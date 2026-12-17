use anyhow::{Context, Result, ensure};
use aws_lc_rs::{
    aead,
    rand::{SecureRandom, SystemRandom},
};
use zeroize::Zeroizing;

/// Session Manager uses independent AES-256-GCM keys in each direction.
/// No key material is logged or persisted.
pub(super) struct Cipher {
    decrypt: aead::LessSafeKey,
    encrypt: aead::LessSafeKey,
}

impl Cipher {
    pub fn from_key(key: Zeroizing<Vec<u8>>) -> Result<Self> {
        ensure!(key.len() == 64, "KMS returned an invalid SSM data key");
        let make = |key| -> Result<_> {
            Ok(aead::LessSafeKey::new(
                aead::UnboundKey::new(&aead::AES_256_GCM, key)
                    .map_err(|_| anyhow::anyhow!("could not initialize SSM encryption"))?,
            ))
        };
        Ok(Self {
            decrypt: make(&key[..32])?,
            encrypt: make(&key[32..])?,
        })
    }

    pub async fn negotiate(
        client: &aws_sdk_kms::Client,
        key_id: &str,
        session: &str,
        target: &str,
    ) -> Result<(Self, Vec<u8>)> {
        let output = client.generate_data_key().key_id(key_id).number_of_bytes(64)
            .encryption_context("aws:ssm:SessionId", session)
            .encryption_context("aws:ssm:TargetId", target)
            .send().await.context("SSM KMS GenerateDataKey failed; check the key policy and kms:GenerateDataKey permission")?;
        let key = Zeroizing::new(
            output
                .plaintext
                .context("KMS returned no plaintext data key")?
                .into_inner(),
        );
        let encrypted = output
            .ciphertext_blob
            .context("KMS returned no encrypted data key")?
            .into_inner();
        Ok((Self::from_key(key)?, encrypted))
    }

    pub fn encrypt(&self, bytes: &[u8]) -> Result<Vec<u8>> {
        let mut nonce = [0; 12];
        SystemRandom::new()
            .fill(&mut nonce)
            .map_err(|_| anyhow::anyhow!("could not generate SSM encryption nonce"))?;
        let mut output = bytes.to_vec();
        self.encrypt
            .seal_in_place_append_tag(
                aead::Nonce::assume_unique_for_key(nonce),
                aead::Aad::empty(),
                &mut output,
            )
            .map_err(|_| anyhow::anyhow!("SSM encryption failed"))?;
        let mut result = nonce.to_vec();
        result.extend(output);
        Ok(result)
    }

    pub fn decrypt(&self, bytes: &[u8]) -> Result<Vec<u8>> {
        ensure!(bytes.len() >= 28, "truncated encrypted SSM payload");
        let nonce = aead::Nonce::try_assume_unique_for_key(&bytes[..12])
            .map_err(|_| anyhow::anyhow!("invalid SSM nonce"))?;
        let mut ciphertext = bytes[12..].to_vec();
        let plaintext = self
            .decrypt
            .open_in_place(nonce, aead::Aad::empty(), &mut ciphertext)
            .map_err(|_| anyhow::anyhow!("SSM payload authentication failed"))?;
        Ok(plaintext.to_vec())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn agent_and_client_use_opposite_keys_and_reject_tampering() {
        let key: Vec<u8> = (0..64).collect();
        let client = Cipher::from_key(Zeroizing::new(key.clone())).unwrap();
        let mut reverse = key[32..].to_vec();
        reverse.extend_from_slice(&key[..32]);
        let agent = Cipher::from_key(Zeroizing::new(reverse)).unwrap();
        let mut output = agent.encrypt(b"snow \xe9\x9b\xaa\0").unwrap();
        assert_eq!(client.decrypt(&output).unwrap(), b"snow \xe9\x9b\xaa\0");
        assert_eq!(
            agent.decrypt(&client.encrypt(b"\x03").unwrap()).unwrap(),
            b"\x03"
        );
        output[13] ^= 1;
        assert!(client.decrypt(&output).is_err());
        assert!(client.decrypt(&[0; 12]).is_err());
        assert!(Cipher::from_key(Zeroizing::new(vec![0; 32])).is_err());
    }
}
