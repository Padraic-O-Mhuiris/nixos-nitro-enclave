//! Reading an attestation document, and checking who signed it. The tools
//! that run outside the enclave share this module: `signer-client`, which
//! trusts a signature, and `mock-kms`, which releases a secret.

use aws_nitro_enclaves_cose::crypto::Openssl;
use aws_nitro_enclaves_cose::CoseSign1;
use aws_nitro_enclaves_nsm_api::api::AttestationDoc;
use openssl::pkey::{PKey, Public};
use openssl::stack::Stack;
use openssl::x509::store::X509StoreBuilder;
use openssl::x509::{X509StoreContext, X509};
use serde_bytes::ByteBuf;

/// An attestation document whose signature hasn't been checked yet.
pub struct Attestation {
    cose: CoseSign1,
    pub doc: AttestationDoc,
}

impl Attestation {
    /// Reads a document: a COSE_Sign1 envelope around a CBOR payload.
    pub fn parse(document: &[u8]) -> Result<Self, String> {
        let cose = CoseSign1::from_bytes(document)
            .map_err(|e| format!("the attestation isn't a COSE_Sign1 document: {e:?}"))?;
        let payload = cose
            .get_payload::<Openssl>(None)
            .map_err(|e| format!("the attestation has no payload: {e:?}"))?;
        let doc = AttestationDoc::from_binary(&payload)
            .map_err(|e| format!("the attestation's payload isn't a document: {e:?}"))?;
        Ok(Attestation { cose, doc })
    }

    /// Checks that the document's certificate chains, through its CA bundle,
    /// to the root in `root_path`, and that it signed the document.
    pub fn check_signature(&self, root_path: &str) -> Result<(), String> {
        let leaf = check_chain(&self.doc.certificate, &self.doc.cabundle, root_path)?;
        self.cose
            .get_payload::<Openssl>(Some(&leaf))
            .map(|_| ())
            .map_err(|_| "the attestation's signature doesn't verify".to_string())
    }

    /// PCR `index`, if the document has it.
    pub fn pcr(&self, index: usize) -> Option<&[u8]> {
        self.doc.pcrs.get(&index).map(|pcr| pcr.as_slice())
    }
}

/// Checks that `certificate` chains, through `cabundle`, to the root in
/// `root_path`, and returns the certificate's public key.
fn check_chain(
    certificate: &[u8],
    cabundle: &[ByteBuf],
    root_path: &str,
) -> Result<PKey<Public>, String> {
    let error = |e: openssl::error::ErrorStack| e.to_string();
    let pem = std::fs::read(root_path).map_err(|e| format!("{root_path}: {e}"))?;
    let root = X509::from_pem(&pem).map_err(|_| format!("{root_path} isn't a PEM certificate"))?;
    let leaf = X509::from_der(certificate)
        .map_err(|_| "the attestation's certificate isn't a certificate".to_string())?;

    // The bundle starts with the root, which comes from `root_path` instead.
    let mut chain = Stack::new().map_err(error)?;
    for der in cabundle.iter().skip(1) {
        let certificate = X509::from_der(der).map_err(|_| {
            "the attestation's CA bundle holds something that isn't a certificate".to_string()
        })?;
        chain.push(certificate).map_err(error)?;
    }

    let mut store = X509StoreBuilder::new().map_err(error)?;
    store.add_cert(root).map_err(error)?;
    let store = store.build();
    let mut context = X509StoreContext::new().map_err(error)?;
    let (valid, why) = context
        .init(&store, &leaf, &chain, |c| {
            Ok((c.verify_cert()?, c.error().error_string()))
        })
        .map_err(error)?;
    if !valid {
        return Err(format!(
            "the attestation's certificate doesn't chain to {root_path}: {why}"
        ));
    }
    leaf.public_key().map_err(error)
}
