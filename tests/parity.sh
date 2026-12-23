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
#   7. nimg tool: decode->encode->decode of a real NIMG segment yields the
#      same image (semantic round-trip; container byte-identity with the
#      vendor is NOT expected — vendor encoder quirk, RESEARCH.md §1.1);
#      decode verifies CRC by default, --no-verify skips it
#   8. np1501 package (optional, $FW2): extract verifies the LEB-aware
#      ubirefimg CRCs; extract+create round-trips byte-identically
#      (contiguous segment layout, no 512-byte padding); `ubifs` tool
#      info+extract smoke on the 1-file Settings volume
set -euo pipefail

FW=${1:-$HOME/noah-repo/assets/firmware/np6800p/upgrade-1.0.9.bin}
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
    # allow the intentional zig extensions (fstype naming + optional
    # extended-cfg keys), then re-diff
    sed -e 's/^fstype=nimg$/fstype=unknown15/' \
        -e '/^reserved=/d' -e '/^devraw=/d' \
        -e '/^nimg_blocks=/d' -e '/^nimg_crc32=/d' \
        -e '/^slot[0-9][0-9]=/d' \
        -e 's/^crc=\(0x[0-9a-f]*\)$/# crc=\1/' \
        "$WORK/zig/pkg.cfg" > "$WORK/pkg.cfg.norm"
    if diff -r --exclude=pkg.cfg "$WORK/ref" "$WORK/zig" >/dev/null 2>&1 &&
       diff "$WORK/ref/pkg.cfg" "$WORK/pkg.cfg.norm" >/dev/null 2>&1; then
        ok "extract: identical modulo fstype-15 naming + extended-cfg keys"
    else
        bad "extract mismatch:"; head -40 "$WORK/diff.txt"
    fi
fi

# ---------------------------------------------------------------- repack
# Parity checks:
#   a) zig --create == C++ --create from the same C++ cfg (byte-identical;
#      a C++ cfg has no extended keys, so reserved areas are zero-filled
#      exactly like C++),
#   b) zig --create from the ZIG extended cfg reproduces the vendor original
#      byte-for-byte (reserved header bytes, junk slots, dev stash and the
#      named NIMG fields all live in the cfg itself),
#   c) semantic round-trip: re-extracting the repacked file yields identical
#      segments + cfg,
#   d) negative: a corrupted NIMG segment fails create (orgi_crc32 check).
mkdir -p "$WORK/repack" "$WORK/repack-cpp"
( cd "$WORK/repack" && "$ZIG_BIN/mkpkg" --create "$WORK/ref/pkg.cfg" repacked.bin 2> create.log )
( cd "$WORK/repack-cpp" && "$REF_DIR/mkpkg" --create "$WORK/ref/pkg.cfg" repacked-cpp.bin 2> create.log )
if cmp -s "$WORK/repack/repacked.bin" "$WORK/repack-cpp/repacked-cpp.bin"; then
    ok "repack: zig --create == C++ --create byte-for-byte"
else
    bad "repack: zig differs from C++ create"
    cmp "$WORK/repack/repacked.bin" "$WORK/repack-cpp/repacked-cpp.bin" 2>&1 | head -3 || true
fi

# b) extended-cfg byte identity (no template needed — the cfg carries it)
mkdir -p "$WORK/repack-ext"
( cd "$WORK/repack-ext" && "$ZIG_BIN/mkpkg" --create "$WORK/zig/pkg.cfg" extended.bin 2> create.log )
if cmp -s "$WORK/repack-ext/extended.bin" "$FW"; then
    ok "repack extended-cfg: byte-identical to vendor upgrade.bin"
else
    bad "repack extended-cfg not byte-identical"
    cmp "$WORK/repack-ext/extended.bin" "$FW" 2>&1 | head -3 || true
fi

# d) negative: corrupted NIMG segment must fail create
mkdir -p "$WORK/neg"
cp "$WORK/zig/pkg.cfg" "$WORK/neg/"
cp "$WORK/zig/segment06.bin" "$WORK/neg/"
for f in "$WORK"/zig/segment*.bin; do
    b=$(basename "$f")
    [ "$b" = segment06.bin ] && continue
    ln -s "$f" "$WORK/neg/$b"
done
printf '\xff' | dd of="$WORK/neg/segment06.bin" bs=1 seek=$((0x100000 + 100)) conv=notrunc 2>/dev/null
if ( cd "$WORK/neg" && "$ZIG_BIN/mkpkg" --create pkg.cfg bad.bin 2> neg.log ); then
    bad "corrupt NIMG segment: create should have failed"
elif grep -q 'orgi_crc32 mismatch' "$WORK/neg/neg.log"; then
    ok "corrupt NIMG segment: create fails with orgi_crc32 mismatch"
else
    bad "corrupt NIMG segment: unexpected failure"; tail -2 "$WORK/neg/neg.log"
fi

# e) nimg tool: decode -> encode -> decode must be semantically stable.
#    Byte-identity of the RE-ENCODED container with the vendor file is NOT
#    expected: the vendor encoder stores many all-zero blocks (seg06: 153 of
#    192 stored blocks are zero — no content-based rule derivable; see
#    upgrade-re/RESEARCH.md), while ours emits the canonical minimal sparse
#    form. Compare the decoded images, not the containers.
mkdir -p "$WORK/nimgtool"
if ( cd "$WORK/nimgtool" && \
     "$ZIG_BIN/nimg" decode "$WORK/zig/segment06.bin" raw1.img && \
     "$ZIG_BIN/nimg" encode raw1.img mine.nimg && \
     "$ZIG_BIN/nimg" decode mine.nimg raw2.img && \
     cmp -s raw1.img raw2.img ); then
    ok "nimg tool: segment06 decode->encode->decode identical"
else
    bad "nimg tool: semantic round-trip differs"
fi
# corruption is rejected by default, --no-verify skips the CRC
cp "$WORK/zig/segment06.bin" "$WORK/nimgtool/corrupt.nimg"
printf '\xff' | dd of="$WORK/nimgtool/corrupt.nimg" bs=1 seek=$((0x100000 + 100)) conv=notrunc status=none
if ( cd "$WORK/nimgtool" && "$ZIG_BIN/nimg" decode corrupt.nimg /dev/null 2> nv.log ); then
    bad "nimg tool: corrupt segment should fail decode"
elif ( cd "$WORK/nimgtool" && "$ZIG_BIN/nimg" decode --no-verify corrupt.nimg nv.raw 2>/dev/null ); then
    ok "nimg tool: decode verifies by default; --no-verify skips CRC"
else
    bad "nimg tool: --no-verify should have succeeded"
fi

# re-extract the EXTENDED repack (byte-identical to the original): stable
# round-trip — logs legitimately differ (they embed the input path; compare
# segments + cfg only, against the zig extraction so both cfgs are the same
# extended flavor)
mkdir -p "$WORK/reextract"
( cd "$WORK/reextract" && "$ZIG_BIN/mkpkg" --extract "$WORK/repack-ext/extended.bin" pkg.cfg 2> extract.log )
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

# ---------------------------------------------------------------- np1501
# Second real package (optional; skipped when the firmware is absent):
# regression for the contiguous segment layout (no C++-style 512-byte
# padding) and the LEB-aware ubirefimg CRC path.
FW2=${FW2:-$HOME/noah-repo/assets/firmware/np1501/upgrade_np1501_SM_1.4.0.bin}
if [ -f "$FW2" ]; then
    mkdir -p "$WORK/np1501"
    if ( cd "$WORK/np1501" && "$ZIG_BIN/mkpkg" --extract "$FW2" pkg.cfg 2> extract.log ) &&
       ( cd "$WORK/np1501" && "$ZIG_BIN/mkpkg" --create pkg.cfg repacked.bin 2> create.log ) &&
       cmp -s "$WORK/np1501/repacked.bin" "$FW2"; then
        ok "np1501: extract+create byte-identical (contiguous layout, ubifs LEB CRC)"
    else
        bad "np1501: extract/create/repack failed"
        tail -3 "$WORK/np1501/extract.log" "$WORK/np1501/create.log" 2>/dev/null || true
        cmp "$WORK/np1501/repacked.bin" "$FW2" 2>&1 | head -2 || true
    fi
    if [ -f "$WORK/np1501/repacked.bin" ]; then rm -f "$WORK/np1501/repacked.bin"; fi
    # ubifs tool smoke: info + extract of the 1-file Settings volume
    if ( cd "$WORK/np1501" && "$ZIG_BIN/ubifs" info segment05.bin > info.log 2>&1 &&
         "$ZIG_BIN/ubifs" extract segment05.bin x05 > extract-ubifs.log 2>&1 &&
         [ "$(cat x05/.version 2>/dev/null)" = "V1.0.11_20071109" ] ); then
        ok "np1501: ubifs info+extract (Settings .version == V1.0.11_20071109)"
    else
        bad "np1501: ubifs info/extract failed"
        tail -3 "$WORK/np1501/info.log" "$WORK/np1501/extract-ubifs.log" 2>/dev/null || true
    fi
    rm -f "$WORK"/np1501/segment*.bin
    rm -rf "$WORK/np1501/x05"
else
    echo "SKIP: np1501 firmware not present ($FW2)"
fi

echo
echo "== $pass passed, $fail failed"
[ "$fail" -eq 0 ]