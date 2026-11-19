#!/usr/bin/env bash
# build-tesseract-bundle.sh TARGET [OUTDIR]
#
# Builds the portable Tesseract OCR bundle VIMS fetches when no system
# tesseract exists (vims: pkg/ocr/tesseract.go, cmd/server/runtime_updater.go).
# TARGET is linux-amd64, linux-arm64 or windows-amd64. Writes
# OUTDIR/tesseract-TARGET.tar.gz and prints its sha256.
#
# The archive root is the bundle root:
#   linux:   bin/tesseract  lib/<shared-library closure>  share/tessdata/
#   windows: tesseract.exe  <DLL closure>                 tessdata/
#
# Binaries come from conda-forge (relocatable: the ELF RPATH is
# $ORIGIN/../lib; Windows loads DLLs from the exe's directory), so the
# bundle runs from wherever it is unpacked with no install step. Only
# the libraries tesseract actually links are kept. Any host can build
# any target — nothing from the env is executed.
#
# Published to the pinned prerelease tag tesseract-<version>; vims pins
# the per-target sha256, so a rebuilt bundle needs both updated together.
#
# Requires: micromamba (or $MICROMAMBA), readelf, python3, curl, tar.
set -euo pipefail

TESSERACT_VERSION="${TESSERACT_VERSION:-5.5.4}"
# tessdata_fast: the integer LSTM models (4 MB for English).
TESSDATA_TAG="4.1.0"
ENG_SHA256="7d4322bd2a7749724879683fc3912cb542f19906c83bcc1a52132556427170b2"

target="${1:?usage: build-tesseract-bundle.sh linux-amd64|linux-arm64|windows-amd64 [outdir]}"
outdir="$(mkdir -p "${2:-.}" && cd "${2:-.}" && pwd)"
case "$target" in
  linux-amd64)   platform=linux-64 ;;
  linux-arm64)   platform=linux-aarch64 ;;
  windows-amd64) platform=win-64 ;;
  *) echo "unsupported target: $target" >&2; exit 2 ;;
esac

mm="${MICROMAMBA:-micromamba}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export MAMBA_ROOT_PREFIX="$work/mamba"
env="$work/env"
"$mm" create -y -q -p "$env" --platform "$platform" -c conda-forge "tesseract=$TESSERACT_VERSION" >&2

root="$work/bundle"
mkdir -p "$root"

if [[ "$target" == windows-amd64 ]]; then
  src="$env/Library/bin"
  tessdata="$root/tessdata"
  cp "$src/tesseract.exe" "$root/"
  # Walk PE import tables from tesseract.exe, keeping every DLL the env
  # ships. The Universal CRT and its api-ms-win-* forwarders are part of
  # Windows 10+ and stay out.
  python3 - "$src" "$root" <<'PY'
import os, shutil, struct, sys
src, dst = sys.argv[1], sys.argv[2]
have = {n.lower(): n for n in os.listdir(src) if n.lower().endswith(".dll")}

def imports(path):
    d = open(path, "rb").read()
    pe = struct.unpack_from("<I", d, 0x3C)[0]
    nsec, optsz = struct.unpack_from("<H", d, pe + 6)[0], struct.unpack_from("<H", d, pe + 20)[0]
    opt = pe + 24
    dirs = opt + (112 if struct.unpack_from("<H", d, opt)[0] == 0x20B else 96)
    secs = [struct.unpack_from("<IIII", d, opt + optsz + 40 * i + 8) for i in range(nsec)]
    def off(rva):
        for vsize, va, rsize, raw in secs:
            if va <= rva < va + max(vsize, rsize):
                return raw + rva - va
        return None
    def names(table, size, name_at):
        o = off(table) if table else None
        while o is not None:
            rva = struct.unpack_from("<I", d, o + name_at)[0]
            if not rva:
                break
            n = off(rva)
            yield d[n:d.index(b"\0", n)].decode("ascii", "replace").lower()
            o += size
    yield from names(struct.unpack_from("<I", d, dirs + 8)[0], 20, 12)        # imports
    yield from names(struct.unpack_from("<I", d, dirs + 8 * 13)[0], 32, 4)    # delay-load imports

seen, todo = set(), [os.path.join(src, "tesseract.exe")]
while todo:
    for name in imports(todo.pop()):
        if name in seen or name not in have or name.startswith("api-ms-win-") or name == "ucrtbase.dll":
            continue
        seen.add(name)
        shutil.copy2(os.path.join(src, have[name]), os.path.join(dst, have[name]))
        todo.append(os.path.join(src, have[name]))
PY
  share="$env/Library/share/tessdata"
else
  tessdata="$root/share/tessdata"
  mkdir -p "$root/bin" "$root/lib"
  cp "$env/bin/tesseract" "$root/bin/"
  # Breadth-first over DT_NEEDED, keeping what the env ships (glibc and
  # the loader come from the host). Each library is copied under its
  # soname, dereferenced, so the bundle carries no symlinks.
  todo=("$root/bin/tesseract")
  while ((${#todo[@]})); do
    f="${todo[0]}"; todo=("${todo[@]:1}")
    while read -r lib; do
      [[ -e "$env/lib/$lib" && ! -e "$root/lib/$lib" ]] || continue
      cp -L "$env/lib/$lib" "$root/lib/$lib"
      todo+=("$root/lib/$lib")
    done < <(readelf -d "$f" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p')
  done
  share="$env/share/tessdata"
fi

mkdir -p "$tessdata"
cp -R "$share/configs" "$share/tessconfigs" "$tessdata/"
[[ -f "$share/pdf.ttf" ]] && cp "$share/pdf.ttf" "$tessdata/"
curl -fsSL -o "$tessdata/eng.traineddata" \
  "https://github.com/tesseract-ocr/tessdata_fast/raw/$TESSDATA_TAG/eng.traineddata"
echo "$ENG_SHA256  $tessdata/eng.traineddata" | sha256sum -c - >&2

out="$outdir/tesseract-$target.tar.gz"
# Fixed order, owner and mtime: the same inputs give the same archive.
tar -C "$root" --sort=name --owner=0 --group=0 --numeric-owner --mtime='2020-01-01 00:00Z' -cf - . | gzip -n9 > "$out"
sha256sum "$out"
