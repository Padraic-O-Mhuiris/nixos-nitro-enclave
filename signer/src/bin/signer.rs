//! The enclave's signer.
//!
//! At start it makes an Ed25519 key in memory. The private half never
//! leaves the enclave: nothing writes it out, and the enclave has no disk.
//! For each request it signs the message, and asks the security module for
//! an attestation document that carries the public half and the client's
//! nonce, signed on EC2 by AWS's Nitro PKI.

use std::io;
use std::os::fd::RawFd;

use aws_nitro_enclaves_nsm_api::api::{Request, Response};
use aws_nitro_enclaves_nsm_api::driver::{nsm_init, nsm_process_request};
use ed25519_dalek::{Signer, SigningKey};
use rand_core::OsRng;
use serde_bytes::ByteBuf;
use signer::{read_frame, write_frame, GREETING, PORT};
use vsock::{VsockListener, VsockStream, VMADDR_CID_ANY};

fn main() {
    let key = SigningKey::generate(&mut OsRng);

    let nsm = nsm_init();
    if nsm < 0 {
        eprintln!("signer: cannot open /dev/nsm");
        std::process::exit(1);
    }

    let listener = match VsockListener::bind_with_cid_port(VMADDR_CID_ANY, PORT) {
        Ok(listener) => listener,
        Err(error) => {
            eprintln!("signer: cannot listen on vsock port {PORT}: {error}");
            std::process::exit(1);
        }
    };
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

/// Answers one request: the greeting, then the attestation document and the
/// signature.
fn serve(stream: &mut VsockStream, key: &SigningKey, nsm: RawFd) -> io::Result<()> {
    write_frame(stream, GREETING)?;
    let nonce = read_frame(stream)?;
    let message = read_frame(stream)?;

    let request = Request::Attestation {
        public_key: Some(ByteBuf::from(key.verifying_key().to_bytes().to_vec())),
        nonce: Some(ByteBuf::from(nonce)),
        user_data: None,
    };
    let document = match nsm_process_request(nsm, request) {
        Response::Attestation { document } => document,
        other => {
            return Err(io::Error::other(format!(
                "the security module refused an attestation: {other:?}"
            )))
        }
    };

    let signature = key.sign(&message);

    write_frame(stream, &document)?;
    write_frame(stream, &signature.to_bytes())?;
    println!("signer: signed {} bytes", message.len());
    Ok(())
}
