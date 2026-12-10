//! A stand-in for AWS KMS, for tests without EC2. It keeps one key, and
//! releases what that key sealed only to an enclave whose attestation its
//! policy names.
//!
//! It does what matters in KMS's Decrypt with a Recipient:
//!
//! - the key policy names the image, by the attestation's PCR0, as
//!   `kms:RecipientAttestation:ImageSha384` does;
//! - the answer is encrypted with RSAES-OAEP-SHA-256 to the public key in
//!   the attestation, so whoever relays it reads nothing.
//!
//! It differs where the trust doesn't change. Requests are frames over TCP,
//! not signed HTTPS calls. The sealed key is AES-256-GCM under a key in a
//! file, not a KMS ciphertext blob. The answer is bare RSA-OAEP ciphertext,
//! where KMS wraps it in CMS EnvelopedData. And `--unsigned` turns off the
//! check of AWS's signature, which QEMU's documents can't pass.

use std::fs::OpenOptions;
use std::io::Write;
use std::net::{TcpListener, TcpStream};
use std::os::unix::fs::OpenOptionsExt;
use std::process::ExitCode;

use openssl::encrypt::Encrypter;
use openssl::hash::MessageDigest;
use openssl::pkey::PKey;
use openssl::rand::rand_bytes;
use openssl::rsa::Padding;
use openssl::symm::{decrypt_aead, encrypt_aead, Cipher};
use signer::{read_frame, write_frame, KMS_OK};

#[path = "../attestation.rs"]
mod attestation;
use attestation::Attestation;

const USAGE: &str = "\
usage:
  mock-kms new-key --out <file>
  mock-kms seal --key <file> --in <file> --out <file>
  mock-kms serve --key <file> --listen <address> --pcr0 <hex> (--root <pem> | --unsigned)";

/// Bound into every sealed key, so that nothing else sealed under the same
/// key opens as one.
const CONTEXT: &[u8] = b"mock-kms sealed key 1";
const IV_LENGTH: usize = 12;
const TAG_LENGTH: usize = 16;

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let options = match Options::parse(args.get(1..).unwrap_or_default()) {
        Ok(options) => options,
        Err(why) => return usage(&why),
    };
    let result = match args.first().map(String::as_str) {
        Some("new-key") => new_key(&options),
        Some("seal") => seal(&options),
        Some("serve") => serve(&options),
        _ => return usage("no command"),
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(why) => {
            eprintln!("mock-kms: {why}");
            ExitCode::FAILURE
        }
    }
}

fn usage(why: &str) -> ExitCode {
    eprintln!("mock-kms: {why}\n{USAGE}");
    ExitCode::from(2)
}

#[derive(Default)]
struct Options {
    key: Option<String>,
    input: Option<String>,
    out: Option<String>,
    listen: Option<String>,
    pcr0: Option<Vec<u8>>,
    root: Option<String>,
    unsigned: bool,
}

impl Options {
    fn parse(args: &[String]) -> Result<Self, String> {
        let mut options = Options::default();
        let mut args = args.iter();
        while let Some(flag) = args.next() {
            if flag == "--unsigned" {
                options.unsigned = true;
                continue;
            }
            let value = args.next().ok_or(format!("{flag} needs a value"))?.clone();
            match flag.as_str() {
                "--key" => options.key = Some(value),
                "--in" => options.input = Some(value),
                "--out" => options.out = Some(value),
                "--listen" => options.listen = Some(value),
                "--root" => options.root = Some(value),
                "--pcr0" => {
                    options.pcr0 = Some(hex::decode(&value).map_err(|_| "--pcr0 isn't hex")?)
                }
                _ => return Err(format!("unknown option {flag}")),
            }
        }
        Ok(options)
    }
}

fn required<'a, T>(value: &'a Option<T>, flag: &str) -> Result<&'a T, String> {
    value.as_ref().ok_or(format!("{flag} is required"))
}

fn openssl(error: openssl::error::ErrorStack) -> String {
    error.to_string()
}

/// Writes `data` to a new file that only its owner can read.
fn write_private(path: &str, data: &[u8]) -> Result<(), String> {
    OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)
        .and_then(|mut file| file.write_all(data))
        .map_err(|e| format!("{path}: {e}"))
}

fn read_master_key(path: &str) -> Result<Vec<u8>, String> {
    let key = std::fs::read(path).map_err(|e| format!("{path}: {e}"))?;
    if key.len() != 32 {
        return Err(format!("{path} isn't a 32-byte key"));
    }
    Ok(key)
}

/// Makes the KMS key.
fn new_key(options: &Options) -> Result<(), String> {
    let mut key = [0u8; 32];
    rand_bytes(&mut key).map_err(openssl)?;
    write_private(required(&options.out, "--out")?, &key)
}

/// Seals a secret under the KMS key, as an admin does when they hand KMS a
/// secret: the sealed form can sit anywhere, and only KMS opens it.
fn seal(options: &Options) -> Result<(), String> {
    let key = read_master_key(required(&options.key, "--key")?)?;
    let input = required(&options.input, "--in")?;
    let secret = std::fs::read(input).map_err(|e| format!("{input}: {e}"))?;

    let mut iv = [0u8; IV_LENGTH];
    rand_bytes(&mut iv).map_err(openssl)?;
    let mut tag = [0u8; TAG_LENGTH];
    let ciphertext = encrypt_aead(
        Cipher::aes_256_gcm(),
        &key,
        Some(&iv),
        CONTEXT,
        &secret,
        &mut tag,
    )
    .map_err(openssl)?;

    let sealed = [&iv[..], &tag, &ciphertext].concat();
    write_private(required(&options.out, "--out")?, &sealed)
}

/// Opens a sealed secret.
fn open(key: &[u8], sealed: &[u8]) -> Result<Vec<u8>, String> {
    if sealed.len() < IV_LENGTH + TAG_LENGTH {
        return Err("the sealed key is too short".into());
    }
    let (iv, rest) = sealed.split_at(IV_LENGTH);
    let (tag, ciphertext) = rest.split_at(TAG_LENGTH);
    decrypt_aead(
        Cipher::aes_256_gcm(),
        key,
        Some(iv),
        CONTEXT,
        ciphertext,
        tag,
    )
    .map_err(|_| "the sealed key wasn't sealed under this KMS key".into())
}

/// Answers Decrypt requests until it is stopped.
fn serve(options: &Options) -> Result<(), String> {
    let key = read_master_key(required(&options.key, "--key")?)?;
    let address = required(&options.listen, "--listen")?;
    let policy = Policy {
        pcr0: required(&options.pcr0, "--pcr0")?.clone(),
        root: options.root.clone(),
    };
    if options.root.is_some() == options.unsigned {
        return Err("give exactly one of --root and --unsigned".into());
    }

    let listener = TcpListener::bind(address).map_err(|e| format!("{address}: {e}"))?;
    println!(
        "mock-kms: listening on {address}; the policy names PCR0 {}{}",
        hex::encode(&policy.pcr0),
        if options.unsigned {
            ", and AWS's signature isn't checked"
        } else {
            ""
        }
    );
    for stream in listener.incoming() {
        match stream {
            Ok(stream) => answer(stream, &key, &policy),
            Err(e) => eprintln!("mock-kms: {e}"),
        }
    }
    Ok(())
}

/// What the KMS key's policy allows.
struct Policy {
    /// The one image whose enclaves may have the key opened for them.
    pcr0: Vec<u8>,
    /// AWS's root, or None to leave the attestation's signature unchecked.
    root: Option<String>,
}

fn answer(mut stream: TcpStream, key: &[u8], policy: &Policy) {
    let mut first = [0u8; 1];
    match stream.peek(&mut first) {
        // Closed before a request, as a probe of the port does.
        Ok(0) => return,
        Ok(_) => {}
        Err(e) => {
            eprintln!("mock-kms: {e}");
            return;
        }
    }
    let request = (|| {
        let operation = read_frame(&mut stream)?;
        let sealed = read_frame(&mut stream)?;
        let document = read_frame(&mut stream)?;
        Ok::<_, std::io::Error>((operation, sealed, document))
    })();
    let (status, ciphertext) = match request {
        Err(e) => (format!("a malformed request: {e}"), Vec::new()),
        Ok((operation, _, _)) if operation != b"Decrypt" => (
            format!(
                "an unknown operation, {:?}",
                String::from_utf8_lossy(&operation)
            ),
            Vec::new(),
        ),
        Ok((_, sealed, document)) => match decrypt_for(&sealed, &document, key, policy) {
            Ok(ciphertext) => (String::from_utf8_lossy(KMS_OK).into_owned(), ciphertext),
            Err(why) => (why, Vec::new()),
        },
    };
    if ciphertext.is_empty() {
        println!("mock-kms: refused: {status}");
    } else {
        println!("mock-kms: released the key, encrypted to the enclave");
    }
    let _ = write_frame(&mut stream, status.as_bytes())
        .and_then(|()| write_frame(&mut stream, &ciphertext));
}

/// Opens `sealed` and encrypts it to the public key in `document`, if the
/// document satisfies the policy.
fn decrypt_for(
    sealed: &[u8],
    document: &[u8],
    key: &[u8],
    policy: &Policy,
) -> Result<Vec<u8>, String> {
    let attestation = Attestation::parse(document)?;
    if let Some(root) = &policy.root {
        attestation.check_signature(root)?;
    }

    let pcr0 = attestation.pcr(0).ok_or("the attestation has no PCR0")?;
    if pcr0 != policy.pcr0.as_slice() {
        return Err(format!(
            "the key policy doesn't name PCR0 {}",
            hex::encode(pcr0)
        ));
    }

    let public_key = attestation
        .doc
        .public_key
        .as_deref()
        .ok_or("the attestation carries no public key to encrypt to")?;
    let recipient = PKey::public_key_from_der(public_key)
        .ok()
        .filter(|key| key.rsa().is_ok() && key.bits() >= 2048)
        .ok_or("the attested public key isn't an RSA key of 2048 bits or more")?;

    let secret = open(key, sealed)?;

    let mut encrypter = Encrypter::new(&recipient).map_err(openssl)?;
    encrypter
        .set_rsa_padding(Padding::PKCS1_OAEP)
        .map_err(openssl)?;
    encrypter
        .set_rsa_oaep_md(MessageDigest::sha256())
        .map_err(openssl)?;
    encrypter
        .set_rsa_mgf1_md(MessageDigest::sha256())
        .map_err(openssl)?;
    let mut ciphertext = vec![0; encrypter.encrypt_len(&secret).map_err(openssl)?];
    let length = encrypter
        .encrypt(&secret, &mut ciphertext)
        .map_err(openssl)?;
    ciphertext.truncate(length);
    Ok(ciphertext)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_sealed_secret_opens_only_under_its_key() {
        let key = [7u8; 32];
        let mut iv = [1u8; IV_LENGTH];
        rand_bytes(&mut iv).unwrap();
        let mut tag = [0u8; TAG_LENGTH];
        let ciphertext = encrypt_aead(
            Cipher::aes_256_gcm(),
            &key,
            Some(&iv),
            CONTEXT,
            b"seed",
            &mut tag,
        )
        .unwrap();
        let sealed = [&iv[..], &tag, &ciphertext].concat();

        assert_eq!(open(&key, &sealed).unwrap(), b"seed");
        assert!(open(&[8u8; 32], &sealed).is_err());
    }
}
