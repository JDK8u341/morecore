#!/bin/bash
# Prefer a local mirror when available. Validate all inputs before unpacking.
set -euo pipefail
source "$(dirname "$0")/env.sh"
mkdir -p "$S"
cd "$S"
mirror=${MC_MIRROR:-$MC/sources}
while read -r sum archive dest url; do
    if [ ! -s "$archive" ]; then
        if [ -f "$mirror/$archive" ]; then
            cp "$mirror/$archive" "$archive.part"
        else
            curl --fail --location --retry 3 "$url" --output "$archive.part"
        fi
        echo "$sum  $archive.part" | sha256sum -c -
        mv "$archive.part" "$archive"
    fi
    echo "$sum  $archive" | sha256sum -c -
    if [ "$dest" != "-" ] && [ ! -e "$dest" ]; then
        stage=$(mktemp -d "$S/.extract.XXXXXXXX")
        tar --no-same-owner -xf "$archive" -C "$stage" --strip-components=1
        mv -T "$stage" "$dest"
    fi
done < "$MC/scripts/sources.tsv"
