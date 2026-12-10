#!/bin/bash
# Parity test: Zig build vs the C++ reference build, on real firmware.
#
# Usage: tests/parity.sh [path-to-upgrade.bin]
#
# Requires:
#   - C++ reference binaries in $REF_DIR (default /tmp/ns-ref): mkpkg, pkginfo, xor, conv
#   - Zig build output in zig-out/bin (run `zig build` first)
#
# Checks:
#   1. extract: segments byte-identical; cfg identical modulo the intentional
#      fstype-15 naming (zig: "nimg", C++: "unknown15"); stderr logs identical
#   2. repack: `mkpkg --create` from the C++-extracted cfg reproduces the
#      original upgrade.bin byte-for-byte
#   3. re-extract of the repacked bin matches step 1 (round-trip stability)
#   4. zig create from the zig cfg (fstype=nimg) also reproduces the original
#   5. pkginfo stdout identical modulo the fstype-15 naming
#   6. mipsel binaries (qemu-mipsel) produce identical outputs (pkginfo,
#      mkpkg --info, xor, conv on samples)
set -euo pipefail

FW=${1:-$HOME/qemu-virt/np6800p/upgrade-1.0.9.bin}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
REF_DIR=${REF_DIR:-/tmp/ns-ref}
ZIG_BIN=$ROOT/zig-out/bin
# The suite needs ~21 GB of scratch (five 3.4 GB copies) — keep it on disk;
# /tmp may be a small tmpfs. Override the base with PARITY_WORKDIR.
WORK=$(mktemp -d "${PARITY_WORKDIR:-$HOME/.cache}/ns-parity.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

pass=0; fail=0
ok()   { echo "PASS: $1"; pass=$((pass+1)); }
bad()  { echo "FAIL: $1"; fail=$((fail+1)); }
check(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want [$3] got [$2])"; fi; }

[ -x "$REF_DIR/mkpkg" ] || { echo "missing C++ reference binaries in $REF_DIR"; exit 2; }
[ -x "$ZIG_BIN/mkpkg" ] || { echo "missing zig build (run: zig build)"; exit 2; }
[ -f "$FW" ] || { echo "missing firmware: $FW"; exit 2; }

echo "== firmware: $FW ($(stat -c%s "$FW") bytes)"

# ---------------------------------------------------------------- extract
mkdir -p "$WORK/ref" "$WORK/zig"
( cd "$WORK/ref" && "$REF_DIR/mkpkg" --extract "$FW" pkg.cfg 2> extract.log )
( cd "$WORK/zig" && "$ZIG_BIN/mkpkg" --extract "$FW" pkg.cfg 2> extract.log )

if diff -r "$WORK/ref" "$WORK/zig" > "$WORK/diff.txt" 2>&1; then
    ok "extract: segments + cfg + logs byte-identical"
else
    # allow the intentional fstype naming difference, then re-diff
    sed 's/^fstype=nimg$/fstype=unknown15/' "$WORK/zig/pkg.cfg" > "$WORK/pkg.cfg.norm"
    if diff -r --exclude=pkg.cfg "$WORK/ref" "$WORK/zig" >/dev/null 2>&1 &&
       diff "$WORK/ref/pkg.cfg" "$WORK/pkg.cfg.norm" >/dev/null 2>&1; then
        ok "extract: identical modulo fstype-15 naming (nimg vs unknown15)"
    else
        bad "extract mismatch:"; head -40 "$WORK/diff.txt"
    fi
fi

# ---------------------------------------------------------------- repack
# NOTE: the vendor's original upgrade.bin carries non-zero data in areas the
# mkpkg format ignores (header bytes 12..63, and after-NUL bytes in each
# dev field — the latter hold the NIMG block counts/checksums). Both the C++
# and the Zig --create zero those areas, so a byte-identical reproduction of
# the vendor file is impossible with either tool. Parity is therefore:
#   a) zig --create == C++ --create from the same cfg (byte-identical), and
#   b) semantic equality with the original: re-extracting the repacked file
#      yields identical segments + cfg (all mkpkg-tracked fields).
mkdir -p "$WORK/repack" "$WORK/repack-cpp"
( cd "$WORK/repack" && "$ZIG_BIN/mkpkg" --create "$WORK/ref/pkg.cfg" repacked.bin 2> create.log )
( cd "$WORK/repack-cpp" && "$REF_DIR/mkpkg" --create "$WORK/ref/pkg.cfg" repacked-cpp.bin 2> create.log )
if cmp -s "$WORK/repack/repacked.bin" "$WORK/repack-cpp/repacked-cpp.bin"; then
    ok "repack: zig --create == C++ --create byte-for-byte"
else
    bad "repack: zig differs from C++ create"
    cmp "$WORK/repack/repacked.bin" "$WORK/repack-cpp/repacked-cpp.bin" 2>&1 | head -3 || true
fi

# zig create from the zig cfg (fstype=nimg) must equal the C++-cfg create
mkdir -p "$WORK/repack2"
( cd "$WORK/repack2" && "$ZIG_BIN/mkpkg" --create "$WORK/zig/pkg.cfg" repacked2.bin 2> create.log )
if cmp -s "$WORK/repack2/repacked2.bin" "$WORK/repack/repacked.bin"; then
    ok "repack: cfg fstype naming (nimg vs unknown15) is representationally identical"
else
    bad "repack from zig cfg differs"
fi

# Zig-only --template: preserving the vendor's reserved header bytes must
# reproduce the original upgrade.bin byte-for-byte
mkdir -p "$WORK/repack-tmpl"
( cd "$WORK/repack-tmpl" && "$ZIG_BIN/mkpkg" --create --template="$FW" "$WORK/ref/pkg.cfg" identical.bin 2> create.log )
if cmp -s "$WORK/repack-tmpl/identical.bin" "$FW"; then
    ok "repack --template: byte-identical to vendor upgrade.bin"
else
    bad "repack --template not byte-identical"
    cmp "$WORK/repack-tmpl/identical.bin" "$FW" 2>&1 | head -3 || true
fi

# re-extract the repacked bin: stable round-trip (logs legitimately differ —
# they embed the input path; compare segments + cfg only, against the zig
# extraction so both cfgs use the same fstype naming)
mkdir -p "$WORK/reextract"
( cd "$WORK/reextract" && "$ZIG_BIN/mkpkg" --extract "$WORK/repack/repacked.bin" pkg.cfg 2> extract.log )
if diff -r --exclude=extract.log "$WORK/zig" "$WORK/reextract" >/dev/null 2>&1; then
    ok "re-extract: segments + cfg identical to first extraction (round-trip stable)"
else
    bad "re-extract differs"
    diff -r --exclude=extract.log "$WORK/zig" "$WORK/reextract" 2>&1 | head -10
fi

# ---------------------------------------------------------------- pkginfo
"$REF_DIR/pkginfo" "$FW" > "$WORK/pi-ref.txt" 2>&1 || true
"$ZIG_BIN/pkginfo" "$FW" > "$WORK/pi-zig.txt" 2>&1 || true
sed 's/\tnimg\t/\tunknown15\t/' "$WORK/pi-zig.txt" > "$WORK/pi-zig.norm"
if cmp -s "$WORK/pi-ref.txt" "$WORK/pi-zig.norm"; then
    ok "pkginfo: identical modulo fstype-15 naming"
else
    bad "pkginfo differs"; diff "$WORK/pi-ref.txt" "$WORK/pi-zig.norm" | head -10
fi

# ---------------------------------------------------------------- xor / conv
head -c 100000 "$FW" | tail -c 65536 > "$WORK/sample.bin"   # mid-file sample
"$REF_DIR/xor" --pattern=np890 --offset=8192 --size=32768 "$WORK/sample.bin" "$WORK/xor-ref.bin"
"$ZIG_BIN/xor" --pattern=np890 --offset=8192 --size=32768 "$WORK/sample.bin" "$WORK/xor-zig.bin"
cmp -s "$WORK/xor-ref.bin" "$WORK/xor-zig.bin" && ok "xor: identical output" || bad "xor differs"

head -c 12345 "$FW" > "$WORK/conv-in.bin"
"$REF_DIR/conv" < "$WORK/conv-in.bin" > "$WORK/conv-ref.bin"
"$ZIG_BIN/conv" < "$WORK/conv-in.bin" > "$WORK/conv-zig.bin"
cmp -s "$WORK/conv-ref.bin" "$WORK/conv-zig.bin" && ok "conv: identical output" || bad "conv differs"

# ---------------------------------------------------------------- mipsel
if command -v qemu-mipsel >/dev/null 2>&1; then
    "$ZIG_BIN/pkginfo.mipsel" --help >/dev/null 2>&1 || true
    qemu-mipsel "$ZIG_BIN/pkginfo.mipsel" "$FW" > "$WORK/pi-mips.txt" 2>&1 || true
    sed 's/\tnimg\t/\tunknown15\t/' "$WORK/pi-mips.txt" > "$WORK/pi-mips.norm"
    if cmp -s "$WORK/pi-ref.txt" "$WORK/pi-mips.norm"; then
        ok "mipsel pkginfo (qemu-mipsel): identical output"
    else
        bad "mipsel pkginfo differs"; diff "$WORK/pi-ref.txt" "$WORK/pi-mips.norm" | head -5
    fi
    mkdir -p "$WORK/mips-info"
    ( cd "$WORK/mips-info" && qemu-mipsel "$ZIG_BIN/mkpkg.mipsel" --info "$FW" pkg.cfg 2> info.log )
    if diff "$WORK/zig/pkg.cfg" "$WORK/mips-info/pkg.cfg" >/dev/null 2>&1; then
        ok "mipsel mkpkg --info: identical cfg (vs host zig)"
    else
        bad "mipsel mkpkg --info differs"
        diff "$WORK/zig/pkg.cfg" "$WORK/mips-info/pkg.cfg" | head -5
    fi
    qemu-mipsel "$ZIG_BIN/xor.mipsel" --pattern=np890 --offset=8192 --size=32768 "$WORK/sample.bin" "$WORK/xor-mips.bin"
    cmp -s "$WORK/xor-ref.bin" "$WORK/xor-mips.bin" && ok "mipsel xor: identical output" || bad "mipsel xor differs"
    qemu-mipsel "$ZIG_BIN/conv.mipsel" < "$WORK/conv-in.bin" > "$WORK/conv-mips.bin"
    cmp -s "$WORK/conv-ref.bin" "$WORK/conv-mips.bin" && ok "mipsel conv: identical output" || bad "mipsel conv differs"
else
    echo "SKIP: qemu-mipsel not available"
fi

echo
echo "== $pass passed, $fail failed"
[ "$fail" -eq 0 ]