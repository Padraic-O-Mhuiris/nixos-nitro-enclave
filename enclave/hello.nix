# The smallest program for an enclave: one line every two seconds.
{ busybox, writeShellScript }:

writeShellScript "hello" ''
  export PATH=${busybox}/bin
  while true; do
    echo "hello from the enclave"
    sleep 2
  done
''
