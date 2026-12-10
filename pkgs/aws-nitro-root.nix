# AWS's Nitro Attestation PKI root, which signs every attestation document
# a real enclave produces. The build checks it against the fingerprint AWS
# publishes in "Verifying the root of trust" of the Nitro Enclaves guide.
{
  fetchzip,
  openssl,
  runCommand,
}:
let
  fingerprint = "64:1A:03:21:A3:E2:44:EF:E4:56:46:31:95:D6:06:31:7E:D7:CD:CC:3C:17:56:E0:98:93:F3:C6:8F:79:BB:5B";

  zip = fetchzip {
    url = "https://aws-nitro-enclaves.amazonaws.com/AWS_NitroEnclaves_Root-G1.zip";
    stripRoot = false;
    hash = "sha256-m/o9ccD1IarJifQjKB0QR/mzRuj5BxSCDbHIjwq+MxM=";
  };
in
runCommand "aws-nitro-root.pem" { nativeBuildInputs = [ openssl ]; } ''
  got=$(openssl x509 -in ${zip}/root.pem -noout -fingerprint -sha256 | cut -d= -f2)
  if [ "$got" != "${fingerprint}" ]; then
    echo "root.pem has fingerprint $got, not AWS's ${fingerprint}" >&2
    exit 1
  fi
  cp ${zip}/root.pem $out
''
