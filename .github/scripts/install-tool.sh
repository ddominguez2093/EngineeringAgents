#!/usr/bin/env bash
# Descarga un binario publicado, comprueba su SHA-256 y lo deja en el PATH del job.
#   install-tool.sh <url del .tar.*> <sha256> <ruta del binario dentro del archivo>
set -euo pipefail
dir="$(mktemp -d)"
curl -fsSL --retry 3 -o "$dir/archivo" "$1"
echo "$2  $dir/archivo" | sha256sum --check --quiet
tar -xf "$dir/archivo" -C "$dir"
mkdir -p "$RUNNER_TEMP/bin"
install -m 755 "$dir/$3" "$RUNNER_TEMP/bin/"
echo "$RUNNER_TEMP/bin" >> "$GITHUB_PATH"
