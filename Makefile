all: x86-linux x86-64-linux wasm-wave jvm v3i

.PHONY: clean x86-linux x86-64-linux wasm-wave wasm-all jvm v3i \
	wasm-shadow wasm-shadow-mv wasm-bytecode wasm-ast wasm-gc
clean:
	rm -f TAGS bin/*
	cp scripts/* bin/

x86-linux: bin/cicero.x86-linux

x86-64-linux: bin/cicero.x86-64-linux

jvm: bin/cicero.jvm

wasm-wave: ; TIER2=shadow ./build.sh cicero wasm-wave

# One binary per tier-2 configuration (see TIER2 in build.sh). Each ships only
# the `fast:` exports its own JIT calls, and sets its selectors via -redef-field.
# Serialized: every build.sh run writes the same bin/CiceroTexts.v3,
# bin/Build-wasm-wave.v3 and bin/cicero.wasm, so these cannot run concurrently.
.NOTPARALLEL:
wasm-all: wasm-shadow wasm-shadow-mv wasm-bytecode wasm-ast
wasm-shadow:    ; TIER2=shadow    ./build.sh cicero wasm-wave
wasm-shadow-mv: ; TIER2=shadow-mv ./build.sh cicero wasm-wave
wasm-bytecode:  ; TIER2=bytecode  ./build.sh cicero wasm-wave
wasm-ast:       ; TIER2=ast       ./build.sh cicero wasm-wave
# wasm-gc targets the actual wasm-gc engine feature (JIT holds real eqref refs);
# needs the wasm-gc-wave v3c driver and a v3c with the Cicero wasm-gc intrinsics.
wasm-gc:        ; TIER2=wasm-gc   ./build.sh cicero wasm-gc-wave

v3i: bin/cicero.v3i

ENGINE=src/*.v3 src/object/*.v3 src/eval/*.v3 src/util/*.v3 src/ast/*.v3 src/bytecode/*.v3 src/bytecode/analyze/*.v3 src/profiling/*.v3
CORE=lib/*.co
CICERO=$(ENGINE) $(CORE)

TAGS: $(CICERO)
	vctags -e $(CICERO)

# JVM targets
bin/cicero.jvm: $(CICERO) src/native/*.v3 build.sh
	./build.sh cicero jvm

# WAVE targets
# NOTE: no bin/cicero.wasm file rule. build.sh copies bin/cicero-$TIER2.wasm over
# bin/cicero.wasm, so its timestamp reflects the last config built, not the
# default one; a file rule here would make `make wasm-wave` a no-op that silently
# leaves another config's binary in place for test/test_core.sh to run.

# x86-linux targets
bin/cicero.x86-linux: $(CICERO) src/native/*.v3 build.sh
	./build.sh cicero x86-linux

# x86-64-linux targets
bin/cicero.x86-64-linux: $(CICERO) src/native/*.v3 build.sh
	./build.sh cicero x86-64-linux

# interpreter targets
bin/cicero.v3i: $(CICERO) src/native/*.v3 build.sh
	./build.sh cicero v3i
