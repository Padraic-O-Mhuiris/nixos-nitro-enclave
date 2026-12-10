//! The client of the enclave's signer, run on the host or anywhere else.
//!
//! `request` asks the signer to sign a message and saves the answer.
//! `verify` decides whether to trust that answer, and trusts it only if:
//!
//! 1. the attestation document is signed by a certificate that chains to
//!    AWS's Nitro root (unless `--unsigned`, for QEMU, whose documents carry
//!    no signature);
//! 2. the document carries the nonce of this request, so it isn't replayed;
//! 3. its PCRs are the ones given, so it comes from the image that was
//!    built and read;
//! 4. the signature verifies under the public key the document carries.
//!
//! Together these say that the message was signed by a key that exists only
//! inside an enclave running that image.

use std::fs::File;
use std::io::BufReader;
use std::process::ExitCode;

use aws_nitro_enclaves_cose::crypto::Openssl;
use aws_nitro_enclaves_cose::CoseSign1;
use aws_nitro_enclaves_nsm_api::api::AttestationDoc;
use ed25519_dalek::{Signature, VerifyingKey};
use openssl::pkey::{PKey, Public};
use openssl::stack::Stack;
use openssl::x509::store::X509StoreBuilder;
use openssl::x509::{X509StoreContext, X509};
use rand_core::{OsRng, RngCore};
use serde_bytes::ByteBuf;
use signer::{read_frame, write_frame, GREETING, PORT};
use vsock::VsockStream;

const USAGE: &str = "\
usage:
  signer-client request --cid <cid> [--port <port>] --message <text> --out <file>
  signer-client verify --response <file> --message <text> --pcr <n>=<hex>...
                       (--root <pem> | --unsigned) [--nonce <hex>]";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let result = match args.first().map(String::as_str) {
        Some("request") => Options::parse(&args[1..]).and_then(|o| request(&o)),
        Some("verify") => Options::parse(&args[1..]).and_then(|o| verify(&o)),
        _ => Err(Failure::Usage("no command".into())),
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(Failure::Usage(why)) => {
            eprintln!("signer-client: {why}\n{USAGE}");
            ExitCode::from(2)
        }
        Err(Failure::Refused(why)) => {
            eprintln!("refused: {why}");
            ExitCode::FAILURE
        }
    }
}

enum Failure {
    /// The command line is wrong.
    Usage(String),
    /// The request failed, or the answer isn't to be trusted.
    Refused(String),
}

fn refused(why: impl std::fmt::Display) -> Failure {
    Failure::Refused(why.to_string())
}

#[derive(Default)]
struct Options {
    cid: Option<u32>,
    port: Option<u32>,
    message: Option<String>,
    out: Option<String>,
    response: Option<String>,
    pcrs: Vec<(usize, Vec<u8>)>,
    root: Option<String>,
    unsigned: bool,
    nonce: Option<Vec<u8>>,
}

impl Options {
    fn parse(args: &[String]) -> Result<Self, Failure> {
        let mut options = Options::default();
        let mut args = args.iter();
        while let Some(flag) = args.next() {
            if flag == "--unsigned" {
                options.unsigned = true;
                continue;
            }
            let value = args
                .next()
                .ok_or_else(|| Failure::Usage(format!("{flag} needs a value")))?;
            let bad = |what: &str| Failure::Usage(format!("{flag} {value}: {what}"));
            match flag.as_str() {
                "--cid" => options.cid = Some(value.parse().map_err(|_| bad("not a number"))?),
                "--port" => options.port = Some(value.parse().map_err(|_| bad("not a number"))?),
                "--message" => options.message = Some(value.clone()),
                "--out" => options.out = Some(value.clone()),
                "--response" => options.response = Some(value.clone()),
                "--root" => options.root = Some(value.clone()),
                "--nonce" => options.nonce = Some(hex::decode(value).map_err(|_| bad("not hex"))?),
                "--pcr" => {
                    let (index, digest) =
                        value.split_once('=').ok_or_else(|| bad("not <n>=<hex>"))?;
                    let index = index.parse().map_err(|_| bad("not <n>=<hex>"))?;
                    let digest = hex::decode(digest).map_err(|_| bad("not <n>=<hex>"))?;
                    options.pcrs.push((index, digest));
                }
                _ => return Err(Failure::Usage(format!("unknown option {flag}"))),
            }
        }
        Ok(options)
    }
}

fn required<'a, T>(value: &'a Option<T>, flag: &str) -> Result<&'a T, Failure> {
    value
        .as_ref()
        .ok_or_else(|| Failure::Usage(format!("{flag} is required")))
}

/// Sends a fresh nonce and the message to the signer, and saves the nonce,
/// the attestation document and the signature, in that order, as frames.
fn request(options: &Options) -> Result<(), Failure> {
    let cid = *required(&options.cid, "--cid")?;
    let port = options.port.unwrap_or(PORT);
    let message = required(&options.message, "--message")?;
    let out = required(&options.out, "--out")?;

    let mut nonce = [0u8; 32];
    OsRng.fill_bytes(&mut nonce);

    let mut stream = VsockStream::connect_with_cid_port(cid, port).map_err(|e| {
        refused(format!(
            "cannot reach the signer at vsock {cid}:{port}: {e}"
        ))
    })?;
    let greeting = read_frame(&mut stream).map_err(refused)?;
    if greeting != GREETING {
        return Err(refused(format!(
            "vsock {cid}:{port} isn't the signer: it greets with {:?}",
            String::from_utf8_lossy(&greeting)
        )));
    }
    write_frame(&mut stream, &nonce).map_err(refused)?;
    write_frame(&mut stream, message.as_bytes()).map_err(refused)?;
    let document = read_frame(&mut stream).map_err(refused)?;
    let signature = read_frame(&mut stream).map_err(refused)?;

    let mut file = File::create(out).map_err(|e| refused(format!("{out}: {e}")))?;
    for frame in [&nonce[..], &document, &signature] {
        write_frame(&mut file, frame).map_err(|e| refused(format!("{out}: {e}")))?;
    }
    println!("nonce {}", hex::encode(nonce));
    Ok(())
}

fn verify(options: &Options) -> Result<(), Failure> {
    let response = required(&options.response, "--response")?;
    let message = required(&options.message, "--message")?;
    if options.pcrs.is_empty() {
        return Err(Failure::Usage("give at least one --pcr".into()));
    }
    if options.root.is_some() == options.unsigned {
        return Err(Failure::Usage(
            "give exactly one of --root and --unsigned".into(),
        ));
    }

    let mut file =
        BufReader::new(File::open(response).map_err(|e| refused(format!("{response}: {e}")))?);
    let mut frame = || read_frame(&mut file).map_err(|e| refused(format!("{response}: {e}")));
    let sent_nonce = frame()?;
    let document = frame()?;
    let signature = frame()?;

    // 1. Who signed the attestation document.
    let cose = CoseSign1::from_bytes(&document).map_err(|e| {
        refused(format!(
            "the attestation isn't a COSE_Sign1 document: {e:?}"
        ))
    })?;
    let unchecked = cose
        .get_payload::<Openssl>(None)
        .map_err(|e| refused(format!("the attestation has no payload: {e:?}")))?;
    let doc = AttestationDoc::from_binary(&unchecked)
        .map_err(|e| refused(format!("the attestation's payload isn't a document: {e:?}")))?;
    match &options.root {
        Some(root) => {
            let leaf = check_chain(&doc.certificate, &doc.cabundle, root)?;
            cose.get_payload::<Openssl>(Some(&leaf))
                .map_err(|_| refused("the attestation's signature doesn't verify"))?;
            println!("attestation: signed by a certificate that chains to {root}");
        }
        None => println!("attestation: signature not checked (--unsigned)"),
    }

    // 2. That it answers this request.
    let expected_nonce = options.nonce.as_ref().unwrap_or(&sent_nonce);
    if doc.nonce.as_deref().map(Vec::as_slice) != Some(expected_nonce.as_slice()) {
        return Err(refused(
            "the attestation carries another nonce: it answers another request",
        ));
    }
    println!("nonce: matches");

    // 3. Which image it comes from.
    for (index, expected) in &options.pcrs {
        let measured = doc.pcrs.get(index).map(|pcr| pcr.as_slice());
        if measured != Some(expected.as_slice()) {
            return Err(refused(format!(
                "PCR{index} is {}, not the one given: another image signed this",
                measured
                    .map(hex::encode)
                    .unwrap_or_else(|| "missing".into())
            )));
        }
        println!("PCR{index}: matches");
    }

    // 4. That the attested key signed the message.
    let public_key: [u8; 32] = doc
        .public_key
        .as_deref()
        .and_then(|key| key.as_slice().try_into().ok())
        .ok_or_else(|| refused("the attestation carries no Ed25519 public key"))?;
    let key = VerifyingKey::from_bytes(&public_key)
        .map_err(|_| refused("the attested public key isn't an Ed25519 key"))?;
    let signature = Signature::from_slice(&signature)
        .map_err(|_| refused("the signature isn't an Ed25519 signature"))?;
    key.verify_strict(message.as_bytes(), &signature)
        .map_err(|_| {
            refused("the signature doesn't verify for this message under the attested key")
        })?;
    println!("signature: by the attested key {}", hex::encode(public_key));

    println!("verified");
    Ok(())
}

/// Checks that the document's certificate chains, through its CA bundle, to
/// the root in `root_path`, and returns the certificate's public key.
fn check_chain(
    certificate: &[u8],
    cabundle: &[ByteBuf],
    root_path: &str,
) -> Result<PKey<Public>, Failure> {
    let pem = std::fs::read(root_path).map_err(|e| refused(format!("{root_path}: {e}")))?;
    let root = X509::from_pem(&pem)
        .map_err(|_| refused(format!("{root_path} isn't a PEM certificate")))?;
    let leaf = X509::from_der(certificate)
        .map_err(|_| refused("the attestation's certificate isn't a certificate"))?;

    // The bundle starts with the root, which comes from `root_path` instead.
    let mut chain = Stack::new().map_err(refused)?;
    for der in cabundle.iter().skip(1) {
        let certificate = X509::from_der(der).map_err(|_| {
            refused("the attestation's CA bundle holds something that isn't a certificate")
        })?;
        chain.push(certificate).map_err(refused)?;
    }

    let mut store = X509StoreBuilder::new().map_err(refused)?;
    store.add_cert(root).map_err(refused)?;
    let store = store.build();
    let mut context = X509StoreContext::new().map_err(refused)?;
    let (valid, why) = context
        .init(&store, &leaf, &chain, |c| {
            Ok((c.verify_cert()?, c.error().error_string()))
        })
        .map_err(refused)?;
    if !valid {
        return Err(refused(format!(
            "the attestation's certificate doesn't chain to {root_path}: {why}"
        )));
    }
    leaf.public_key().map_err(refused)
}
