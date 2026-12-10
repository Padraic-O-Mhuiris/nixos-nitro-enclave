//! The enclave's signer.
//!
//! It holds an Ed25519 key in memory. By default it makes the key at start,
//! so each boot has a new one. With `--key-from-kms` it gets the key that
//! KMS keeps sealed for this image instead, so every boot of the image has
//! the same key, and no other image can have it. Either way the private
//! half never leaves the enclave: nothing writes it out, and the enclave has
//! no disk.
//!
//! For each request it signs the message, and asks the security module for
//! an attestation document that carries the public half and the client's
//! nonce, signed on EC2 by AWS's Nitro PKI.

use std::io::{self, Read};
use std::os::fd::RawFd;

use aws_nitro_enclaves_nsm_api::api::{Request, Response};
use aws_nitro_enclaves_nsm_api::driver::{nsm_init, nsm_process_request};
use ed25519_dalek::{Signer, SigningKey};
use openssl::encrypt::Decrypter;
use openssl::hash::MessageDigest;
use openssl::pkey::PKey;
use openssl::rsa::{Padding, Rsa};
use rand_core::OsRng;
use serde_bytes::ByteBuf;
use signer::{
    read_frame, write_frame, GREETING, KMS_OK, KMS_PORT, MAX_FRAME, PARENT_CID, PORT,
    SEALED_KEY_PORT,
};
use vsock::{VsockListener, VsockStream, VMADDR_CID_ANY};

fn main() {
    let from_kms = match std::env::args().nth(1).as_deref() {
        None => false,
        Some("--key-from-kms") => true,
        Some(other) => fail(&format!("unknown option {other}")),
    };

    let nsm = nsm_init();
    if nsm < 0 {
        fail("cannot open /dev/nsm");
    }

    let key = if from_kms {
        let key = key_from_kms(nsm).unwrap_or_else(|why| fail(&why));
        println!("signer: KMS released the signing key");
        key
    } else {
        SigningKey::generate(&mut OsRng)
    };

    let listener = VsockListener::bind_with_cid_port(VMADDR_CID_ANY, PORT)
        .unwrap_or_else(|e| fail(&format!("cannot listen on vsock port {PORT}: {e}")));
    println!(
        "signer: listening on vsock port {PORT}, public key {}",
        hex::encode(key.verifying_key().as_bytes())
    );

    for stream in listener.incoming() {
        let result = stream.and_then(|mut stream| serve(&mut stream, &key, nsm));
        if let Err(error) = result {
            eprintln!("signer: {error}");
        }
    }
}

fn fail(why: &str) -> ! {
    eprintln!("signer: {why}");
    std::process::exit(1);
}

/// Answers one request: the greeting, then the attestation document and the
/// signature.
fn serve(stream: &mut VsockStream, key: &SigningKey, nsm: RawFd) -> io::Result<()> {
    write_frame(stream, GREETING)?;
    let nonce = read_frame(stream)?;
    let message = read_frame(stream)?;

    let document = attest(nsm, key.verifying_key().to_bytes().to_vec(), Some(nonce))
        .map_err(io::Error::other)?;
    let signature = key.sign(&message);

    write_frame(stream, &document)?;
    write_frame(stream, &signature.to_bytes())?;
    println!("signer: signed {} bytes", message.len());
    Ok(())
}

/// Asks the security module for an attestation document that carries
/// `public_key` and `nonce`.
fn attest(nsm: RawFd, public_key: Vec<u8>, nonce: Option<Vec<u8>>) -> Result<Vec<u8>, String> {
    let request = Request::Attestation {
        public_key: Some(ByteBuf::from(public_key)),
        nonce: nonce.map(ByteBuf::from),
        user_data: None,
    };
    match nsm_process_request(nsm, request) {
        Response::Attestation { document } => Ok(document),
        other => Err(format!(
            "the security module refused an attestation: {other:?}"
        )),
    }
}

/// Gets the signing key that KMS keeps sealed for this image.
///
/// The parent keeps the sealed key, which it can't open. The signer makes a
/// throwaway RSA key pair, and sends KMS the sealed key with an attestation
/// document that carries the RSA public key. KMS checks the document against
/// its key policy, and answers with the key encrypted to that public key, so
/// the parent relays nothing it can read.
fn key_from_kms(nsm: RawFd) -> Result<SigningKey, String> {
    let mut sealed = Vec::new();
    VsockStream::connect_with_cid_port(PARENT_CID, SEALED_KEY_PORT)
        .and_then(|stream| stream.take(MAX_FRAME as u64).read_to_end(&mut sealed))
        .map_err(|e| format!("cannot fetch the sealed key from the parent: {e}"))?;

    let openssl = |e: openssl::error::ErrorStack| e.to_string();
    let recipient = Rsa::generate(2048)
        .and_then(PKey::from_rsa)
        .map_err(openssl)?;
    let public_key = recipient.public_key_to_der().map_err(openssl)?;
    let document = attest(nsm, public_key, None)?;

    let reach = |e: io::Error| format!("cannot reach KMS through the parent: {e}");
    let mut kms = VsockStream::connect_with_cid_port(PARENT_CID, KMS_PORT).map_err(reach)?;
    write_frame(&mut kms, b"Decrypt").map_err(reach)?;
    write_frame(&mut kms, &sealed).map_err(reach)?;
    write_frame(&mut kms, &document).map_err(reach)?;
    let status = read_frame(&mut kms).map_err(reach)?;
    let ciphertext = read_frame(&mut kms).map_err(reach)?;
    if status != KMS_OK {
        return Err(format!("KMS refused: {}", String::from_utf8_lossy(&status)));
    }

    let mut decrypter = Decrypter::new(&recipient).map_err(openssl)?;
    decrypter
        .set_rsa_padding(Padding::PKCS1_OAEP)
        .map_err(openssl)?;
    decrypter
        .set_rsa_oaep_md(MessageDigest::sha256())
        .map_err(openssl)?;
    decrypter
        .set_rsa_mgf1_md(MessageDigest::sha256())
        .map_err(openssl)?;
    let mut plaintext = vec![0; decrypter.decrypt_len(&ciphertext).map_err(openssl)?];
    let length = decrypter
        .decrypt(&ciphertext, &mut plaintext)
        .map_err(|_| "KMS's answer isn't encrypted to this enclave's key".to_string())?;
    plaintext.truncate(length);

    let seed: [u8; 32] = plaintext
        .as_slice()
        .try_into()
        .map_err(|_| "KMS released something that isn't an Ed25519 key".to_string())?;
    Ok(SigningKey::from_bytes(&seed))
}
