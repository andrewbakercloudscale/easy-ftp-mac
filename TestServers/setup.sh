#!/bin/bash
# Creates the throwaway test CA, server certificates and SSH keys the integration tests and
# Docker servers use, then starts the servers. Nothing here is a real credential: every
# file is generated locally, ignored by git, and only trusted by the tests themselves.
#   bash TestServers/setup.sh          # generate if missing, build and start
#   bash TestServers/setup.sh --fresh  # regenerate everything
set -euo pipefail
cd "$(dirname "$0")"
[ "${1:-}" = "--fresh" ] && rm -rf certs/*.pem certs/*.key certs/*.srl certs/*.csr keys

mkdir -p certs keys
if [ ! -f certs/ca.pem ]; then
  echo "== test CA and certificates"
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=Easy FTP Test CA" -keyout certs/ca.key -out certs/ca.pem 2>/dev/null
  openssl req -newkey rsa:2048 -nodes -subj "/CN=localhost" -keyout certs/server.key -out certs/server.csr 2>/dev/null
  printf 'subjectAltName=DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth\n' > certs/ext.cnf
  openssl x509 -req -in certs/server.csr -CA certs/ca.pem -CAkey certs/ca.key -CAcreateserial -days 3650 -extfile certs/ext.cnf -out certs/server.pem 2>/dev/null
  # Not signed by the test CA: the bad-certificate server on 2123 must be refused.
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=localhost" -keyout certs/selfsigned.key -out certs/selfsigned.pem 2>/dev/null
  rm -f certs/server.csr
fi
if [ ! -f keys/id_ed25519 ]; then
  echo "== test SSH keys"
  ssh-keygen -q -t ed25519 -N "" -C easyftp-test -f keys/id_ed25519
  ssh-keygen -q -t ed25519 -N "test-passphrase" -C easyftp-test-enc -f keys/id_ed25519_enc
fi
cat keys/id_ed25519.pub keys/id_ed25519_enc.pub > authorized_keys

echo "== servers"
docker compose -f docker-compose.yml up -d --build
echo "Ready: sftp 2222, scp-only 2223, ftp 2121, ftps explicit 2122, implicit 2990, bad cert 2123"
