#!/bin/sh
set -eu
umask 077
cd /out
mkdir -p server client
if [ -f ready ]; then exit 0; fi
command -v openssl >/dev/null || { echo "Missing openssl in generator image" >&2; exit 1; }
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
cd "$scratch"
openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -x509 -days 90 -subj /CN=flowrun-stage06-ca -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" -keyout ca.key -out ca.crt
for name in server client; do
    openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj "/CN=flowrun-$name" -keyout "$name.key" -out "$name.csr"
    echo 'basicConstraints=critical,CA:FALSE' > leaf.conf
    if [ "$name" = server ]; then
        echo 'extendedKeyUsage=serverAuth' >> leaf.conf
        echo 'subjectAltName=DNS:flowrun-bridge,IP:172.28.20.10' >> leaf.conf
    else
        echo 'extendedKeyUsage=clientAuth' >> leaf.conf
    fi
    openssl x509 -req -in "$name.csr" -CA ca.crt -CAkey ca.key -CAcreateserial -days 60 -extfile leaf.conf -out "$name.crt"
    openssl verify -CAfile ca.crt "$name.crt"
    cat "$name.crt" "$name.key" > "/out/$name/$name.pem"
    cp ca.crt "/out/$name/ca.crt"
done
touch /out/ready
