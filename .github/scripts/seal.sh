#!/bin/bash
# seal.sh <out folder> <file>...
#
# This repository is public, so anyone with a GitHub account can download its build artifacts. The build's files (the app,
# its signing key) are therefore locked before they are uploaded: a new random key per build locks the files, and that key
# is locked with AppMare's PUBLIC key (.github/keys/build-files.pub.pem). Only AppMare's server has the private key that
# opens it (orchestrator Services/BuildFiles.cs). Nothing in this repository or its secrets can open a build.
#
# Writes: build.sealed  AES-256-CBC of a tar with the files
#         key.sealed    RSA-OAEP (SHA-256) of encryption key (32) + HMAC key (32) + IV (16)
#         build.mac     HMAC-SHA256 of build.sealed, so a damaged or changed file is refused
set -euo pipefail
out="$1"; shift
pub="$(cd "$(dirname "$0")/.." && pwd)/keys/build-files.pub.pem"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
mkdir -p "$work/files" "$out"
found=0
for f in "$@"; do
  [ -n "$f" ] || continue
  if command -v cygpath >/dev/null 2>&1; then f="$(cygpath -u "$f")"; fi
  if [ -f "$f" ]; then cp "$f" "$work/files/"; found=$((found+1)); fi
done
if [ "$found" = 0 ]; then echo "No build files to hand over."; exit 0; fi
tar -cf "$work/build.tar" -C "$work/files" .
enc="$(openssl rand -hex 32)"; mac="$(openssl rand -hex 32)"; iv="$(openssl rand -hex 16)"
openssl enc -aes-256-cbc -K "$enc" -iv "$iv" -in "$work/build.tar" -out "$out/build.sealed"
openssl dgst -sha256 -mac HMAC -macopt "hexkey:$mac" "$out/build.sealed" | awk '{print $NF}' > "$out/build.mac"
printf "$(printf '%s%s%s' "$enc" "$mac" "$iv" | sed 's/../\\x&/g')" > "$work/keys"   # hex to bytes, without extra tools
[ "$(wc -c < "$work/keys")" -eq 80 ] || { echo "The build key was not made correctly."; exit 1; }
openssl pkeyutl -encrypt -pubin -inkey "$pub" -pkeyopt rsa_padding_mode:oaep -pkeyopt rsa_oaep_md:sha256 -in "$work/keys" -out "$out/key.sealed"
echo "Locked $found file(s) for AppMare's server."
