ZIG ?= zig
OPT ?= ReleaseSafe

.PHONY: all mipsel test clean

all:
	$(ZIG) build -Doptimize=$(OPT)
	cp -f zig-out/bin/mkpkg zig-out/bin/pkginfo zig-out/bin/xor zig-out/bin/conv zig-out/bin/nimg zig-out/bin/ubifs .
	cp -f zig-out/bin/mkpkg.mipsel zig-out/bin/pkginfo.mipsel zig-out/bin/xor.mipsel zig-out/bin/conv.mipsel .

mipsel:
	$(ZIG) build

test: all
	tests/parity.sh

clean:
	rm -f mkpkg pkginfo xor conv nimg ubifs mkpkg.mipsel pkginfo.mipsel xor.mipsel conv.mipsel
	$(ZIG) build clean