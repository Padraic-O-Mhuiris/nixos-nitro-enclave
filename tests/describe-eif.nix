# Has AWS's own nitro-cli read each image and predict its PCRs, and checks
# that the prediction matches the build's pcr.json. nitro-cli is what starts
# an image on EC2, so this catches an image file it can't read, and a build
# whose measurements AWS's tooling would compute differently.
{
  lib,
  runCommand,
  jq,
  nitro-cli,
  # The images to check, by name.
  images,
}:

runCommand "describe-eif" { nativeBuildInputs = [ jq ]; } ''
  # nitro-cli logs to /var/log/nitro_enclaves unless told otherwise.
  export NITRO_CLI_LOGS_PATH=$TMPDIR NITRO_CLI_ARTIFACTS=$TMPDIR
  ${lib.concatStringsSep "\n" (
    lib.mapAttrsToList (name: image: ''
      ${nitro-cli}/bin/nitro-cli describe-eif --eif-path ${image}/image.eif > described.json
      jq -r '.Measurements | "\(.PCR0) \(.PCR1) \(.PCR2)"' described.json > predicted
      jq -r '"\(.PCR0) \(.PCR1) \(.PCR2)"' ${image}/pcr.json > built
      if ! cmp -s predicted built; then
        echo "${name}: nitro-cli predicts $(cat predicted), the build printed $(cat built)" >&2
        exit 1
      fi
      echo "${name}: nitro-cli predicts the PCRs in pcr.json"
    '') images
  )}
  touch $out
''
