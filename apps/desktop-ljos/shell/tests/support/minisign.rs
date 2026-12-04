//! Throwaway minisign keys for the update tests: a key from a seed, its
//! `.pub` file, and signatures as `minisign -S -H` writes them (Ed25519
//! over the file's BLAKE2b-512, the trusted comment under the global
//! signature).

use base64::Engine as _;
use blake2::Digest as _;
use ring::signature::{Ed25519KeyPair, KeyPair as _};

const B64: base64::engine::GeneralPurpose = base64::engine::general_purpose::STANDARD;

pub struct TestKey {
    pair: Ed25519KeyPair,
    id: [u8; 8],
}

impl TestKey {
    pub fn new(seed: u8) -> TestKey {
        TestKey {
            pair: Ed25519KeyPair::from_seed_unchecked(&[seed; 32]).expect("a seed"),
            id: [seed, 1, 2, 3, 4, 5, 6, 7],
        }
    }

    /// The `minisign.pub` file.
    pub fn pub_file(&self) -> String {
        let mut bin = b"Ed".to_vec();
        bin.extend_from_slice(&self.id);
        bin.extend_from_slice(self.pair.public_key().as_ref());
        format!(
            "untrusted comment: minisign public key\n{}\n",
            B64.encode(bin)
        )
    }

    pub fn public(&self) -> minisign_verify::PublicKey {
        minisign_verify::PublicKey::decode(&self.pub_file()).expect("a key")
    }

    /// The `.minisig` of `bytes`, prehashed, for the asset named `file`.
    pub fn sign(&self, bytes: &[u8], file: &str) -> String {
        self.sign_with(bytes, &format!("timestamp:1\tfile:{file}"), true)
    }

    /// The `.minisig` of `bytes`: prehashed (`ED`) or the legacy kind
    /// (`Ed`) over the bytes themselves.
    pub fn sign_with(&self, bytes: &[u8], trusted: &str, prehashed: bool) -> String {
        let signed = if prehashed {
            blake2::Blake2b512::digest(bytes).to_vec()
        } else {
            bytes.to_vec()
        };
        let signature = self.pair.sign(&signed);
        let mut line = if prehashed {
            b"ED".to_vec()
        } else {
            b"Ed".to_vec()
        };
        line.extend_from_slice(&self.id);
        line.extend_from_slice(signature.as_ref());
        let mut global = signature.as_ref().to_vec();
        global.extend_from_slice(trusted.as_bytes());
        let global = self.pair.sign(&global);
        format!(
            "untrusted comment: signature from a test key\n{}\ntrusted comment: {trusted}\n{}\n",
            B64.encode(line),
            B64.encode(global.as_ref())
        )
    }
}
