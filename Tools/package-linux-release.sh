#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "usage: $0 <autolith-bridge-binary> <version>" >&2
  exit 2
fi

binary="$1"
version="$2"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
dist="$root/dist"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

if [ "$(uname -m)" != "x86_64" ]; then
  echo "Linux bundle packaging requires x86_64" >&2
  exit 1
fi

bundle="$work/autolith-bridge"
mkdir -p "$bundle/bin" "$bundle/lib" "$bundle/share/licenses/autolith-bridge"

install -m 755 "$binary" "$bundle/bin/autolith-bridge"
resources="$(dirname "$binary")/AutolithCompanion_AutolithBridge.resources"
if [ ! -d "$resources" ]; then
  echo "missing Swift resource bundle: $resources" >&2
  exit 1
fi
cp -R "$resources" "$bundle/bin/"
install -m 644 "$root/LICENSE" "$bundle/share/licenses/autolith-bridge/LICENSE"

while IFS= read -r line; do
  read -r name arrow lib _rest <<< "$line"
  if [ "${arrow:-}" = "=>" ]; then
    if [ "$lib" = "not" ]; then
      echo "missing shared library: $line" >&2
      exit 1
    fi
    source="$lib"
    target="$name"
  elif [[ "$name" == /* ]]; then
    source="$name"
    target="$(basename "$source")"
  else
    continue
  fi
  case "$target" in
    libc.so.6|libm.so.6|libpthread.so.0|libdl.so.2|librt.so.1|libutil.so.1|libresolv.so.2|ld-linux*|linux-vdso.so.1)
      continue
      ;;
  esac
  cp -L "$source" "$bundle/lib/$target"
done < <(ldd "$bundle/bin/autolith-bridge")

patchelf --force-rpath --set-rpath '$ORIGIN/../lib' "$bundle/bin/autolith-bridge"

mkdir -p "$dist"
archive="$dist/autolith-bridge-${version}-linux-x86_64.tar.gz"
tar -C "$work" -czf "$archive" autolith-bridge
printf '%s\n' "$archive"
