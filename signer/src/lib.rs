//! What the enclave's signer and the tools outside it share: the ports, and
//! the frames they exchange.
//!
//! Once the client connects, the signer speaks first, with [`GREETING`].
//! The client then sends two frames: a nonce it chose, then the message.
//! The signer answers with two: an attestation document that binds the
//! nonce and the signer's public key to the enclave's measurements, then an
//! Ed25519 signature of the message.
//!
//! The greeting tells the client that it reached the signer, and that the
//! connection is open both ways before it sends anything. QEMU's vsock
//! forwarder needs the second: it closes a connection whose client writes
//! before the enclave has accepted it.
//!
//! With its key sealed in KMS, the signer first fetches the sealed key from
//! the parent's [`SEALED_KEY_PORT`], which sends it and closes. It then asks
//! KMS through the parent's [`KMS_PORT`], in three frames: `Decrypt`, the
//! sealed key, and an attestation document carrying a public key to encrypt
//! the answer to. KMS answers with two: `ok` or why it refused, then the
//! key encrypted to that public key.

use std::io::{self, Read, Write};

/// The vsock port the signer listens on in the enclave.
pub const PORT: u32 = 5000;

/// The parent instance's vsock CID, as an enclave sees it.
pub const PARENT_CID: u32 = 3;

/// The parent's port that relays to KMS.
pub const KMS_PORT: u32 = 6000;

/// The parent's port that hands out the sealed key.
pub const SEALED_KEY_PORT: u32 = 7000;

/// The first frame on every connection, from the signer.
pub const GREETING: &[u8] = b"nitro-enclave signer 1";

/// KMS's first frame when it releases the key.
pub const KMS_OK: &[u8] = b"ok";

/// The largest frame either side accepts, so that a peer can't make the
/// other allocate without bound.
pub const MAX_FRAME: usize = 1 << 20;

/// Reads one frame: a 4-byte big-endian length, then that many bytes.
pub fn read_frame(reader: &mut impl Read) -> io::Result<Vec<u8>> {
    let mut length = [0u8; 4];
    reader.read_exact(&mut length)?;
    let length = u32::from_be_bytes(length) as usize;
    if length > MAX_FRAME {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("a frame of {length} bytes is over the limit of {MAX_FRAME}"),
        ));
    }
    let mut data = vec![0u8; length];
    reader.read_exact(&mut data)?;
    Ok(data)
}

/// Writes one frame.
pub fn write_frame(writer: &mut impl Write, data: &[u8]) -> io::Result<()> {
    let length = u32::try_from(data.len())
        .ok()
        .filter(|&length| length as usize <= MAX_FRAME)
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "frame too large"))?;
    writer.write_all(&length.to_be_bytes())?;
    writer.write_all(data)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_frame_reads_back() {
        let mut buffer = Vec::new();
        write_frame(&mut buffer, b"release 1.2.3").unwrap();
        assert_eq!(
            read_frame(&mut buffer.as_slice()).unwrap(),
            b"release 1.2.3"
        );
    }

    #[test]
    fn an_oversized_length_is_refused_before_allocating() {
        let header = (MAX_FRAME as u32 + 1).to_be_bytes();
        let error = read_frame(&mut header.as_slice()).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
    }
}
