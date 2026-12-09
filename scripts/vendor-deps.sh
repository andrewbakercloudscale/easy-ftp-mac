#!/usr/bin/env bash
# Copies libssh2 + OpenSSL static libraries and headers from Homebrew into Vendor/ so the app
# links them statically and runs on Macs without Homebrew. Re-run after `brew upgrade libssh2`.
set -euo pipefail
cd "$(dirname "$0")/.."
SSH2="$(brew --prefix libssh2)"
SSL="$(brew --prefix openssl@3)"
rm -rf Vendor/libssh2 && mkdir -p Vendor/libssh2/include Vendor/libssh2/lib
cp "$SSH2"/include/*.h Vendor/libssh2/include/
# Swift imports CSSH2 through its include/ folder, so the headers live beside the shim too.
cp "$SSH2"/include/libssh2.h "$SSH2"/include/libssh2_sftp.h "$SSH2"/include/libssh2_publickey.h Sources/CSSH2/include/
cp "$SSH2/lib/libssh2.a" "$SSL/lib/libcrypto.a" "$SSL/lib/libssl.a" Vendor/libssh2/lib/
brew list --versions libssh2 openssl@3 > Vendor/libssh2/VERSIONS.txt
cp "$SSH2/COPYING" Vendor/libssh2/LICENSE-libssh2.txt 2>/dev/null || true
cp "$SSL/LICENSE.txt" Vendor/libssh2/LICENSE-openssl.txt 2>/dev/null || true
echo "vendored: $(tr '\n' ' ' < Vendor/libssh2/VERSIONS.txt)"
