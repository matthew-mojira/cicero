#!/bin/bash

function exit_usage() {
    echo "Usage: build.sh <cicero> <x86-linux|x86-64-darwin|x86-64-linux|jvm|wasm-wave>"
    exit 1
}

if [ "$#" -lt 2 ]; then
    exit_usage
fi

V3C=${V3C:=$(which v3c)}
if [ ! -x "$V3C" ]; then
    echo "Virgil compiler (v3c) not found in \$PATH, and \$V3C not set"
    exit 1
fi

# Set default compiler optimization level to `-O2` if not set by the user
if [ "$V3C_OPTS" = "" ]; then
    V3C_OPTS="-O2"
fi

if [ "$VIRGIL_LIB" = "" ]; then
    if [ "$VIRGIL_LOC" = "" ]; then
        V3C_LOC=$(dirname $V3C)
	VIRGIL_LOC=$(cd $V3C_LOC/../ && pwd)
    fi
    VIRGIL_LIB=${VIRGIL_LOC}/lib/
fi

if [ ! -e "$VIRGIL_LIB/util/Vector.v3" ]; then
    echo "Virgil library code not found (searched $VIRGIL_LIB)."
    echo "Please set either: "
    echo "  VIRGIL_LOC, to the root of your Virgil installation"
    echo "  VIRGIL_LIB, to point directly to root of the library"
    exit 1
fi

ENGINE="src/*.v3 src/object/*.v3 src/util/*.v3 src/eval/*.v3 src/ast/*.v3 src/bytecode/*.v3 src/bytecode/analyze/*.v3 src/profiling/*.v3 src/tracing/*.v3 $VIRGIL_LIB/util/*.v3"

PROGRAM=$1
TARGET=$2

function make_build_file() {
	local target=$TARGET

	local build_time=$(date "+%Y-%m-%d %H:%M:%S")
	build_file="bin/Build-${TARGET}.v3"
	if [ "$release" == "release" ]; then
		local build_data="$target $build_time Release"
	else
		local build_data="$target $build_time by ${USER}@${HOST}"
	fi

        # TODO: handle case where build is not in a git repo
	# TODO: use -redef-field instead of generating a build file
        REVS="$(git rev-list --count HEAD)"
	echo "var unused__ = (Version.buildData = \"$build_data\", Version.minorVersion = $REVS);" > $build_file

	echo $build_file
}


# Tier-2 configuration. Each produces a distinct binary: TIER2 picks both the
# compiler selectors (via -redef-field) and the matching export set, so the two
# can never disagree. Only the runtime functions a configuration's JIT actually
# calls are exported, and they are exported as `fast:` - see src/wasm/exports/.
TIER2=${TIER2:=shadow}
case "$TIER2" in
    shadow)    TIER2_REDEF="CiceroOptions.useShadowStack=true,CiceroOptions.useMultiValueReturn=false" ;;
    shadow-mv) TIER2_REDEF="CiceroOptions.useShadowStack=true,CiceroOptions.useMultiValueReturn=true" ;;
    bytecode)  TIER2_REDEF="CiceroOptions.useShadowStack=false,CiceroOptions.compileFromTier1=true,CiceroOptions.useMultiValueReturn=false" ;;
    ast)       TIER2_REDEF="CiceroOptions.useShadowStack=false,CiceroOptions.compileFromTier1=false,CiceroOptions.useMultiValueReturn=false" ;;
    wasm-gc)   TIER2_REDEF="CiceroOptions.useWasmGc=true,CiceroOptions.useShadowStack=false,CiceroOptions.useRefcounting=false,CiceroOptions.useMultiValueReturn=false" ;;
    *) echo "Unknown TIER2 \"$TIER2\". Expected: shadow | shadow-mv | bytecode | ast | wasm-gc"; exit 1 ;;
esac
case "$TIER2" in
    shadow)    TIER2_EXPORTS="src/wasm/exports/shadow.v3" ;;
    shadow-mv) TIER2_EXPORTS="src/wasm/exports/shadow-mv.v3" ;;
    wasm-gc)   TIER2_EXPORTS="src/wasm/exports/wasm-gc.v3" ;;
    *)         TIER2_EXPORTS="src/wasm/exports/refcount.v3" ;;   # ast and bytecode share the refcounted family
esac
# The wasm-gc tier's compiler/runtime name the Oop (eqref) type, which only
# exists under the wasm-gc target; every other config links no-op stubs instead.
if [ "$TIER2" = "wasm-gc" ]; then
    GC_SRC="src/wasm/gc/*.v3"
else
    GC_SRC="src/wasm/gcstub/*.v3"
fi

# shadow-mv needs a v3c that can lower multi-result returns on the Wasm target.
# Probe once, so a wrong compiler fails here with an actionable message instead
# of several hundred "unexpected opcode TupleGetElem in WASM codegen" errors.
function require_multi_value_v3c() {
    local probe=$(mktemp -d)
    cat > "$probe/mv.v3" <<'PROBE'
def pair(x: int) -> (int, bool) { return (x + 1, x > 0); }
def main(a: Array<string>) -> int { var r = pair(41); return r.0 + (if(r.1, 0, 100)); }
PROBE
    local probe_v3c="$(dirname "$V3C")/dev/v3c-$TARGET"
    if ! (cd "$probe" && "$probe_v3c" -wasm.multi-value=true mv.v3 >/dev/null 2>&1); then
        rm -rf "$probe"
        echo "TIER2=shadow-mv requires a v3c whose Wasm backend supports multi-value returns."
        echo "  current: $V3C"
        echo "  fix:     V3C=/path/to/virgil-multi-return/bin/v3c \$0 $PROGRAM $TARGET"
        echo "           (branch 'multi_return'; stock v3c cannot lower TupleGetElem)"
        exit 1
    fi
    rm -rf "$probe"
}

# compute sources (src/wasm/*.v3 is non-recursive, so exports/ is opt-in only)
if [ "$PROGRAM" = "cicero" ]; then
    if [[ "$TARGET" == wasm-* ]]; then
        SOURCES="$ENGINE src/wasm/*.v3 $GC_SRC $TIER2_EXPORTS"
    else
        SOURCES="$ENGINE src/native/*.v3"
    fi
else
    exit_usage
fi

# make build file with target
BUILD_FILE=$(make_build_file)

# build cicero text
CICERO_TEXT="bin/CiceroTexts.v3"
echo "component CiceroTexts {" > "$CICERO_TEXT"

cicero_input="src/cicero-texts.txt"

cat $cicero_input | while read p; do
  cicero_filepath=./$(echo "$p" | awk '{print $1}')
  cicero_output=$(echo "$p" | awk '{print $2}')

  if [[ -f "$cicero_filepath" ]]; then
      cicero_content=$(tr -d '\n' < "$cicero_filepath")
      cicero_content=$(printf "%s" "$cicero_content" | sed 's/\\/\\\\/g')
      cicero_content=$(printf "%s" "$cicero_content" | sed 's/"/\\"/g')
      echo "	def $cicero_output: string = \"$cicero_content\";" >> "$CICERO_TEXT"
  else
      echo "Warning: File '$cicero_filepath' not found." >&2
  fi
done
echo "}" >> "$CICERO_TEXT"

PREGEN=${PREGEN:=1}

LANG_OPTS="-simple-bodies -fun-exprs"
V3C_OPTS="$V3C_OPTS -symbols -shadow-stack-size=32M -heap-size=1800M -stack-size=32M"
if [[ "$TARGET" == wasm-* ]]; then
    V3C_OPTS="$V3C_OPTS -redef-field=$TIER2_REDEF"
    # Only shadow-mv emits multi-result host-call signatures, and only that
    # config needs a v3c whose Wasm backend can lower them. Stock v3c fails with
    # "unexpected opcode TupleGetElem in WASM codegen"; see MULTI_VALUE_V3C below.
    if [ "$TIER2" = "shadow-mv" ]; then
        require_multi_value_v3c
        V3C_OPTS="$V3C_OPTS -wasm.multi-value=true"
    fi
fi

# build
exe=${PROGRAM}.${TARGET}
if [[ "$TARGET" = "x86-linux" || "$TARGET" = "x86_linux" ]]; then
    exec v3c-x86-linux $LANG_OPTS $V3C_OPTS -program-name=${exe} -output=bin/ $SOURCES $BUILD_FILE $CICERO_TEXT $TARGET_V3
elif [[ "$TARGET" = "x86-64-darwin" || "$TARGET" = "x86_64_darwin" ]]; then
    exec v3c-x86-64-darwin $LANG_OPTS $V3C_OPTS -program-name=${exe} -output=bin/ $SOURCES $BUILD_FILE $CICERO_TEXT $TARGET_V3
elif [[ "$TARGET" = "x86-64-linux" || "$TARGET" = "x86_64_linux" ]]; then
    v3c-x86-64-linux $LANG_OPTS $V3C_OPTS -program-name=${exe} -output=bin/ $SOURCES $BUILD_FILE $CICERO_TEXT $TARGET_X86_64
    STATUS=$?
    if [ $STATUS != 0 ]; then
	exit $STATUS
    fi
elif [ "$TARGET" = "jvm" ]; then
    v3c-jar $LANG_OPTS $V3C_OPTS -program-name=${exe} -output=bin/ $SOURCES $BUILD_FILE $CICERO_TEXT $TARGET_V3
elif [[ "$TARGET" == wasm-* ]]; then
    # Compile to a wasm target
    V3C_PATH="$(dirname "$V3C")"
    V3C_WASM_TARGET="$V3C_PATH/dev/v3c-$TARGET"
    if [ ! -x $V3C_WASM_TARGET ]; then
	echo Unknown Wasm target \"$TARGET\". Found these:
	ls -a ${V3C_PATH/bin\/v3c/bin\/dev\/v3c-wasm-*} | cat
	exit 1
    fi
    # One binary per tier-2 configuration; bin/cicero.wasm tracks the most
    # recently built one so the existing test/bench tooling keeps working.
    WASM_PROGRAM="${PROGRAM}-${TIER2}"
    $V3C_WASM_TARGET $LANG_OPTS $V3C_OPTS -program-name=${WASM_PROGRAM} -output=bin/ $SOURCES $BUILD_FILE $CICERO_TEXT $TARGET_V3
    STATUS=$?
    if [ $STATUS != 0 ]; then
	exit $STATUS
    fi
    PROGRAM=$WASM_PROGRAM

    # Optionally post-process with binaryen's wasm-opt. Set BINARYEN_OPT to the
    # -O level to pass (e.g. "3"); leave unset to skip.
    if [ "$BINARYEN_OPT" != "" ]; then
	WASM_OPT_BIN=${WASM_OPT_BIN:=$(which wasm-opt)}
	if [ ! -x "$WASM_OPT_BIN" ]; then
	    echo "wasm-opt not found in \$PATH, and \$WASM_OPT_BIN not set"
	    exit 1
	fi
	WASM_FILE="bin/${PROGRAM}.wasm"
	echo "Optimizing $WASM_FILE with wasm-opt: -O$BINARYEN_OPT"
	"$WASM_OPT_BIN" --skip-pass=duplicate-function-elimination --skip-pass=remove-unused-module-elements --preserve-type-order \
	    "$WASM_FILE" -all -O$BINARYEN_OPT -o "$WASM_FILE.opt" && mv "$WASM_FILE.opt" "$WASM_FILE"
    fi
    cp "bin/${PROGRAM}.wasm" bin/cicero.wasm
elif [ "$TARGET" = "v3i" ]; then
    # check that the sources typecheck
    $V3C $LANG_OPTS $V3C_OPTS $SOURCES $TARGET_V3 $CICERO_TEXT
    RET=$?
    if [ $RET != 0 ]; then
	exit $RET
    fi
    DIR=$(pwd)
    LIST=""
    for f in $SOURCES $TARGET_V3; do
	if [[ "$f" != /* ]]; then
	    f="$DIR/$f"
	fi
	LIST="$LIST $(ls $f)"
    done
    echo '#!/bin/bash' > bin/$PROGRAM.v3i
    echo "v3i $LANG_OPTS \$V3C_OPTS $LIST $CICERO_TEXT" '$@' >> bin/$PROGRAM.v3i
    chmod 755 bin/$PROGRAM.v3i
    # run v3c just to check for compile errors
    exec $V3C $LANG_OPTS $V3C_OPTS $LIST $CICERO_TEXT
else
    exit_usage
fi
