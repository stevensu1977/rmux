//! Session Manager's binary data-channel envelope.
//! Protocol reference: aws/session-manager-plugin, src/message.
use anyhow::{Context, Result, ensure};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::time::{SystemTime, UNIX_EPOCH};
use uuid::Uuid;

const HEADER: usize = 120;
pub(super) const MAX_MESSAGE: usize = 1024 * 1024;

#[derive(Clone, Debug)]
pub(super) struct Packet {
    pub kind: String,
    pub sequence: u64,
    pub id: Uuid,
    pub payload_type: u32,
    pub payload: Vec<u8>,
}

impl Packet {
    pub fn new(kind: &str, sequence: u64, payload_type: u32, payload: Vec<u8>) -> Self {
        Self {
            kind: kind.into(),
            sequence,
            id: Uuid::new_v4(),
            payload_type,
            payload,
        }
    }

    pub fn encode(&self) -> Vec<u8> {
        let mut bytes = vec![0; HEADER];
        bytes[0..4].copy_from_slice(&116_u32.to_be_bytes());
        bytes[4..4 + self.kind.len()].copy_from_slice(self.kind.as_bytes());
        bytes[36..40].copy_from_slice(&1_u32.to_be_bytes());
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_millis() as u64;
        bytes[40..48].copy_from_slice(&now.to_be_bytes());
        bytes[48..56].copy_from_slice(&self.sequence.to_be_bytes());
        // ACKs are control messages: SYN | FIN, rather than a sequenced stream item.
        if self.kind == "acknowledge" {
            bytes[56..64].copy_from_slice(&3_u64.to_be_bytes());
        }
        // SSM sends the UUID's least-significant 64 bits first, each in network order.
        bytes[64..72].copy_from_slice(&self.id.as_bytes()[8..16]);
        bytes[72..80].copy_from_slice(&self.id.as_bytes()[0..8]);
        bytes[80..112].copy_from_slice(&Sha256::digest(&self.payload));
        bytes[112..116].copy_from_slice(&self.payload_type.to_be_bytes());
        bytes[116..120].copy_from_slice(&(self.payload.len() as u32).to_be_bytes());
        bytes.extend_from_slice(&self.payload);
        bytes
    }

    pub fn decode(bytes: &[u8]) -> Result<Self> {
        ensure!(
            (HEADER..=MAX_MESSAGE).contains(&bytes.len()),
            "invalid SSM message length"
        );
        let number = |offset| u32::from_be_bytes(bytes[offset..offset + 4].try_into().unwrap());
        ensure!(
            number(0) == 116 && number(36) == 1,
            "unsupported SSM message header"
        );
        ensure!(
            number(116) as usize == bytes.len() - HEADER,
            "truncated SSM payload"
        );
        let payload = &bytes[HEADER..];
        ensure!(
            Sha256::digest(payload).as_slice() == &bytes[80..112],
            "SSM payload digest mismatch"
        );
        let kind = std::str::from_utf8(&bytes[4..36])
            .context("invalid SSM message type")?
            .trim_end_matches(['\0', ' '])
            .to_owned();
        let mut id = [0; 16];
        id[0..8].copy_from_slice(&bytes[72..80]);
        id[8..16].copy_from_slice(&bytes[64..72]);
        Ok(Self {
            kind,
            sequence: u64::from_be_bytes(bytes[48..56].try_into().unwrap()),
            id: Uuid::from_bytes(id),
            payload_type: number(112),
            payload: payload.to_vec(),
        })
    }

    pub fn acknowledge(&self) -> Result<Self> {
        Ok(Self::new(
            "acknowledge",
            0,
            0,
            serde_json::to_vec(&json!({
                "AcknowledgedMessageType": self.kind,
                "AcknowledgedMessageId": self.id,
                "AcknowledgedMessageSequenceNumber": self.sequence,
                "IsSequentialMessage": true
            }))?,
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn matches_wire_offsets_and_uuid_order() {
        let mut packet = Packet::new("input_stream_data", 3, 1, b"\x00snow\xe9\x9b\xaa".to_vec());
        packet.id = Uuid::parse_str("00112233-4455-6677-8899-aabbccddeeff").unwrap();
        let bytes = packet.encode();
        assert_eq!(
            &bytes[64..80],
            &[
                0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0, 0x11, 0x22, 0x33, 0x44, 0x55,
                0x66, 0x77
            ]
        );
        let decoded = Packet::decode(&bytes).unwrap();
        assert_eq!(decoded.id, packet.id);
        assert_eq!(decoded.sequence, 3);
        assert_eq!(decoded.payload, packet.payload);
        let ack: serde_json::Value =
            serde_json::from_slice(&packet.acknowledge().unwrap().payload).unwrap();
        assert_eq!(ack["AcknowledgedMessageId"], packet.id.to_string());
        assert_eq!(
            &packet.acknowledge().unwrap().encode()[56..64],
            &3_u64.to_be_bytes()
        );
    }

    #[test]
    fn rejects_truncation_corruption_and_unbounded_payloads() {
        let packet = Packet::new("output_stream_data", 0, 1, b"test".to_vec());
        let bytes = packet.encode();
        for end in 0..bytes.len() {
            assert!(Packet::decode(&bytes[..end]).is_err());
        }
        let mut corrupt = bytes;
        corrupt[120] ^= 1;
        assert!(Packet::decode(&corrupt).is_err());
        assert!(Packet::decode(&vec![0; MAX_MESSAGE + 1]).is_err());
    }
}
