#!/bin/sh
set -eu
umask 077
cd /pki
mkdir -p ca issued live public
cat > ca.cnf <<'CFG'
[ca]
default_ca = flow
[flow]
database = ./ca/index
new_certs_dir = ./issued
certificate = ./public/ca.crt
private_key = ./ca/ca.key
serial = ./ca/serial
crlnumber = ./ca/crlnumber
default_md = sha256
default_days = 30
default_crl_days = 30
policy = names
unique_subject = no
x509_extensions = server
[names]
commonName = supplied
[server]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
subjectAltName = DNS:localhost,DNS:edge,IP:127.0.0.1,IP:::1
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid
CFG
issue() {
    openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -subj '/CN=localhost' -keyout candidate.key -out candidate.csr
    openssl ca -batch -notext -config ca.cnf -in candidate.csr -out candidate.crt
    openssl verify -purpose sslserver -verify_hostname localhost -CAfile public/ca.crt candidate.crt
    rm -f candidate.csr
}
crl() {
    openssl ca -config ca.cnf -gencrl -out public/current.crl
    openssl verify -CAfile public/ca.crt -CRLfile public/current.crl -crl_check live/tls.crt
}
case "$1" in
 init)
    if [ ! -f public/ca.crt ]; then
        test ! -f ca/ca.key && test ! -f live/tls.crt || exit 1
        openssl req -new -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
            -days 365 -subj '/CN=FlowRun Local Lab CA' -keyout ca/ca.key -out public/ca.crt \
            -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
            -addext "keyUsage=critical,keyCertSign,cRLSign"
        touch ca/index
        echo 'unique_subject = no' > ca/index.attr
        echo 1000 > ca/serial
        echo 1000 > ca/crlnumber
    fi
    if [ ! -f live/tls.crt ]; then
        issue
        mv candidate.key live/tls.key
        mv candidate.crt live/tls.crt
    fi
    if [ ! -s ca/token ]; then
        openssl rand -hex 32 | tr -d '\n' > ca/token
    fi
    printf 'proxy_set_header X-FlowRun-Key %s;\n' "$(cat ca/token)" > ca/edge.conf
    test -s live/tls.key
    crl
    ;;
 prepare)
    test ! -f pending.crt || { echo 'Finish the previous rotation first.'; exit 1; }
    issue
    cp live/tls.crt pending.crt
    mv candidate.key live/tls.key
    mv candidate.crt live/tls.crt
    ;;
 revoke)
    test -s pending.crt
    if openssl verify -CAfile public/ca.crt -CRLfile public/current.crl -crl_check pending.crt >/dev/null 2>&1; then
        openssl ca -config ca.cnf -revoke pending.crt -crl_reason superseded
    fi
    crl
    if openssl verify -CAfile public/ca.crt -CRLfile public/current.crl -crl_check pending.crt >result 2>&1; then
        echo 'Old certificate is still accepted'; exit 1
    fi
    grep 'error 23 ' result
    mv pending.crt previous.crt
    echo 'CRL OK: previous revoked, current valid'
    ;;
 *) exit 2 ;;
esac
openssl x509 -in live/tls.crt -noout -dates -serial -sha256 -fingerprint
