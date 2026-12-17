//! A single smux v1 stream per SSM port session, implemented directly in Rust.
//! Independent sessions isolate TCP connections and allow bounded cancellation.
use anyhow::{Context, Result, bail, ensure};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

const STREAM: u32 = 3;
const DATA_SIZE: usize = 32 * 1024;

fn header(command: u8, size: u16, stream: u32) -> [u8; 8] {
    let mut bytes = [1, command, 0, 0, 0, 0, 0, 0];
    bytes[2..4].copy_from_slice(&size.to_le_bytes());
    bytes[4..8].copy_from_slice(&stream.to_le_bytes());
    bytes
}

pub(super) async fn bridge<T, S>(local: T, wire: S) -> Result<()>
where
    T: AsyncRead + AsyncWrite + Unpin,
    S: AsyncRead + AsyncWrite + Unpin,
{
    let (mut input, mut output) = tokio::io::split(local);
    let (mut reader, mut writer) = tokio::io::split(wire);
    writer.write_all(&header(0, 0, STREAM)).await?; // SYN
    let upload = async {
        let mut buffer = vec![0; DATA_SIZE];
        loop {
            let size = input.read(&mut buffer).await?;
            if size == 0 {
                writer.write_all(&header(1, 0, STREAM)).await?; // FIN
                writer.shutdown().await?;
                return Ok::<_, anyhow::Error>(());
            }
            writer.write_all(&header(2, size as u16, STREAM)).await?;
            writer.write_all(&buffer[..size]).await?;
        }
    };
    let download = async {
        let mut buffer = vec![0; u16::MAX as usize];
        loop {
            let mut frame = [0; 8];
            reader
                .read_exact(&mut frame)
                .await
                .context("SSM port stream closed")?;
            let size = u16::from_le_bytes(frame[2..4].try_into().unwrap()) as usize;
            let stream = u32::from_le_bytes(frame[4..8].try_into().unwrap());
            ensure!(frame[0] == 1, "Unsupported SSM smux protocol version");
            match frame[1] {
                2 => {
                    // PSH
                    ensure!(
                        stream == STREAM,
                        "SSM returned data for an unknown TCP stream"
                    );
                    reader.read_exact(&mut buffer[..size]).await?;
                    output.write_all(&buffer[..size]).await?;
                }
                1 => {
                    // FIN
                    ensure!(
                        stream == STREAM && size == 0,
                        "Invalid SSM port close frame"
                    );
                    output.shutdown().await?;
                    return Ok(());
                }
                3 => {
                    ensure!(size == 0, "Invalid SSM port keepalive");
                } // NOP
                _ => bail!("Unsupported SSM port frame"),
            }
        }
    };
    tokio::select! { result = upload => result, result = download => result }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn native_smux_preserves_binary_data_and_remote_close() {
        let (mut app, local) = tokio::io::duplex(131072);
        let (wire, mut agent) = tokio::io::duplex(131072);
        let bytes = (0..=255).cycle().take(75000).collect::<Vec<_>>();
        let client = async {
            app.write_all(&bytes).await.unwrap();
            let mut response = Vec::new();
            app.read_to_end(&mut response).await.unwrap();
            assert_eq!(response, bytes);
        };
        let server = async {
            let mut syn = [0; 8];
            agent.read_exact(&mut syn).await.unwrap();
            assert_eq!(syn, header(0, 0, STREAM));
            let mut received: Vec<u8> = Vec::new();
            while received.len() < bytes.len() {
                let mut frame = [0; 8];
                agent.read_exact(&mut frame).await.unwrap();
                let size = u16::from_le_bytes(frame[2..4].try_into().unwrap()) as usize;
                assert_eq!(frame[1], 2);
                let mut block = vec![0; size];
                agent.read_exact(&mut block).await.unwrap();
                received.extend(&block);
                // Exercise partial frame reads and all byte values.
                for fragment in header(2, size as u16, STREAM).chunks(3) {
                    agent.write_all(fragment).await.unwrap();
                }
                agent.write_all(&block).await.unwrap();
            }
            assert_eq!(received, bytes);
            agent.write_all(&header(3, 0, 0)).await.unwrap();
            agent.write_all(&header(1, 0, STREAM)).await.unwrap();
        };
        let (result, _, _) = tokio::join!(bridge(local, wire), client, server);
        result.unwrap();
    }
}
