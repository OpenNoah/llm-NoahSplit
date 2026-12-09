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
./mkpkg --info    upgrade.bin out/pkg.cfg     # cfg only, no segments
./mkpkg --type=np890 --extract update.bin log.txt
./pkginfo upgrade.bin                         # header dump
./xor --pattern=np890 [--offset=N] [--size=N] in.bin out.bin
./conv < in.bin > out.bin                     # header codec filter
```

## fstype names

`fstype=15` — the NP6800 NIMG container (vendor-compressed ext3/FAT32
partitions, magic `NIMG`) — is named **`nimg`**; the original C++ printed
`unknown15`. Both names parse back to 15. CRC for `nimg` (and every other
unknown type) is the plain CRC-32 over the whole container, which matches
the vendor-stored package-header CRCs (verified against
`upgrade-1.0.9.bin`).

## Auxiliary scripts

`dump_mop_image.py`, `upg.py`, `rmg.py`, `scripts/` — unchanged Python
helpers from the original repo.