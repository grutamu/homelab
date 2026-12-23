#!/usr/bin/env bash
# Pack what cache.nixos.org does not have of a build's closure as a Nix binary
# cache in one flat directory, because release assets cannot have folders.
#
# Usage: pack-nix-cache.sh <store path> <output directory>
set -euo pipefail

path=$1 out=$2
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$out"

# Nix refuses to copy a path without everything it refers to, so copy it all and
# keep only our part.
nix copy --to "file://$tmp?compression=zstd" "$path"
nix path-info --recursive --sigs "$path" | grep -v 'cache\.nixos\.org-1:' | awk '{ print $1 }' >"$tmp/ours"

while read -r p; do
  hash=$(basename "$p" | cut -c1-32)
  nar=$(sed -n 's/^URL: //p' "$tmp/$hash.narinfo")
  cp "$tmp/$nar" "$out/"
  sed "s|^URL: .*|URL: $(basename "$nar")|" "$tmp/$hash.narinfo" >"$out/$hash.narinfo"
  echo "$p"
done <"$tmp/ours"
# Asked last (cache.nixos.org is 40), so it only sees requests for our paths.
printf 'StoreDir: /nix/store\nWantMassQuery: 1\nPriority: 90\n' >"$out/nix-cache-info"
