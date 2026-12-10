# mkpkg

Create, extract or inspect `upgrade.bin` files for Noah mobile learning
devices (np1000-family and np890-family packages).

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

`zig build` produces eight binaries in `zig-out/bin/`: `mkpkg`, `pkginfo`,
`xor`, `conv` for the host, and the same four as `*.mipsel` — static musl,
MIPS32 little-endian, targeting the Ingenic JZ4740/XBurst CPUs of the Noah
devices (same CPU model as OpenNoah/bootrom; the vendor toolchain's "MIPS-I"
ELF stamps are a kernel CPU-code bug — the cores are MIPS32, and the vendor
kernel/libc demonstrably use MIPS-II+ atomics and FPU instructions).

## Usage

```
./mkpkg --extract upgrade.bin out/pkg.cfg     # split into segmentNN.bin + cfg
./mkpkg --create  out/pkg.cfg upgrade.bin     # join back
./mkpkg --create --template=upgrade.bin out/pkg.cfg upgrade-new.bin
                                              # join back preserving the
                                              # vendor's reserved header
                                              # bytes (byte-identical repack
                                              # of unchanged content)
./mkpkg --info    upgrade.bin out/pkg.cfg     # cfg only, no segments
./mkpkg --type=np890 --extract update.bin log.txt
./pkginfo upgrade.bin                         # header dump
./xor --pattern=np890 [--offset=N] [--size=N] in.bin out.bin
./conv < in.bin > out.bin                     # header codec filter
```

## fstype names & NIMG verification

`fstype=15` — the NP6800 NIMG container (vendor `ext3_qc`: a **sparse**
encoded image, magic `NIMG`; zero blocks are not stored) — is named
**`nimg`**; the original C++ printed `unknown15`. Both names parse back to
15.

Checksums (both are vendor CRC-32: reflected table, **init 0, no final
xor** — *not* zlib's CRC-32):

- package header `crc`: over the whole segment blob — verified on extract,
  recomputed on create (same as the C++ tool);
- NIMG `orgi_crc32` (container header +0x10): over the stored blocks only.
  Zig `mkpkg --extract` verifies it for every fstype-15 segment (silent on
  success, hard error on mismatch) — the same check the device-side
  `write_qc` performs against the flashed partition.

Format details and the full reverse-engineering writeup:
`../np6800p/upgrade-re/RESEARCH.md`. With `--template`, the vendor-stashed
NIMG metadata in the package header's dev-reserved area (pos_array_len at
dev+26, orgi_crc32 at dev+30) is refreshed from each segment's actual NIMG
header.

## Auxiliary scripts

`dump_mop_image.py`, `upg.py`, `rmg.py`, `scripts/` — unchanged Python
helpers from the original repo.