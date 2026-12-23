# NoahSplit

Firmware tooling for Noah mobile learning devices: create, extract or
inspect `upgrade.bin` packages (np1000-family and np890-family), plus the
`nimg` tool to convert NIMG package segments (`fstype 15`) to raw disk
images and back.

Written in Zig — a 1:1 port of the original C++ implementation
(`main.cpp`/`np1000.cpp`/`np890.cpp`/`info.c`/`xor.cpp`/`conv.c`, removed
with the conversion; see git history). Outputs are byte-identical to the
C++ build, including log-format quirks; `tests/parity.sh` verifies this
against real firmware.

## Build

```bash
zig build          # host tools + static mipsel tools -> zig-out/bin/
make               # same, plus copies binaries to the repo root (./mkpkg workflow)
zig build test     # unit tests
make test          # unit tests + byte-parity suite (needs C++ reference binaries)
```

`zig build` produces ten binaries in `zig-out/bin/`: `mkpkg`, `pkginfo`,
`xor`, `conv`, `nimg`, `ubifs` for the host, and the first four as
`*.mipsel` — static musl, MIPS32 little-endian, targeting the Ingenic
JZ4740/XBurst CPUs of the Noah devices (same CPU model as
OpenNoah/bootrom; the vendor toolchain's "MIPS-I" ELF stamps are a kernel
CPU-code bug — the cores are MIPS32, and the vendor kernel/libc
demonstrably use MIPS-II+ atomics and FPU instructions). `nimg` and
`ubifs` are host-only (the devices flash containers directly; they never
convert).

## Usage

```
./mkpkg --extract upgrade.bin out/pkg.cfg     # split into segmentNN.bin + cfg
                                              # (verifies every segment:
                                              #  package CRC + NIMG orgi_crc32)
./mkpkg --create  out/pkg.cfg upgrade.bin     # join back (always calculates
                                              #  CRCs; checks optional keys)
./mkpkg --info    upgrade.bin out/pkg.cfg     # cfg only, no segments,
                                              #  no CRC verification (fast)
./mkpkg --type=np890 --extract update.bin log.txt
./pkginfo upgrade.bin                         # header dump
./xor --pattern=np890 [--offset=N] [--size=N] in.bin out.bin
./conv < in.bin > out.bin                     # header codec filter
./nimg decode segment.nimg raw.img            # NIMG container -> raw image
./nimg encode raw.img segment.nimg            # raw image -> NIMG container
./nimg info segment.nimg                      # header + block summary
./ubifs extract segment.bin DIR [--no-preserve]  # UBIFS volume -> file tree
./ubifs unref segment.bin out.img [--tag=T]   # ubirefimg -> volume image
./ubifs info segment.bin                      # container + SB + master dump
```

## Extended cfg (zig-only optional keys)

`mkpkg --extract` records the vendor's reserved header data as optional
hex/decimal keys, so `mkpkg --create` from that cfg reproduces the original
`upgrade.bin` **byte-for-byte** (no sidecar files needed):

| key | section | meaning |
|---|---|---|
| `reserved=` | `[header]` | vendor-reserved header bytes 12..64 (52 B hex) |
| `slotNN=` | `[header]` | raw 64 B of an unused (size==0) package slot — the vendor leaves garbage there |
| `devraw=` | `[pkg]` | exact 44-byte dev field (string + NUL + vendor stash tail) |
| `nimg_blocks=` | `[pkg]` | NIMG `pos_array_len` (vendor stash at dev+26) — proper name from the device tool |
| `nimg_crc32=` | `[pkg]` | NIMG `orgi_crc32` (vendor stash at dev+30) |
| `crc=` | `[pkg]` | segment CRC — **checked** against the computed value on create (mismatch = error); the C++ tool instead *overrides* with it |
| `crc_oob=0` | `[pkg]` | `yaffs` only: the segment CRC covers the page data without the OOB areas (NP1200 1.2.42). Written by `--extract` when that is the CRC that matches; `--info` does not check CRCs, so it never writes it |

All keys are optional: a C++-extracted cfg (no extended keys) creates with
zero-filled reserved areas, byte-identical to the C++ tool's output. The
C++ `mkpkg` rejects the extended keys (`Unrecognised ... configuration`).

**Segment layout**: `--create` writes segments back-to-back (contiguous),
which is what the vendor packages do — every entry offset equals the
previous segment's end. The C++ tool instead pads each segment to a
512-byte boundary ("align for mount"), which cannot reproduce vendor files
whose segment sizes are not 512-multiples (e.g. np1501's ubirefimg
volumes). NP6800+ sizes happen to all be 512-multiples, so both tools
agree there (parity-tested).

## fstype names & NIMG

`fstype=15` — the NP6800 NIMG container (vendor `ext3_qc`: a **sparse**
encoded disk image, magic `NIMG`) — is named **`nimg`**; the original C++
printed `unknown15`. Both names parse back to 15.

`mkpkg --extract` writes NIMG segments in container form. The `nimg` tool
converts them to raw images for inspection/mounting/modification and back:

```
./nimg decode segment06.bin settings.img    # verifies orgi_crc32 (device
                                            # write_qc check); --no-verify
                                            # to skip
./nimg encode settings.img segment06.new    # canonical minimal sparse form
./nimg info   segment06.bin                 # block/header summary (no CRCs)
```

- `decode` writes `pos_array_len x block_len` bytes: stored blocks verbatim,
  skipped blocks as zeros (the raw image is always a multiple of
  `block_len`; vendor images are exact multiples).
- `encode` skips every all-zero block. **Vendor containers may also store
  all-zero blocks** (encoder quirk: seg06 stores 153 zero blocks among 192 —
  no content-based rule derivable, see `../np6800p/upgrade-re/RESEARCH.md`
  §1.1), so re-encoded output is *smaller* and not byte-identical to vendor
  files, but decodes to the same image. A trailing partial block is
  zero-padded.
- `orgi_length` is a u32 truncated mod 2^32 for decoded sizes > 4 GiB (the
  vendor does the same; seg09 = 5.86 GiB decoded).

Checksums (both are vendor CRC-32: reflected table, **init 0, no final
xor** — *not* zlib's CRC-32):

- package header `crc`: over the whole segment blob — except for
  fstype-specific variants, dispatched exactly like the C++ tool:
  `ubifs` segments are **ubirefimg** containers (`[u32 logical LEB
  index][LEB data]` chunks; only mapped LEBs stored) and their CRC chains
  over the LEB data only (index fields excluded, all-FF LEBs excluded;
  LEB size from the UBIFS superblock; the FAT user disk has none and takes
  that of the volumes before it; else per tag — np1501/np1380/np2150/np5000:
  504 KiB, others 252 KiB); `nand` segments are page-aware (in-band page bytes per
  page+OOB block, np1100 only); `yaffs` segments exist in both kinds —
  NP1000 and NP1100 packages over the whole blob, NP1200 1.2.42 (also tag
  `np1100`) over the page data only — so `--extract` accepts either and
  notes the second as `crc_oob=0`. No header field tells them apart: the
  rule is compiled into the updater in segment 3 of each package. A flipped OOB byte goes unnoticed there,
  as for `nand`;
- NIMG `orgi_crc32`: over the stored blocks only.

Verification matrix: `--extract` always verifies both (all segments, incl.
NIMG); `--create` always calculates both and fully verifies NIMG segments
(failing on `orgi_crc32` mismatch) plus checks any `crc=`/`nimg_*` keys
present; `--info` verifies nothing (fast metadata dump); `nimg decode`
verifies by default. Format details and the reverse-engineering writeup:
`../np6800p/upgrade-re/RESEARCH.md`.

## Verification status

Everything below is verified against the real NP6800+ firmware
(`upgrade-1.0.9.bin`, 3.4 GB; analysis notes in `../np6800p/`):

- **C++ parity** — `tests/parity.sh`, 15 checks, all passing: extract and
  repack byte-identical to the C++ tool's output, extended-cfg create
  reproduces the vendor `upgrade.bin` byte-for-byte, corrupted segments are
  rejected, the four `*.mipsel` binaries behave identically under
  `qemu-mipsel`, and the `nimg` decode→encode→decode round-trip is stable.
- **NIMG decode** — `orgi_crc32` verifies on all five segments (the same
  check the device-side `write_qc` performs against the flashed
  partition), and the decoded partitions were compared against the vendor
  system image `../np6800p/upgrade-1.0.9.qcow2` (8 GiB): the boot loader,
  both kernels and the complete 5.86 GiB udisk partition (seg09 —
  including every skipped zero block) are **byte-identical**. The other
  four partitions carry the same filesystems (identical ext UUIDs; for
  rootfs/ProgFS/Data identical superblocks too) but are assembled from
  overlapping duplicate copies, and Settings' primary is a device-captured
  used generation (mounted twice, clock unset at 1999-11-30,
  `s_free_blocks_count` 41604 → 40654) — full characterization:
  `../np6800p/NOTES.md` §5.
- **Second package: NP1501** (`../np1501/upgrade_np1501_SM_1.4.0.bin`,
  1.73 GB, tag `np1501`): NOR boot/kernel segments + seven **ubirefimg**
  ubifs volumes (`[u32 LEB index][504 KiB LEB]` chunks, only mapped LEBs
  stored). Extract verifies all LEB-aware CRCs; extract→create round-trips
  **byte-identically** (contiguous layout). See `../np1501/NOTES.md`.
- **`ubifs` extraction** — validated against two independent oracles on
  all five UBIFS volumes of the NP1501 package: `unref` is byte-identical
  to OpenNoah `unubirefimg`, and `extract` matches `ubidump.py --preserve`
  with **0 content/structure diffs** (dangling symlinks, loops and
  mode-000 dirs included). Device nodes/ownership verified under sudo —
  where the tool is *more* correct than ubidump, which misreads the
  kernel's device-descriptor encoding. Full RE: `../np1501/RESEARCH.md`.

## Auxiliary scripts

`dump_mop_image.py`, `upg.py`, `rmg.py`, `scripts/` — unchanged Python
helpers from the original repo.