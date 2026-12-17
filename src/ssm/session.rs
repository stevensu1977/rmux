use std::process::Output;
use std::time::Duration;

use anyhow::{Context, Result, bail, ensure};
use aws_config::{BehaviorVersion, Region, retry::RetryConfig, timeout::TimeoutConfig};
use aws_sdk_ssm::error::ProvideErrorMetadata;
use tokio::signal::unix::{SignalKind, signal};
use tokio_tungstenite::tungstenite::protocol::WebSocketConfig;
use url::Url;

use super::{COMMAND_DOCUMENT, SsmConnection, channel::Channel, protocol::MAX_MESSAGE};

pub(super) async fn run(
    connection: &SsmConnection,
    script: Option<&str>,
    interactive: bool,
    file_stream: Option<tokio::io::DuplexStream>,
) -> Result<Output> {
    run_session(connection, script, interactive, file_stream, None, None).await
}

pub(super) async fn run_port(
    connection: &SsmConnection,
    config: &crate::forward::ForwardConfig,
    stream: tokio::io::DuplexStream,
    stop: tokio::sync::watch::Receiver<bool>,
) -> Result<()> {
    run_session(
        connection,
        None,
        false,
        Some(stream),
        Some(config),
        Some(stop),
    )
    .await?;
    Ok(())
}

async fn run_session(
    connection: &SsmConnection,
    script: Option<&str>,
    interactive: bool,
    file_stream: Option<tokio::io::DuplexStream>,
    port: Option<&crate::forward::ForwardConfig>,
    mut stop: Option<tokio::sync::watch::Receiver<bool>>,
) -> Result<Output> {
    if stop.as_ref().is_some_and(|stop| *stop.borrow()) {
        return Ok(Output {
            status: super::remote_status(0),
            stdout: Vec::new(),
            stderr: Vec::new(),
        });
    }
    // Register before starting the session so a GUI cancellation cannot skip cleanup.
    let mut terminate = signal(SignalKind::terminate())?;
    let mut interrupt = signal(SignalKind::interrupt())?;
    let mut hangup = signal(SignalKind::hangup())?;
    let mut loader = aws_config::defaults(BehaviorVersion::latest())
        .retry_config(RetryConfig::standard().with_max_attempts(1))
        .timeout_config(
            TimeoutConfig::builder()
                .connect_timeout(Duration::from_secs(10))
                .operation_timeout(Duration::from_secs(15))
                .build(),
        );
    if let Some(profile) = &connection.profile {
        loader = loader.profile_name(profile);
    }
    if let Some(region) = &connection.region {
        loader = loader.region(Region::new(region.clone()));
    }
    let config = tokio::time::timeout(Duration::from_secs(15), loader.load())
        .await
        .context("AWS configuration loading timed out")?;
    if stop.as_ref().is_some_and(|stop| *stop.borrow()) {
        return Ok(Output {
            status: super::remote_status(0),
            stdout: Vec::new(),
            stderr: Vec::new(),
        });
    }
    let region = config
        .region()
        .context(
            "AWS Region is missing. Set the host's AWS Region or configure it in your AWS profile.",
        )?
        .as_ref();
    let client = aws_sdk_ssm::Client::new(&config);
    let kms = aws_sdk_kms::Client::new(&config);
    let mut request = client
        .start_session()
        .target(&connection.target)
        .reason(if port.is_some() {
            "rmux forward"
        } else if file_stream.is_some() {
            "rmux files"
        } else {
            "rmux terminal"
        });
    if let Some(port) = port {
        // Both documents provide a native binary port data channel. Newer agents
        // multiplex TCP with smux v1; no shell, remote helper or plugin is used.
        request = request
            .document_name(
                if matches!(port.remote_host.as_str(), "127.0.0.1" | "localhost") {
                    "AWS-StartPortForwardingSession"
                } else {
                    "AWS-StartPortForwardingSessionToRemoteHost"
                },
            )
            .parameters("portNumber", vec![port.remote_port.to_string()])
            .parameters("localPortNumber", vec!["0".into()]);
        if !matches!(port.remote_host.as_str(), "127.0.0.1" | "localhost") {
            request = request.parameters("host", vec![port.remote_host.clone()]);
        }
    } else if let Some(script) = script {
        request = request
            .document_name(COMMAND_DOCUMENT)
            .parameters("command", vec![script.to_owned()]);
    }
    let started = request.send().await.context(
        "SSM StartSession failed; check the AWS profile, target, and ssm:StartSession permission",
    )?;
    let session = started
        .session_id
        .as_deref()
        .context("SSM returned no session ID")?;

    // Every path after StartSession (including bad URLs, cancellation, KMS,
    // handshake failure and timeout) converges on TerminateSession.
    let stream = async {
        let stream_url = started
            .stream_url
            .as_deref()
            .context("SSM returned no stream URL")?;
        validate_stream_url(stream_url, region, session)?;
        let token = started
            .token_value
            .as_deref()
            .context("SSM returned no data-channel token")?;
        let ws_config = WebSocketConfig::default()
            .max_message_size(Some(MAX_MESSAGE))
            .max_frame_size(Some(MAX_MESSAGE));
        let (mut socket, _) = tokio::time::timeout(
            Duration::from_secs(10),
            tokio_tungstenite::connect_async_with_config(stream_url, Some(ws_config), false),
        )
        .await
        .context("SSM WebSocket connection timed out")?
        .map_err(|_| {
            anyhow::anyhow!("could not establish a TLS-verified SSM WebSocket connection")
        })?;
        let is_file_stream = file_stream.is_some();
        let channel = Channel::new(session, &connection.target, Some(&kms));
        let run = async {
            if port.is_some() {
                channel
                    .run_port(
                        &mut socket,
                        token,
                        file_stream.context("Missing port stream")?,
                    )
                    .await
            } else {
                channel
                    .run_with_stream(&mut socket, token, interactive, file_stream)
                    .await
            }
        };
        if interactive || is_file_stream {
            run.await
        } else {
            tokio::time::timeout(Duration::from_secs(30), run)
                .await
                .context("SSM query timed out after 30 seconds")?
        }
    };
    let result = tokio::select! {
        result = stream => result,
        _ = terminate.recv() => Err(anyhow::anyhow!("SSM session cancelled")),
        _ = interrupt.recv() => Err(anyhow::anyhow!("SSM session interrupted")),
        _ = hangup.recv() => Err(anyhow::anyhow!("SSM terminal closed")),
        _ = async {
            if let Some(stop) = &mut stop {
                if !*stop.borrow() { let _ = stop.changed().await; }
            } else { std::future::pending::<()>().await; }
        } => Ok(Output { status: super::remote_status(0), stdout: Vec::new(), stderr: Vec::new() }),
    };
    // Use a bounded attempt even when the data channel has already disconnected.
    let cleanup = tokio::time::timeout(
        Duration::from_secs(5),
        client.terminate_session().session_id(session).send(),
    )
    .await;
    match cleanup {
        Ok(Ok(_)) => {}
        Ok(Err(error)) if error.as_service_error().is_some_and(session_already_closed) => {}
        Ok(Err(_)) | Err(_) => {
            eprintln!(
                "rmux: could not confirm termination of SSM session {session}; check it in Session Manager."
            );
        }
    }
    result
}

fn session_already_closed(error: &impl ProvideErrorMetadata) -> bool {
    matches!(
        error.code(),
        Some("DoesNotExistException" | "ResourceNotFoundException" | "InvalidSessionId")
    ) || (error.code() == Some("ValidationException")
        && error.message() == Some("Session is not in a valid state"))
}

fn validate_stream_url(value: &str, region: &str, session: &str) -> Result<()> {
    let url = Url::parse(value).context("invalid SSM stream URL")?;
    ensure!(
        url.scheme() == "wss"
            && url.username().is_empty()
            && url.password().is_none()
            && url.port().is_none_or(|port| port == 443)
            && url.fragment().is_none(),
        "SSM stream must use an authenticated AWS TLS endpoint"
    );
    let host = url.host_str().context("SSM stream URL has no host")?;
    let valid = ["amazonaws.com", "amazonaws.com.cn", "api.aws"]
        .iter()
        .any(|suffix| {
            ["ssmmessages", "ssmmessages-fips"].iter().any(|service| {
                host == format!("{service}.{region}.{suffix}")
                    || host
                        .strip_suffix(&format!(".{service}.{region}.vpce.{suffix}"))
                        .is_some_and(|prefix| prefix.starts_with("vpce-") && !prefix.contains('.'))
            })
        });
    ensure!(valid, "SSM returned an unexpected stream endpoint");
    ensure!(
        url.path() == format!("/v1/data-channel/{session}"),
        "SSM stream URL does not match the created session"
    );
    if url
        .query_pairs()
        .any(|(key, value)| key == "role" && value == "publish_subscribe")
    {
        Ok(())
    } else {
        bail!("SSM stream URL has no publish-subscribe role");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recognizes_already_terminated_sessions_without_hiding_other_errors() {
        use aws_sdk_ssm::{
            error::ErrorMetadata, operation::terminate_session::TerminateSessionError,
        };

        for (code, message, closed) in [
            ("InvalidSessionId", "already gone", true),
            ("DoesNotExistException", "already gone", true),
            ("ResourceNotFoundException", "already gone", true),
            (
                "ValidationException",
                "Session is not in a valid state",
                true,
            ),
            ("ValidationException", "Invalid session ID", false),
            (
                "AccessDeniedException",
                "Session is not in a valid state",
                false,
            ),
            ("InternalServerError", "try again", false),
        ] {
            let error = TerminateSessionError::generic(
                ErrorMetadata::builder().code(code).message(message).build(),
            );
            assert_eq!(session_already_closed(&error), closed, "{code}: {message}");
        }
    }

    #[test]
    fn accepts_only_tls_aws_streams_for_the_created_session_and_region() {
        for host in [
            "ssmmessages.us-west-2.amazonaws.com",
            "ssmmessages-fips.us-west-2.amazonaws.com",
            "vpce-123-abc.ssmmessages.us-west-2.vpce.amazonaws.com",
            "ssmmessages.us-west-2.api.aws",
        ] {
            assert!(
                validate_stream_url(
                    &format!("wss://{host}/v1/data-channel/session?role=publish_subscribe"),
                    "us-west-2",
                    "session"
                )
                .is_ok()
            );
        }
        for url in [
            "ws://ssmmessages.us-west-2.amazonaws.com/v1/data-channel/session?role=publish_subscribe",
            "wss://ssmmessages.us-west-2.amazonaws.com.evil.test/v1/data-channel/session?role=publish_subscribe",
            "wss://ssmmessages.us-east-1.amazonaws.com/v1/data-channel/session?role=publish_subscribe",
            "wss://ssmmessages.us-west-2.amazonaws.com/v1/data-channel/other?role=publish_subscribe",
            "wss://token@ssmmessages.us-west-2.amazonaws.com/v1/data-channel/session?role=publish_subscribe",
        ] {
            assert!(validate_stream_url(url, "us-west-2", "session").is_err());
        }
    }
}
