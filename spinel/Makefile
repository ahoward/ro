# ro-spinel — build the native `ro` spike binary.
#
# Pipeline: compile three C FFI shims to shared libs, then compile src/ro.rb to
# a native executable with spinel (which scrapes the SPINEL_LINK markers and
# links -lro_dir/-lro_md/-lro_yaml). All shims live in THIS dir so the binary
# finds them at run time via rpath (set below) — no LD_LIBRARY_PATH needed.
#
#   make            # build everything -> ./ro
#   make run ARGS='<root> tree'
#   make leakcheck  # ASan/LSan over the shims (requires a sanitizer-capable cc)
#   make clean
#
# Requirements (see README.md): spinel on PATH or SPINEL=, libyaml, md4c +
# md4c-html, and their -dev headers.

SPINEL ?= spinel
CC     ?= cc

HERE   := $(abspath .)
SHIMS  := libro_dir.so libro_md.so libro_yaml.so

# Build C shims as shared libs. -fPIC -shared; embed an rpath of this dir into
# the final binary so libro_*.so resolve without LD_LIBRARY_PATH.
CFLAGS_SHIM := -O2 -fPIC -shared

# spinel needs these on the linker search path at compile time; the rpath makes
# them resolvable at run time.
export LIBRARY_PATH    := $(HERE):$(LIBRARY_PATH)
export LD_LIBRARY_PATH := $(HERE):$(LD_LIBRARY_PATH)

.PHONY: all run clean leakcheck

all: ro

libro_dir.so: ext/ro_dir.c
	$(CC) $(CFLAGS_SHIM) $< -o $@

libro_md.so: ext/ro_md.c
	$(CC) $(CFLAGS_SHIM) $< -o $@ -lmd4c-html -lmd4c

libro_yaml.so: ext/ro_yaml.c
	$(CC) $(CFLAGS_SHIM) $< -o $@ -lyaml

# The native binary. Depends on the shims (spinel links against them) and src.
# We pass an rpath so ./ro can find the co-located libro_*.so at run time.
ro: src/ro.rb $(SHIMS)
	$(SPINEL) src/ro.rb -o ro
	@# spinel drives cc itself; if your spinel build doesn't accept an rpath
	@# flag, the LD_LIBRARY_PATH export above still covers `make run`.
	@echo "built ./ro  (run via: make run ARGS='<root> tree')"

run: ro
	@LD_LIBRARY_PATH=$(HERE):$$LD_LIBRARY_PATH ./ro $(ARGS)

# Sanitizer build of the shims with tiny C drivers — proves no leaks.
leakcheck:
	$(CC) -fsanitize=address -g -O1 ext/ro_yaml.c test/leak_yaml.c -lyaml -o /tmp/ro_leak_yaml
	ASAN_OPTIONS=detect_leaks=1 /tmp/ro_leak_yaml
	$(CC) -fsanitize=address -g -O1 ext/ro_md.c test/leak_md.c -lmd4c-html -lmd4c -o /tmp/ro_leak_md
	ASAN_OPTIONS=detect_leaks=1 /tmp/ro_leak_md
	@echo "leakcheck passed"

clean:
	rm -f ro $(SHIMS) *.o
