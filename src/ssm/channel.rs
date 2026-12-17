use std::collections::BTreeMap;
use std::io::{self, Write};
use std::process::Output;
use std::time::Duration;

use anyhow::{Context, Result, bail, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, DuplexStream, WriteHalf};
use tokio::time::Instant;
use tokio_tungstenite::{
    WebSocketStream,
    tungstenite::{Error as WebSocketError, Message},
};

use super::{crypto::Cipher, protocol::Packet, remote_status, terminal::Terminal};

// This is the data-channel protocol version, not an external plugin executable.
const PROTOCOL_VERSION: &str = "1.2.764.0";
const MAX_BUFFERED: usize = 64;
const MAX_QUERY_OUTPUT: usize = 64 * 1024 * 1024;

struct Pending {
    packet: Packet,
    encoded: Vec<u8>,
    first_sent: Instant,
    last_sent: Instant,
}

pub(super) struct Channel<'a> {
    session: &'a str,
    target: &'a str,
    kms: Option<&'a aws_sdk_kms::Client>,
    cipher: Option<Cipher>,
    incoming: BTreeMap<u64, Packet>,
    outgoing: BTreeMap<u64, Pending>,
    expected: u64,
    next: u64,
    ready: bool,
    negotiated: bool,
    paused: bool,
    stdout: Vec<u8>,
    stderr: Vec<u8>,
    exit_code: u8,
    file_output: Option<WriteHalf<DuplexStream>>,
    file_ready: bool,
    file_prefix: Vec<u8>,
    file_frames: Vec<u8>,
    port_stream: bool,
}

impl<'a> Channel<'a> {
    pub fn new(session: &'a str, target: &'a str, kms: Option<&'a aws_sdk_kms::Client>) -> Self {
        Self {
            session,
            target,
            kms,
            cipher: None,
            incoming: BTreeMap::new(),
            outgoing: BTreeMap::new(),
            expected: 0,
            next: 0,
            ready: false,
            negotiated: false,
            paused: false,
            stdout: Vec::new(),
            stderr: Vec::new(),
            exit_code: 0,
            file_output: None,
            file_ready: false,
            file_prefix: Vec::new(),
            file_frames: Vec::new(),
            port_stream: false,
        }
    }

    #[cfg(test)]
    pub async fn run<S: AsyncRead + AsyncWrite + Unpin>(
        self,
        socket: &mut WebSocketStream<S>,
        token: &str,
        interactive: bool,
    ) -> Result<Output> {
        self.run_with_stream(socket, token, interactive, None).await
    }

    pub async fn run_with_stream<S: AsyncRead + AsyncWrite + Unpin>(
        self,
        socket: &mut WebSocketStream<S>,
        token: &str,
        interactive: bool,
        stream: Option<DuplexStream>,
    ) -> Result<Output> {
        self.run_stream(socket, token, interactive, stream, false)
            .await
    }

    pub async fn run_port<S: AsyncRead + AsyncWrite + Unpin>(
        self,
        socket: &mut WebSocketStream<S>,
        token: &str,
        stream: DuplexStream,
    ) -> Result<Output> {
        self.run_stream(socket, token, false, Some(stream), true)
            .await
    }

    async fn run_stream<S: AsyncRead + AsyncWrite + Unpin>(
        mut self,
        socket: &mut WebSocketStream<S>,
        token: &str,
        interactive: bool,
        stream: Option<DuplexStream>,
        port_stream: bool,
    ) -> Result<Output> {
        self.port_stream = port_stream;
        let mut file_input = stream.map(|stream| {
            let (input, output) = tokio::io::split(stream);
            self.file_output = Some(output);
            input
        });
        let mut file_buffer = vec![0; 16 * 1024];
        // The token is sent only over the validated TLS stream and never formatted into errors.
        send(
            socket,
            Message::Text(
                json!({
                    "MessageSchemaVersion": "1.0",
                    "RequestId": uuid::Uuid::new_v4(),
                    "TokenValue": token,
                    "ClientId": uuid::Uuid::new_v4(),
                    "ClientVersion": PROTOCOL_VERSION
                })
                .to_string()
                .into(),
            ),
        )
        .await?;
        let mut terminal = None;
        let mut size = (0, 0);
        let mut tick = tokio::time::interval(Duration::from_millis(20));
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let started = Instant::now();
        let mut last_ping = Instant::now();
        let mut last_received = Instant::now();
        loop {
            tokio::select! {
                input = async {
                    match file_input.as_mut() {
                        Some(input) => input.read(&mut file_buffer).await,
                        None => std::future::pending().await,
                    }
                }, if (self.file_ready || self.port_stream) && self.ready && !self.paused && self.outgoing.len() < MAX_BUFFERED => {
                    let count = input?;
                    if count == 0 { break; }
                    let frame = if self.port_stream {
                        file_buffer[..count].to_vec()
                    } else {
                        let mut frame = STANDARD.encode(&file_buffer[..count]).into_bytes();
                        frame.push(b'\n');
                        frame
                    };
                    self.input(socket, 1, frame).await?;
                }
                incoming = socket.next() => {
                    last_received = Instant::now();
                    match incoming {
                        Some(Ok(Message::Binary(bytes))) => {
                            let packet = Packet::decode(&bytes)?;
                            if self.receive(socket, packet, interactive).await? { break; }
                        }
                        Some(Ok(Message::Ping(bytes))) => send(socket, Message::Pong(bytes)).await?,
                        Some(Ok(Message::Pong(_))) => {},
                        Some(Ok(Message::Close(_))) | None => {
                            // A bare WebSocket close does not prove that remote work completed.
                            bail!("SSM connection closed before the session finished");
                        }
                        Some(Err(error)) => bail!(
                            "SSM connection lost ({}); input will not be replayed into another session",
                            connection_error(&error)
                        ),
                        Some(Ok(_)) => bail!("unexpected SSM WebSocket message"),
                    }
                }
                _ = tick.tick() => {
                    ensure!(self.ready || started.elapsed() < Duration::from_secs(20), "SSM handshake timed out");
                    ensure!(self.port_stream || file_input.is_none() || self.file_ready || started.elapsed() < Duration::from_secs(25),
                        "SSM file server did not become ready; install openssh-sftp-server on the node");
                    ensure!(last_received.elapsed() < Duration::from_secs(90), "SSM connection stopped responding");
                    if last_ping.elapsed() >= Duration::from_secs(20) {
                        send(socket, Message::Ping(Vec::new().into())).await?;
                        last_ping = Instant::now();
                    }
                    for pending in self.outgoing.values_mut() {
                        ensure!(pending.first_sent.elapsed() < Duration::from_secs(30), "SSM input acknowledgement timed out");
                        if !self.paused && pending.last_sent.elapsed() >= Duration::from_secs(2) {
                            send(socket, Message::Binary(pending.encoded.clone().into())).await?;
                            pending.last_sent = Instant::now();
                        }
                    }
                    if self.ready && !self.paused && self.outgoing.len() < MAX_BUFFERED {
                        if interactive && terminal.is_none() {
                            terminal = Some(Terminal::enter(libc::STDIN_FILENO)?);
                        }
                        let current_size = terminal.as_ref().map_or((120,40), Terminal::size);
                        if file_input.is_none() && size != current_size {
                            self.input(socket, 3, serde_json::to_vec(&json!({
                                "cols": current_size.0, "rows": current_size.1
                            }))?).await?;
                            size = current_size;
                        }
                        // The resize above can consume the last available slot.
                        // Leave stdin unread until ACKs make room again.
                        if self.outgoing.len() < MAX_BUFFERED
                            && let Some(terminal) = &terminal
                            && let Some(input) = terminal.read_ready()? {
                                if input.is_empty() { break; }
                                self.input(socket, 1, input).await?;
                            }
                    }
                }
            }
        }
        ensure!(
            self.incoming.is_empty(),
            "SSM session ended with missing output messages"
        );
        ensure!(
            self.port_stream || file_input.is_none() || self.file_ready,
            "SSM file server did not start. The node requires python3 and openssh-sftp-server accessible to the Session Manager OS user."
        );
        Ok(Output {
            status: remote_status(self.exit_code),
            stdout: self.stdout,
            stderr: self.stderr,
        })
    }

    async fn input<S: AsyncRead + AsyncWrite + Unpin>(
        &mut self,
        socket: &mut WebSocketStream<S>,
        payload_type: u32,
        mut payload: Vec<u8>,
    ) -> Result<()> {
        ensure!(
            self.outgoing.len() < MAX_BUFFERED,
            "SSM input buffer is full"
        );
        if payload_type == 1
            && let Some(cipher) = &self.cipher
        {
            payload = cipher.encrypt(&payload)?;
        }
        let packet = Packet::new("input_stream_data", self.next, payload_type, payload);
        self.next = self
            .next
            .checked_add(1)
            .context("SSM input sequence overflow")?;
        let encoded = packet.encode();
        send(socket, Message::Binary(encoded.clone().into())).await?;
        self.outgoing.insert(
            packet.sequence,
            Pending {
                packet,
                encoded,
                first_sent: Instant::now(),
                last_sent: Instant::now(),
            },
        );
        Ok(())
    }

    async fn receive<S: AsyncRead + AsyncWrite + Unpin>(
        &mut self,
        socket: &mut WebSocketStream<S>,
        packet: Packet,
        interactive: bool,
    ) -> Result<bool> {
        match packet.kind.as_str() {
            "acknowledge" => {
                let ack: Value = serde_json::from_slice(&packet.payload)
                    .context("invalid SSM acknowledgement")?;
                if let Some(sequence) = ack["AcknowledgedMessageSequenceNumber"].as_u64()
                    && let Some(pending) = self.outgoing.get(&sequence)
                    && ack["AcknowledgedMessageId"].as_str() == Some(&pending.packet.id.to_string())
                    && ack["AcknowledgedMessageType"] == "input_stream_data"
                    && ack["IsSequentialMessage"] == true
                {
                    self.outgoing.remove(&sequence);
                }
            }
            "start_publication" => self.paused = false,
            "pause_publication" => self.paused = true,
            "channel_closed" => {
                let closed: Value = serde_json::from_slice(&packet.payload)
                    .context("invalid SSM session-close message")?;
                ensure!(
                    closed["SessionId"].as_str() == Some(self.session),
                    "SSM closed a different session"
                );
                if let Some(output) = closed["Output"].as_str().filter(|text| !text.is_empty()) {
                    bail!("SSM session ended: {output}");
                }
                return Ok(true);
            }
            "output_stream_data" => {
                if packet.sequence > self.expected && !self.incoming.contains_key(&packet.sequence)
                {
                    ensure!(
                        self.incoming.len() < MAX_BUFFERED,
                        "SSM output reorder buffer is full"
                    );
                    ensure!(
                        packet.sequence - self.expected <= MAX_BUFFERED as u64,
                        "SSM output sequence gap is too large"
                    );
                }
                // ACK duplicates too, but never display or decrypt their payload twice.
                send(
                    socket,
                    Message::Binary(packet.acknowledge()?.encode().into()),
                )
                .await?;
                if packet.sequence >= self.expected {
                    if let Some(previous) = self.incoming.get(&packet.sequence) {
                        ensure!(
                            previous.id == packet.id && previous.payload == packet.payload,
                            "conflicting SSM output sequence"
                        );
                    } else {
                        self.incoming.insert(packet.sequence, packet);
                    }
                    while let Some(packet) = self.incoming.remove(&self.expected) {
                        self.process(socket, packet, interactive).await?;
                        self.expected = self
                            .expected
                            .checked_add(1)
                            .context("SSM output sequence overflow")?;
                    }
                }
            }
            _ => bail!("unsupported SSM data-channel message"),
        }
        Ok(false)
    }

    async fn process<S: AsyncRead + AsyncWrite + Unpin>(
        &mut self,
        socket: &mut WebSocketStream<S>,
        mut packet: Packet,
        interactive: bool,
    ) -> Result<()> {
        match packet.payload_type {
            5 => {
                ensure!(
                    !self.negotiated && !self.ready,
                    "repeated SSM handshake request"
                );
                let request: Value = serde_json::from_slice(&packet.payload)
                    .context("invalid SSM handshake request")?;
                if self.port_stream {
                    let version = request["AgentVersion"]
                        .as_str()
                        .unwrap_or_default()
                        .split('.')
                        .map(str::parse::<u32>)
                        .collect::<std::result::Result<Vec<_>, _>>();
                    ensure!(
                        version.is_ok_and(|parts| parts.len() == 4
                            && parts.as_slice() >= [3, 1, 1374, 0].as_slice()),
                        "Native port forwarding requires SSM Agent 3.1.1374.0 or newer; update the agent on the managed node"
                    );
                }
                let actions = request["RequestedClientActions"]
                    .as_array()
                    .context("SSM handshake has no client actions")?;
                let mut processed = Vec::new();
                let mut errors = Vec::new();
                let mut session_type = false;
                for action in actions {
                    let kind = action["ActionType"]
                        .as_str()
                        .context("SSM handshake action has no type")?;
                    let params = &action["ActionParameters"];
                    let result: Result<Value> = match kind {
                        "SessionType" => {
                            let accepted = if self.port_stream {
                                params["SessionType"] == "Port"
                            } else {
                                matches!(
                                    params["SessionType"].as_str(),
                                    Some(
                                        "Standard_Stream"
                                            | "InteractiveCommands"
                                            | "NonInteractiveCommands"
                                    )
                                )
                            };
                            if accepted && !session_type {
                                session_type = true;
                                Ok(Value::Null)
                            } else {
                                Err(anyhow::anyhow!("unsupported or repeated SSM session type"))
                            }
                        }
                        "KMSEncryption" => {
                            if self.cipher.is_some() {
                                Err(anyhow::anyhow!("repeated SSM encryption action"))
                            } else {
                                self.negotiate(params).await
                            }
                        }
                        _ => Err(anyhow::anyhow!("unsupported SSM handshake action: {kind}")),
                    };
                    match result {
                        Ok(value) => processed.push(json!({"ActionType":kind, "ActionStatus":1, "ActionResult":value, "Error":""})),
                        Err(error) => {
                            let message = error.to_string();
                            processed.push(json!({"ActionType":kind, "ActionStatus":2, "ActionResult":null, "Error":message}));
                            errors.push(message);
                        }
                    }
                }
                if !session_type {
                    errors.push("SSM handshake did not select the requested session type".into());
                }
                self.input(socket, 6, serde_json::to_vec(&json!({
                    "ClientVersion": PROTOCOL_VERSION, "ProcessedClientActions": processed, "Errors": errors
                }))?).await?;
                ensure!(
                    errors.is_empty(),
                    "SSM handshake failed: {}",
                    errors.join("; ")
                );
                self.negotiated = true;
            }
            7 => {
                ensure!(
                    self.negotiated && !self.ready,
                    "SSM handshake completed without negotiation"
                );
                let complete: Value = serde_json::from_slice(&packet.payload)
                    .context("invalid SSM handshake completion")?;
                if interactive
                    && let Some(message) = complete["CustomerMessage"]
                        .as_str()
                        .filter(|s| !s.is_empty())
                {
                    writeln!(io::stdout(), "{message}")?;
                }
                self.ready = true;
            }
            8 => {
                let cipher = self
                    .cipher
                    .as_ref()
                    .context("SSM sent an encryption challenge before key negotiation")?;
                let challenge: Value = serde_json::from_slice(&packet.payload)
                    .context("invalid SSM encryption challenge")?;
                let encrypted = STANDARD.decode(
                    challenge["Challenge"]
                        .as_str()
                        .context("SSM challenge is missing")?,
                )?;
                let plaintext = zeroize::Zeroizing::new(cipher.decrypt(&encrypted)?);
                let response = cipher.encrypt(&plaintext)?;
                self.input(
                    socket,
                    9,
                    serde_json::to_vec(&json!({"Challenge":STANDARD.encode(response)}))?,
                )
                .await?;
            }
            1 | 11 | 12 => {
                // Pre-handshake agents send plain shell output directly. Once a
                // handshake starts, data is forbidden until it completes.
                ensure!(
                    self.ready || !self.negotiated,
                    "SSM sent terminal data before handshake completion"
                );
                self.ready = true;
                if let Some(cipher) = &self.cipher {
                    packet.payload = cipher.decrypt(&packet.payload)?;
                }
                if packet.payload_type == 12 {
                    self.exit_code = std::str::from_utf8(&packet.payload)?
                        .trim()
                        .parse()
                        .context("invalid SSM exit code")?;
                } else if self.port_stream {
                    ensure!(packet.payload_type == 1, "Unexpected SSM port output type");
                    self.file_output
                        .as_mut()
                        .context("Missing SSM port stream")?
                        .write_all(&packet.payload)
                        .await?;
                } else if let Some(output) = self.file_output.as_mut() {
                    if !self.file_ready {
                        const MARKER: &[u8] = b"\x1eRMUX_SFTP_READY\x1f";
                        self.file_prefix.extend(&packet.payload);
                        if let Some(position) = self
                            .file_prefix
                            .windows(MARKER.len())
                            .position(|s| s == MARKER)
                        {
                            self.file_ready = true;
                            self.file_frames
                                .extend(&self.file_prefix[position + MARKER.len()..]);
                            self.file_prefix.clear();
                        } else {
                            ensure!(
                                self.file_prefix.len() <= 8192,
                                "Unexpected output before SSM file server readiness"
                            );
                        }
                    } else {
                        self.file_frames.extend(&packet.payload);
                    }
                    while let Some(newline) = self.file_frames.iter().position(|b| *b == b'\n') {
                        ensure!(newline <= 32768, "SSM file frame is too large");
                        let frame = STANDARD
                            .decode(&self.file_frames[..newline])
                            .context("Invalid SSM file frame encoding")?;
                        output.write_all(&frame).await?;
                        self.file_frames.drain(..=newline);
                    }
                    ensure!(
                        self.file_frames.len() <= 32768,
                        "Unterminated SSM file frame"
                    );
                } else if interactive {
                    if packet.payload_type == 11 {
                        io::stderr().write_all(&packet.payload)?;
                        io::stderr().flush()?;
                    } else {
                        io::stdout().write_all(&packet.payload)?;
                        io::stdout().flush()?;
                    }
                } else {
                    ensure!(
                        self.stdout.len() + self.stderr.len() + packet.payload.len()
                            <= MAX_QUERY_OUTPUT,
                        "SSM query output exceeds 64 MiB"
                    );
                    if packet.payload_type == 11 {
                        self.stderr.extend(packet.payload);
                    } else {
                        self.stdout.extend(packet.payload);
                    }
                }
            }
            2 => bail!(
                "SSM agent reported: {}",
                String::from_utf8_lossy(&packet.payload)
            ),
            10 if self.port_stream => {
                let flag = u32::from_be_bytes(
                    packet
                        .payload
                        .as_slice()
                        .try_into()
                        .context("Invalid SSM port flag")?,
                );
                ensure!(
                    flag != 3,
                    "Connection to the destination port failed; check the remote address and port"
                );
                bail!("SSM port session ended (flag {flag})");
            }
            _ => bail!("unsupported SSM payload type {}", packet.payload_type),
        }
        Ok(())
    }

    async fn negotiate(&mut self, params: &Value) -> Result<Value> {
        let key = params["KMSKeyId"]
            .as_str()
            .context("SSM KMS key ID is missing")?;
        let client = self.kms.context("SSM encryption requires a KMS client")?;
        let (cipher, encrypted) = Cipher::negotiate(client, key, self.session, self.target).await?;
        self.cipher = Some(cipher);
        Ok(json!({"KMSCipherTextKey": STANDARD.encode(encrypted), "KMSCipherTextHash": null}))
    }
}

fn connection_error(error: &WebSocketError) -> String {
    // Never format an entire WebSocket error: HTTP responses or buffered
    // messages can contain a token or terminal input.
    match error {
        WebSocketError::Io(error) => format!("I/O: {}", error.kind()),
        WebSocketError::Protocol(error) => format!("protocol: {error}"),
        WebSocketError::Tls(_) => "TLS error".into(),
        WebSocketError::Capacity(_) => "message capacity exceeded".into(),
        WebSocketError::ConnectionClosed | WebSocketError::AlreadyClosed => "socket closed".into(),
        _ => "WebSocket transport error".into(),
    }
}

async fn send<S: AsyncRead + AsyncWrite + Unpin>(
    socket: &mut WebSocketStream<S>,
    message: Message,
) -> Result<()> {
    tokio::time::timeout(Duration::from_secs(5), socket.send(message))
        .await
        .context("SSM WebSocket write timed out")?
        .map_err(|_| anyhow::anyhow!("could not write to SSM data channel"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{DuplexStream, duplex};
    use tokio_tungstenite::tungstenite::protocol::Role;

    async fn pair() -> (WebSocketStream<DuplexStream>, WebSocketStream<DuplexStream>) {
        let (left, right) = duplex(64 * 1024);
        tokio::join!(
            WebSocketStream::from_raw_socket(left, Role::Client, None),
            WebSocketStream::from_raw_socket(right, Role::Server, None),
        )
    }

    async fn receive_packet(socket: &mut WebSocketStream<DuplexStream>) -> Packet {
        let Message::Binary(bytes) = socket.next().await.unwrap().unwrap() else {
            panic!("expected binary message");
        };
        Packet::decode(&bytes).unwrap()
    }

    async fn output(
        socket: &mut WebSocketStream<DuplexStream>,
        sequence: u64,
        kind: u32,
        payload: Vec<u8>,
    ) {
        send(
            socket,
            Message::Binary(
                Packet::new("output_stream_data", sequence, kind, payload)
                    .encode()
                    .into(),
            ),
        )
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn file_frames_preserve_all_byte_values_across_split_packets_and_reject_corruption() {
        let (mut socket, _agent) = pair().await;
        let (mut reader, stream) = tokio::io::duplex(8192);
        let (_, writer) = tokio::io::split(stream);
        let mut channel = Channel::new("session", "i-1234abcd", None);
        channel.ready = true;
        channel.file_output = Some(writer);
        let bytes = (0..=255).cycle().take(2048).collect::<Vec<u8>>();
        let mut wire = b"\x1eRMUX_SFTP_READY\x1f".to_vec();
        wire.extend(STANDARD.encode(&bytes).as_bytes());
        wire.push(b'\n');
        for chunk in wire.chunks(13) {
            channel
                .process(
                    &mut socket,
                    Packet::new("output_stream_data", 0, 1, chunk.to_vec()),
                    false,
                )
                .await
                .unwrap();
        }
        let mut decoded = vec![0; bytes.len()];
        reader.read_exact(&mut decoded).await.unwrap();
        assert_eq!(decoded, bytes);
        assert!(
            channel.stdout.is_empty(),
            "File data must not accumulate in query output"
        );
        assert!(
            channel
                .process(
                    &mut socket,
                    Packet::new("output_stream_data", 0, 1, b"invalid!\n".to_vec()),
                    false
                )
                .await
                .is_err()
        );
    }

    #[tokio::test]
    async fn port_handshake_streams_raw_binary_and_reports_destination_failure() {
        let (mut client, mut agent) = pair().await;
        let (mut app, wire) = duplex(8192);
        let bytes = (0..=255).collect::<Vec<_>>();
        let (done, finished) = tokio::sync::oneshot::channel();
        let server = async {
            assert!(matches!(
                agent.next().await.unwrap().unwrap(),
                Message::Text(_)
            ));
            output(&mut agent, 0, 5, serde_json::to_vec(&json!({
                "AgentVersion":"3.3.0.0",
                "RequestedClientActions":[{"ActionType":"SessionType","ActionParameters":{"SessionType":"Port"}}]
            })).unwrap()).await;
            assert_eq!(receive_packet(&mut agent).await.kind, "acknowledge");
            let handshake = receive_packet(&mut agent).await;
            let response: Value = serde_json::from_slice(&handshake.payload).unwrap();
            assert_eq!(response["Errors"], json!([]));
            send(
                &mut agent,
                Message::Binary(handshake.acknowledge().unwrap().encode().into()),
            )
            .await
            .unwrap();
            output(&mut agent, 1, 7, b"{}".to_vec()).await;
            assert_eq!(receive_packet(&mut agent).await.kind, "acknowledge");
            let input = receive_packet(&mut agent).await;
            assert_eq!(input.payload_type, 1);
            assert_eq!(
                input.payload, bytes,
                "Port data must not be base64 encoded or resized"
            );
            send(
                &mut agent,
                Message::Binary(input.acknowledge().unwrap().encode().into()),
            )
            .await
            .unwrap();
            output(&mut agent, 2, 1, bytes.clone()).await;
            assert_eq!(receive_packet(&mut agent).await.kind, "acknowledge");
            output(&mut agent, 3, 10, 3_u32.to_be_bytes().to_vec()).await;
            assert_eq!(receive_packet(&mut agent).await.kind, "acknowledge");
            let _ = done.send(());
        };
        let app_io = async {
            app.write_all(&bytes).await.unwrap();
            let mut response = vec![0; bytes.len()];
            app.read_exact(&mut response).await.unwrap();
            assert_eq!(response, bytes);
            let _ = finished.await;
        };
        let (run, _, _) = tokio::join!(
            Channel::new("session", "i-1234abcd", None).run_port(&mut client, "test-token", wire),
            server,
            app_io
        );
        assert!(
            run.unwrap_err()
                .to_string()
                .contains("destination port failed")
        );
    }

    #[tokio::test]
    async fn complete_native_handshake_reorders_output_and_deduplicates_retries() {
        let (mut client, mut agent) = pair().await;
        let run = Channel::new("session", "i-1234abcd", None).run(&mut client, "test-token", false);
        let server = async {
            let Message::Text(open) = agent.next().await.unwrap().unwrap() else {
                panic!("no open channel");
            };
            let open: Value = serde_json::from_str(&open).unwrap();
            assert_eq!(open["TokenValue"], "test-token");
            output(&mut agent, 0, 5, serde_json::to_vec(&json!({
                "AgentVersion":"3.3.0",
                "RequestedClientActions":[{"ActionType":"SessionType","ActionParameters":{"SessionType":"InteractiveCommands"}}]
            })).unwrap()).await;
            let ack = receive_packet(&mut agent).await;
            assert_eq!(ack.kind, "acknowledge");
            let response = receive_packet(&mut agent).await;
            assert_eq!(response.payload_type, 6);
            let response_payload: Value = serde_json::from_slice(&response.payload).unwrap();
            assert_eq!(
                response_payload["ProcessedClientActions"][0]["ActionStatus"],
                1
            );
            send(
                &mut agent,
                Message::Binary(response.acknowledge().unwrap().encode().into()),
            )
            .await
            .unwrap();
            output(&mut agent, 1, 7, b"{}".to_vec()).await;
            let second = Packet::new("output_stream_data", 3, 1, b"second".to_vec());
            send(&mut agent, Message::Binary(second.encode().into()))
                .await
                .unwrap();
            output(&mut agent, 2, 1, "first雪".as_bytes().to_vec()).await;
            send(&mut agent, Message::Binary(second.encode().into()))
                .await
                .unwrap();
            let mut acknowledgements = 0;
            while acknowledgements < 4 {
                let packet = receive_packet(&mut agent).await;
                if packet.kind == "acknowledge" {
                    acknowledgements += 1;
                } else {
                    send(
                        &mut agent,
                        Message::Binary(packet.acknowledge().unwrap().encode().into()),
                    )
                    .await
                    .unwrap();
                }
            }
            send(
                &mut agent,
                Message::Binary(
                    Packet::new(
                        "channel_closed",
                        0,
                        0,
                        serde_json::to_vec(&json!({"SessionId":"session","Output":""})).unwrap(),
                    )
                    .encode()
                    .into(),
                ),
            )
            .await
            .unwrap();
        };
        let (result, _) =
            tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(run, server) })
                .await
                .unwrap();
        let result = result.unwrap();
        assert_eq!(result.stdout, "first雪second".as_bytes());
        assert!(result.status.success());
    }

    #[tokio::test]
    async fn unknown_handshake_action_fails_before_terminal_input() {
        let (mut client, mut agent) = pair().await;
        let run = Channel::new("session", "i-1234abcd", None).run(&mut client, "test-token", false);
        let server = async {
            agent.next().await.unwrap().unwrap();
            output(&mut agent, 0, 5, serde_json::to_vec(&json!({
                "RequestedClientActions":[{"ActionType":"FutureEncryption","ActionParameters":{}}]
            })).unwrap()).await;
            assert_eq!(receive_packet(&mut agent).await.kind, "acknowledge");
            let response = receive_packet(&mut agent).await;
            assert_eq!(response.payload_type, 6);
            let response: Value = serde_json::from_slice(&response.payload).unwrap();
            assert!(!response["Errors"].as_array().unwrap().is_empty());
        };
        let (result, _) =
            tokio::time::timeout(Duration::from_secs(3), async { tokio::join!(run, server) })
                .await
                .unwrap();
        assert!(result.unwrap_err().to_string().contains("handshake failed"));
    }

    #[tokio::test]
    async fn acknowledgement_must_match_sequence_uuid_and_type() {
        let (mut client, _agent) = pair().await;
        let mut channel = Channel::new("session", "i-1234abcd", None);
        channel
            .input(&mut client, 1, b"command".to_vec())
            .await
            .unwrap();
        let mut acknowledgement = channel.outgoing[&0].packet.acknowledge().unwrap();
        let correct = acknowledgement.clone();
        let mut payload: Value = serde_json::from_slice(&acknowledgement.payload).unwrap();
        payload["AcknowledgedMessageId"] = json!(uuid::Uuid::new_v4());
        acknowledgement.payload = serde_json::to_vec(&payload).unwrap();
        channel
            .receive(&mut client, acknowledgement, false)
            .await
            .unwrap();
        assert_eq!(channel.outgoing.len(), 1);
        channel.receive(&mut client, correct, false).await.unwrap();
        assert!(channel.outgoing.is_empty());
    }

    #[tokio::test]
    async fn encrypted_challenge_proves_both_directional_keys() {
        let (mut client, mut agent_socket) = pair().await;
        let key: Vec<u8> = (0..64).collect();
        let mut reverse = key[32..].to_vec();
        reverse.extend_from_slice(&key[..32]);
        let agent = Cipher::from_key(zeroize::Zeroizing::new(reverse)).unwrap();
        let mut channel = Channel::new("session", "i-1234abcd", None);
        channel.cipher = Some(Cipher::from_key(zeroize::Zeroizing::new(key)).unwrap());
        let challenge = json!({"Challenge": STANDARD.encode(agent.encrypt(b"challenge").unwrap())});
        channel
            .process(
                &mut client,
                Packet::new(
                    "output_stream_data",
                    0,
                    8,
                    serde_json::to_vec(&challenge).unwrap(),
                ),
                false,
            )
            .await
            .unwrap();
        let response = receive_packet(&mut agent_socket).await;
        assert_eq!(response.payload_type, 9);
        let payload: Value = serde_json::from_slice(&response.payload).unwrap();
        let encrypted = STANDARD
            .decode(payload["Challenge"].as_str().unwrap())
            .unwrap();
        assert_eq!(agent.decrypt(&encrypted).unwrap(), b"challenge");
    }
}
