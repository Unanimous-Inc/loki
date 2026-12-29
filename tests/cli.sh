#!/bin/sh
# End-to-end cases for `loki build` and its commands, run against a throwaway
# copy of examples/workspace: three packages, two leaves and one that depends on
# both. Every case asserts a behaviour a person would notice, and prints the
# number it measured.
#
#   sh tests/cli.sh bin/loki
#
# TANDEM names the compiler; it defaults to `tandem` on PATH.

set -u

loki=${1:-bin/loki}
case "$loki" in
  /*) ;;
  *) loki=$(pwd)/$loki ;;
esac
if [ ! -x "$loki" ]; then
  echo "no loki at $loki" >&2
  exit 1
fi

here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
server_pid=""
rolling_pid=""
trap 'rm -rf "$work"; if [ -n "$server_pid" ]; then kill "$server_pid" 2>/dev/null; fi; if [ -n "$rolling_pid" ]; then kill "$rolling_pid" 2>/dev/null; fi' EXIT INT TERM
cp -r "$here/examples/workspace" "$work/ws"
cd "$work/ws/app" || exit 1

export TANDEM=${TANDEM:-tandem}
# Never install into the real home: every install case lands under $work.
LOKI_PREFIX="$work/prefix"
export LOKI_PREFIX
LOKI_HOME="$work/loki-home"
export LOKI_HOME

# This CI's tandem may be a release before bare package resolution (#588/#665).
# Probe the feature once so the bare-import cases skip with a sentence instead
# of failing on an older compiler.
bare_supported=0
mkdir -p "$work/bareprobe/vendor/probe/src"
printf 'name = "probe"\nentry = "src/lib.tdm"\ndeps = []\n' > "$work/bareprobe/vendor/probe/package.tdm"
printf 'export fn ok(): string { return "ok"; }\n' > "$work/bareprobe/vendor/probe/src/lib.tdm"
printf 'import { ok } from "probe";\nprintln(ok());\n' > "$work/bareprobe/main.tdm"
if (cd "$work/bareprobe" && "$TANDEM" check main.tdm >/dev/null 2>&1); then
  bare_supported=1
fi

# Start a static file server with every inherited descriptor above stderr
# closed, so a server left behind by a failed run cannot hold the caller's
# flock (or any other fd) open.
serve_dir() {
  dir=$1
  port=$2
  ( cd "$dir" && exec python3 -c 'import os, sys; os.closerange(3, 1024); os.execvp(sys.executable, [sys.executable, "-m", "http.server", sys.argv[1], "--bind", "127.0.0.1"])' "$port" >/dev/null 2>&1 ) &
}

# Every command checks the rolling release against its own build stamp. Serve a
# build.txt that names this binary's build; the update cases change it.
rolling_port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
mkdir -p "$work/rolling"
build_id=$("$loki" --version | sed -n 's/.*(build \([^)]*\)).*/\1/p')
printf '%s\n' "$build_id" > "$work/rolling/build.txt"
serve_dir "$work/rolling" "$rolling_port"
rolling_pid=$!
sleep 1
export LOKI_UPDATE_SITE="http://127.0.0.1:$rolling_port"

fails=0
count=0
ok() {
  count=$((count + 1))
  printf 'ok   %s\n' "$1"
}
bad() {
  count=$((count + 1))
  fails=$((fails + 1))
  printf 'FAIL %s\n' "$1"
  if [ -n "${2:-}" ]; then printf '     %s\n' "$2"; fi
}

skip() {
  count=$((count + 1))
  printf 'skip %s (%s)\n' "$1" "$2"
}

now_ms() { date +%s%3N; }

# A package directory with the split manifest: package.tdm (metadata plus the
# pointer) and loki.toon (entry, deps, targets).
mkpkg() {
  mkdir -p "$1/src"
  printf 'name = "%s"\nloki = "loki.toon"\n' "$2" > "$1/package.tdm"
  printf 'entry: %s\ndeps: []\n' "$3" > "$1/loki.toon"
}

# Replace the require block in loki.toon with the given name,version pairs.
set_require() {
  python3 - "$@" <<'PY'
import sys
path = "loki.toon"
lines = open(path).read().splitlines()
out = []
skip = False
for line in lines:
    if line.startswith("require"):
        skip = True
        continue
    if skip:
        if line.startswith("  "):
            continue
        skip = False
    out.append(line)
reqs = sys.argv[1:]
if reqs:
    out.append("require[%d]{name,version}:" % len(reqs))
    for r in reqs:
        out.append("  " + r)
open(path, "w").write("\n".join(out) + "\n")
PY
}


# rebuilt N from the summary line, or -1 when the line is missing
rebuilt_in() {
  sed -n 's/.*([0-9]* units: \([0-9]*\) rebuilt.*/\1/p'
}

ms_between() { echo $(( $2 - $1 )); }

# A server started by this suite must not inherit the caller's lock fd: hold a
# lock in a subshell, start a server the way the suite does, let the holder
# exit, and prove the lock is free while the server is still running.
if command -v flock >/dev/null 2>&1; then
  probe_port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
  lockfile="$work/server-lock"
  (
    exec 9>"$lockfile"
    flock 9
    serve_dir "$work/rolling" "$probe_port"
    echo $! > "$work/probe.pid"
  )
  sleep 1
  if flock -n "$lockfile" true 2>/dev/null; then
    ok "the test server does not inherit the caller's lock fd"
  else
    bad "the test server inherited the caller's lock fd" "$(ls -l /proc/$(cat "$work/probe.pid")/fd 2>&1)"
  fi
  kill "$(cat "$work/probe.pid")" 2>/dev/null
else
  skip "the test server does not inherit the caller's lock fd" "flock is not installed"
fi

# ---------------------------------------------------------------- clean build

start=$(now_ms)
out=$("$loki" build -j2 2>&1)
status=$?
elapsed=$(ms_between "$start" "$(now_ms)")
rebuilt=$(printf '%s' "$out" | rebuilt_in)
if [ "$status" -eq 0 ] && [ "$rebuilt" = "6" ]; then
  ok "clean build: 6 units in ${elapsed}ms"
else
  bad "clean build built $rebuilt units (status $status)" "$out"
fi

artefacts=$(find build -name '*.bin' -o -name '*.ok' | wc -l)
if [ "$artefacts" -eq 6 ]; then
  ok "clean build wrote 6 artefacts"
else
  bad "clean build wrote $artefacts artefacts"
fi

# -------------------------------------------------------------------- no work

start=$(now_ms)
out=$("$loki" build -j2 2>&1)
status=$?
elapsed=$(ms_between "$start" "$(now_ms)")
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q "nothing to do" && [ "$elapsed" -lt 1000 ]; then
  ok "second build did no work (${elapsed}ms)"
else
  bad "second build: status $status in ${elapsed}ms" "$out"
fi

# ------------------------------------------- a leaf only the benchmark imports

cp build/dev/app/bench/bench-report.bin "$work/bench.before"
cp build/dev/app/tests/tests-two.bin "$work/two.before"
printf '// touched\n' >> ../geometry/src/rounding.tdm
out=$("$loki" build -j2 2>&1)
rebuilt=$(printf '%s' "$out" | rebuilt_in)
if [ "$rebuilt" = "1" ] && printf '%s' "$out" | grep -q "Compiling app bench"; then
  ok "leaf change imported by one unit rebuilt exactly 1 unit"
else
  bad "leaf change rebuilt $rebuilt units" "$out"
fi

# ------------------------------------------------- a leaf half the workspace sees

cp build/dev/app/tests/tests-two.bin "$work/two.same"
printf '// touched again\n' >> ../geometry/src/lib.tdm
out=$("$loki" build -j2 2>&1)
rebuilt=$(printf '%s' "$out" | rebuilt_in)
if [ "$rebuilt" = "4" ]; then
  ok "leaf change rebuilt the leaf and its three dependents, 4 units"
else
  bad "leaf change rebuilt $rebuilt units, wanted 4" "$out"
fi
if cmp -s "$work/two.same" build/dev/app/tests/tests-two.bin; then
  ok "a unit that does not import the changed module kept its artefact"
else
  bad "an unrelated unit was rebuilt"
fi

# ------------------------------------------------ one job and four, same bytes

"$loki" clean >/dev/null 2>&1
"$loki" build -j1 >/dev/null 2>&1
find build -name '*.bin' -o -name '*.ok' | sort | xargs sha256sum > "$work/j1.txt"
"$loki" clean >/dev/null 2>&1
"$loki" build -j4 >/dev/null 2>&1
find build -name '*.bin' -o -name '*.ok' | sort | xargs sha256sum > "$work/j4.txt"
if diff -q "$work/j1.txt" "$work/j4.txt" >/dev/null; then
  ok "-j1 and -j4 wrote byte-identical artefacts ($(wc -l < "$work/j1.txt") files)"
else
  bad "-j1 and -j4 artefacts differ" "$(diff "$work/j1.txt" "$work/j4.txt" | head -4)"
fi

# ------------------------------------------------------- a broken unit stops it

cp src/main.tdm "$work/main.tdm"
printf 'const broken = ;\n' >> src/main.tdm
out=$("$loki" build -j2 2>&1)
status=$?
cp "$work/main.tdm" src/main.tdm
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "^error: app:app:src/main.tdm"; then
  lines=$(printf '%s\n' "$out" | grep -c 'error')
  ok "a broken file exits 1 with $lines line(s) naming the unit"
else
  bad "a broken file gave status $status" "$out"
fi
if printf '%s' "$out" | grep -q "Unexpected\|Expected\|error:"; then
  ok "the compiler's own diagnostic is printed verbatim"
else
  bad "no compiler diagnostic in the output"
fi

# ----------------------------------------------------------------- locked modes

"$loki" build --locked >/dev/null 2>&1
if [ $? -eq 0 ]; then ok "--locked builds when loki.lock is current"; else bad "--locked refused a current lock"; fi

cp loki.toon "$work/loki.toon"
sed -i 's|^deps\[2\]: ../geometry,../units|deps[3]: ../geometry,../units,../late|' loki.toon
mkdir -p ../late
mkpkg ../late late src/lib.tdm
printf 'export fn later(): string { return "later"; }\n' > ../late/src/lib.tdm
out=$("$loki" build --locked 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "out of date"; then
  ok "--locked refuses to resolve a dependency that is not locked"
else
  bad "--locked accepted a stale lock (status $status)" "$out"
fi
cp "$work/loki.toon" loki.toon
rm -rf ../late

mv loki.lock "$work/loki.lock"
out=$("$loki" build --locked 2>&1)
status=$?
mv "$work/loki.lock" loki.lock
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "loki.lock is missing"; then
  ok "--locked with no lock names the file and exits 1"
else
  bad "--locked with no lock gave status $status" "$out"
fi

# ------------------------------------------------------------------- the verbs

out=$("$loki" run 2>&1)
if printf '%s' "$out" | grep -q "width = 50.8 mm"; then
  ok "run built and ran the binary"
else
  bad "run printed nothing useful" "$out"
fi

out=$("$loki" test 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q "test result: ok. 2 passed"; then
  ok "test ran both test units and passed"
else
  bad "test gave status $status" "$out"
fi

cp tests/one.tdm "$work/one.tdm"
printf 'assert(inchesToMm(1) === 999);\n' >> tests/one.tdm
out=$("$loki" test 2>&1)
status=$?
cp "$work/one.tdm" tests/one.tdm
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "FAILED"; then
  ok "a failing assertion exits 1 and names the failing unit"
else
  bad "a failing assertion gave status $status" "$out"
fi

out=$("$loki" bench 2>&1)
if printf '%s' "$out" | grep -q "report:"; then
  ok "bench built and ran the benchmark"
else
  bad "bench printed nothing" "$out"
fi

"$loki" check --profile release >/dev/null 2>&1
if [ $? -eq 0 ] && [ -n "$(find build/release -name '*.ok' 2>/dev/null)" ]; then
  ok "check typechecks under a named profile"
else
  bad "check did not write release stamps"
fi

out=$("$loki" list 2>&1)
if printf '%s' "$out" | grep -q "geometry path ../geometry"; then
  ok "list reads the graph from the lock"
else
  bad "list printed nothing" "$out"
fi

"$loki" install >/dev/null 2>&1
if [ -f .loki/lib/geometry/package.tdm ] && grep -q 'entry = ".*geometry/src/lib.tdm"' .loki/lib/geometry/package.tdm \
   && [ ! -e vendor ] && [ ! -e "$LOKI_PREFIX/lib/geometry" ]; then
  ok "install links a path dependency through .loki/lib and leaves no vendor/ copy"
else
  bad "install did not resolve through the link farm" "$(ls -la .loki/lib vendor "$LOKI_PREFIX/lib" 2>&1)"
fi

out=$("$loki" list 2>&1)
if printf '%s' "$out" | grep -q "geometry path ../geometry  entry src/lib.tdm"; then
  ok "list shows the entry a bare import resolves to"
else
  bad "list did not show the entry" "$out"
fi

mv ../geometry/src/lib.tdm "$work/geometry-lib.tdm"
out=$("$loki" verify 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "is not a file in"; then
  ok "verify fails an installed package whose entry is gone"
else
  bad "verify gave status $status for a module without its entry" "$out"
fi
mv "$work/geometry-lib.tdm" ../geometry/src/lib.tdm
out=$("$loki" verify 2>&1)
if [ "$?" -eq 0 ]; then
  ok "verify passes again once the entry is back"
else
  bad "verify still refused after the entry returned" "$out"
fi

rm -rf .loki/lib/geometry
out=$("$loki" verify 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q '\.loki/lib/geometry is missing' \
   && [ ! -d .loki/lib/geometry ]; then
  ok "verify fails a locked dependency whose module shim is missing and leaves the farm alone"
else
  bad "verify gave status $status for a missing module shim" "$out; $(ls .loki/lib 2>&1)"
fi
"$loki" install >/dev/null 2>&1
out=$("$loki" verify 2>&1)
if [ "$?" -eq 0 ]; then
  ok "install restores a module shim that was missing"
else
  bad "verify still refused after install restored the shim" "$out"
fi

printf 'name = "geometry"\nentry = "%s/src/main.tdm"\n' "$PWD" > .loki/lib/geometry/package.tdm
out=$("$loki" verify 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'points at .*src/main.tdm, not .*geometry/src/lib.tdm'; then
  ok "verify fails a module shim that points somewhere else"
else
  bad "verify gave status $status for a shim pointing at another file" "$out"
fi
"$loki" install >/dev/null 2>&1
out=$("$loki" verify 2>&1)
if [ "$?" -eq 0 ] && grep -q 'geometry/src/lib.tdm' .loki/lib/geometry/package.tdm; then
  ok "install rewrites a module shim that pointed somewhere else"
else
  bad "install left the shim pointing elsewhere" "$out; $(cat .loki/lib/geometry/package.tdm 2>&1)"
fi

rm -rf .loki
out=$("$loki" list 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'geometry path ../geometry  entry src/lib.tdm' \
   && [ ! -d .loki ]; then
  ok "list reads the lock without writing the link farm"
else
  bad "list with no link farm gave status $status" "$out; $(ls .loki 2>&1)"
fi
"$loki" install >/dev/null 2>&1

printf 'name = "geometry"\nentry = "%s/src/main.tdm"\n' "$PWD" > .loki/lib/geometry/package.tdm
out=$("$loki" list 2>&1)
status=$?
if [ "$status" -eq 0 ] && grep -q 'src/main.tdm' .loki/lib/geometry/package.tdm; then
  ok "list leaves an existing module shim exactly as it is"
else
  bad "list rewrote a module shim (status $status)" "$out; $(cat .loki/lib/geometry/package.tdm 2>&1)"
fi
"$loki" install >/dev/null 2>&1

out=$("$loki" list --profile nope 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "no profile named 'nope'"; then
  ok "list refuses a profile loki.toon does not name"
else
  bad "list with an unknown profile gave status $status" "$out"
fi
out=$("$loki" list --target nope 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "no target named 'nope'"; then
  ok "list refuses a target loki.toon does not name"
else
  bad "list with an unknown target gave status $status" "$out"
fi

# A global install is experimental and happens only when it is asked for by name.
out=$(LOKI_PREFIX="$LOKI_PREFIX" "$loki" install --use-experimental-global-install 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ -f "$LOKI_PREFIX/lib/geometry/package.tdm" ] && [ -f "$LOKI_PREFIX/lib/app/package.tdm" ]; then
  ok "install --use-experimental-global-install writes the global prefix, root package included"
else
  bad "global install behind the flag gave status $status" "$out"
fi
out=$(LOKI_PREFIX="$LOKI_PREFIX" "$loki" verify --use-experimental-global-install 2>&1)
status=$?
if [ "$status" -eq 0 ]; then
  ok "verify --use-experimental-global-install checks the global prefix"
else
  bad "global verify gave status $status" "$out"
fi
mv ../geometry/src/lib.tdm "$work/geometry-lib.tdm"
out=$("$loki" verify 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "is not a file in"; then
  ok "verify without the flag stays on the project"
else
  bad "verify without the flag gave status $status" "$out"
fi
mv "$work/geometry-lib.tdm" ../geometry/src/lib.tdm
out=$(LOKI_PREFIX="$LOKI_PREFIX" "$loki" verify --use-experimental-global-install 2>&1)
status=$?
if [ "$status" -eq 0 ]; then
  ok "a broken project copy does not fail the global verify"
else
  bad "global verify followed the project copy (status $status)" "$out"
fi
"$loki" install >/dev/null 2>&1

out=$("$loki" verify 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q "not verified"; then
  ok "verify names path dependencies as unverified and exits 0"
else
  bad "verify gave status $status" "$out"
fi

mkdir -p ../bare
printf 'name = "bare"\nloki = "loki.toon"\n' > ../bare/package.tdm
printf 'deps: []\n' > ../bare/loki.toon
out=$(cd ../bare && "$loki" build 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "declares no entry"; then
  ok "a package with no entry is refused by name"
else
  bad "a package with no entry gave status $status" "$out"
fi
rm -f ../bare/loki.toon
out=$(cd ../bare && "$loki" build 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "no loki manifest"; then
  ok "a package with no loki.toon is refused by name"
else
  bad "a package with no loki.toon gave status $status" "$out"
fi
rm -rf ../bare

"$loki" add ../late >/dev/null 2>&1
if [ -d ../late ]; then :; fi
mkpkg ../late late src/lib.tdm
printf 'export fn later(): string { return "later"; }\n' > ../late/src/lib.tdm
if "$loki" add ../late >/dev/null 2>&1 && grep -q '../late' loki.toon && grep -q 'path "late"' loki.lock; then
  ok "add writes the manifest and the lock"
else
  bad "add did not record the dependency"
fi
if "$loki" remove late >/dev/null 2>&1 && ! grep -q '../late' loki.toon; then
  ok "remove takes it back out of both"
else
  bad "remove left the dependency behind"
fi
rm -rf ../late

out=$("$loki" script hello 2>&1)
if printf '%s' "$out" | grep -q "hello from app"; then
  ok "script runs a named command from the manifest"
else
  bad "script printed nothing" "$out"
fi

"$loki" clean >/dev/null 2>&1
if [ ! -d build ]; then
  ok "clean removes the build directory"
else
  bad "clean left build/ behind"
fi


# ------------------------------------------------------------------- scripts

mkdir -p "$work/scriptapp/src"
printf 'name = "scriptapp"\nloki = "loki.toon"\n' > "$work/scriptapp/package.tdm"
cat > "$work/scriptapp/loki.toon" <<'EOF'
entry: src/main.tdm
deps: []
scripts[5]:
  - name: greet
    run: "echo hello $1"
  - name: each
    run: "printf '[%s]\\n' \"$@\""
  - name: where
    run: "pwd"
  - name: fail
    run: "exit 7"
  - name: multi
    run: "echo first; echo $1"
EOF
printf 'println("scriptapp");\n' > "$work/scriptapp/src/main.tdm"

out=$(cd "$work/scriptapp" && "$loki" script 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -qF 'greet = echo hello $1' \
   && printf '%s' "$out" | grep -qF 'each = printf' \
   && printf '%s' "$out" | grep -qF 'where = pwd'; then
  ok "script with no name lists every script and its command"
else
  bad "script listing gave status $status" "$out"
fi

out=$(cd "$work/scriptapp" && "$loki" script nope 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "has no script named 'nope'"; then
  ok "script refuses an unknown name"
else
  bad "unknown script gave status $status" "$out"
fi

out=$(cd "$work/scriptapp" && "$loki" script greet world 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ "$out" = "hello world" ]; then
  ok "script passes positional arguments as \$1"
else
  bad "script positional argument gave status $status" "$out"
fi

out=$(cd "$work/scriptapp" && "$loki" script greet -- world 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ "$out" = "hello world" ]; then
  ok "script passes arguments after -- as \$1"
else
  bad "script -- argument gave status $status" "$out"
fi

out=$(cd "$work/scriptapp" && "$loki" script each one "two words" 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s\n' "$out" | grep -qxF '[one]' \
   && printf '%s\n' "$out" | grep -qxF '[two words]'; then
  ok "script passes positional arguments as \$@ with quoting intact"
else
  bad "script positional \$@ arguments gave status $status" "$out"
fi

out=$(cd "$work/scriptapp" && "$loki" script each -- one "two words" 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s\n' "$out" | grep -qxF '[one]' \
   && printf '%s\n' "$out" | grep -qxF '[two words]'; then
  ok "script passes arguments after -- as \$@ with quoting intact"
else
  bad "script -- \$@ arguments gave status $status" "$out"
fi

out=$(cd "$work/scriptapp" && "$loki" script each -- --flag 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ "$out" = "[--flag]" ]; then
  ok "script passes an option-looking argument after --"
else
  bad "script -- --flag gave status $status" "$out"
fi

out=$(cd "$work/scriptapp" && "$loki" script where 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ "$out" = "$work/scriptapp" ]; then
  ok "script runs in the package directory"
else
  bad "script working directory gave status $status" "$out"
fi

out=$(cd "$work/scriptapp" && "$loki" script fail -- x 2>&1)
status=$?
if [ "$status" -eq 7 ] && [ -z "$out" ]; then
  ok "script returns the command's exit status"
else
  bad "script exit status gave status $status" "$out"
fi

out=$(cd "$work/scriptapp" && "$loki" script multi -- x 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ "$out" = "$(printf 'first\nx')" ]; then
  ok "script keeps a multi-command run string intact when arguments are passed"
else
  bad "script multi-command run gave status $status" "$out"
fi

mkdir -p "$work/noscripts/src"
printf 'name = "noscripts"\nloki = "loki.toon"\n' > "$work/noscripts/package.tdm"
printf 'entry: src/main.tdm\ndeps: []\n' > "$work/noscripts/loki.toon"
printf 'println("noscripts");\n' > "$work/noscripts/src/main.tdm"
out=$(cd "$work/noscripts" && "$loki" script 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'defines no scripts'; then
  ok "script names a package with no scripts"
else
  bad "script with no scripts gave status $status" "$out"
fi

out=$(cd "$work/scriptapp" && "$loki" script each a -- b 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ "$out" = "$(printf '[a]\n[b]')" ]; then
  ok "script passes positional arguments before -- arguments"
else
  bad "script positional then -- arguments gave status $status" "$out"
fi

mkdir -p "$work/scriptbare/src"
printf 'name = "scriptbare"\nloki = "loki.toon"\n' > "$work/scriptbare/package.tdm"
printf 'entry: src/main.tdm\ndeps: []\nscripts[2]{name,run}:\n  hi,echo hi $1\n  here,pwd\n' > "$work/scriptbare/loki.toon"
printf 'println("scriptbare");\n' > "$work/scriptbare/src/main.tdm"
out=$(cd "$work/scriptbare" && "$loki" script 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -qF 'hi = echo hi $1' \
   && [ ! -e "$work/scriptbare/loki.lock" ]; then
  ok "script lists scripts without a lock and writes none"
else
  bad "script listing without a lock gave status $status" "$out; $(ls -la "$work/scriptbare" 2>&1)"
fi

out=$(cd "$work/scriptbare" && "$loki" script hi --offline 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^hi' \
   && [ ! -e "$work/scriptbare/loki.lock" ]; then
  ok "script --offline runs without a lock"
else
  bad "script --offline without a lock gave status $status" "$out"
fi

out=$(cd "$work/scriptbare" && "$loki" script hi world --offline 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ "$out" = "hi world" ] \
   && [ ! -e "$work/scriptbare/loki.lock" ]; then
  ok "script passes arguments without a lock"
else
  bad "script with arguments without a lock gave status $status" "$out"
fi

mkdir -p "$work/scriptreq/src"
printf 'name = "scriptreq"\nloki = "loki.toon"\n' > "$work/scriptreq/package.tdm"
printf 'entry: src/main.tdm\ndeps: []\nrequire[1]{name,version}:\n  ansi,0.1.0\nscripts[1]{name,run}:\n  hi,echo hi from scriptreq\n' > "$work/scriptreq/loki.toon"
printf 'println("scriptreq");\n' > "$work/scriptreq/src/main.tdm"
out=$(cd "$work/scriptreq" && "$loki" script hi 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'hi from scriptreq' \
   && [ ! -e "$work/scriptreq/loki.lock" ]; then
  ok "script runs a package with uninstalled requirements and writes no lock"
else
  bad "script with a requirement and no lock gave status $status" "$out; $(ls -la "$work/scriptreq" 2>&1)"
fi

mkdir -p "$work/scriptnone"
out=$(cd "$work/scriptnone" && "$loki" script hi 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'no package.tdm'; then
  ok "script outside a package names the missing package"
else
  bad "script outside a package gave status $status" "$out"
fi

printf 'lockfile = 1\n' > "$work/scriptbare/loki.lock"
out=$(cd "$work/scriptbare" && "$loki" script hi again 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ "$out" = "hi again" ] \
   && [ "$(cat "$work/scriptbare/loki.lock")" = "lockfile = 1" ]; then
  ok "script leaves an existing loki.lock untouched"
else
  bad "script with an existing lock gave status $status" "$out"
fi

# ------------------------------------------------------------------ bin/links

(
  cd ../tool || exit 1
  "$loki" build >/dev/null 2>&1 || exit 1
  "$loki" install >/dev/null 2>&1 || exit 1
) || bad "tool did not build and install"

if [ -L ../tool/.loki/bin/tool ] && [ -L ../tool/.loki/bin/tool-alt ] && [ ! -e "$LOKI_PREFIX/bin/tool" ]; then
  ok "install puts both the bin and the link inside the project's .loki/bin"
else
  bad "install left no project links" "$(ls -l ../tool/.loki/bin "$LOKI_PREFIX/bin" 2>&1)"
fi

said=$(cd ../tool && ./.loki/bin/tool-alt 2>&1)
if printf '%s' "$said" | grep -q "tool says hello"; then
  ok "the project link runs the installed binary"
else
  bad "the link did not run" "$said"
fi

out=$(cd ../tool && "$loki" verify 2>&1)
status=$?
if [ "$status" -eq 0 ]; then
  ok "verify accepts the project's installed links"
else
  bad "verify refused fresh links (status $status)" "$out"
fi

rm ../tool/.loki/bin/tool-alt
out=$(cd ../tool && "$loki" verify 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "bin/tool-alt is missing"; then
  ok "a missing link fails verify by name"
else
  bad "verify gave status $status for a missing link" "$out"
fi

out=$(cd ../tool && "$loki" install 2>&1)
if [ -L ../tool/.loki/bin/tool-alt ]; then
  ok "install restores the link it was missing"
else
  bad "install did not restore the link" "$out"
fi

prefix=$work/prefix
mkdir -p "$prefix"
out=$(cd ../tool && LOKI_PREFIX="$prefix" "$loki" install --use-experimental-global-install 2>&1)
if [ -L "$prefix/bin/tool" ] && [ -L "$prefix/bin/tool-alt" ]; then
  ok "the global prefix gets the links only behind --use-experimental-global-install"
else
  bad "global install behind the flag left no links" "$out"
fi

out=$(cd ../tool && LOKI_PREFIX="$prefix" "$loki" verify --use-experimental-global-install 2>&1)
if [ "$?" -eq 0 ]; then
  ok "global verify accepts the globally installed links"
else
  bad "global verify refused fresh links" "$out"
fi

LOKI_PREFIX="$prefix" "$loki" add ../tool >/dev/null 2>&1
LOKI_PREFIX="$prefix" "$loki" install --use-experimental-global-install >/dev/null 2>&1
LOKI_PREFIX="$prefix" "$loki" remove tool --use-experimental-global-install >/dev/null 2>&1
if [ ! -e "$prefix/bin/tool" ] && [ ! -L "$prefix/bin/tool" ] && [ ! -L "$prefix/bin/tool-alt" ] && [ ! -d "$prefix/apps/tool" ]; then
  ok "remove behind the flag leaves no dangling global link behind"
else
  bad "remove left global links behind" "$(ls -l "$prefix/bin" 2>&1)"
fi

"$loki" add ../tool >/dev/null 2>&1
"$loki" install >/dev/null 2>&1
"$loki" remove tool >/dev/null 2>&1
if [ ! -e .loki/bin/tool ] && [ ! -L .loki/bin/tool ] && [ ! -L .loki/bin/tool-alt ] && [ ! -d .loki/apps/tool ] && [ ! -d .loki/lib/tool ]; then
  ok "remove takes the project's installed links and module back out"
else
  bad "remove left project links behind" "$(ls -l .loki/bin vendor 2>&1)"
fi

# -------------------------------------------------------------------- clean

mkdir -p "$work/ws/cleanapp/src"
printf 'name = "cleanapp"\nloki = "loki.toon"\n' > "$work/ws/cleanapp/package.tdm"
printf 'entry: src/main.tdm\ndeps[1]: ../tool\n' > "$work/ws/cleanapp/loki.toon"
printf 'println("cleanapp");\n' > "$work/ws/cleanapp/src/main.tdm"
(cd "$work/ws/cleanapp" && "$loki" install >/dev/null 2>&1 && "$loki" build >/dev/null 2>&1)
if [ -L "$work/ws/cleanapp/.loki/bin/tool" ] && [ -L "$work/ws/cleanapp/.loki/bin/tool-alt" ] \
   && [ -f "$work/ws/cleanapp/.loki/apps/tool/src-main.bin" ] \
   && [ -f "$work/ws/cleanapp/.loki/lib/tool/package.tdm" ] \
   && [ -d "$work/ws/cleanapp/build/dev" ]; then
  ok "clean fixture has build, links, app binaries and module shims"
else
  bad "clean fixture did not install and build" "$(ls -la "$work/ws/cleanapp" "$work/ws/cleanapp/.loki" 2>&1)"
fi

out=$(cd "$work/ws/cleanapp" && "$loki" clean 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'Removed build and .loki' \
   && [ ! -d "$work/ws/cleanapp/build" ] && [ ! -d "$work/ws/cleanapp/.loki" ] \
   && [ -f "$work/ws/cleanapp/loki.lock" ] && [ -f "$work/ws/cleanapp/loki.toon" ]; then
  ok "clean removes build and .loki links, app binaries and module shims"
else
  bad "clean left build or .loki behind (status $status)" "$out; $(ls -la "$work/ws/cleanapp" 2>&1)"
fi

(cd "$work/ws/cleanapp" && "$loki" install >/dev/null 2>&1)
out=$(cd "$work/ws/cleanapp" && "$loki" clean 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'Removed .loki' \
   && [ ! -d "$work/ws/cleanapp/.loki" ] && [ ! -d "$work/ws/cleanapp/build" ]; then
  ok "clean removes .loki when build is already gone"
else
  bad "clean with only .loki gave status $status" "$out; $(ls -la "$work/ws/cleanapp" 2>&1)"
fi

out=$(cd "$work/ws/cleanapp" && "$loki" clean 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'loki: nothing to clean'; then
  ok "clean reports nothing when build and .loki are both absent"
else
  bad "clean with nothing gave status $status" "$out"
fi

(cd "$work/ws/cleanapp" && "$loki" install >/dev/null 2>&1 && "$loki" build >/dev/null 2>&1)
out=$(cd "$work/ws/cleanapp" && "$loki" clean --profile dev 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'Removed build/dev' \
   && [ ! -d "$work/ws/cleanapp/build/dev" ] && [ -d "$work/ws/cleanapp/.loki" ] \
   && [ -f "$work/ws/cleanapp/.loki/lib/tool/package.tdm" ]; then
  ok "clean --profile removes only that profile's build and leaves .loki alone"
else
  bad "clean --profile dev gave status $status" "$out; $(ls -la "$work/ws/cleanapp" "$work/ws/cleanapp/.loki" 2>&1)"
fi

out=$(cd "$work/ws/cleanapp" && "$loki" clean --profile release 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'loki: nothing to clean' \
   && [ -d "$work/ws/cleanapp/.loki" ]; then
  ok "clean --profile reports nothing when that profile is absent"
else
  bad "clean --profile release gave status $status" "$out"
fi

(cd "$work/ws/cleanapp" && "$loki" clean >/dev/null 2>&1)
out=$(cd "$work/ws/cleanapp" && "$loki" build 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ -d "$work/ws/cleanapp/build/dev" ] \
   && [ -f "$work/ws/cleanapp/.loki/lib/tool/package.tdm" ]; then
  ok "build after clean recreates the module shims it needs"
else
  bad "build after clean gave status $status" "$out; $(ls -la "$work/ws/cleanapp" "$work/ws/cleanapp/.loki" 2>&1)"
fi

out=$(cd "$work/ws/cleanapp" && "$loki" install 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ -L "$work/ws/cleanapp/.loki/bin/tool" ] \
   && [ -L "$work/ws/cleanapp/.loki/bin/tool-alt" ] \
   && (cd "$work/ws/cleanapp" && "$loki" verify >/dev/null 2>&1); then
  ok "install after clean restores the links and verify passes"
else
  bad "install after clean gave status $status" "$out; $(ls -la "$work/ws/cleanapp/.loki" 2>&1)"
fi

out=$(cd ../tool && "$loki" clean 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'Removed build and .loki' \
   && [ ! -d ../tool/build ] && [ ! -d ../tool/.loki ]; then
  ok "clean removes the root package's build and .loki links"
else
  bad "root package clean gave status $status" "$out; $(ls -la ../tool 2>&1)"
fi

(cd "$work/ws/app" && "$loki" install >/dev/null 2>&1 && "$loki" build >/dev/null 2>&1)
if [ -d "$work/ws/app/build/dev/app/app" ] && [ -d "$work/ws/app/build/dev/app/tests" ] \
   && [ -d "$work/ws/app/build/dev/app/bench" ] && [ -d "$work/ws/app/.loki" ]; then
  ok "target clean fixture has app, tests and bench build directories"
else
  bad "target clean fixture did not build" "$(find "$work/ws/app/build" -maxdepth 4 -type d 2>&1)"
fi

out=$(cd "$work/ws/app" && "$loki" clean --target tests 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'Removed build/dev/app/tests' \
   && [ ! -d "$work/ws/app/build/dev/app/tests" ] \
   && [ -d "$work/ws/app/build/dev/app/app" ] && [ -d "$work/ws/app/build/dev/app/bench" ] \
   && [ -d "$work/ws/app/.loki" ]; then
  ok "clean --target removes only that target's build directory"
else
  bad "clean --target tests gave status $status" "$out; $(find "$work/ws/app/build" -maxdepth 4 -type d 2>&1)"
fi

out=$(cd "$work/ws/app" && "$loki" clean --target nope 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "no target named 'nope'" \
   && [ -d "$work/ws/app/build/dev/app/app" ] && [ -d "$work/ws/app/.loki" ]; then
  ok "clean --target refuses an unknown target and removes nothing"
else
  bad "clean --target nope gave status $status" "$out"
fi

out=$(cd "$work/ws/app" && "$loki" clean --target tests --profile release 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'loki: nothing to clean' \
   && [ -d "$work/ws/app/build/dev/app/app" ] && [ -d "$work/ws/app/.loki" ]; then
  ok "clean --target with a missing profile reports nothing and removes nothing"
else
  bad "clean --target tests --profile release gave status $status" "$out"
fi

out=$(cd "$work/ws/app" && "$loki" build 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ -d "$work/ws/app/build/dev/app/tests" ] \
   && [ -d "$work/ws/app/build/dev/app/app" ] && [ -d "$work/ws/app/.loki" ]; then
  ok "build after clean --target rebuilds that target"
else
  bad "build after clean --target gave status $status" "$out"
fi

(cd "$work/ws/app" && "$loki" clean >/dev/null 2>&1)

gprefix="$work/globalprefix"
(cd ../tool && "$loki" build >/dev/null 2>&1)
(cd "$work/ws/cleanapp" && "$loki" install >/dev/null 2>&1 && "$loki" build >/dev/null 2>&1)
(cd "$work/ws/cleanapp" && LOKI_PREFIX="$gprefix" "$loki" install --global >/dev/null 2>&1)
mkdir -p "$gprefix/bin"
printf '#!/bin/sh\necho other\n' > "$gprefix/bin/other"
if [ -L "$gprefix/bin/tool" ] && [ -f "$gprefix/apps/tool/src-main.bin" ] \
   && [ -d "$gprefix/lib/tool" ] && [ -d "$work/ws/cleanapp/build/dev" ] \
   && [ -d "$work/ws/cleanapp/.loki" ]; then
  ok "global clean fixture has prefix links, app binaries and module shims"
else
  bad "global clean fixture did not install" "$(ls -la "$gprefix" "$gprefix/bin" "$gprefix/apps" "$gprefix/lib" 2>&1)"
fi

out=$(cd "$work/ws/cleanapp" && LOKI_PREFIX="$gprefix" "$loki" clean --global 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q "Removed global bin links, app binaries and module shims under $gprefix" \
   && [ ! -e "$gprefix/bin/tool" ] && [ ! -L "$gprefix/bin/tool" ] \
   && [ ! -L "$gprefix/bin/tool-alt" ] && [ ! -d "$gprefix/apps" ] \
   && [ ! -d "$gprefix/lib/tool" ] && [ -f "$gprefix/bin/other" ] \
   && [ -d "$work/ws/cleanapp/build/dev" ] && [ -d "$work/ws/cleanapp/.loki" ]; then
  ok "clean --global removes prefix links, app binaries and module shims and leaves the project alone"
else
  bad "clean --global gave status $status" "$out; $(ls -la "$gprefix" "$gprefix/bin" 2>&1)"
fi

out=$(cd "$work/ws/cleanapp" && LOKI_PREFIX="$gprefix" "$loki" clean --global 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'loki: nothing to clean' \
   && [ -f "$gprefix/bin/other" ]; then
  ok "clean --global reports nothing when the prefix has no link farm"
else
  bad "clean --global with nothing gave status $status" "$out"
fi

(cd "$work/ws/cleanapp" && LOKI_PREFIX="$gprefix" "$loki" install --global >/dev/null 2>&1)
out=$(cd "$work/ws/cleanapp" && LOKI_PREFIX="$gprefix" "$loki" verify --global 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ -L "$gprefix/bin/tool" ] && [ -d "$gprefix/apps/tool" ] \
   && [ -d "$gprefix/lib/tool" ]; then
  ok "install --global after clean --global restores the prefix and verify passes"
else
  bad "install --global after clean --global gave status $status" "$out; $(ls -la "$gprefix" "$gprefix/bin" 2>&1)"
fi

bareout="$work/bareout"
mkdir -p "$bareout/build/dev" "$bareout/.loki/lib/x"
out=$(cd "$bareout" && "$loki" clean 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'Removed build and .loki' \
   && [ ! -d "$bareout/build" ] && [ ! -d "$bareout/.loki" ]; then
  ok "clean outside a package removes the directory's build and .loki"
else
  bad "clean outside a package gave status $status" "$out; $(ls -la "$bareout" 2>&1)"
fi

mkdir -p "$bareout/build/dev" "$bareout/build/release" "$bareout/.loki/lib/x"
out=$(cd "$bareout" && "$loki" clean --profile dev 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'Removed build/dev' \
   && [ ! -d "$bareout/build/dev" ] && [ -d "$bareout/build/release" ] \
   && [ -d "$bareout/.loki" ]; then
  ok "clean --profile outside a package removes only that profile"
else
  bad "clean --profile outside a package gave status $status" "$out; $(ls -la "$bareout" 2>&1)"
fi

out=$(cd "$bareout" && "$loki" clean --target tests 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'no package.tdm' \
   && [ -d "$bareout/.loki" ]; then
  ok "clean --target outside a package names the missing package and removes nothing"
else
  bad "clean --target outside a package gave status $status" "$out"
fi

# ------------------------------------------------ commands that never compile

mkdir -p "$work/nocc/src"
printf 'name = "nocc"\nloki = "loki.toon"\n' > "$work/nocc/package.tdm"
printf 'entry: src/main.tdm\ndeps: []\nscripts[1]{name,run}:\n  hi,echo hi from nocc\n' > "$work/nocc/loki.toon"
printf 'println("nocc");\n' > "$work/nocc/src/main.tdm"

out=$(cd "$work/nocc" && TANDEM=/nonexistent/tandem "$loki" install 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ -f "$work/nocc/loki.lock" ]; then
  ok "install does not need a compiler"
else
  bad "install with no compiler gave status $status" "$out"
fi

out=$(cd "$work/nocc" && TANDEM=/nonexistent/tandem "$loki" list 2>&1)
status=$?
if [ "$status" -eq 0 ]; then
  ok "list does not need a compiler"
else
  bad "list with no compiler gave status $status" "$out"
fi

out=$(cd "$work/nocc" && TANDEM=/nonexistent/tandem "$loki" verify 2>&1)
status=$?
if [ "$status" -eq 0 ]; then
  ok "verify does not need a compiler"
else
  bad "verify with no compiler gave status $status" "$out"
fi

out=$(cd "$work/nocc" && TANDEM=/nonexistent/tandem "$loki" script hi 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'hi from nocc'; then
  ok "script does not need a compiler"
else
  bad "script with no compiler gave status $status" "$out"
fi

mkdir -p "$work/nocc/build/dev"
out=$(cd "$work/nocc" && TANDEM=/nonexistent/tandem "$loki" clean 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'Removed build' \
   && [ ! -d "$work/nocc/build" ]; then
  ok "clean does not need a compiler"
else
  bad "clean with no compiler gave status $status" "$out"
fi

nocc_prefix="$work/nocc-prefix"
mkdir -p "$nocc_prefix/bin" "$nocc_prefix/apps/nocc" "$nocc_prefix/lib/nocc"
printf 'bin\n' > "$nocc_prefix/apps/nocc/main.bin"
ln -s ../apps/nocc/main.bin "$nocc_prefix/bin/nocc"
printf 'name = "nocc"\nentry = "/elsewhere/src/lib.tdm"\n' > "$nocc_prefix/lib/nocc/package.tdm"
out=$(cd "$work" && TANDEM=/nonexistent/tandem LOKI_PREFIX="$nocc_prefix" "$loki" clean --global 2>&1)
status=$?
if [ "$status" -eq 0 ] \
   && printf '%s' "$out" | grep -q "Removed global bin links, app binaries and module shims under $nocc_prefix" \
   && [ ! -L "$nocc_prefix/bin/nocc" ] && [ ! -d "$nocc_prefix/apps" ] \
   && [ ! -d "$nocc_prefix/lib/nocc" ]; then
  ok "clean --global works outside a package and needs no compiler"
else
  bad "clean --global outside a package gave status $status" "$out; $(ls -la "$nocc_prefix" 2>&1)"
fi

# ------------------------------------------------------- the registry: add/install

mkrepo() {
  rm -rf "$work/repo"
  mkpkg "$work/repo/hello" hello src/lib.tdm
  printf 'export fn hi(): string { return "hi"; }\n' > "$work/repo/hello/src/lib.tdm"
  ( cd "$work/repo" && tar -czf hello-0.1.0.tar.gz -C hello package.tdm loki.toon src )
  mkpkg "$work/repo/hello2" hello src/lib.tdm
  printf 'export fn hi(): string { return "hi two"; }\n' > "$work/repo/hello2/src/lib.tdm"
  ( cd "$work/repo" && tar -czf hello-0.2.0.tar.gz -C hello2 package.tdm loki.toon src )
  mkpkg "$work/repo/hello3" hello src/lib.tdm
  printf 'export fn hi(): string { return "hi three"; }\n' > "$work/repo/hello3/src/lib.tdm"
  ( cd "$work/repo" && tar -czf hello-0.3.0.tar.gz -C hello3 package.tdm loki.toon src )
  mkpkg "$work/repo/gizmo1" gizmo src/lib.tdm
  printf 'export fn spin(): string { return "gizmo one"; }\n' > "$work/repo/gizmo1/src/lib.tdm"
  ( cd "$work/repo" && tar -czf gizmo-0.1.0.tar.gz -C gizmo1 package.tdm loki.toon src )
  mkpkg "$work/repo/gizmo2" gizmo src/lib.tdm
  printf 'export fn spin(): string { return "gizmo two"; }\n' > "$work/repo/gizmo2/src/lib.tdm"
  ( cd "$work/repo" && tar -czf gizmo-0.2.0.tar.gz -C gizmo2 package.tdm loki.toon src )
  mkpkg "$work/repo/gizmo3" gizmo src/lib.tdm
  printf 'export fn spin(): string { return "gizmo three"; }\n' > "$work/repo/gizmo3/src/lib.tdm"
  ( cd "$work/repo" && tar -czf gizmo-0.3.0.tar.gz -C gizmo3 package.tdm loki.toon src )
  mkpkg "$work/repo/base1" base src/lib.tdm
  printf 'export fn base(): string { return "base one"; }\n' > "$work/repo/base1/src/lib.tdm"
  ( cd "$work/repo" && tar -czf base-0.1.0.tar.gz -C base1 package.tdm loki.toon src )
  mkpkg "$work/repo/base2" base src/lib.tdm
  printf 'export fn base(): string { return "base two"; }\n' > "$work/repo/base2/src/lib.tdm"
  ( cd "$work/repo" && tar -czf base-0.2.0.tar.gz -C base2 package.tdm loki.toon src )
  mkpkg "$work/repo/liba" liba src/lib.tdm
  printf 'require[1]{name,version}:\n  base,0.1.0\n' >> "$work/repo/liba/loki.toon"
  printf 'export fn liba(): string { return "liba"; }\n' > "$work/repo/liba/src/lib.tdm"
  ( cd "$work/repo" && tar -czf liba-0.1.0.tar.gz -C liba package.tdm loki.toon src )
  mkpkg "$work/repo/toolpkg1" toolpkg src/lib.tdm
  printf 'bin[1]: bin/toolpkg\nlinks[1]: toolpkg-alt\n' >> "$work/repo/toolpkg1/loki.toon"
  mkdir -p "$work/repo/toolpkg1/bin"
  printf 'export fn toolpkg(): string { return "toolpkg one"; }\n' > "$work/repo/toolpkg1/src/lib.tdm"
  printf '#!/bin/sh\necho toolpkg one\n' > "$work/repo/toolpkg1/bin/toolpkg"
  chmod +x "$work/repo/toolpkg1/bin/toolpkg"
  ( cd "$work/repo" && tar -czf toolpkg-0.1.0.tar.gz -C toolpkg1 package.tdm loki.toon src bin )
  mkpkg "$work/repo/toolpkg2" toolpkg src/lib.tdm
  printf 'bin[1]: bin/toolpkg\nlinks[1]: toolpkg-new\n' >> "$work/repo/toolpkg2/loki.toon"
  mkdir -p "$work/repo/toolpkg2/bin"
  printf 'export fn toolpkg(): string { return "toolpkg two"; }\n' > "$work/repo/toolpkg2/src/lib.tdm"
  printf '#!/bin/sh\necho toolpkg two\n' > "$work/repo/toolpkg2/bin/toolpkg"
  chmod +x "$work/repo/toolpkg2/bin/toolpkg"
  ( cd "$work/repo" && tar -czf toolpkg-0.2.0.tar.gz -C toolpkg2 package.tdm loki.toon src bin )
  mkpkg "$work/repo/twobin1" twobin src/lib.tdm
  printf 'export fn twobin(): string { return "twobin"; }\n' > "$work/repo/twobin1/src/lib.tdm"
  printf 'bin[2]: bin/one,bin/two\n' >> "$work/repo/twobin1/loki.toon"
  mkdir -p "$work/repo/twobin1/bin"
  printf '#!/bin/sh\necho twobin one\n' > "$work/repo/twobin1/bin/one"
  printf '#!/bin/sh\necho twobin two\n' > "$work/repo/twobin1/bin/two"
  chmod +x "$work/repo/twobin1/bin/one" "$work/repo/twobin1/bin/two"
  ( cd "$work/repo" && tar -czf twobin-0.1.0.tar.gz -C twobin1 package.tdm loki.toon src bin )
  mkpkg "$work/repo/twobin2" twobin src/lib.tdm
  printf 'export fn twobin(): string { return "twobin"; }\n' > "$work/repo/twobin2/src/lib.tdm"
  printf 'bin[1]: bin/one\n' >> "$work/repo/twobin2/loki.toon"
  mkdir -p "$work/repo/twobin2/bin"
  printf '#!/bin/sh\necho twobin one two\n' > "$work/repo/twobin2/bin/one"
  chmod +x "$work/repo/twobin2/bin/one"
  ( cd "$work/repo" && tar -czf twobin-0.2.0.tar.gz -C twobin2 package.tdm loki.toon src bin )
  mkpkg "$work/repo/bad" bad src/lib.tdm
  printf 'export fn no(): string { return "no"; }\n' > "$work/repo/bad/src/lib.tdm"
  ( cd "$work/repo" && tar -czf bad-0.1.0.tar.gz -C bad package.tdm loki.toon src )
  mkdir -p "$work/repo/evil/src"
  printf 'name = "evil"\nloki = "loki.toon"\n' > "$work/repo/evil/package.tdm"
  printf 'entry: src/lib.tdm\ndeps: []\n' > "$work/repo/evil/loki.toon"
  printf 'export fn hi(): string { return "hi"; }\n' > "$work/repo/evil/src/lib.tdm"
  ln -s /etc/passwd "$work/repo/evil/src/leak"
  ( cd "$work/repo" && tar -czf evil-0.1.0.tar.gz -C evil package.tdm loki.toon src )
  h1=$(sha256sum "$work/repo/hello-0.1.0.tar.gz" | cut -d' ' -f1)
  h2=$(sha256sum "$work/repo/hello-0.2.0.tar.gz" | cut -d' ' -f1)
  h3=$(sha256sum "$work/repo/hello-0.3.0.tar.gz" | cut -d' ' -f1)
  hg1=$(sha256sum "$work/repo/gizmo-0.1.0.tar.gz" | cut -d' ' -f1)
  hg2=$(sha256sum "$work/repo/gizmo-0.2.0.tar.gz" | cut -d' ' -f1)
  hg3=$(sha256sum "$work/repo/gizmo-0.3.0.tar.gz" | cut -d' ' -f1)
  hb=$(sha256sum "$work/repo/bad-0.1.0.tar.gz" | cut -d' ' -f1)
  he=$(sha256sum "$work/repo/evil-0.1.0.tar.gz" | cut -d' ' -f1)
  hb1=$(sha256sum "$work/repo/base-0.1.0.tar.gz" | cut -d' ' -f1)
  hb2=$(sha256sum "$work/repo/base-0.2.0.tar.gz" | cut -d' ' -f1)
  hla=$(sha256sum "$work/repo/liba-0.1.0.tar.gz" | cut -d' ' -f1)
  htp1=$(sha256sum "$work/repo/toolpkg-0.1.0.tar.gz" | cut -d' ' -f1)
  htp2=$(sha256sum "$work/repo/toolpkg-0.2.0.tar.gz" | cut -d' ' -f1)
  htw1=$(sha256sum "$work/repo/twobin-0.1.0.tar.gz" | cut -d' ' -f1)
  htw2=$(sha256sum "$work/repo/twobin-0.2.0.tar.gz" | cut -d' ' -f1)
  {
    printf '# test catalog\n'
    printf 'hello 0.1.0 http://127.0.0.1:%s/hello-0.1.0.tar.gz %s\n' "$port" "$h1"
    printf 'hello 0.2.0 http://127.0.0.1:%s/hello-0.2.0.tar.gz %s\n' "$port" "$h2"
    printf 'gizmo 0.1.0 http://127.0.0.1:%s/gizmo-0.1.0.tar.gz %s\n' "$port" "$hg1"
    printf 'gizmo 0.2.0 http://127.0.0.1:%s/gizmo-0.2.0.tar.gz %s\n' "$port" "$hg2"
    printf 'base   0.1.0 http://127.0.0.1:%s/base-0.1.0.tar.gz %s\n' "$port" "$hb1"
    printf 'base   0.2.0 http://127.0.0.1:%s/base-0.2.0.tar.gz %s\n' "$port" "$hb2"
    printf 'liba   0.1.0 http://127.0.0.1:%s/liba-0.1.0.tar.gz %s\n' "$port" "$hla"
    printf 'toolpkg 0.1.0 http://127.0.0.1:%s/toolpkg-0.1.0.tar.gz %s\n' "$port" "$htp1"
    printf 'toolpkg 0.2.0 http://127.0.0.1:%s/toolpkg-0.2.0.tar.gz %s\n' "$port" "$htp2"
    printf 'twobin 0.1.0 http://127.0.0.1:%s/twobin-0.1.0.tar.gz %s\n' "$port" "$htw1"
    printf 'twobin 0.2.0 http://127.0.0.1:%s/twobin-0.2.0.tar.gz %s\n' "$port" "$htw2"
    printf 'bad   0.1.0 http://127.0.0.1:%s/bad-0.1.0.tar.gz %s\n' "$port" "0000000000000000000000000000000000000000000000000000000000000000"
    printf 'evil  0.1.0 http://127.0.0.1:%s/evil-0.1.0.tar.gz %s\n' "$port" "$he"
  } > "$work/repo/index.tdm"
}

# The sha256 the lock records for one package block.
locked_sha() {
  awk -v pkg="\"$1\"" '$1 == "package" && $2 == pkg { f = 1 } f && $1 == "sha256" { gsub(/"/, "", $3); print $3; exit }' loki.lock
}

store_of() {
  echo "$LOKI_HOME/store/$(locked_sha "$1")"
}

# The version = line of one package block in loki.lock.
locked_version() {
  awk -v pkg="\"$1\"" '$1 == "package" && $2 == pkg { f = 1 } f && $1 == "version" { gsub(/"/, "", $3); print $3; exit }' loki.lock
}

port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
mkrepo
serve_dir "$work/repo" "$port"
server_pid=$!
sleep 1
printf 'catalog: http://127.0.0.1:%s/index.tdm\n' "$port" >> loki.toon

out=$("$loki" add hello@0.9.0 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'hello has no version 0.9.0' \
   && ! grep -q 'name = "hello", version' package.tdm; then
  ok "a pinned dependency refuses a version the catalog does not publish"
else
  bad "pinned add of a missing version gave status $status" "$out"
fi

out=$("$loki" add hello@latest 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'rolling'; then
  ok "an add suffix other than an exact version or rolling is refused by name"
else
  bad "add hello@latest gave status $status" "$out"
fi

out=$("$loki" add hello 2>&1)
status=$?
if [ "$status" -eq 0 ] && grep -q 'hello,0.2.0' loki.toon \
   && grep -q 'package "hello"' loki.lock && grep -q 'version = "0.2.0"' loki.lock \
   && [ -f "$(store_of hello)/package.tdm" ] && [ ! -e vendor ]; then
  ok "add resolves hello from the catalog, fetches it into the shared store and locks it"
else
  bad "add hello failed (status $status)" "$out; $(cat loki.lock 2>/dev/null)"
fi

out=$("$loki" list 2>&1)
if printf '%s' "$out" | grep -q 'hello 0.2.0 http://127.0.0.1:'; then
  ok "list shows the locked registry package"
else
  bad "list did not show hello" "$out"
fi

out=$("$loki" verify 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'ok hello 0.2.0'; then
  ok "verify recomputes the fetched tree and passes"
else
  bad "verify of a fetched package gave status $status" "$out"
fi

rm -rf .loki/lib/hello
out=$("$loki" verify 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q '\.loki/lib/hello is missing'; then
  ok "verify fails a locked registry package whose module shim is missing"
else
  bad "verify gave status $status for a missing registry shim" "$out"
fi
"$loki" install >/dev/null 2>&1
out=$("$loki" verify 2>&1)
if [ "$?" -eq 0 ] && [ -f .loki/lib/hello/package.tdm ]; then
  ok "install restores the registry package's module shim"
else
  bad "verify still refused after installing the shim" "$out"
fi

hello_store=$(store_of hello)
printf '// tampered\n' >> "$hello_store/src/lib.tdm"
out=$("$loki" verify 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'does not match the lock'; then
  ok "verify refuses a store tree edited after fetch"
else
  bad "verify accepted a tampered store tree (status $status)" "$out"
fi
out=$("$loki" build 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'does not match the lock'; then
  ok "build refuses a tampered store entry instead of compiling it"
else
  bad "build used a tampered store entry (status $status)" "$out"
fi
out=$("$loki" list 2>&1)
status=$?
if [ "$status" -eq 0 ] && ! printf '%s' "$out" | grep -q 'hello .*entry'; then
  ok "list does not read a module entry from a tampered store tree"
else
  bad "list trusted a tampered store tree (status $status)" "$out"
fi
out=$("$loki" install 2>&1)
if [ $? -eq 0 ] && "$loki" verify >/dev/null 2>&1; then
  ok "install refetches a store entry that no longer matches the lock"
else
  bad "install did not repair the tampered store entry" "$out"
fi

out=$("$loki" add bad 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'checksum mismatch' \
   && [ ! -d "$LOKI_HOME/store/0000000000000000000000000000000000000000000000000000000000000000" ] \
   && ! ls "$LOKI_HOME/store"/.download-* >/dev/null 2>&1; then
  ok "a tarball whose sha256 does not match the catalog is refused before unpacking"
else
  bad "checksum mismatch gave status $status" "$out"
fi
if grep -q 'name = "bad"' package.tdm || grep -q 'bad,' loki.toon; then
  "$loki" remove bad >/dev/null 2>&1
fi

mkdir -p "$work/evilapp/src"
printf 'name = "evilapp"\nloki = "loki.toon"\n' > "$work/evilapp/package.tdm"
printf 'entry: src/main.tdm\ncatalog: "http://127.0.0.1:%s/index.tdm"\ndeps: []\n' "$port" > "$work/evilapp/loki.toon"
printf 'println("evilapp");\n' > "$work/evilapp/src/main.tdm"
out=$(cd "$work/evilapp" && "$loki" add evil 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'not a regular file or directory' \
   && [ ! -d "$work/evilapp/vendor/evil" ]; then
  ok "a tarball holding a symlink is refused before unpacking"
else
  bad "symlink tarball gave status $status" "$out"
fi

mkdir -p "$work/badlock/src"
printf 'name = "badlock"\nloki = "loki.toon"\n' > "$work/badlock/package.tdm"
printf 'entry: src/main.tdm\ncatalog: "http://127.0.0.1:%s/index.tdm"\ndeps: []\nrequire[1]{name,version}:\n  hello,0.1.0\n' "$port" > "$work/badlock/loki.toon"
printf 'println("badlock");\n' > "$work/badlock/src/main.tdm"
cat > "$work/badlock/loki.lock" <<EOF
lockfile = 1
catalog = "http://127.0.0.1:$port/index.tdm"

package "hello" {
  version = "0.1.0"
  url     = "http://127.0.0.1:$port/hello-0.1.0.tar.gz"
  sha256  = "abc"
  tree    = "def"
  require = []
}
EOF
out=$(cd "$work/badlock" && "$loki" install 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "has no sha256 digest"; then
  ok "install refuses a lock entry whose sha256 is not a digest"
else
  bad "malformed lock digest gave status $status" "$out"
fi

# --------------------------------------------------- the registry: pinned vs rolling

# Pin hello to 0.1.0 by hand while the catalog publishes 0.1.0 and 0.2.0, and
# ask gizmo to roll. The pin holds at 0.1.0 (a pinned dependency refuses the
# newer 0.2.0) while rolling takes 0.2.0 and the lock says so.
"$loki" remove hello >/dev/null 2>&1
printf 'require[2]{name,version}:\n  hello,0.1.0\n  gizmo,rolling\n' >> loki.toon
out=$("$loki" install 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ "$(locked_version hello)" = "0.1.0" ] \
   && [ "$(locked_version gizmo)" = "0.2.0" ] \
   && grep -q 'hi()' "$(store_of hello)/src/lib.tdm" && ! grep -q 'hi two' "$(store_of hello)/src/lib.tdm" \
   && grep -q 'gizmo two' "$(store_of gizmo)/src/lib.tdm"; then
  ok "a pinned dependency refuses the newer 0.2.0 while rolling takes it; the lock records which"
else
  bad "pinned/rolling install gave status $status (hello $(locked_version hello), gizmo $(locked_version gizmo))" "$out"
fi

printf 'hello 0.3.0 http://127.0.0.1:%s/hello-0.3.0.tar.gz %s\n' "$port" "$h3" >> "$work/repo/index.tdm"
printf 'gizmo 0.3.0 http://127.0.0.1:%s/gizmo-0.3.0.tar.gz %s\n' "$port" "$hg3" >> "$work/repo/index.tdm"
out=$("$loki" refresh 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ "$(locked_version hello)" = "0.1.0" ] \
   && [ "$(locked_version gizmo)" = "0.3.0" ] \
   && grep -q 'gizmo three' "$(store_of gizmo)/src/lib.tdm"; then
  ok "refresh leaves pinned hello at 0.1.0 and moves rolling gizmo to 0.3.0"
else
  bad "refresh gave status $status (hello $(locked_version hello), gizmo $(locked_version gizmo))" "$out"
fi
out=$("$loki" verify 2>&1)
if [ "$?" -eq 0 ] && printf '%s' "$out" | grep -q 'ok hello 0.1.0' \
   && printf '%s' "$out" | grep -q 'ok gizmo 0.3.0'; then
  ok "verify passes offline after the rolling update and names the versions the lock resolved to"
else
  bad "verify after update" "$out"
fi

sed -i 's|gizmo,rolling|gizmo,latest|' loki.toon
out=$("$loki" list 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'rolling'; then
  ok "loki.toon refuses a requirement version that is neither exact nor rolling"
else
  bad "manifest version latest gave status $status" "$out"
fi
sed -i 's|gizmo,latest|gizmo,rolling|' loki.toon

out=$("$loki" remove hello 2>&1)
status=$?
if [ "$status" -eq 0 ] && ! grep -q 'hello,0.1.0' loki.toon \
   && ! grep -q 'package "hello"' loki.lock && [ ! -d .loki/lib/hello ]; then
  ok "remove takes a registry package out of loki.toon, the lock and the link farm"
else
  bad "remove hello gave status $status" "$out; $(cat loki.lock 2>/dev/null)"
fi
"$loki" remove gizmo >/dev/null 2>&1

# ------------------------------------------ dependency lifecycle: transitive, locked, conflicts

out=$("$loki" add liba 2>&1)
status=$?
if [ "$status" -eq 0 ] && grep -q 'package "liba"' loki.lock && grep -q 'package "base"' loki.lock \
   && [ -f "$(store_of base)/package.tdm" ] && [ -f .loki/lib/base/package.tdm ]; then
  ok "add keeps a transitive requirement in the lock, the store and the link farm"
else
  bad "add liba did not keep base (status $status)" "$out; $(cat loki.lock 2>/dev/null)"
fi

out=$("$loki" list 2>&1)
if printf '%s' "$out" | grep -q '^base 0.1.0 ' && printf '%s' "$out" | grep -q '^liba 0.1.0 '; then
  ok "list shows the transitive package beside the direct one"
else
  bad "list dropped the transitive package" "$out"
fi

out=$("$loki" verify 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'ok base 0.1.0' && printf '%s' "$out" | grep -q 'ok liba 0.1.0'; then
  ok "verify checks the transitive package too"
else
  bad "verify of a transitive lock gave status $status" "$out"
fi

mv "$work/repo/index.tdm" "$work/repo/index.tdm.hidden"
rm -rf .loki/lib "$(store_of liba)" "$(store_of base)"
out=$("$loki" install --locked 2>&1)
status=$?
mv "$work/repo/index.tdm.hidden" "$work/repo/index.tdm"
if [ "$status" -eq 0 ] && [ -f "$(store_of liba)/package.tdm" ] && [ -f "$(store_of base)/package.tdm" ] \
   && [ -f .loki/lib/liba/package.tdm ] && [ -f .loki/lib/base/package.tdm ] \
   && "$loki" verify >/dev/null 2>&1; then
  ok "install --locked rebuilds the store and link farm from the lock without consulting the catalog"
else
  bad "install --locked with the catalog hidden gave status $status" "$out"
fi

cp loki.toon loki.toon.before
set_require liba,0.1.0 base,0.2.0
cp loki.toon loki.toon.conflict
out=$("$loki" install 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'the project requires 0.2.0' \
   && printf '%s' "$out" | grep -q 'liba requires 0.1.0' \
   && cmp -s loki.toon loki.toon.conflict && grep -q 'package "base"' loki.lock; then
  ok "a version conflict names both requirements and leaves the manifest and lock alone"
else
  bad "version conflict gave status $status" "$out"
fi
cp loki.toon.before loki.toon
rm -f loki.toon.before loki.toon.conflict

cp loki.toon loki.toon.before
out=$("$loki" add base@0.2.0 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'liba requires 0.1.0' \
   && cmp -s loki.toon loki.toon.before && grep -q 'version = "0.1.0"' loki.lock \
   && grep -q 'base one' "$(store_of base)/src/lib.tdm" && "$loki" verify >/dev/null 2>&1; then
  ok "an add that would conflict is refused before the manifest, lock or store changes"
else
  bad "conflicting add gave status $status" "$out"
fi
rm -f loki.toon.before

out=$("$loki" remove liba 2>&1)
status=$?
if [ "$status" -eq 0 ] && ! grep -q 'package "liba"' loki.lock && ! grep -q 'package "base"' loki.lock \
   && [ ! -d .loki/lib/liba ] && [ ! -d .loki/lib/base ]; then
  ok "remove drops the orphaned transitive package from the lock and the link farm"
else
  bad "remove liba left base behind (status $status)" "$out; $(cat loki.lock 2>/dev/null)"
fi

out=$("$loki" add toolpkg@0.1.0 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ -L .loki/bin/toolpkg ] && [ -L .loki/bin/toolpkg-alt ] && [ ! -e .loki/bin/toolpkg-new ]; then
  ok "add installs a registry package's bin and links"
else
  bad "add toolpkg@0.1.0 gave status $status" "$out; $(ls -l .loki/bin 2>&1)"
fi

set_require toolpkg,rolling
out=$("$loki" refresh 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ -L .loki/bin/toolpkg ] && [ -L .loki/bin/toolpkg-new ] && [ ! -L .loki/bin/toolpkg-alt ] \
   && grep -q 'toolpkg two' "$(store_of toolpkg)/src/lib.tdm"; then
  ok "refresh moves a rolling package and replaces its stale links"
else
  bad "refresh of toolpkg gave status $status" "$out; $(ls -l .loki/bin 2>&1)"
fi

out=$("$loki" remove toolpkg 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ ! -e .loki/bin/toolpkg ] && [ ! -L .loki/bin/toolpkg ] && [ ! -L .loki/bin/toolpkg-new ] \
   && [ ! -d .loki/apps/toolpkg ] && [ ! -d .loki/lib/toolpkg ]; then
  ok "remove drops the package's links, apps directory and module shim"
else
  bad "remove toolpkg gave status $status" "$out; $(ls -l .loki/bin 2>&1)"
fi

cp loki.toon loki.toon.before
sed -i 's|^catalog: .*|catalog: "http://127.0.0.1:1/other.tdm"|' loki.toon
out=$("$loki" install --locked 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'the catalog is'; then
  ok "--locked refuses a lock resolved against a different catalog"
else
  bad "catalog mismatch gave status $status" "$out"
fi
cp loki.toon.before loki.toon
rm -f loki.toon.before

cp loki.toon loki.toon.before
set_require hello,0.2.0
out=$("$loki" verify 2>&1)
status=$?
cp loki.toon.before loki.toon
rm -f loki.toon.before
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'loki.lock is out of date' \
   && printf '%s' "$out" | grep -q 'hello 0.2.0' && ! grep -q 'package "hello"' loki.lock; then
  ok "verify reports a stale lock instead of resolving or writing it"
else
  bad "verify with a stale lock gave status $status" "$out"
fi

cp loki.toon loki.toon.before
set_require hello,0.2.0
out=$("$loki" list 2>&1)
status=$?
cp loki.toon.before loki.toon
rm -f loki.toon.before
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'loki.lock is out of date' \
   && ! grep -q 'package "hello"' loki.lock; then
  ok "list refuses a stale lock instead of resolving or writing it"
else
  bad "list with a stale lock gave status $status" "$out"
fi

cp loki.toon loki.toon.before
sed -i '/^catalog: /d' loki.toon
"$loki" install >/dev/null 2>&1
out=$("$loki" install --locked 2>&1)
status=$?
if [ "$status" -eq 0 ] && grep -q 'catalog = "https://raw.githubusercontent.com/Unanimous-Inc/packages/main/index.tdm"' loki.lock; then
  ok "a lock resolved against a removed catalog is rewritten to the default"
else
  bad "removing catalog left the lock stale (status $status)" "$out; $(grep '^catalog' loki.lock 2>/dev/null)"
fi
cp loki.toon.before loki.toon
"$loki" install >/dev/null 2>&1
rm -f loki.toon.before

mkdir -p "$work/nolock/src"
printf 'name = "nolock"\nloki = "loki.toon"\n' > "$work/nolock/package.tdm"
printf 'entry: src/main.tdm\ndeps: []\n' > "$work/nolock/loki.toon"
printf 'println("nolock");\n' > "$work/nolock/src/main.tdm"
out=$(cd "$work/nolock" && "$loki" install --locked 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'loki.lock is missing'; then
  ok "install --locked with no lock names the missing file"
else
  bad "install --locked with no lock gave status $status" "$out"
fi
out=$(cd "$work/nolock" && "$loki" list 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'loki.lock is missing; run `loki install`' \
   && [ ! -f "$work/nolock/loki.lock" ]; then
  ok "list with no lock names the missing file and writes none"
else
  bad "list with no lock gave status $status" "$out"
fi

mkdir -p "$work/lockver/src"
printf 'name = "lockver"\nloki = "loki.toon"\n' > "$work/lockver/package.tdm"
printf 'entry: src/main.tdm\ndeps: []\n' > "$work/lockver/loki.toon"
printf 'println("lockver");\n' > "$work/lockver/src/main.tdm"
cat > "$work/lockver/loki.lock" <<EOF
lockfile = 2
catalog = ""
EOF
out=$(cd "$work/lockver" && "$loki" list 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'lockfile version 2 is not supported'; then
  ok "a lockfile version this loki does not read is refused by number"
else
  bad "lockfile version 2 gave status $status" "$out"
fi
cat > "$work/lockver/loki.lock" <<EOF
lockfile = 1
catalog = ""
package "dup" {
  version = "0.1.0"
  url = "https://x/dup.tgz"
  sha256 = "aa"
  tree = "bb"
  require = []
}
package "dup" {
  version = "0.2.0"
  url = "https://x/dup.tgz"
  sha256 = "aa"
  tree = "bb"
  require = []
}
EOF
out=$(cd "$work/lockver" && "$loki" list 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "two package blocks are named 'dup'"; then
  ok "two package blocks with the same name are refused"
else
  bad "duplicate package blocks gave status $status" "$out"
fi

# ------------------------------------------------ install reconciles changed packages

(cd ../tool && "$loki" build >/dev/null 2>&1)
mkdir -p "$work/reconcile/src"
printf 'name = "reconcile"\nloki = "loki.toon"\n' > "$work/reconcile/package.tdm"
printf 'entry: src/main.tdm\ndeps: []\ncatalog: "http://127.0.0.1:%s/index.tdm"\nrequire[1]{name,version}:\n  twobin,0.1.0\n' "$port" > "$work/reconcile/loki.toon"
printf 'println("reconcile");\n' > "$work/reconcile/src/main.tdm"
(cd "$work/reconcile" && "$loki" install >/dev/null 2>&1)
if [ -L "$work/reconcile/.loki/bin/twobin" ] && [ -L "$work/reconcile/.loki/bin/twobin-two" ] \
   && [ -f "$work/reconcile/.loki/apps/twobin/one" ] && [ -f "$work/reconcile/.loki/apps/twobin/two" ]; then
  ok "install puts both binaries of a two-bin package in place"
else
  bad "two-bin install left the wrong links or apps" "$(ls -l "$work/reconcile/.loki/bin" "$work/reconcile/.loki/apps/twobin" 2>&1)"
fi

sed -i 's/twobin,0.1.0/twobin,0.2.0/' "$work/reconcile/loki.toon"
out=$(cd "$work/reconcile" && "$loki" install 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ -L "$work/reconcile/.loki/bin/twobin" ] \
   && [ ! -e "$work/reconcile/.loki/bin/twobin-two" ] && [ ! -L "$work/reconcile/.loki/bin/twobin-two" ] \
   && [ -f "$work/reconcile/.loki/apps/twobin/one" ] && [ ! -e "$work/reconcile/.loki/apps/twobin/two" ] \
   && (cd "$work/reconcile" && "$loki" verify >/dev/null 2>&1); then
  ok "install drops a changed package's stale bin link and app binary"
else
  bad "install after twobin version change gave status $status" "$out; $(ls -l "$work/reconcile/.loki/bin" "$work/reconcile/.loki/apps/twobin" 2>&1)"
fi

mkdir -p "$work/reconcilelink/src"
printf 'name = "reconcilelink"\nloki = "loki.toon"\n' > "$work/reconcilelink/package.tdm"
printf 'entry: src/main.tdm\ndeps: []\ncatalog: "http://127.0.0.1:%s/index.tdm"\nrequire[1]{name,version}:\n  toolpkg,0.1.0\n' "$port" > "$work/reconcilelink/loki.toon"
printf 'println("reconcilelink");\n' > "$work/reconcilelink/src/main.tdm"
(cd "$work/reconcilelink" && "$loki" install >/dev/null 2>&1)
sed -i 's/toolpkg,0.1.0/toolpkg,0.2.0/' "$work/reconcilelink/loki.toon"
out=$(cd "$work/reconcilelink" && "$loki" install 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ -L "$work/reconcilelink/.loki/bin/toolpkg" ] \
   && [ -L "$work/reconcilelink/.loki/bin/toolpkg-new" ] \
   && [ ! -e "$work/reconcilelink/.loki/bin/toolpkg-alt" ] && [ ! -L "$work/reconcilelink/.loki/bin/toolpkg-alt" ] \
   && grep -q 'toolpkg two' "$work/reconcilelink/.loki/apps/toolpkg/toolpkg"; then
  ok "install replaces a changed package's links list"
else
  bad "install after toolpkg version change gave status $status" "$out; $(ls -l "$work/reconcilelink/.loki/bin" 2>&1)"
fi

mkdir -p "$work/ws/reconcilepath/src"
printf 'name = "reconcilepath"\nloki = "loki.toon"\n' > "$work/ws/reconcilepath/package.tdm"
printf 'entry: src/main.tdm\ndeps[1]: ../tool\n' > "$work/ws/reconcilepath/loki.toon"
printf 'println("reconcilepath");\n' > "$work/ws/reconcilepath/src/main.tdm"
(cd "$work/ws/reconcilepath" && "$loki" install >/dev/null 2>&1)
if [ -L "$work/ws/reconcilepath/.loki/bin/tool" ] && [ -L "$work/ws/reconcilepath/.loki/bin/tool-alt" ]; then
  ok "install links a path dependency's bins"
else
  bad "path dependency install left no links" "$(ls -l "$work/ws/reconcilepath/.loki/bin" 2>&1)"
fi

cp ../tool/loki.toon "$work/tool.toon.before"
sed -i 's/links\[1\]: tool-alt/links[1]: tool-new/' ../tool/loki.toon
out=$(cd "$work/ws/reconcilepath" && "$loki" install 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ -L "$work/ws/reconcilepath/.loki/bin/tool-new" ] \
   && [ ! -e "$work/ws/reconcilepath/.loki/bin/tool-alt" ] && [ ! -L "$work/ws/reconcilepath/.loki/bin/tool-alt" ]; then
  ok "install replaces a path dependency's changed links"
else
  bad "path dependency link change gave status $status" "$out; $(ls -l "$work/ws/reconcilepath/.loki/bin" 2>&1)"
fi
cp "$work/tool.toon.before" ../tool/loki.toon
rm -f "$work/tool.toon.before"

cp ../tool/loki.toon "$work/tool.toon.before"
sed -i 's/links\[1\]: tool-alt/links[1]: tool-root-new/' ../tool/loki.toon
out=$(cd ../tool && "$loki" install 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ -L ../tool/.loki/bin/tool-root-new ] \
   && [ ! -e ../tool/.loki/bin/tool-alt ] && [ ! -L ../tool/.loki/bin/tool-alt ]; then
  ok "install replaces the root package's changed links"
else
  bad "root package link change gave status $status" "$out; $(ls -l ../tool/.loki/bin 2>&1)"
fi
cp "$work/tool.toon.before" ../tool/loki.toon
(cd ../tool && "$loki" install >/dev/null 2>&1)
rm -f "$work/tool.toon.before"

cp ../tool/loki.toon "$work/tool.toon.before"
sed -i 's/links\[1\]: tool-alt/links[1]: tool-locked-new/' ../tool/loki.toon
out=$(cd ../tool && "$loki" install --locked 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ -L ../tool/.loki/bin/tool-locked-new ] \
   && [ ! -e ../tool/.loki/bin/tool-alt ] && [ ! -L ../tool/.loki/bin/tool-alt ]; then
  ok "install --locked replaces the root package's changed links"
else
  bad "install --locked link change gave status $status" "$out; $(ls -l ../tool/.loki/bin 2>&1)"
fi
cp "$work/tool.toon.before" ../tool/loki.toon
(cd ../tool && "$loki" install >/dev/null 2>&1)

sed -i 's/links\[1\]: tool-alt/links[1]: tool-offline-new/' ../tool/loki.toon
out=$(cd ../tool && "$loki" install --offline 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ -L ../tool/.loki/bin/tool-offline-new ] \
   && [ ! -e ../tool/.loki/bin/tool-alt ] && [ ! -L ../tool/.loki/bin/tool-alt ]; then
  ok "install --offline replaces the root package's changed links"
else
  bad "install --offline link change gave status $status" "$out; $(ls -l ../tool/.loki/bin 2>&1)"
fi
cp "$work/tool.toon.before" ../tool/loki.toon
(cd ../tool && "$loki" install >/dev/null 2>&1)
rm -f "$work/tool.toon.before"

# ------------------------------------------------- hardening the store fetch

evil="$work/evil"
mkdir -p "$evil/src"
printf 'name = "evil"\nloki = "loki.toon"\n' > "$evil/package.tdm"
printf 'export fn x(): f64 { return 1; }\n' > "$evil/src/lib.tdm"
write_evil_toon() {
  printf 'entry: src/lib.tdm\ndeps: []\ncatalog: "http://127.0.0.1:%s/index.tdm"\n' "$port" > "$evil/loki.toon"
}

# Each hostile tarball is built by python's tarfile so its exact member types
# and paths are under the test's control, hashed into the served catalog, and
# then handed to `loki add` in a fresh project.
python3 - "$work/repo" "$port" <<'PY'
import io, os, sys, tarfile, hashlib, random
repo, port = sys.argv[1], sys.argv[2]
good_tdm = b'name = "%s"\nloki = "loki.toon"\n'
good_toon = b'entry: src/lib.tdm\ndeps: []\n'
def add_index(name, path):
    h = hashlib.sha256(open(path, "rb").read()).hexdigest()
    with open(os.path.join(repo, "index.tdm"), "a") as f:
        f.write(f"{name} 0.1.0 http://127.0.0.1:{port}/{os.path.basename(path)} {h}\n")
    print(name, h)
def make(name, members):
    path = os.path.join(repo, name + "-0.1.0.tar.gz")
    with tarfile.open(path, "w:gz") as tf:
        for arcname, data in members:
            ti = tarfile.TarInfo(arcname)
            ti.size = len(data)
            tf.addfile(ti, io.BytesIO(data))
    add_index(name, path)
make("escape", [("package.tdm", good_tdm % b"escape"), ("loki.toon", good_toon), ("../escape.txt", b"escaped\n")])
make("abspath", [("package.tdm", good_tdm % b"abspath"), ("loki.toon", good_toon), ("/tmp/loki-abs-escape.txt", b"absolute\n")])
make("nomanifest", [("src/a.tdm", b"// nothing\n")])
make("notoon", [("package.tdm", good_tdm % b"notoon"), ("src/lib.tdm", b"// x\n")])
random.seed(7)
make("big", [("package.tdm", good_tdm % b"big"), ("loki.toon", good_toon), ("src/lib.tdm", b"// x\n"), ("src/big.bin", bytes(random.getrandbits(8) for _ in range(200000)))])

path = os.path.join(repo, "symlink-0.1.0.tar.gz")
with tarfile.open(path, "w:gz") as tf:
    for arcname, data in [("package.tdm", good_tdm % b"symlink"), ("loki.toon", good_toon)]:
        ti = tarfile.TarInfo(arcname)
        ti.size = len(data)
        tf.addfile(ti, io.BytesIO(data))
    ti = tarfile.TarInfo("src/link")
    ti.type = tarfile.SYMTYPE
    ti.linkname = "/etc/passwd"
    tf.addfile(ti)
add_index("symlink", path)
PY
index_sha() { awk -v n="$1" '$1 == n { print $4; exit }' "$work/repo/index.tdm"; }
h_escape=$(index_sha escape)
h_abspath=$(index_sha abspath)
h_symlink=$(index_sha symlink)
h_nomanifest=$(index_sha nomanifest)

write_evil_toon
out=$(cd "$evil" && "$loki" add escape 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'outside the package directory' \
   && [ ! -e "$work/escape.txt" ] && [ ! -d "$LOKI_HOME/store/$h_escape" ]; then
  ok "a tarball naming ../escape.txt is refused before anything is unpacked"
else
  bad "path escape gave status $status" "$out"
fi

write_evil_toon
out=$(cd "$evil" && "$loki" add abspath 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'outside the package directory' \
   && [ ! -e /tmp/loki-abs-escape.txt ] && [ ! -d "$LOKI_HOME/store/$h_abspath" ]; then
  ok "a tarball naming an absolute path is refused before anything is unpacked"
else
  bad "absolute path gave status $status" "$out"
fi

write_evil_toon
out=$(cd "$evil" && "$loki" add symlink 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'contains a symlink' \
   && [ ! -d "$LOKI_HOME/store/$h_symlink" ]; then
  ok "a tarball containing a symlink is refused"
else
  bad "symlink tarball gave status $status" "$out"
fi

write_evil_toon
out=$(cd "$evil" && "$loki" add nomanifest 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'neither package.tdm nor loki.toon' \
   && [ ! -d "$LOKI_HOME/store/$h_nomanifest" ]; then
  ok "a tarball with neither package.tdm nor loki.toon is refused"
else
  bad "manifest-less tarball gave status $status" "$out"
fi

write_evil_toon
out=$(cd "$evil" && "$loki" add notoon 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'no loki manifest'; then
  ok "a tarball whose package.tdm has no loki.toon beside it is refused by name"
else
  bad "package without loki.toon gave status $status" "$out"
fi

write_evil_toon
out=$(cd "$evil" && LOKI_MAX_DOWNLOAD=1000 "$loki" add big 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'over the 1000-byte cap'; then
  ok "a download over the size cap is refused before it is written"
else
  bad "size cap gave status $status" "$out"
fi

# ------------------------------------------------- two projects, one store entry

mkdir -p "$work/second/src"
printf 'name = "second"\nloki = "loki.toon"\n' > "$work/second/package.tdm"
printf 'entry: src/lib.tdm\ndeps: []\ncatalog: "http://127.0.0.1:%s/index.tdm"\nrequire[1]{name,version}:\n  hello,0.2.0\n' "$port" > "$work/second/loki.toon"
printf 'export fn x(): f64 { return 1; }\n' > "$work/second/src/lib.tdm"
out=$(cd "$work/second" && "$loki" install 2>&1)
status=$?
sha_second=$(awk '$1 == "package" && $2 == "\"hello\"" { f = 1 } f && $1 == "sha256" { gsub(/"/, "", $3); print $3; exit }' "$work/second/loki.lock")
if [ "$status" -eq 0 ] && [ -n "$sha_second" ] && [ -d "$LOKI_HOME/store/$sha_second" ] \
   && [ ! -e "$work/second/vendor" ]; then
  ok "a second project resolves hello from the one shared store entry and keeps no vendor/ tree"
else
  bad "second project gave status $status (sha '$sha_second')" "$out"
fi

# ------------------------------------------------------- the content-addressed store

if [ -f "$LOKI_HOME/store/$hla/package.tdm" ] && [ -f "$LOKI_HOME/store/$hla.tree" ] \
   && [ -f "$LOKI_HOME/store/$hb1/package.tdm" ]; then
  ok "add populates the content-addressed store for the package and its transitive dependency"
else
  bad "add did not populate the store" "$(ls -l "$LOKI_HOME/store" 2>&1)"
fi

out=$("$loki" store 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q "$hla" && printf '%s' "$out" | grep -q ' ok'; then
  ok "loki store lists the store entries and their state"
else
  bad "loki store gave status $status" "$out"
fi

mkdir -p "$work/storeapp/src"
printf 'name = "storeapp"\nloki = "loki.toon"\n' > "$work/storeapp/package.tdm"
printf 'entry: src/main.tdm\ndeps: []\ncatalog: "http://127.0.0.1:%s/index.tdm"\nrequire[1]{name,version}:\n  liba,0.1.0\n' "$port" > "$work/storeapp/loki.toon"
printf 'println("storeapp");\n' > "$work/storeapp/src/main.tdm"
out=$(cd "$work/storeapp" && "$loki" install 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ -f "$work/storeapp/.loki/lib/liba/package.tdm" ] && [ -f "$work/storeapp/.loki/lib/base/package.tdm" ] \
   && [ ! -e "$work/storeapp/vendor" ]; then
  ok "install populates the store and the link farm for a project"
else
  bad "storeapp install gave status $status" "$out"
fi

mv "$work/repo/liba-0.1.0.tar.gz" "$work/repo/liba-0.1.0.tar.gz.hidden"
mv "$work/repo/base-0.1.0.tar.gz" "$work/repo/base-0.1.0.tar.gz.hidden"
rm -rf "$work/storeapp/.loki/lib"
out=$(cd "$work/storeapp" && "$loki" install --locked 2>&1)
status=$?
mv "$work/repo/liba-0.1.0.tar.gz.hidden" "$work/repo/liba-0.1.0.tar.gz"
mv "$work/repo/base-0.1.0.tar.gz.hidden" "$work/repo/base-0.1.0.tar.gz"
if [ "$status" -eq 0 ] && [ -f "$work/storeapp/.loki/lib/liba/package.tdm" ] && [ -f "$work/storeapp/.loki/lib/base/package.tdm" ] \
   && (cd "$work/storeapp" && "$loki" verify >/dev/null 2>&1); then
  ok "install --locked restores a project from the store with the tarballs unavailable"
else
  bad "install --locked from the store gave status $status" "$out"
fi

printf '// corrupt\n' >> "$LOKI_HOME/store/$hla/src/lib.tdm"
rm -rf "$work/storeapp/.loki/lib"
out=$(cd "$work/storeapp" && "$loki" install --locked 2>&1)
status=$?
if [ "$status" -eq 0 ] && (cd "$work/storeapp" && "$loki" verify >/dev/null 2>&1) \
   && ! grep -q 'corrupt' "$LOKI_HOME/store/$hla/src/lib.tdm"; then
  ok "a corrupt store entry is refused and refetched"
else
  bad "corrupt store repair gave status $status" "$out"
fi

mkdir -p "$LOKI_HOME/store/.unpack-dead-beef"
printf 'stale\n' > "$LOKI_HOME/store/.unpack-dead-beef/package.tdm"
out=$("$loki" store clean 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'Removed' && ! ls "$LOKI_HOME/store" 2>/dev/null | grep -q "$hla" \
   && [ ! -e "$LOKI_HOME/store/.unpack-dead-beef" ]; then
  ok "loki store clean removes store entries and leftover staging directories"
else
  bad "loki store clean gave status $status" "$out"
fi

out=$("$loki" store 2>&1)
if printf '%s' "$out" | grep -q '(empty)'; then
  ok "loki store reports an empty store after clean"
else
  bad "loki store after clean" "$out"
fi

out=$("$loki" store nope 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "unknown action 'nope'"; then
  ok "loki store refuses an unknown action by name"
else
  bad "loki store unknown action gave status $status" "$out"
fi

out=$(LOKI_STORE="$work/custom-store" "$loki" store 2>&1)
if printf '%s' "$out" | grep -q "$work/custom-store"; then
  ok "LOKI_STORE overrides the store directory"
else
  bad "LOKI_STORE override" "$out"
fi

# ------------------------------------------------------------------- offline

mkdir -p "$work/offlineapp/src"
printf 'name = "offlineapp"\nsource = "octocat/offlineapp"\nloki = "loki.toon"\n' > "$work/offlineapp/package.tdm"
printf 'entry: src/main.tdm\ndeps: []\ncatalog: "http://127.0.0.1:%s/index.tdm"\nrequire[1]{name,version}:\n  liba,0.1.0\n' "$port" > "$work/offlineapp/loki.toon"
printf 'println("offlineapp");\n' > "$work/offlineapp/src/main.tdm"
out=$(cd "$work/offlineapp" && "$loki" install 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ -f "$work/offlineapp/.loki/lib/liba/package.tdm" ] && [ -f "$work/offlineapp/.loki/lib/base/package.tdm" ]; then
  ok "the offline fixture installs online first"
else
  bad "offline fixture install gave status $status" "$out"
fi

mv "$work/repo/index.tdm" "$work/repo/index.tdm.hidden"
mv "$work/repo/liba-0.1.0.tar.gz" "$work/repo/liba-0.1.0.tar.gz.hidden"
mv "$work/repo/base-0.1.0.tar.gz" "$work/repo/base-0.1.0.tar.gz.hidden"
rm -rf "$work/offlineapp/.loki/lib" "$work/offlineapp/.loki/bin"

out=$(cd "$work/offlineapp" && "$loki" install --offline 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'Installed 2 locked package(s) from loki.lock (offline)' \
   && [ -f "$work/offlineapp/.loki/lib/liba/package.tdm" ] && [ -f "$work/offlineapp/.loki/lib/base/package.tdm" ] \
   && (cd "$work/offlineapp" && "$loki" verify >/dev/null 2>&1); then
  ok "install --offline restores the link farm from the lock and store with the catalog and tarballs gone"
else
  bad "install --offline gave status $status" "$out"
fi

out=$(cd "$work/offlineapp" && "$loki" build --offline 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'Finished'; then
  ok "build --offline builds from the lock and store without the catalog"
else
  bad "build --offline gave status $status" "$out"
fi

cp "$work/rolling/build.txt" "$work/rolling/build.txt.before"
printf '0000000000000000000000000000000000000000\n' > "$work/rolling/build.txt"
out=$(cd "$work/offlineapp" && "$loki" build --offline 2>&1)
status=$?
if [ "$status" -eq 0 ]; then
  ok "--offline skips the rolling-release check"
else
  bad "--offline build with a newer release gave status $status" "$out"
fi
out=$(cd "$work/offlineapp" && "$loki" build 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'out of date'; then
  ok "a non-offline command still refuses an outdated build"
else
  bad "non-offline build with a newer release gave status $status" "$out"
fi
cp "$work/rolling/build.txt.before" "$work/rolling/build.txt"
rm -f "$work/rolling/build.txt.before"

mkdir -p "$work/offlinenolock/src"
printf 'name = "offlinenolock"\nloki = "loki.toon"\n' > "$work/offlinenolock/package.tdm"
printf 'entry: src/main.tdm\ndeps: []\n' > "$work/offlinenolock/loki.toon"
printf 'println("offlinenolock");\n' > "$work/offlinenolock/src/main.tdm"
out=$(cd "$work/offlinenolock" && "$loki" install --offline 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'loki.lock is missing' \
   && printf '%s' "$out" | grep -q 'offline'; then
  ok "install --offline with no lock names the missing file and refuses to resolve"
else
  bad "install --offline with no lock gave status $status" "$out"
fi
out=$(cd "$work/offlinenolock" && "$loki" build --offline 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'loki.lock is missing'; then
  ok "build --offline with no lock refuses before building"
else
  bad "build --offline with no lock gave status $status" "$out"
fi

cp "$work/offlineapp/loki.toon" "$work/offlineapp/loki.toon.before"
sed -i 's/liba,0.1.0/liba,0.2.0/' "$work/offlineapp/loki.toon"
out=$(cd "$work/offlineapp" && "$loki" install --offline 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'out of date' \
   && printf '%s' "$out" | grep -q -- '--offline refuses'; then
  ok "install --offline refuses a stale lock instead of resolving"
else
  bad "install --offline with a stale lock gave status $status" "$out"
fi
out=$(cd "$work/offlineapp" && "$loki" build --offline 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'out of date'; then
  ok "build --offline refuses a stale lock instead of resolving"
else
  bad "build --offline with a stale lock gave status $status" "$out"
fi
cp "$work/offlineapp/loki.toon.before" "$work/offlineapp/loki.toon"
rm -f "$work/offlineapp/loki.toon.before"

rm -rf "$(cd "$work/offlineapp" && store_of liba)" "$(cd "$work/offlineapp" && store_of base)"
out=$(cd "$work/offlineapp" && "$loki" install --offline 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q -- '--offline will not fetch' \
   && [ ! -d "$(cd "$work/offlineapp" && store_of liba)" ]; then
  ok "install --offline refuses a missing store entry instead of fetching it"
else
  bad "install --offline with a missing store entry gave status $status" "$out"
fi
out=$(cd "$work/offlineapp" && "$loki" build --offline 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q -- '--offline will not fetch'; then
  ok "build --offline refuses a missing store entry instead of fetching it"
else
  bad "build --offline with a missing store entry gave status $status" "$out"
fi

mv "$work/repo/index.tdm.hidden" "$work/repo/index.tdm"
mv "$work/repo/liba-0.1.0.tar.gz.hidden" "$work/repo/liba-0.1.0.tar.gz"
mv "$work/repo/base-0.1.0.tar.gz.hidden" "$work/repo/base-0.1.0.tar.gz"
out=$(cd "$work/offlineapp" && "$loki" install 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ -f "$work/offlineapp/.loki/lib/liba/package.tdm" ]; then
  ok "the offline fixture restores its store online"
else
  bad "restoring the offline fixture gave status $status" "$out"
fi

out=$(cd "$work/offlineapp" && "$loki" --offline search hello 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'loki search: --offline cannot fetch the catalog'; then
  ok "search --offline refuses to fetch the catalog"
else
  bad "search --offline gave status $status" "$out"
fi
out=$(cd "$work/offlineapp" && "$loki" --offline info liba 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'loki info: --offline cannot fetch the catalog'; then
  ok "info --offline refuses to fetch the catalog"
else
  bad "info --offline gave status $status" "$out"
fi
out=$(cd "$work/offlineapp" && "$loki" --offline outdated 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'loki outdated: --offline cannot fetch the catalog'; then
  ok "outdated --offline refuses to fetch the catalog when packages are locked"
else
  bad "outdated --offline gave status $status" "$out"
fi
out=$(cd "$work/offlineapp" && "$loki" --offline refresh 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'loki refresh: --offline cannot fetch the catalog'; then
  ok "refresh --offline refuses to fetch the catalog"
else
  bad "refresh --offline gave status $status" "$out"
fi
out=$(cd "$work/offlineapp" && "$loki" --offline add liba 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'loki add: --offline cannot resolve dependencies'; then
  ok "add --offline refuses to resolve dependencies"
else
  bad "add --offline gave status $status" "$out"
fi
out=$(cd "$work/offlineapp" && "$loki" --offline remove liba 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'loki remove: --offline cannot resolve dependencies'; then
  ok "remove --offline refuses to resolve dependencies"
else
  bad "remove --offline gave status $status" "$out"
fi
out=$(cd "$work/offlineapp" && "$loki" --offline update 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'loki update: --offline cannot fetch a release'; then
  ok "update --offline refuses to fetch a release"
else
  bad "update --offline gave status $status" "$out"
fi
out=$(cd "$work/offlineapp" && "$loki" --offline tandem install 4.13.0 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'loki tandem install: --offline cannot download a Tandem release'; then
  ok "tandem install --offline refuses to download a Tandem release"
else
  bad "tandem install --offline gave status $status" "$out"
fi
out=$(cd "$work/offlineapp" && "$loki" --offline publish 0.1.0 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'loki publish: --offline cannot open a pull request'; then
  ok "publish --offline refuses to open a pull request"
else
  bad "publish --offline gave status $status" "$out"
fi
out=$(cd "$work/offlineapp" && "$loki" --offline publish 0.1.0 --dry-run 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'dry run: nothing was sent'; then
  ok "publish --dry-run is allowed offline"
else
  bad "publish --dry-run offline gave status $status" "$out"
fi

out=$(cd "$work/offlineapp" && "$loki" --offline doctor 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'catalog' \
   && printf '%s' "$out" | grep -q 'skipped (--offline)'; then
  ok "doctor --offline skips the catalog check and still checks the rest"
else
  bad "doctor --offline gave status $status" "$out"
fi
out=$(cd "$work/offlineapp" && "$loki" --offline verify 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'ok liba 0.1.0'; then
  ok "verify --offline checks the store and links without the network"
else
  bad "verify --offline gave status $status" "$out"
fi
out=$(cd "$work/offlineapp" && "$loki" --offline list 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^liba 0.1.0 '; then
  ok "list --offline reads the lock without the network"
else
  bad "list --offline gave status $status" "$out"
fi

mkdir -p "$work/offlineempty/src"
printf 'name = "offlineempty"\nloki = "loki.toon"\n' > "$work/offlineempty/package.tdm"
printf 'entry: src/main.tdm\ndeps: []\n' > "$work/offlineempty/loki.toon"
printf 'println("offlineempty");\n' > "$work/offlineempty/src/main.tdm"
(cd "$work/offlineempty" && "$loki" install >/dev/null 2>&1)
out=$(cd "$work/offlineempty" && "$loki" --offline outdated 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'everything is current'; then
  ok "outdated --offline answers from a lock with no packages"
else
  bad "outdated --offline with no packages gave status $status" "$out"
fi

# ------------------------------------------------------------ catalog search and info

printf '# claims\nhello octocat/hello\ngizmo octocat/gizmo\n' > "$work/repo/claims.tdm"

out=$("$loki" search hello 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^hello 0.3.0 octocat/hello$'; then
  ok "search names the latest version and claim of a matching package"
else
  bad "search hello gave status $status" "$out"
fi

out=$("$loki" search 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^base 0.2.0 -$' \
   && printf '%s' "$out" | grep -q '^hello 0.3.0 octocat/hello$'; then
  ok "search with no term lists every package, unclaimed ones with a dash"
else
  bad "search with no term gave status $status" "$out"
fi

out=$("$loki" search o 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^gizmo ' \
   && printf '%s' "$out" | grep -q '^hello ' && printf '%s' "$out" | grep -q '^toolpkg '; then
  ok "search matches a substring across package names"
else
  bad "search o gave status $status" "$out"
fi

out=$("$loki" search zzz 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q "no packages match 'zzz'"; then
  ok "search reports no matches without failing"
else
  bad "search zzz gave status $status" "$out"
fi

out=$("$loki" info hello 2>&1)
status=$?
order=$(printf '%s\n' "$out" | grep -E '^  [ *] [0-9]' | sed 's/^  [ *] //; s/  .*//' | tr '\n' ' ')
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^name    hello$' \
   && printf '%s' "$out" | grep -q '^claim   octocat/hello$' \
   && printf '%s' "$out" | grep -q '^latest  0.3.0$' \
   && printf '%s' "$out" | grep -q '\* 0.3.0' \
   && [ "$order" = "0.1.0 0.2.0 0.3.0 " ]; then
  ok "info shows the claim, latest version and every version in order"
else
  bad "info hello gave status $status (order '$order')" "$out"
fi

out=$("$loki" info nope 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'nope is not in'; then
  ok "info refuses a name the catalog does not publish"
else
  bad "info nope gave status $status" "$out"
fi

out=$("$loki" info 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'needs a package name'; then
  ok "info with no name says what it needs"
else
  bad "info with no name gave status $status" "$out"
fi

mv "$work/repo/claims.tdm" "$work/repo/claims.tdm.hidden"
out=$("$loki" info hello 2>&1)
status=$?
mv "$work/repo/claims.tdm.hidden" "$work/repo/claims.tdm"
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^claim   (unclaimed)$'; then
  ok "info treats a missing claims ledger as unclaimed"
else
  bad "info without claims gave status $status" "$out"
fi

# ------------------------------------------------------------------- doctor

out=$("$loki" doctor 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^ok   compiler' \
   && printf '%s' "$out" | grep -q '^ok   store' \
   && printf '%s' "$out" | grep -q '^ok   package' \
   && printf '%s' "$out" | grep -q '^ok   deps' \
   && printf '%s' "$out" | grep -q '^ok   lock' \
   && printf '%s' "$out" | grep -q '^ok   locked' \
   && printf '%s' "$out" | grep -q '^ok   links' \
   && printf '%s' "$out" | grep -q '^ok   modules' \
   && printf '%s' "$out" | grep -q '^ok   catalog' \
   && printf '%s' "$out" | grep -q '^doctor: 9 check(s) ok$'; then
  ok "doctor passes on a healthy project and names every check"
else
  bad "doctor on a healthy project gave status $status" "$out"
fi

"$loki" add liba >/dev/null 2>&1
rm -rf "$(store_of liba)"
out=$("$loki" doctor 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q '^FAIL locked' \
   && printf '%s' "$out" | grep -q 'missing from the store' \
   && printf '%s' "$out" | grep -q 'first: liba'; then
  ok "doctor names a locked package missing from the store"
else
  bad "doctor with a missing store tree gave status $status" "$out"
fi
"$loki" install >/dev/null 2>&1

printf '// tampered\n' >> "$(store_of liba)/src/lib.tdm"
out=$("$loki" doctor 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q '^FAIL locked' \
   && printf '%s' "$out" | grep -q 'do not match the lock' \
   && printf '%s' "$out" | grep -q 'first: liba'; then
  ok "doctor names a store tree that does not match the lock"
else
  bad "doctor with a tampered store tree gave status $status" "$out"
fi
"$loki" install >/dev/null 2>&1

"$loki" add toolpkg@0.1.0 >/dev/null 2>&1
rm -f .loki/bin/toolpkg
out=$("$loki" doctor 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q '^FAIL links' \
   && printf '%s' "$out" | grep -q 'toolpkg: bin/toolpkg is missing'; then
  ok "doctor names a missing installed link"
else
  bad "doctor with a missing link gave status $status" "$out"
fi
"$loki" install >/dev/null 2>&1

printf '// corrupt\n' >> "$LOKI_HOME/store/$hla/src/lib.tdm"
out=$("$loki" doctor 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q '^FAIL store' \
   && printf '%s' "$out" | grep -q 'corrupt entry'; then
  ok "doctor names a corrupt store entry"
else
  bad "doctor with a corrupt store entry gave status $status" "$out"
fi
"$loki" store clean >/dev/null 2>&1

"$loki" remove toolpkg >/dev/null 2>&1
"$loki" remove liba >/dev/null 2>&1

cp loki.toon loki.toon.before
set_require hello,0.2.0
out=$("$loki" doctor 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q '^FAIL lock' \
   && printf '%s' "$out" | grep -q 'hello 0.2.0 is required in loki.toon but not locked'; then
  ok "doctor names a requirement missing from loki.lock"
else
  bad "doctor with a stale lock gave status $status" "$out"
fi
cp loki.toon.before loki.toon
rm -f loki.toon.before

mv loki.lock loki.lock.hidden
out=$("$loki" doctor 2>&1)
status=$?
mv loki.lock.hidden loki.lock
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q '^FAIL lock' \
   && printf '%s' "$out" | grep -q 'loki.lock is missing'; then
  ok "doctor names a missing loki.lock"
else
  bad "doctor with no lock gave status $status" "$out"
fi

cp loki.toon loki.toon.before
sed -i 's|^catalog: .*|catalog: "http://127.0.0.1:1/dead.tdm"|' loki.toon
out=$("$loki" doctor 2>&1)
status=$?
cp loki.toon.before loki.toon
rm -f loki.toon.before
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q '^FAIL catalog' \
   && printf '%s' "$out" | grep -q 'Connection refused'; then
  ok "doctor names an unreachable catalog"
else
  bad "doctor with an unreachable catalog gave status $status" "$out"
fi

printf 'name = "geometry"\nentry = "src/missing.tdm"\n' > .loki/lib/geometry/package.tdm
out=$("$loki" doctor 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q '^FAIL modules' \
   && printf '%s' "$out" | grep -q '.loki/lib/geometry' \
   && printf '%s' "$out" | grep -q 'src/missing.tdm'; then
  ok "doctor names an installed module whose entry is missing"
else
  bad "doctor with a broken module gave status $status" "$out"
fi
"$loki" install >/dev/null 2>&1

printf 'name = "geometry"\nentry = "%s/src/main.tdm"\n' "$PWD" > .loki/lib/geometry/package.tdm
out=$("$loki" doctor 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q '^FAIL modules' \
   && printf '%s' "$out" | grep -q 'points at .*src/main.tdm, not .*geometry/src/lib.tdm'; then
  ok "doctor names a module shim that points somewhere else"
else
  bad "doctor with a misdirected module gave status $status" "$out"
fi
"$loki" install >/dev/null 2>&1

rm -rf .loki/lib/geometry
out=$("$loki" doctor 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q '^FAIL modules' \
   && printf '%s' "$out" | grep -q '\.loki/lib/geometry is missing'; then
  ok "doctor names a dependency with no module shim"
else
  bad "doctor with a missing module shim gave status $status" "$out"
fi
"$loki" install >/dev/null 2>&1

mkdir -p "$work/emptyproj"
out=$(cd "$work/emptyproj" && "$loki" doctor 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q '^FAIL package' \
   && printf '%s' "$out" | grep -q 'no package.tdm'; then
  ok "doctor names a directory with no package.tdm"
else
  bad "doctor outside a package gave status $status" "$out"
fi

out=$(TANDEM=/nonexistent/tandem "$loki" doctor 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^skip compiler' \
   && printf '%s' "$out" | grep -q 'build commands need a supported Tandem' \
   && printf '%s' "$out" | grep -q '^ok   store'; then
  ok "doctor skips a compiler that cannot be run without failing the run"
else
  bad "doctor with a broken compiler gave status $status" "$out"
fi

# ---------------------------------------------------------------------- why

out=$("$loki" why app 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^app is this project'; then
  ok "why names the root package as this project"
else
  bad "why app gave status $status" "$out"
fi

out=$("$loki" why geometry 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^app deps includes ../geometry$' \
   && printf '%s' "$out" | grep -q '^geometry is a path dependency at ../geometry'; then
  ok "why explains a path dependency from deps and the lock"
else
  bad "why geometry gave status $status" "$out"
fi

out=$("$loki" why 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'needs a package name'; then
  ok "why with no name says what it needs"
else
  bad "why with no name gave status $status" "$out"
fi

out=$("$loki" why nope 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'nope is not in loki.lock'; then
  ok "why refuses a name that is not in the lock"
else
  bad "why nope gave status $status" "$out"
fi

"$loki" add liba >/dev/null 2>&1
out=$("$loki" why liba 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^app requires liba 0.1.0$' \
   && printf '%s' "$out" | grep -q '^liba 0.1.0 is locked from http://' \
   && printf '%s' "$out" | grep -q '^  sha256 ' && printf '%s' "$out" | grep -q '^  tree   '; then
  ok "why shows a direct requirement and the lock entry that pulls it in"
else
  bad "why liba gave status $status" "$out"
fi

out=$("$loki" why base 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^app requires liba 0.1.0$' \
   && printf '%s' "$out" | grep -q '^liba 0.1.0 requires base 0.1.0$' \
   && printf '%s' "$out" | grep -q '^base 0.1.0 is locked from http://'; then
  ok "why shows the chain to a transitive package"
else
  bad "why base gave status $status" "$out"
fi

cp loki.toon loki.toon.before
set_require liba,0.1.0 hello,0.2.0
out=$("$loki" why hello 2>&1)
status=$?
cp loki.toon.before loki.toon
rm -f loki.toon.before
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q '^app requires hello 0.2.0$' \
   && printf '%s' "$out" | grep -q 'hello 0.2.0 is required in loki.toon but is not in loki.lock'; then
  ok "why names a requirement that is not in the lock"
else
  bad "why hello with a stale lock gave status $status" "$out"
fi

mv loki.lock loki.lock.hidden
out=$("$loki" why liba 2>&1)
status=$?
mv loki.lock.hidden loki.lock
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'loki.lock is missing'; then
  ok "why names a missing loki.lock"
else
  bad "why with no lock gave status $status" "$out"
fi

"$loki" remove liba >/dev/null 2>&1

mkdir -p "$work/whyapp/src"
printf 'name = "whyapp"\nloki = "loki.toon"\n' > "$work/whyapp/package.tdm"
printf 'entry: src/main.tdm\ndeps: []\nrequire[2]{name,version}:\n  a,0.1.0\n  b,0.1.0\n' > "$work/whyapp/loki.toon"
printf 'println("whyapp");\n' > "$work/whyapp/src/main.tdm"
cat > "$work/whyapp/loki.lock" <<EOF
lockfile = 1
catalog = ""

package "a" {
  version = "0.1.0"
  url     = "https://x/a-0.1.0.tar.gz"
  sha256  = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  tree    = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  require = [{ name = "base", version = "0.1.0" }]
}
package "b" {
  version = "0.1.0"
  url     = "https://x/b-0.1.0.tar.gz"
  sha256  = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
  tree    = "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
  require = [{ name = "base", version = "0.1.0" }]
}
package "base" {
  version = "0.1.0"
  url     = "https://x/base-0.1.0.tar.gz"
  sha256  = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
  tree    = "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"
  require = []
}
package "orphan" {
  version = "0.1.0"
  url     = "https://x/orphan-0.1.0.tar.gz"
  sha256  = "1111111111111111111111111111111111111111111111111111111111111111"
  tree    = "2222222222222222222222222222222222222222222222222222222222222222"
  require = []
}
EOF
out=$(cd "$work/whyapp" && "$loki" why base 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^whyapp requires a 0.1.0$' \
   && printf '%s' "$out" | grep -q '^whyapp requires b 0.1.0$' \
   && [ "$(printf '%s\n' "$out" | grep -c 'requires base 0.1.0')" -eq 2 ] \
   && printf '%s' "$out" | grep -q '^base 0.1.0 is locked from https://x/base-0.1.0.tar.gz$'; then
  ok "why shows every chain that pulls a package in"
else
  bad "why base in whyapp gave status $status" "$out"
fi
out=$(cd "$work/whyapp" && "$loki" why orphan 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^orphan 0.1.0 is locked but nothing requires it$'; then
  ok "why names a locked package nothing requires"
else
  bad "why orphan gave status $status" "$out"
fi

# --------------------------------------------------------------------- lint

mkclean() {
  dir=$1
  mkdir -p "$dir/src"
  printf 'export fn hi(): string { return "hi"; }\n' > "$dir/src/lib.tdm"
  cat > "$dir/package.tdm" <<'PKG'
name = "clean"
version = "0.1.0"
source = "octocat/clean"
compiler = "4.12.0"
loki = "loki.toon"
PKG
  cat > "$dir/loki.toon" <<'TOON'
entry: src/lib.tdm
catalog: "https://example.invalid/index.tdm"
deps: []
require[1]{name,version}:
  hello,0.1.0
targets[1]:
  - name: lib
    kind: library
    roots[1]: src
profiles[1]:
  - name: dev
    flags[1]: "-O0"
scripts[1]:
  - name: hi
    run: "echo hi"
bin[1]: bin/tool
links[1]: tool-alt
TOON
}

mkclean "$work/lint-clean"
out=$(cd "$work/lint-clean" && "$loki" lint 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^lint: package.tdm and loki.toon clean$'; then
  ok "lint passes a clean manifest"
else
  bad "lint on a clean manifest gave status $status" "$out"
fi

mkclean "$work/lint-nosource"
sed -i '/^source = /d' "$work/lint-nosource/package.tdm"
out=$(cd "$work/lint-nosource" && "$loki" lint 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'warning: no source; loki publish will refuse' \
   && printf '%s' "$out" | grep -q '^lint: 0 error(s), 1 warning(s) in package.tdm and loki.toon$'; then
  ok "lint warns about a missing source without failing"
else
  bad "lint without source gave status $status" "$out"
fi

mkclean "$work/lint-unknown"
printf 'foo = "bar"\n' >> "$work/lint-unknown/package.tdm"
out=$(cd "$work/lint-unknown" && "$loki" lint 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "error: unknown key 'foo'"; then
  ok "lint refuses an unknown key by name"
else
  bad "lint with an unknown key gave status $status" "$out"
fi

mkclean "$work/lint-values"
sed -i 's|^compiler = .*|compiler = "latest"|' "$work/lint-values/package.tdm"
sed -i 's|^catalog: .*|catalog: "ftp://x"|' "$work/lint-values/loki.toon"
out=$(cd "$work/lint-values" && "$loki" lint 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "error: compiler must be X.Y.Z, got 'latest'" \
   && printf '%s' "$out" | grep -q "error: catalog must be an http(s) URL, got 'ftp://x'"; then
  ok "lint checks the compiler version and catalog URL shapes"
else
  bad "lint with bad compiler/catalog gave status $status" "$out"
fi

mkclean "$work/lint-entry"
sed -i 's|^entry: .*|entry: src/missing.tdm|' "$work/lint-entry/loki.toon"
out=$(cd "$work/lint-entry" && "$loki" lint 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'error: entry src/missing.tdm is not a file'; then
  ok "lint names an entry file that is not there"
else
  bad "lint with a missing entry gave status $status" "$out"
fi

mkdir -p "$work/lint-empty"
out=$(cd "$work/lint-empty" && "$loki" lint 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'error: no package.tdm in'; then
  ok "lint names a directory with no package.tdm"
else
  bad "lint outside a package gave status $status" "$out"
fi

mkdir -p "$work/lint-syntax"
printf 'name = "bad"\nsources [1]\n' > "$work/lint-syntax/package.tdm"
out=$(cd "$work/lint-syntax" && "$loki" lint 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "expected '='"; then
  ok "lint reports a manifest syntax error"
else
  bad "lint with a syntax error gave status $status" "$out"
fi

mkclean "$work/lint-deps"
sed -i 's|^deps: .*|deps: "x"|' "$work/lint-deps/loki.toon"
out=$(cd "$work/lint-deps" && "$loki" lint 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'error: deps must be an array of strings'; then
  ok "lint refuses a deps value that is not an array"
else
  bad "lint with deps not an array gave status $status" "$out"
fi

mkclean "$work/lint-depmissing"
sed -i 's|^deps: .*|deps[1]: ../nope|' "$work/lint-depmissing/loki.toon"
out=$(cd "$work/lint-depmissing" && "$loki" lint 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "dependency '../nope' resolves to" \
   && printf '%s' "$out" | grep -q 'which has no package.tdm'; then
  ok "lint names a path dependency with no package.tdm"
else
  bad "lint with a missing path dependency gave status $status" "$out"
fi

mkclean "$work/lint-depbare"
sed -i 's|^deps: .*|deps[1]: nope|' "$work/lint-depbare/loki.toon"
out=$(cd "$work/lint-depbare" && "$loki" lint 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "dependency 'nope' is not installed"; then
  ok "lint names a bare dependency that is not installed"
else
  bad "lint with a missing bare dependency gave status $status" "$out"
fi

mkclean "$work/lint-require"
( cd "$work/lint-require" && set_require a,0.1.0 a,latest )
out=$(cd "$work/lint-require" && "$loki" lint 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "error: two requirements are named 'a'" \
   && printf '%s' "$out" | grep -q "error: a has version 'latest'"; then
  ok "lint refuses duplicate requirements and a bad version"
else
  bad "lint with bad requirements gave status $status" "$out"
fi

mkclean "$work/lint-targets"
cat > "$work/lint-targets/loki.toon" <<'TOON'
entry: src/lib.tdm
catalog: "https://example.invalid/index.tdm"
deps: []
require[1]{name,version}:
  hello,0.1.0
targets[2]:
  - name: a
    kind: widget
    sources[1]: src/missing.tdm
    roots[1]: nope
  - name: a
    kind: binary
    roots[1]: src
profiles[1]:
  - name: dev
    flags[1]: "-O0"
scripts[1]:
  - name: hi
    run: "echo hi"
bin[1]: bin/tool
links[1]: tool-alt
TOON
out=$(cd "$work/lint-targets" && "$loki" lint 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "target 'a' has kind 'widget'" \
   && printf '%s' "$out" | grep -q "target 'a' source 'src/missing.tdm' is not a file" \
   && printf '%s' "$out" | grep -q "target 'a' root 'nope' is not a directory" \
   && printf '%s' "$out" | grep -q "two targets are named 'a'" \
   && printf '%s' "$out" | grep -q "target 'a' is a binary and needs at least one source"; then
  ok "lint reports every target problem in one run"
else
  bad "lint with bad targets gave status $status" "$out"
fi

mkclean "$work/lint-links"
sed -i '/^bin\[1\]: /d; s|^links\[1\]: .*|links[1]: a/b|' "$work/lint-links/loki.toon"
out=$(cd "$work/lint-links" && "$loki" lint 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "link name 'a/b' must be a bare name" \
   && printf '%s' "$out" | grep -q 'links name a binary that `bin` does not declare'; then
  ok "lint refuses a link with a slash and a link without bin"
else
  bad "lint with bad links gave status $status" "$out"
fi

mkclean "$work/lint-dups"
cat > "$work/lint-dups/loki.toon" <<'TOON'
entry: src/lib.tdm
catalog: "https://example.invalid/index.tdm"
deps: []
require[1]{name,version}:
  hello,0.1.0
targets[1]:
  - name: lib
    kind: library
    roots[1]: src
profiles[2]:
  - name: dev
    flags[1]: "-O0"
  - name: dev
    flags[1]: "-O1"
scripts[2]:
  - name: x
    run: "echo 1"
  - name: x
    run: "echo 2"
bin[1]: bin/tool
links[1]: tool-alt
TOON
out=$(cd "$work/lint-dups" && "$loki" lint 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "two scripts are named 'x'" \
   && printf '%s' "$out" | grep -q "two profiles are named 'dev'"; then
  ok "lint refuses duplicate scripts and profiles"
else
  bad "lint with duplicate scripts/profiles gave status $status" "$out"
fi

mkclean "$work/lint-many"
printf 'foo = "bar"\n' >> "$work/lint-many/package.tdm"
sed -i 's|^compiler = .*|compiler = "latest"|' "$work/lint-many/package.tdm"
sed -i 's|^entry: .*|entry: src/missing.tdm|' "$work/lint-many/loki.toon"
out=$(cd "$work/lint-many" && "$loki" lint 2>&1)
status=$?
errors=$(printf '%s\n' "$out" | grep -c 'error:')
if [ "$status" -eq 1 ] && [ "$errors" -ge 3 ]; then
  ok "lint reports every problem in one run"
else
  bad "lint with several problems gave status $status and $errors error lines" "$out"
fi

mkclean "$work/lint-name"
sed -i 's|^name = .*|name = "bad name"|' "$work/lint-name/package.tdm"
out=$(cd "$work/lint-name" && "$loki" lint 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q "warning: name 'bad name' cannot be a catalog name"; then
  ok "lint warns about a name that cannot be published"
else
  bad "lint with an unsafe name gave status $status" "$out"
fi

mkclean "$work/lint-emptyname"
sed -i '/^name = /d' "$work/lint-emptyname/package.tdm"
out=$(cd "$work/lint-emptyname" && "$loki" lint 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'error: a package needs a name'; then
  ok "lint names a manifest with no name"
else
  bad "lint with no name gave status $status" "$out"
fi

mkclean "$work/lint-noentry"
sed -i '/^entry: /d' "$work/lint-noentry/loki.toon"
out=$(cd "$work/lint-noentry" && "$loki" lint 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'declares no entry'; then
  ok "lint names a manifest with no entry"
else
  bad "lint with no entry gave status $status" "$out"
fi

mkclean "$work/lint-notoon"
rm -f "$work/lint-notoon/loki.toon"
out=$(cd "$work/lint-notoon" && "$loki" lint 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'loki manifest loki.toon is missing'; then
  ok "lint names a missing loki.toon"
else
  bad "lint with no loki.toon gave status $status" "$out"
fi

# ---------------------------------------------------------------------- fmt

mkfmt() {
  dir=$1
  mkdir -p "$dir/src"
  printf 'name = "fmtapp"\nloki = "loki.toon"\n' > "$dir/package.tdm"
  printf 'export fn main(): void {}\n' > "$dir/src/main.tdm"
  cat > "$dir/loki.toon" <<'TOON'
entry: src/main.tdm
scripts[2]:
  - name: a
    run: echo a
  - name: b
    run: echo b
TOON
}

mkfmt "$work/fmtapp"
out=$(cd "$work/fmtapp" && "$loki" fmt --check 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'loki.toon is not formatted; run `loki fmt`' \
   && grep -q '^  - name: a$' "$work/fmtapp/loki.toon"; then
  ok "fmt --check refuses a non-canonical loki.toon and writes nothing"
else
  bad "fmt --check on a non-canonical file gave status $status" "$out"
fi

out=$(cd "$work/fmtapp" && "$loki" fmt --stdout 2>/dev/null)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^scripts\[2\]{name,run}:$' \
   && printf '%s' "$out" | grep -q '^  a,echo a$' \
   && grep -q '^  - name: a$' "$work/fmtapp/loki.toon"; then
  ok "fmt --stdout prints canonical TOON and leaves the file alone"
else
  bad "fmt --stdout gave status $status" "$out"
fi

out=$(cd "$work/fmtapp" && "$loki" fmt 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'formatted loki.toon' \
   && grep -q '^scripts\[2\]{name,run}:$' "$work/fmtapp/loki.toon" \
   && grep -q '^  a,echo a$' "$work/fmtapp/loki.toon"; then
  ok "fmt rewrites loki.toon in canonical TOON form"
else
  bad "fmt gave status $status" "$out"
fi

before=$(sha256sum "$work/fmtapp/loki.toon" | cut -d' ' -f1)
out=$(cd "$work/fmtapp" && "$loki" fmt 2>&1)
status=$?
after=$(sha256sum "$work/fmtapp/loki.toon" | cut -d' ' -f1)
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'already formatted' && [ "$before" = "$after" ]; then
  ok "fmt leaves an already canonical file byte-identical"
else
  bad "fmt on a canonical file gave status $status" "$out"
fi

out=$(cd "$work/fmtapp" && "$loki" fmt --check 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'loki.toon is formatted'; then
  ok "fmt --check passes a canonical loki.toon"
else
  bad "fmt --check on a canonical file gave status $status" "$out"
fi

out=$(cd "$work/fmtapp" && "$loki" fmt --check --stdout 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'cannot be combined'; then
  ok "fmt refuses --check and --stdout together"
else
  bad "fmt --check --stdout gave status $status" "$out"
fi

out=$(cd "$work/fmtapp" && TANDEM=/nonexistent/tandem "$loki" fmt --check 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'loki.toon is formatted'; then
  ok "fmt does not need a compiler"
else
  bad "fmt with no compiler gave status $status" "$out"
fi

mkfmt "$work/fmtpath"
out=$(cd "$work" && "$loki" fmt fmtpath/loki.toon 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'formatted fmtpath/loki.toon' \
   && grep -q '^scripts\[2\]{name,run}:$' "$work/fmtpath/loki.toon"; then
  ok "fmt accepts an explicit path outside a package"
else
  bad "fmt with an explicit path gave status $status" "$out"
fi

mkfmt "$work/fmtcomment"
printf '# keep this note\n' >> "$work/fmtcomment/loki.toon"
cp "$work/fmtcomment/loki.toon" "$work/fmtcomment.before"
out=$(cd "$work/fmtcomment" && "$loki" fmt 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'comment line' \
   && cmp -s "$work/fmtcomment/loki.toon" "$work/fmtcomment.before"; then
  ok "fmt refuses a file with comments instead of dropping them"
else
  bad "fmt with comments gave status $status" "$out"
fi

mkfmt "$work/fmtbad"
printf 'entry: src/main.tdm\nscripts[2]:\n  - name: a\n' > "$work/fmtbad/loki.toon"
cp "$work/fmtbad/loki.toon" "$work/fmtbad.before"
out=$(cd "$work/fmtbad" && "$loki" fmt 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'loki fmt: loki.toon:' \
   && cmp -s "$work/fmtbad/loki.toon" "$work/fmtbad.before"; then
  ok "fmt reports a TOON parse error and leaves the file alone"
else
  bad "fmt with invalid TOON gave status $status" "$out"
fi

mkfmt "$work/fmtunknown"
printf 'future: keep\n' >> "$work/fmtunknown/loki.toon"
out=$(cd "$work/fmtunknown" && "$loki" fmt 2>&1)
status=$?
if [ "$status" -eq 0 ] && grep -q '^future: keep$' "$work/fmtunknown/loki.toon"; then
  ok "fmt preserves keys loki does not know"
else
  bad "fmt with an unknown key gave status $status" "$out"
fi

mkdir -p "$work/fmtcustom/src"
printf 'name = "fmtcustom"\nloki = "custom.toon"\n' > "$work/fmtcustom/package.tdm"
printf 'entry: src/main.tdm\nscripts[1]:\n  - name: a\n    run: echo a\n' > "$work/fmtcustom/custom.toon"
out=$(cd "$work/fmtcustom" && "$loki" fmt 2>&1)
status=$?
if [ "$status" -eq 0 ] && grep -q '^scripts\[1\]{name,run}:$' "$work/fmtcustom/custom.toon" \
   && [ ! -e "$work/fmtcustom/loki.toon" ]; then
  ok "fmt follows the loki manifest path package.tdm names"
else
  bad "fmt with a custom manifest name gave status $status" "$out"
fi

mkdir -p "$work/fmtempty"
out=$(cd "$work/fmtempty" && "$loki" fmt 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'no package.tdm'; then
  ok "fmt names a directory with no package.tdm"
else
  bad "fmt outside a package gave status $status" "$out"
fi

mkdir -p "$work/fmtmissing"
printf 'name = "fmtmissing"\nloki = "loki.toon"\n' > "$work/fmtmissing/package.tdm"
out=$(cd "$work/fmtmissing" && "$loki" fmt 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'loki.toon is missing'; then
  ok "fmt names a missing loki.toon"
else
  bad "fmt with a missing loki.toon gave status $status" "$out"
fi

out=$(cd "$work" && "$loki" fmt fmtapp 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'is not a file'; then
  ok "fmt refuses a directory path"
else
  bad "fmt on a directory gave status $status" "$out"
fi

canonical=1
for f in "$here"/examples/workspace/*/loki.toon; do
  if ! (cd "$(dirname "$f")" && "$loki" fmt --check >/dev/null 2>&1); then canonical=0; fi
done
if ! (cd "$here" && "$loki" fmt --check >/dev/null 2>&1); then canonical=0; fi
if [ "$canonical" -eq 1 ]; then
  ok "every loki.toon in the repository is canonical"
else
  bad "a loki.toon in the repository is not canonical"
fi

# -------------------------------------------------------------------- audit

mkaudit() {
  dir=$1
  name=$2
  mkdir -p "$dir/src"
  printf 'name = "%s"\nloki = "loki.toon"\n' "$name" > "$dir/package.tdm"
  printf 'entry: src/main.tdm\ndeps: []\n' > "$dir/loki.toon"
  printf 'println("audit");\n' > "$dir/src/main.tdm"
}

mkaudit "$work/auditclean" auditclean
(cd "$work/auditclean" && LOKI_STORE="$work/audit-store" "$loki" install >/dev/null 2>&1)
out=$(cd "$work/auditclean" && LOKI_STORE="$work/audit-store" "$loki" audit 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^audit: clean$'; then
  ok "audit passes a clean project"
else
  bad "audit on a clean project gave status $status" "$out"
fi

out=$(cd "$work/auditclean" && LOKI_STORE="$work/audit-store" "$loki" audit --strict 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^audit: clean$'; then
  ok "audit --strict passes a clean project"
else
  bad "audit --strict on a clean project gave status $status" "$out"
fi

out=$(cd "$work/auditclean" && TANDEM=/nonexistent/tandem LOKI_STORE="$work/audit-store" "$loki" audit 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^audit: clean$'; then
  ok "audit does not need a compiler"
else
  bad "audit with no compiler gave status $status" "$out"
fi

mkaudit "$work/auditfmt" auditfmt
printf 'scripts[1]:\n  - name: a\n    run: echo a\n' >> "$work/auditfmt/loki.toon"
(cd "$work/auditfmt" && LOKI_STORE="$work/audit-store" "$loki" install >/dev/null 2>&1)
out=$(cd "$work/auditfmt" && LOKI_STORE="$work/audit-store" "$loki" audit 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^warning: format: loki.toon is not canonical; run `loki fmt`$'; then
  ok "audit warns when loki.toon is not canonical"
else
  bad "audit on a non-canonical manifest gave status $status" "$out"
fi
out=$(cd "$work/auditfmt" && LOKI_STORE="$work/audit-store" "$loki" audit --strict 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q '^warning: format:'; then
  ok "audit --strict fails on a warning"
else
  bad "audit --strict on a warning gave status $status" "$out"
fi

mkaudit "$work/auditcomment" auditcomment
printf '# keep this note\n' >> "$work/auditcomment/loki.toon"
(cd "$work/auditcomment" && LOKI_STORE="$work/audit-store" "$loki" install >/dev/null 2>&1)
out=$(cd "$work/auditcomment" && LOKI_STORE="$work/audit-store" "$loki" audit 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^warning: format: loki.toon has comment lines; loki fmt will not rewrite it$'; then
  ok "audit warns about comments instead of failing on them"
else
  bad "audit with comments gave status $status" "$out"
fi

mkaudit "$work/auditlockfmt" auditlockfmt
printf 'lockfile = 1\ncatalog = ""\n\n' > "$work/auditlockfmt/loki.lock"
out=$(cd "$work/auditlockfmt" && LOKI_STORE="$work/audit-store" "$loki" audit 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^warning: lock-format: loki.lock is not in canonical form; run `loki install`$'; then
  ok "audit warns when loki.lock is not canonical"
else
  bad "audit on a non-canonical lock gave status $status" "$out"
fi

mkaudit "$work/auditnolock" auditnolock
out=$(cd "$work/auditnolock" && LOKI_STORE="$work/audit-store" "$loki" audit 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q '^error: lock-missing: loki.lock is missing; run `loki install`$'; then
  ok "audit names a missing loki.lock"
else
  bad "audit with no lock gave status $status" "$out"
fi

mkaudit "$work/auditbadlock" auditbadlock
printf 'lockfile = 2\ncatalog = ""\n' > "$work/auditbadlock/loki.lock"
out=$(cd "$work/auditbadlock" && LOKI_STORE="$work/audit-store" "$loki" audit 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q '^error: lock-parse: loki.lock: lockfile version 2 is not supported'; then
  ok "audit reports a malformed lockfile"
else
  bad "audit with a malformed lock gave status $status" "$out"
fi

mkdir -p "$work/auditlock/src"
printf 'name = "auditlock"\nloki = "loki.toon"\n' > "$work/auditlock/package.tdm"
printf 'entry: src/main.tdm\ncatalog: "http://127.0.0.1:%s/index.tdm"\ndeps: []\nrequire[2]{name,version}:\n  hello,0.2.0\n  missing,0.1.0\n' "$port" > "$work/auditlock/loki.toon"
printf 'println("auditlock");\n' > "$work/auditlock/src/main.tdm"
cat > "$work/auditlock/loki.lock" <<EOF
lockfile = 1
catalog = "http://127.0.0.1:1/other.tdm"

package "hello" {
  version = "0.1.0"
  url     = "https://x/hello.tgz"
  sha256  = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  tree    = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  require = []
}
package "orphan" {
  version = "0.1.0"
  url     = "https://x/orphan.tgz"
  sha256  = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
  tree    = "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
  require = []
}
path "ghost" { path = "../ghost" }
EOF
out=$(cd "$work/auditlock" && LOKI_STORE="$work/audit-store" "$loki" audit 2>&1)
status=$?
if [ "$status" -eq 1 ] \
   && printf '%s' "$out" | grep -q '^error: catalog: the catalog is http://127.0.0.1:' \
   && printf '%s' "$out" | grep -q '^error: lock-missing: missing 0.1.0 is required in loki.toon but not locked$' \
   && printf '%s' "$out" | grep -q '^error: lock-version: hello 0.2.0 is required in loki.toon but 0.1.0 is locked$' \
   && printf '%s' "$out" | grep -q '^error: lock-orphan: orphan 0.1.0 is locked but nothing requires it$' \
   && printf '%s' "$out" | grep -q '^error: path-orphan: ghost is locked as a path dependency but is not in deps$'; then
  ok "audit reports every lock consistency problem in one run"
else
  bad "audit on a broken lock gave status $status" "$out"
fi

mkdir -p "$work/auditdigest/src"
printf 'name = "auditdigest"\nloki = "loki.toon"\n' > "$work/auditdigest/package.tdm"
printf 'entry: src/main.tdm\ndeps: []\nrequire[2]{name,version}:\n  bad,0.1.0\n  nourl,0.1.0\n' > "$work/auditdigest/loki.toon"
printf 'println("auditdigest");\n' > "$work/auditdigest/src/main.tdm"
cat > "$work/auditdigest/loki.lock" <<'EOF'
lockfile = 1
catalog = ""

package "bad" {
  version = "latest"
  url     = "http://x/bad.tgz"
  sha256  = "aa"
  tree    = "bb"
  require = []
}
package "nourl" {
  version = "0.1.0"
  url     = ""
  sha256  = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  tree    = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  require = []
}
EOF
out=$(cd "$work/auditdigest" && LOKI_STORE="$work/audit-store" "$loki" audit 2>&1)
status=$?
if [ "$status" -eq 1 ] \
   && printf '%s' "$out" | grep -q "^error: version: bad has version 'latest', which is not X.Y.Z$" \
   && printf '%s' "$out" | grep -q '^error: digest-sha256: bad latest has a malformed sha256 digest' \
   && printf '%s' "$out" | grep -q '^error: digest-tree: bad latest has a malformed tree digest' \
   && printf '%s' "$out" | grep -q '^warning: url-insecure: bad latest url is not https: http://x/bad.tgz$' \
   && printf '%s' "$out" | grep -q '^error: url-missing: nourl 0.1.0 has no url in loki.lock$'; then
  ok "audit reports malformed digests, versions and urls"
else
  bad "audit on bad digests gave status $status" "$out"
fi

mkdir -p "$work/auditstore/src"
printf 'name = "auditstore"\nloki = "loki.toon"\n' > "$work/auditstore/package.tdm"
printf 'entry: src/main.tdm\ncatalog: "http://127.0.0.1:%s/index.tdm"\ndeps: []\nrequire[1]{name,version}:\n  hello,0.2.0\n' "$port" > "$work/auditstore/loki.toon"
printf 'println("auditstore");\n' > "$work/auditstore/src/main.tdm"
rm -rf "$work/audit-store"
(cd "$work/auditstore" && LOKI_STORE="$work/audit-store" "$loki" install >/dev/null 2>&1)
sha=$(cd "$work/auditstore" && locked_sha hello)
rm -rf "$work/audit-store/$sha" "$work/audit-store/$sha.tree"
out=$(cd "$work/auditstore" && LOKI_STORE="$work/audit-store" "$loki" audit 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "^error: store-missing: hello 0.2.0 is locked but store entry $sha is missing; run \`loki install\`$"; then
  ok "audit names a locked package missing from the store"
else
  bad "audit with a missing store entry gave status $status" "$out"
fi

(cd "$work/auditstore" && LOKI_STORE="$work/audit-store" "$loki" install >/dev/null 2>&1)
printf '// corrupt\n' >> "$work/audit-store/$sha/src/lib.tdm"
out=$(cd "$work/auditstore" && LOKI_STORE="$work/audit-store" "$loki" audit 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "^error: store-corrupt: store entry $sha for hello 0.2.0 does not verify; run \`loki install\`$"; then
  ok "audit names a corrupt store entry"
else
  bad "audit with a corrupt store entry gave status $status" "$out"
fi

(cd "$work/auditstore" && LOKI_STORE="$work/audit-store" "$loki" install >/dev/null 2>&1)
cp "$work/auditstore/loki.lock" "$work/auditstore.lock.good"
sed -i 's|^  tree    = ".*"|  tree    = "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"|' "$work/auditstore/loki.lock"
out=$(cd "$work/auditstore" && LOKI_STORE="$work/audit-store" "$loki" audit 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "^error: store-tree: store entry $sha for hello 0.2.0 has tree .*, lock says ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff; run \`loki install\`$"; then
  ok "audit names a store tree that does not match the lock"
else
  bad "audit with a mismatched store tree gave status $status" "$out"
fi

cp "$work/auditstore.lock.good" "$work/auditstore/loki.lock"
(cd "$work/auditstore" && LOKI_STORE="$work/audit-store" "$loki" install >/dev/null 2>&1)
orphan_sha=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
cp -r "$work/audit-store/$sha" "$work/audit-store/$orphan_sha"
cp "$work/audit-store/$sha.tree" "$work/audit-store/$orphan_sha.tree"
mkdir -p "$work/audit-store/.unpack-leftover"
out=$(cd "$work/auditstore" && LOKI_STORE="$work/audit-store" "$loki" audit 2>&1)
status=$?
if [ "$status" -eq 0 ] \
   && printf '%s' "$out" | grep -q "^warning: store-orphan: store entry $orphan_sha is not referenced by loki.lock; \`loki store clean\` removes it$" \
   && printf '%s' "$out" | grep -q '^warning: store-staging: leftover store staging entry .unpack-leftover; `loki store clean` removes it$'; then
  ok "audit warns about orphan store entries and leftover staging"
else
  bad "audit with orphan store entries gave status $status" "$out"
fi
rm -rf "$work/audit-store"

mkdir -p "$work/auditrolling/src"
printf 'name = "auditrolling"\nloki = "loki.toon"\n' > "$work/auditrolling/package.tdm"
printf 'entry: src/main.tdm\ncatalog: "http://127.0.0.1:%s/index.tdm"\ndeps[1]: ../ws/geometry\nrequire[1]{name,version}:\n  hello,rolling\n' "$port" > "$work/auditrolling/loki.toon"
printf 'println("auditrolling");\n' > "$work/auditrolling/src/main.tdm"
(cd "$work/auditrolling" && LOKI_STORE="$work/audit-store" "$loki" install >/dev/null 2>&1)
out=$(cd "$work/auditrolling" && LOKI_STORE="$work/audit-store" "$loki" audit 2>&1)
status=$?
if [ "$status" -eq 0 ] \
   && printf '%s' "$out" | grep -q '^warning: rolling: hello is rolling (locked 0.3.0); a rolling dependency can change under a build$' \
   && printf '%s' "$out" | grep -q '^warning: path: geometry is a path dependency at ../ws/geometry; its tree is not verified$' \
   && printf '%s' "$out" | grep -q '^warning: catalog-insecure: the catalog is not https: http://127.0.0.1:'; then
  ok "audit warns about rolling requirements, path dependencies and an insecure catalog"
else
  bad "audit on a rolling/path project gave status $status" "$out"
fi
out=$(cd "$work/auditrolling" && LOKI_STORE="$work/audit-store" "$loki" audit --strict 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q '^warning: rolling:'; then
  ok "audit --strict fails on rolling and path warnings"
else
  bad "audit --strict on rolling/path gave status $status" "$out"
fi

mkdir -p "$work/auditlinks/src"
printf 'name = "auditlinks"\nloki = "loki.toon"\n' > "$work/auditlinks/package.tdm"
printf 'entry: src/main.tdm\ncatalog: "http://127.0.0.1:%s/index.tdm"\ndeps: []\nrequire[1]{name,version}:\n  toolpkg,0.1.0\n' "$port" > "$work/auditlinks/loki.toon"
printf 'println("auditlinks");\n' > "$work/auditlinks/src/main.tdm"
(cd "$work/auditlinks" && LOKI_STORE="$work/audit-store" "$loki" install >/dev/null 2>&1)
rm -f "$work/auditlinks/.loki/bin/toolpkg"
out=$(cd "$work/auditlinks" && LOKI_STORE="$work/audit-store" "$loki" audit 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q '^error: links: toolpkg: bin/toolpkg is missing'; then
  ok "audit names a missing installed link"
else
  bad "audit with a missing link gave status $status" "$out"
fi
(cd "$work/auditlinks" && LOKI_STORE="$work/audit-store" "$loki" install >/dev/null 2>&1)
printf 'name = "toolpkg"\nentry = "/nonexistent/entry.tdm"\n' > "$work/auditlinks/.loki/lib/toolpkg/package.tdm"
out=$(cd "$work/auditlinks" && LOKI_STORE="$work/audit-store" "$loki" audit 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q '^error: modules: .loki/lib/toolpkg/.* is missing'; then
  ok "audit names an installed module whose entry is missing"
else
  bad "audit with a broken module gave status $status" "$out"
fi
(cd "$work/auditlinks" && LOKI_STORE="$work/audit-store" "$loki" install >/dev/null 2>&1)
printf 'name = "toolpkg"\nentry = "%s/auditlinks/src/main.tdm"\n' "$work" > "$work/auditlinks/.loki/lib/toolpkg/package.tdm"
out=$(cd "$work/auditlinks" && LOKI_STORE="$work/audit-store" "$loki" audit 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q '^error: modules: .loki/lib/toolpkg/package.tdm points at .*auditlinks/src/main.tdm, not .*src/lib.tdm'; then
  ok "audit names a module shim that points somewhere else"
else
  bad "audit with a misdirected module gave status $status" "$out"
fi
(cd "$work/auditlinks" && LOKI_STORE="$work/audit-store" "$loki" install >/dev/null 2>&1)
rm -rf "$work/auditlinks/.loki/lib/toolpkg"
out=$(cd "$work/auditlinks" && LOKI_STORE="$work/audit-store" "$loki" audit 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q '^error: modules: .loki/lib/toolpkg is missing'; then
  ok "audit names a locked package with no module shim"
else
  bad "audit with a missing module shim gave status $status" "$out"
fi
rm -rf "$work/audit-store"

mkdir -p "$work/auditempty"
out=$(cd "$work/auditempty" && "$loki" audit 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q '^error: manifest: no package.tdm in ' \
   && printf '%s' "$out" | grep -q '^audit: 1 error(s), 0 warning(s)$'; then
  ok "audit reports a directory with no package.tdm as a finding"
else
  bad "audit outside a package gave status $status" "$out"
fi

out=$(cd "$here" && LOKI_STORE="$work/audit-empty-store" "$loki" audit 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^audit: clean$'; then
  ok "audit passes the repository's own manifest"
else
  bad "audit on the repository gave status $status" "$out"
fi

# ----------------------------------------------------------------- outdated

mkoutdated() {
  dir=$1
  name=$2
  mkdir -p "$dir/src"
  printf 'name = "%s"\nloki = "loki.toon"\n' "$name" > "$dir/package.tdm"
  printf 'entry: src/main.tdm\ndeps: []\n' > "$dir/loki.toon"
  printf 'println("outdated");\n' > "$dir/src/main.tdm"
}

rm -rf "$work/outdated-store"
mkoutdated "$work/outdatedapp" outdatedapp
printf 'catalog: "http://127.0.0.1:%s/index.tdm"\nrequire[2]{name,version}:\n  hello,0.1.0\n  gizmo,rolling\n' "$port" >> "$work/outdatedapp/loki.toon"
(cd "$work/outdatedapp" && LOKI_STORE="$work/outdated-store" "$loki" install >/dev/null 2>&1)
out=$(cd "$work/outdatedapp" && LOKI_STORE="$work/outdated-store" "$loki" outdated 2>&1)
status=$?
if [ "$status" -eq 1 ] \
   && printf '%s' "$out" | grep -q '^hello 0.1.0 0.3.0 direct (pinned)$' \
   && printf '%s' "$out" | grep -q '^outdated: 1 package(s) outdated$' \
   && ! printf '%s' "$out" | grep -q '^gizmo '; then
  ok "outdated lists a pinned package behind the catalog and omits a current rolling one"
else
  bad "outdated on outdatedapp gave status $status" "$out"
fi

out=$(cd "$work/outdatedapp" && LOKI_STORE="$work/outdated-store" "$loki" outdated --all 2>&1)
status=$?
if [ "$status" -eq 1 ] \
   && printf '%s' "$out" | grep -q '^hello 0.1.0 0.3.0 direct (pinned)$' \
   && printf '%s' "$out" | grep -q '^gizmo 0.3.0 0.3.0 direct (rolling)$' \
   && printf '%s' "$out" | grep -q '^outdated: 1 package(s) outdated$'; then
  ok "outdated --all includes current packages"
else
  bad "outdated --all gave status $status" "$out"
fi

out=$(cd "$work/outdatedapp" && LOKI_STORE="$work/outdated-store" "$loki" outdated --json 2>/dev/null)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | python3 -c 'import json,sys; rows=json.load(sys.stdin); assert len(rows)==1 and rows[0]["name"]=="hello" and rows[0]["current"]=="0.1.0" and rows[0]["latest"]=="0.3.0" and rows[0]["scope"]=="direct (pinned)" and rows[0]["outdated"] is True and rows[0]["missing"] is False'; then
  ok "outdated --json prints the outdated rows as JSON"
else
  bad "outdated --json gave status $status" "$out"
fi

out=$(cd "$work/outdatedapp" && LOKI_STORE="$work/outdated-store" "$loki" outdated --all --json 2>/dev/null)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | python3 -c 'import json,sys; rows=json.load(sys.stdin); assert len(rows)==2 and rows[0]["name"]=="gizmo" and rows[1]["name"]=="hello"'; then
  ok "outdated --all --json includes current packages"
else
  bad "outdated --all --json gave status $status" "$out"
fi

mkoutdated "$work/outdatedfresh" outdatedfresh
printf 'catalog: "http://127.0.0.1:%s/index.tdm"\nrequire[2]{name,version}:\n  hello,0.3.0\n  gizmo,rolling\n' "$port" >> "$work/outdatedfresh/loki.toon"
(cd "$work/outdatedfresh" && LOKI_STORE="$work/outdated-store" "$loki" install >/dev/null 2>&1)
out=$(cd "$work/outdatedfresh" && LOKI_STORE="$work/outdated-store" "$loki" outdated 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^outdated: everything is current$'; then
  ok "outdated exits 0 when everything is current"
else
  bad "outdated on a current project gave status $status" "$out"
fi

out=$(cd "$work/outdatedfresh" && LOKI_STORE="$work/outdated-store" "$loki" outdated --all 2>&1)
status=$?
if [ "$status" -eq 0 ] \
   && printf '%s' "$out" | grep -q '^gizmo 0.3.0 0.3.0 direct (rolling)$' \
   && printf '%s' "$out" | grep -q '^hello 0.3.0 0.3.0 direct (pinned)$' \
   && printf '%s' "$out" | grep -q '^outdated: everything is current$'; then
  ok "outdated --all lists every current package"
else
  bad "outdated --all on a current project gave status $status" "$out"
fi

out=$(cd "$work/outdatedfresh" && LOKI_STORE="$work/outdated-store" "$loki" outdated --json 2>/dev/null)
status=$?
if [ "$status" -eq 0 ] && [ "$out" = "[]" ]; then
  ok "outdated --json prints an empty array when everything is current"
else
  bad "outdated --json on a current project gave status $status" "$out"
fi

out=$(cd "$work/outdatedfresh" && TANDEM=/nonexistent/tandem LOKI_STORE="$work/outdated-store" "$loki" outdated 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^outdated: everything is current$'; then
  ok "outdated does not need a compiler"
else
  bad "outdated with no compiler gave status $status" "$out"
fi

mkoutdated "$work/outdatedtrans" outdatedtrans
printf 'catalog: "http://127.0.0.1:%s/index.tdm"\nrequire[1]{name,version}:\n  liba,0.1.0\n' "$port" >> "$work/outdatedtrans/loki.toon"
(cd "$work/outdatedtrans" && LOKI_STORE="$work/outdated-store" "$loki" install >/dev/null 2>&1)
out=$(cd "$work/outdatedtrans" && LOKI_STORE="$work/outdated-store" "$loki" outdated 2>&1)
status=$?
if [ "$status" -eq 1 ] \
   && printf '%s' "$out" | grep -q '^base 0.1.0 0.2.0 transitive$' \
   && printf '%s' "$out" | grep -q '^outdated: 1 package(s) outdated$'; then
  ok "outdated reports a transitive package behind the catalog"
else
  bad "outdated on a transitive package gave status $status" "$out"
fi

mkoutdated "$work/outdatedmissing" outdatedmissing
printf 'catalog: "http://127.0.0.1:%s/index.tdm"\nrequire[1]{name,version}:\n  ghost,0.1.0\n' "$port" >> "$work/outdatedmissing/loki.toon"
cat > "$work/outdatedmissing/loki.lock" <<'EOF'
lockfile = 1
catalog = "http://127.0.0.1:1/index.tdm"

package "ghost" {
  version = "0.1.0"
  url     = "https://x/ghost.tgz"
  sha256  = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  tree    = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  require = []
}
EOF
out=$(cd "$work/outdatedmissing" && LOKI_STORE="$work/outdated-store" "$loki" outdated 2>&1)
status=$?
if [ "$status" -eq 1 ] \
   && printf '%s' "$out" | grep -q '^ghost 0.1.0 - direct (pinned) (not in catalog)$' \
   && printf '%s' "$out" | grep -q '^outdated: 1 package(s) missing from the catalog$'; then
  ok "outdated reports a locked package missing from the catalog"
else
  bad "outdated with a missing catalog package gave status $status" "$out"
fi

mkoutdated "$work/outdatednolock" outdatednolock
out=$(cd "$work/outdatednolock" && "$loki" outdated 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'loki outdated: loki.lock is missing; run `loki install`'; then
  ok "outdated names a missing loki.lock"
else
  bad "outdated with no lock gave status $status" "$out"
fi

mkoutdated "$work/outdatednone" outdatednone
printf 'catalog: "http://127.0.0.1:1/dead.tdm"\n' >> "$work/outdatednone/loki.toon"
printf 'lockfile = 1\ncatalog = "http://127.0.0.1:1/dead.tdm"\n' > "$work/outdatednone/loki.lock"
out=$(cd "$work/outdatednone" && "$loki" outdated 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^outdated: everything is current$'; then
  ok "outdated does not fetch the catalog when the lock has no packages"
else
  bad "outdated with no packages and a dead catalog gave status $status" "$out"
fi
out=$(cd "$work/outdatednone" && "$loki" outdated --json 2>/dev/null)
status=$?
if [ "$status" -eq 0 ] && [ "$out" = "[]" ]; then
  ok "outdated --json prints an empty array when the lock has no packages"
else
  bad "outdated --json with no packages gave status $status" "$out"
fi

mkoutdated "$work/outdateddead" outdateddead
printf 'catalog: "http://127.0.0.1:1/dead.tdm"\nrequire[1]{name,version}:\n  hello,0.1.0\n' >> "$work/outdateddead/loki.toon"
cat > "$work/outdateddead/loki.lock" <<'EOF'
lockfile = 1
catalog = "http://127.0.0.1:1/dead.tdm"

package "hello" {
  version = "0.1.0"
  url     = "https://x/hello.tgz"
  sha256  = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  tree    = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  require = []
}
EOF
out=$(cd "$work/outdateddead" && "$loki" outdated 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'loki outdated: could not fetch http://127.0.0.1:1/dead.tdm' \
   && printf '%s' "$out" | grep -q 'Connection refused'; then
  ok "outdated reports an unreachable catalog"
else
  bad "outdated with a dead catalog gave status $status" "$out"
fi

out=$(cd "$here" && "$loki" outdated 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^outdated: everything is current$'; then
  ok "outdated passes the repository's own lock"
else
  bad "outdated on the repository gave status $status" "$out"
fi

rm -rf "$work/outdated-store"

# --------------------------------------------------------------------- init

mkdir -p "$work/initroot"
out=$(cd "$work/initroot" && "$loki" init demo 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'created demo in ' \
   && printf '%s' "$out" | grep -q 'next: cd .*demo && loki build' \
   && [ -f "$work/initroot/demo/package.tdm" ] && [ -f "$work/initroot/demo/loki.toon" ] \
   && [ -f "$work/initroot/demo/src/main.tdm" ] && [ -f "$work/initroot/demo/.gitignore" ] \
   && grep -q '^name = "demo"$' "$work/initroot/demo/package.tdm" \
   && grep -q '^entry: src/main.tdm$' "$work/initroot/demo/loki.toon" \
   && grep -q 'kind: binary' "$work/initroot/demo/loki.toon" \
   && grep -q '^build/$' "$work/initroot/demo/.gitignore" \
   && grep -q '^\.loki/$' "$work/initroot/demo/.gitignore"; then
  ok "init scaffolds a binary package in a named directory"
else
  bad "init demo gave status $status" "$out"
fi

out=$(cd "$work/initroot/demo" && "$loki" fmt --check 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'loki.toon is formatted'; then
  ok "init writes a canonical loki.toon"
else
  bad "init manifest was not canonical (status $status)" "$out"
fi

out=$(cd "$work/initroot/demo" && "$loki" run 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'hello from demo'; then
  ok "the scaffolded binary builds and runs"
else
  bad "scaffolded binary run gave status $status" "$out"
fi

mkdir -p "$work/inithere"
out=$(cd "$work/inithere" && "$loki" init 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'created inithere in ' \
   && printf '%s' "$out" | grep -q 'next: loki build' \
   && grep -q '^name = "inithere"$' "$work/inithere/package.tdm" \
   && [ -f "$work/inithere/src/main.tdm" ]; then
  ok "init with no name uses the current directory's name"
else
  bad "init in the current directory gave status $status" "$out"
fi

mkdir -p "$work/initlib"
out=$(cd "$work/initlib" && "$loki" init --lib mylib 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ -f "$work/initlib/mylib/src/lib.tdm" ] \
   && grep -q '^entry: src/lib.tdm$' "$work/initlib/mylib/loki.toon" \
   && grep -q 'kind: library' "$work/initlib/mylib/loki.toon" \
   && ! grep -q 'roots' "$work/initlib/mylib/loki.toon" \
   && grep -q 'export fn hello' "$work/initlib/mylib/src/lib.tdm"; then
  ok "init --lib scaffolds a library package"
else
  bad "init --lib gave status $status" "$out"
fi
out=$(cd "$work/initlib/mylib" && "$loki" build 2>&1)
status=$?
if [ "$status" -eq 0 ]; then
  ok "the scaffolded library typechecks"
else
  bad "scaffolded library build gave status $status" "$out"
fi

mkdir -p "$work/initpath"
out=$(cd "$work/initpath" && "$loki" init nested/pkg 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ -f "$work/initpath/nested/pkg/package.tdm" ] \
   && grep -q '^name = "pkg"$' "$work/initpath/nested/pkg/package.tdm" \
   && printf '%s' "$out" | grep -q 'next: cd .*nested/pkg && loki build'; then
  ok "init accepts an explicit path and names the package after its directory"
else
  bad "init nested/pkg gave status $status" "$out"
fi

cp "$work/initroot/demo/package.tdm" "$work/initroot/demo.package.before"
out=$(cd "$work/initroot" && "$loki" init demo 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'package.tdm already exists; refusing to overwrite' \
   && cmp -s "$work/initroot/demo/package.tdm" "$work/initroot/demo.package.before"; then
  ok "init refuses to overwrite an existing package.tdm"
else
  bad "init over an existing package gave status $status" "$out"
fi

mkdir -p "$work/initonlytoon"
printf 'entry: src/main.tdm\ndeps: []\n' > "$work/initonlytoon/loki.toon"
out=$(cd "$work/initonlytoon" && "$loki" init 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'loki.toon already exists; refusing to overwrite'; then
  ok "init refuses to overwrite an existing loki.toon"
else
  bad "init over an existing loki.toon gave status $status" "$out"
fi

mkdir -p "$work/initonlysrc/src"
printf 'println("keep");\n' > "$work/initonlysrc/src/main.tdm"
out=$(cd "$work/initonlysrc" && "$loki" init 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'src/main.tdm already exists; refusing to overwrite'; then
  ok "init refuses to overwrite an existing source file"
else
  bad "init over an existing source gave status $status" "$out"
fi

mkdir -p "$work/initbad"
out=$(cd "$work/initbad" && "$loki" init "bad name" 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "not a package name"; then
  ok "init refuses a name that cannot be a package name"
else
  bad "init with a bad name gave status $status" "$out"
fi

mkdir -p "$work/initfile"
printf 'not a directory\n' > "$work/initfile/target"
out=$(cd "$work/initfile" && "$loki" init target 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'is not a directory'; then
  ok "init refuses a target that is a file"
else
  bad "init on a file target gave status $status" "$out"
fi

mkdir -p "$work/initignore"
printf 'custom\n' > "$work/initignore/.gitignore"
out=$(cd "$work/initignore" && "$loki" init 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ "$(cat "$work/initignore/.gitignore")" = "custom" ]; then
  ok "init leaves an existing .gitignore alone"
else
  bad "init with an existing .gitignore gave status $status" "$out"
fi

mkdir -p "$work/initnocompiler"
out=$(cd "$work/initnocompiler" && TANDEM=/nonexistent/tandem "$loki" init nocompiler 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ -f "$work/initnocompiler/nocompiler/package.tdm" ]; then
  ok "init does not need a compiler"
else
  bad "init with no compiler gave status $status" "$out"
fi

out=$(cd "$work/initroot" && "$loki" --dir "$work/initroot" init demo 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'already exists'; then
  ok "init honours --dir and refuses an existing package there"
else
  bad "init with --dir gave status $status" "$out"
fi

# --------------------------------------------------------------------- tree

out=$(cd "$work/ws/app" && "$loki" tree 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^app$' \
   && printf '%s' "$out" | grep -q '^  geometry  path ../geometry$' \
   && printf '%s' "$out" | grep -q '^  units  path ../units$' \
   && ! printf '%s' "$out" | grep -q '^orphan$'; then
  ok "tree prints the root and its path dependencies"
else
  bad "tree in app gave status $status" "$out"
fi

"$loki" add liba >/dev/null 2>&1
out=$(cd "$work/ws/app" && "$loki" tree 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^  liba 0.1.0  direct$' \
   && printf '%s' "$out" | grep -q '^    base 0.1.0  transitive$' \
   && printf '%s' "$out" | grep -q '^  geometry  path ../geometry$'; then
  ok "tree marks direct and transitive registry entries"
else
  bad "tree with liba gave status $status" "$out"
fi
"$loki" remove liba >/dev/null 2>&1

mv loki.lock loki.lock.hidden
out=$(cd "$work/ws/app" && "$loki" tree 2>&1)
status=$?
mv loki.lock.hidden loki.lock
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'loki.lock is missing'; then
  ok "tree names a missing loki.lock"
else
  bad "tree with no lock gave status $status" "$out"
fi

cp loki.toon loki.toon.before
set_require hello,0.2.0
out=$(cd "$work/ws/app" && "$loki" tree 2>&1)
status=$?
cp loki.toon.before loki.toon
rm -f loki.toon.before
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^  hello 0.2.0  direct (not locked)$'; then
  ok "tree marks a direct requirement that is not locked"
else
  bad "tree with an unlocked requirement gave status $status" "$out"
fi

mkdir -p "$work/treeapp/src"
printf 'name = "treeapp"\nloki = "loki.toon"\n' > "$work/treeapp/package.tdm"
printf 'entry: src/main.tdm\ndeps[1]: ../ws/geometry\nrequire[2]{name,version}:\n  a,0.1.0\n  b,0.1.0\n' > "$work/treeapp/loki.toon"
printf 'println("treeapp");\n' > "$work/treeapp/src/main.tdm"
cat > "$work/treeapp/loki.lock" <<EOF
lockfile = 1
catalog = ""

package "a" {
  version = "0.1.0"
  url     = "https://x/a-0.1.0.tar.gz"
  sha256  = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  tree    = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  require = [{ name = "base", version = "0.1.0" }]
}
package "b" {
  version = "0.1.0"
  url     = "https://x/b-0.1.0.tar.gz"
  sha256  = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
  tree    = "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
  require = [{ name = "base", version = "0.1.0" }]
}
package "base" {
  version = "0.1.0"
  url     = "https://x/base-0.1.0.tar.gz"
  sha256  = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
  tree    = "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"
  require = []
}
package "orphan" {
  version = "0.1.0"
  url     = "https://x/orphan-0.1.0.tar.gz"
  sha256  = "1111111111111111111111111111111111111111111111111111111111111111"
  tree    = "2222222222222222222222222222222222222222222222222222222222222222"
  require = []
}
path "geometry" { path = "../ws/geometry" }
EOF
out=$(cd "$work/treeapp" && "$loki" tree 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^  a 0.1.0  direct$' \
   && printf '%s' "$out" | grep -q '^    base 0.1.0  transitive$' \
   && printf '%s' "$out" | grep -q '^    base 0.1.0  transitive (seen)$' \
   && printf '%s' "$out" | grep -q '^  geometry  path ../ws/geometry$' \
   && printf '%s' "$out" | grep -q '^orphan$' \
   && printf '%s' "$out" | grep -q '^  orphan 0.1.0  orphan$'; then
  ok "tree marks shared entries and orphans"
else
  bad "tree in treeapp gave status $status" "$out"
fi

mkdir -p "$work/treecycle/src"
printf 'name = "treecycle"\nloki = "loki.toon"\n' > "$work/treecycle/package.tdm"
printf 'entry: src/main.tdm\ndeps: []\nrequire[1]{name,version}:\n  a,0.1.0\n' > "$work/treecycle/loki.toon"
printf 'println("treecycle");\n' > "$work/treecycle/src/main.tdm"
cat > "$work/treecycle/loki.lock" <<EOF
lockfile = 1
catalog = ""

package "a" {
  version = "0.1.0"
  url     = "https://x/a-0.1.0.tar.gz"
  sha256  = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  tree    = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  require = [{ name = "b", version = "0.1.0" }]
}
package "b" {
  version = "0.1.0"
  url     = "https://x/b-0.1.0.tar.gz"
  sha256  = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
  tree    = "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
  require = [{ name = "a", version = "0.1.0" }]
}
path "ghost" { path = "../ghost" }
EOF
out=$(cd "$work/treecycle" && "$loki" tree 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^      a 0.1.0  transitive (cycle)$' \
   && printf '%s' "$out" | grep -q '^  ghost  path ../ghost  orphan$'; then
  ok "tree marks cycles and orphan path entries"
else
  bad "tree in treecycle gave status $status" "$out"
fi

mkdir -p "$work/treepath/src"
printf 'name = "treepath"\nloki = "loki.toon"\n' > "$work/treepath/package.tdm"
printf 'entry: src/main.tdm\ndeps[1]: ../ws/geometry\n' > "$work/treepath/loki.toon"
printf 'println("treepath");\n' > "$work/treepath/src/main.tdm"
printf 'lockfile = 1\ncatalog = ""\n' > "$work/treepath/loki.lock"
out=$(cd "$work/treepath" && "$loki" tree 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '^  geometry  path ../ws/geometry (not locked)$'; then
  ok "tree marks a path dependency that is not locked"
else
  bad "tree in treepath gave status $status" "$out"
fi

# ------------------------------------------------------ rolling release: update

case "$(uname -s)/$(uname -m)" in
  Linux/x86_64) utarget=linux-x86_64 ;;
  Darwin/arm64) utarget=macos-arm64 ;;
  Darwin/x86_64) utarget=macos-x86_64 ;;
  *) utarget=unknown ;;
esac

uversion=$("$loki" --version | sed -n "s/^loki \([0-9][^ ]*\) .*/\1/p")

printf '0000000000000000000000000000000000000000\n' > "$work/rolling/build.txt"
out=$("$loki" list 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'run `loki update`'; then
  ok "an outdated loki refuses a command and names the fix (loki update)"
else
  bad "outdated loki gave status $status" "$out"
fi
out=$("$loki" --version 2>&1)
if [ $? -eq 0 ] && printf '%s' "$out" | grep -q "$build_id"; then
  ok "an outdated loki still answers --version with its build"
else
  bad "--version failed on an outdated binary" "$out"
fi
out=$("$loki" update 4.12.0 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'no version to pin'; then
  ok "loki update refuses a version: the release is rolling"
else
  bad "loki update with a version gave status $status" "$out"
fi

cp "$loki" "$work/loki-copy"
mkdir -p "$work/rolling/package"
cp "$loki" "$work/rolling/package/loki"
( cd "$work/rolling" && tar -czf "loki-$uversion-$utarget.tar.gz" -C package loki )
( cd "$work/rolling" && printf '0000000000000000000000000000000000000000000000000000000000000000  loki-%s-%s.tar.gz\n' "$uversion" "$utarget" > SHA256SUMS )
out=$(LOKI_UPDATE_SITE="$LOKI_UPDATE_SITE" "$work/loki-copy" update 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'checksum mismatch' && cmp -s "$work/loki-copy" "$loki"; then
  ok "loki update refuses an archive whose sha256 does not match SHA256SUMS and leaves the binary alone"
else
  bad "checksum mismatch on update gave status $status" "$out"
fi

( cd "$work/rolling" && printf 'abc  loki-%s-%s.tar.gz\n' "$uversion" "$utarget" > SHA256SUMS )
out=$(LOKI_UPDATE_SITE="$LOKI_UPDATE_SITE" "$work/loki-copy" update 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'malformed sha256' && cmp -s "$work/loki-copy" "$loki"; then
  ok "loki update refuses a malformed SHA256SUMS digest"
else
  bad "malformed SHA256SUMS on update gave status $status" "$out"
fi

( cd "$work/rolling" && ln -sf /etc/passwd package/leak && tar -czf "loki-$uversion-$utarget.tar.gz" -C package loki leak && sha256sum "loki-$uversion-$utarget.tar.gz" > SHA256SUMS )
out=$(LOKI_UPDATE_SITE="$LOKI_UPDATE_SITE" "$work/loki-copy" update 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'not a regular file or directory' && cmp -s "$work/loki-copy" "$loki"; then
  ok "loki update refuses an archive holding a symlink and leaves the binary alone"
else
  bad "symlink archive on update gave status $status" "$out"
fi
rm -f "$work/rolling/package/leak"
( cd "$work/rolling" && tar -czf "loki-$uversion-$utarget.tar.gz" -C package loki && sha256sum "loki-$uversion-$utarget.tar.gz" > SHA256SUMS )
out=$(LOKI_UPDATE_SITE="$LOKI_UPDATE_SITE" "$work/loki-copy" update 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'updated loki' && cmp -s "$work/loki-copy" "$loki"; then
  ok "loki update verifies, smoke-tests and swaps in the latest binary"
else
  bad "loki update gave status $status" "$out"
fi
printf '%s\n' "$build_id" > "$work/rolling/build.txt"
out=$(LOKI_UPDATE_SITE="$LOKI_UPDATE_SITE" "$work/loki-copy" tandem current 2>&1)
status=$?
if [ "$status" -eq 0 ]; then
  ok "the swapped binary runs and is current again"
else
  bad "the updated binary was not current (status $status)" "$out"
fi

# ----------------------------------------------------- rolling release: upgrade

out=$("$loki" upgrade 4.12.0 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'no version to pin'; then
  ok "loki upgrade refuses a version: the release is rolling"
else
  bad "loki upgrade with a version gave status $status" "$out"
fi

cp "$loki" "$work/loki-upgrade"
printf '0000000000000000000000000000000000000000\n' > "$work/rolling/build.txt"
( cd "$work/rolling" && printf 'abc  loki-%s-%s.tar.gz\n' "$uversion" "$utarget" > SHA256SUMS )
out=$(LOKI_UPDATE_SITE="$LOKI_UPDATE_SITE" "$work/loki-upgrade" upgrade 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'malformed sha256' && cmp -s "$work/loki-upgrade" "$loki"; then
  ok "loki upgrade refuses a malformed SHA256SUMS digest and leaves the binary alone"
else
  bad "malformed SHA256SUMS on upgrade gave status $status" "$out"
fi

( cd "$work/rolling" && printf '0000000000000000000000000000000000000000000000000000000000000000  loki-%s-%s.tar.gz\n' "$uversion" "$utarget" > SHA256SUMS )
out=$(LOKI_UPDATE_SITE="$LOKI_UPDATE_SITE" "$work/loki-upgrade" upgrade 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'checksum mismatch' && cmp -s "$work/loki-upgrade" "$loki"; then
  ok "loki upgrade refuses an archive whose sha256 does not match SHA256SUMS and leaves the binary alone"
else
  bad "checksum mismatch on upgrade gave status $status" "$out"
fi

( cd "$work/rolling" && sha256sum "loki-$uversion-$utarget.tar.gz" > SHA256SUMS )
out=$(LOKI_UPDATE_SITE="$LOKI_UPDATE_SITE" "$work/loki-upgrade" upgrade 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'updated loki' && cmp -s "$work/loki-upgrade" "$loki"; then
  ok "loki upgrade verifies, smoke-tests and swaps in the latest binary"
else
  bad "loki upgrade gave status $status" "$out"
fi
printf '%s\n' "$build_id" > "$work/rolling/build.txt"
out=$(LOKI_UPDATE_SITE="$LOKI_UPDATE_SITE" "$work/loki-upgrade" upgrade 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'loki is current'; then
  ok "loki upgrade reports when the binary is already current"
else
  bad "loki upgrade on a current binary gave status $status" "$out"
fi

# -------------------------------------------------- Tandem versions: the manager

case "$(uname -s)/$(uname -m)" in
  Linux/x86_64) ttarget=linux-x86_64 ;;
  Darwin/arm64) ttarget=macos-arm64 ;;
  Darwin/x86_64) ttarget=macos-x86_64 ;;
  *) ttarget=unknown ;;
esac
export LOKI_TANDEM_SITE="http://127.0.0.1:$port/tandem"
export LOKI_TANDEM_API="http://127.0.0.1:$port/tandem/latest.json"
real_tandem=${TANDEM:-$(command -v tandem)}

mkfake() {
  v=$1
  mode=${2:-good}
  dir="$work/repo/tandems/$v"
  mkdir -p "$dir/bin" "$dir/runtime"
  if [ "$mode" = "wrong" ]; then
    printf '#!/bin/sh\nif [ "$1" = "--version" ]; then echo "tandem 4.12.0"; exit 0; fi\nexit 1\n' > "$dir/bin/tandem"
  elif [ "$mode" = "symlink" ]; then
    printf '#!/bin/sh\nif [ "$1" = "--version" ]; then echo "tandem %s"; exit 0; fi\nexit 1\n' "$v" > "$dir/bin/tandem"
    ln -s /etc/passwd "$dir/runtime/leak"
  elif [ "$mode" = "rtfile" ]; then
    printf '#!/bin/sh\nif [ "$1" = "--version" ]; then echo "tandem %s"; exit 0; fi\nexit 1\n' "$v" > "$dir/bin/tandem"
    rm -rf "$dir/runtime"
    printf 'not a directory\n' > "$dir/runtime"
  elif [ "$v" = "4.13.0" ]; then
    printf '#!/bin/sh\nif [ "$1" = "--version" ]; then echo "tandem %s"; exit 0; fi\nprintf "%%s\\n" "$*" >> "%s"\nTANDEM_RUNTIME="%s/runtime"; export TANDEM_RUNTIME\nexec "%s" "$@"\n' "$v" "$work/tandem-4.13.0-used" "$(cd "$(dirname "$real_tandem")/.." && pwd)" "$real_tandem" > "$dir/bin/tandem"
  else
    printf '#!/bin/sh\nif [ "$1" = "--version" ]; then echo "tandem %s"; exit 0; fi\necho "tandem %s cannot build" >&2; exit 1\n' "$v" "$v" > "$dir/bin/tandem"
  fi
  chmod 755 "$dir/bin/tandem"
  if [ -d "$dir/runtime" ]; then printf 'runtime for %s\n' "$v" > "$dir/runtime/README"; fi
  mkdir -p "$work/repo/tandem/v$v"
  ( cd "$work/repo/tandems" && tar -czf "$work/repo/tandem/v$v/tandem-$v-$ttarget.tar.gz" -C "$v" bin runtime )
  ( cd "$work/repo/tandem/v$v" && sha256sum "tandem-$v-$ttarget.tar.gz" > SHA256SUMS )
}
mkfake 4.13.0
mkfake 4.11.0
mkfake 4.14.0 wrong
mkfake 4.15.0 symlink
mkfake 4.16.0 rtfile
mkfake 4.17.0
( cd "$work/repo/tandem/v4.17.0" && printf 'abc  tandem-4.17.0-%s.tar.gz\n' "$ttarget" > SHA256SUMS )
printf '{"tag_name":"v4.13.0"}\n' > "$work/repo/tandem/latest.json"

out=$("$loki" tandem install 4.13.0 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ -x "$LOKI_HOME/tandem/4.13.0/bin/tandem" ] \
   && "$LOKI_HOME/tandem/4.13.0/bin/tandem" --version | grep -q 'tandem 4.13.0'; then
  ok "tandem install downloads, verifies and installs 4.13.0 with a launcher"
else
  bad "tandem install 4.13.0 gave status $status" "$out"
fi
out=$("$loki" tandem install 4.14.0 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'did not answer `--version` with 4.14.0' && [ ! -d "$LOKI_HOME/tandem/4.14.0" ]; then
  ok "tandem install refuses an archive whose binary reports another version"
else
  bad "wrong-version tandem install gave status $status" "$out"
fi
out=$("$loki" tandem install 4.15.0 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'not a regular file or directory' && [ ! -d "$LOKI_HOME/tandem/4.15.0" ]; then
  ok "tandem install refuses an archive holding a symlink"
else
  bad "symlink tandem archive gave status $status" "$out"
fi
out=$("$loki" tandem install 4.16.0 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'runtime is not a directory' && [ ! -d "$LOKI_HOME/tandem/4.16.0" ]; then
  ok "tandem install refuses an archive whose runtime is not a directory"
else
  bad "runtime-file tandem archive gave status $status" "$out"
fi
out=$("$loki" tandem install 4.17.0 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'malformed sha256' && [ ! -d "$LOKI_HOME/tandem/4.17.0" ]; then
  ok "tandem install refuses a malformed SHA256SUMS digest"
else
  bad "malformed tandem SHA256SUMS gave status $status" "$out"
fi
rm -rf "$LOKI_HOME/tandem/4.13.0"
mkdir -p "$LOKI_HOME/tandem/4.13.0"
out=$("$loki" tandem install 4.13.0 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ -x "$LOKI_HOME/tandem/4.13.0/bin/tandem" ] \
   && "$LOKI_HOME/tandem/4.13.0/bin/tandem" --version | grep -q 'tandem 4.13.0'; then
  ok "tandem install repairs an incomplete installation"
else
  bad "incomplete tandem install repair gave status $status" "$out"
fi
quoted_home="$work/loki 'home"
out=$(LOKI_HOME="$quoted_home" "$loki" tandem install 4.13.0 2>&1)
status=$?
if [ "$status" -eq 0 ] && "$quoted_home/tandem/4.13.0/bin/tandem" --version | grep -q 'tandem 4.13.0'; then
  ok "the tandem launcher works from a LOKI_HOME with a space and a quote"
else
  bad "quoted LOKI_HOME install gave status $status" "$out"
fi
out=$("$loki" tandem install latest 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ -x "$LOKI_HOME/tandem/4.13.0/bin/tandem" ]; then
  ok "tandem install latest resolves the latest release and is idempotent"
else
  bad "tandem install latest gave status $status" "$out"
fi
out=$("$loki" tandem install 4.11.0 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ -x "$LOKI_HOME/tandem/4.11.0/bin/tandem" ]; then
  ok "tandem install accepts an older release that predates loki support"
else
  bad "tandem install 4.11.0 gave status $status" "$out"
fi
out=$("$loki" tandem list 2>&1)
if printf '%s' "$out" | grep -q '4.13.0' && printf '%s' "$out" | grep -q '4.11.0'; then
  ok "tandem list shows both installed versions"
else
  bad "tandem list" "$out"
fi
out=$("$loki" tandem use 4.13.0 2>&1)
if [ $? -eq 0 ] && [ "$(cat .tandem-version 2>/dev/null)" = "4.13.0" ]; then
  ok "tandem use writes .tandem-version in the project"
else
  bad "tandem use 4.13.0" "$out"
fi
out=$(TANDEM= "$loki" tandem current 2>&1)
if printf '%s' "$out" | grep -q '4.13.0 (project'; then
  ok "tandem current reports the project version"
else
  bad "tandem current with a project file" "$out"
fi
out=$(TANDEM= "$loki" build -j2 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'Finished dev' \
   && [ -f "$work/tandem-4.13.0-used" ] && grep -q '^build ' "$work/tandem-4.13.0-used"; then
  ok "a build uses the project-selected tandem from .tandem-version"
else
  bad "build with the project-selected tandem gave status $status" "$out"
fi
rm -f .tandem-version
mkdir -p src/sub
out=$(cd src/sub && "$loki" tandem use 4.13.0 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ "$(cat .tandem-version 2>/dev/null)" = "4.13.0" ] && [ ! -e src/sub/.tandem-version ]; then
  ok "tandem use from a subdirectory writes .tandem-version at the project root"
else
  bad "tandem use from a subdirectory gave status $status" "$out"
fi
out=$(TANDEM= "$loki" tandem current 2>&1)
if printf '%s' "$out" | grep -q '4.13.0 (project'; then
  ok "tandem current sees the project file written from a subdirectory"
else
  bad "tandem current after subdirectory use" "$out"
fi
rmdir src/sub 2>/dev/null || true
rm -f "$work/package.tdm" "$work/.tandem-version"
mkdir -p "$work/nopkg"
out=$(cd "$work/nopkg" && "$loki" tandem use 4.13.0 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ "$(cat "$work/nopkg/.tandem-version" 2>/dev/null)" = "4.13.0" ]; then
  ok "tandem use outside a package writes .tandem-version in the current directory"
else
  bad "tandem use outside a package gave status $status" "$out"
fi
out=$(TANDEM=/nonexistent/tandem "$loki" tandem current 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'TANDEM=/nonexistent/tandem did not answer --version'; then
  ok "tandem current names a TANDEM path that cannot be run"
else
  bad "tandem current with a missing TANDEM gave status $status" "$out"
fi
out=$(TANDEM=/nonexistent/tandem "$loki" build -j2 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'TANDEM=/nonexistent/tandem did not answer --version'; then
  ok "build names a TANDEM path that cannot be run"
else
  bad "build with a missing TANDEM gave status $status" "$out"
fi
rm -f .tandem-version
out=$("$loki" tandem use 4.11.0 2>&1)
out=$(TANDEM= "$loki" build -j2 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'older than the 4.12.0' && printf '%s' "$out" | grep -q '4.11.0'; then
  ok "loki refuses to build with a tandem older than the 4.12.0 it supports"
else
  bad "build with old tandem gave status $status" "$out"
fi
out=$(TANDEM= "$loki" tandem current 2>&1)
if printf '%s' "$out" | grep -q '4.11.0'; then
  ok "an old tandem stays selected and reportable for its own commands"
else
  bad "tandem current with old tandem" "$out"
fi
rm -f .tandem-version
out=$("$loki" tandem default 4.13.0 2>&1)
if [ $? -eq 0 ] && [ "$(cat "$LOKI_HOME/tandem/default" 2>/dev/null)" = "4.13.0" ]; then
  ok "tandem default writes the installed default"
else
  bad "tandem default 4.13.0" "$out"
fi
out=$(TANDEM= "$loki" tandem current 2>&1)
if printf '%s' "$out" | grep -q '4.13.0 (default)'; then
  ok "tandem current falls back to the default"
else
  bad "tandem current with a default" "$out"
fi
out=$("$loki" tandem uninstall 4.11.0 2>&1)
if [ $? -eq 0 ] && [ ! -d "$LOKI_HOME/tandem/4.11.0" ]; then
  ok "tandem uninstall removes an installed version"
else
  bad "tandem uninstall 4.11.0" "$out"
fi
out=$("$loki" tandem use 9.9.9 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'is not installed'; then
  ok "tandem use refuses a version that is not installed"
else
  bad "tandem use 9.9.9 gave status $status" "$out"
fi

# -------------------------------------------------------------------- publish

mkdir -p "$work/pub/src" "$work/pub/tests"
printf 'name = "pub"\nsource = "octocat/pub"\nloki = "loki.toon"\n' > "$work/pub/package.tdm"
printf 'entry: src/lib.tdm\ndeps: []\n' > "$work/pub/loki.toon"
printf 'export fn pub(): f64 { return 1; }\n' > "$work/pub/src/lib.tdm"
printf 'assert(1 === 1);\n' > "$work/pub/tests/one.tdm"

out=$(cd "$work/pub" && "$loki" publish 0.2.0 --dry-run 2>&1)
status=$?
tarfile=$(printf '%s\n' "$out" | sed -n 's/^ *tarball  //p')
said=$(printf '%s\n' "$out" | sed -n 's/^ *sha256   //p')
actual=""
if [ -n "$tarfile" ] && [ -f "$tarfile" ]; then actual=$(sha256sum "$tarfile" | cut -d' ' -f1); fi
if [ "$status" -eq 0 ] && [ -n "$said" ] && [ "$said" = "$actual" ]; then
  ok "publish --dry-run states the sha256 of the tarball it built"
else
  bad "publish --dry-run gave status $status, said '$said', file '$actual'" "$out"
fi
if printf '%s' "$out" | grep -q "pub 0.2.0 https://raw.githubusercontent.com/Unanimous-Inc/packages/main/dist/pub-0.2.0.tar.gz $actual"; then
  ok "publish --dry-run prints the index line with the hash filled in"
else
  bad "publish --dry-run printed no index line" "$out"
fi
if [ -n "$tarfile" ] && tar -tzf "$tarfile" | grep -qx 'package.tdm' && tar -tzf "$tarfile" | grep -qx 'loki.toon' && tar -tzf "$tarfile" | grep -qx 'src/lib.tdm'; then
  ok "publish --dry-run tarball has package.tdm, loki.toon and src/ at the top level"
else
  bad "publish --dry-run tarball layout" "$(tar -tzf "$tarfile" 2>&1)"
fi
if [ -n "$tarfile" ]; then rm -rf "$(dirname "$tarfile")"; fi

mkdir -p "$work/ghbin" "$work/ghinputs"
cat > "$work/ghbin/gh" <<'GH'
#!/bin/sh
printf '%s\n' "$*" >> "$GH_LOG"
last=""
for a in "$@"; do
  if [ "$last" = "--input" ]; then cp "$a" "$GH_INPUTS/input-$(wc -l < "$GH_LOG").json"; fi
  last="$a"
done
if [ "$1" = "auth" ]; then exit 0; fi
if [ "$1" = "repo" ]; then printf '%s\n' "$2 ok"; exit 0; fi
if [ "$1" = "api" ]; then
  shift
  case "$1" in
    user) printf 'octocat\n'; exit 0 ;;
    repos/octocat/packages) exit 0 ;;
    repos/octocat/packages/contents/index.tdm*) cat "$GH_INDEX"; exit 0 ;;
    repos/octocat/packages/contents/claims.tdm*) cat "$GH_CLAIMS"; exit 0 ;;
    repos/octocat/packages/git/ref/heads/main) printf 'basesha\n'; exit 0 ;;
    repos/octocat/packages/git/commits/basesha) printf 'basetree\n'; exit 0 ;;
    repos/octocat/packages/git/blobs) printf 'blob%06d\n' "$(wc -l < "$GH_LOG")"; exit 0 ;;
    repos/octocat/packages/git/trees) printf 'treesha\n'; exit 0 ;;
    repos/octocat/packages/git/commits) printf 'commitsha\n'; exit 0 ;;
    repos/octocat/packages/git/refs) printf 'refs/heads/ok\n'; exit 0 ;;
    repos/Unanimous-Inc/packages/pulls) printf 'https://github.com/Unanimous-Inc/packages/pull/7\n'; exit 0 ;;
  esac
fi
printf 'stub gh: unexpected %s\n' "$*" >&2
exit 1
GH
chmod +x "$work/ghbin/gh"
export GH_LOG="$work/gh.log" GH_INPUTS="$work/ghinputs"
export GH_INDEX="$work/gh-index.tdm" GH_CLAIMS="$work/gh-claims.tdm"
printf '# index\n' > "$GH_INDEX"
printf '# claims\n' > "$GH_CLAIMS"
: > "$GH_LOG"

out=$(cd "$work/pub" && PATH="$work/ghbin:$PATH" "$loki" publish 0.2.0 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'pull/7' \
   && grep -q 'repos/Unanimous-Inc/packages/pulls' "$GH_LOG" \
   && grep -q 'head=octocat:publish/pub-0.2.0' "$GH_LOG"; then
  ok "publish opens the catalog pull request from a branch of the fork"
else
  bad "publish with a stub gh gave status $status" "$out; $(cat "$GH_LOG")"
fi
i=0
for b64 in $(grep 'git/blobs' "$GH_LOG" | sed 's/.*content=//; s/ -q .*//'); do
  i=$((i + 1))
  printf '%s' "$b64" | base64 -d > "$work/blob$i" 2>/dev/null
done
if grep -q '^pub 0.2.0 https://raw.githubusercontent.com/Unanimous-Inc/packages/main/dist/pub-0.2.0.tar.gz [0-9a-f]\{64\}$' "$work/blob2" 2>/dev/null; then
  ok "publish puts the index line with the hash in the commit"
else
  bad "publish wrote no index line" "$(cat "$work/blob2" 2>/dev/null)"
fi
if grep -q '^pub octocat/pub$' "$work/blob3" 2>/dev/null; then
  ok "publish claims a new name in claims.tdm"
else
  bad "publish wrote no claim line" "$(cat "$work/blob3" 2>/dev/null)"
fi
if grep -q 'dist/pub-0.2.0.tar.gz' "$work"/ghinputs/*.json 2>/dev/null; then
  ok "publish adds the tarball to the commit tree"
else
  bad "publish tree names no dist file" "$(cat "$work"/ghinputs/*.json 2>/dev/null)"
fi

mkdir -p "$work/hello/src"
printf 'name = "hello"\nsource = "someone/else"\nloki = "loki.toon"\n' > "$work/hello/package.tdm"
printf 'entry: src/lib.tdm\ndeps: []\n' > "$work/hello/loki.toon"
printf 'export fn hi(): string { return "hi"; }\n' > "$work/hello/src/lib.tdm"
printf '# claims\nhello octocat/hello\n' > "$GH_CLAIMS"
printf '# index\n' > "$GH_INDEX"
out=$(cd "$work/hello" && PATH="$work/ghbin:$PATH" "$loki" publish 0.1.0 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'owned by octocat/hello'; then
  ok "publish refuses a name claimed by another repository"
else
  bad "publish claim conflict gave status $status" "$out"
fi

printf 'name = "hello"\nsource = "octocat/hello"\nloki = "loki.toon"\n' > "$work/hello/package.tdm"
printf '# claims\nhello octocat/hello\n' > "$GH_CLAIMS"
printf '# index\nhello 0.1.0 https://x/hello-0.1.0.tar.gz 0000000000000000000000000000000000000000000000000000000000000000\n' > "$GH_INDEX"
out=$(cd "$work/hello" && PATH="$work/ghbin:$PATH" "$loki" publish 0.1.0 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'already published'; then
  ok "publish refuses a version that is already in the index"
else
  bad "publish duplicate version gave status $status" "$out"
fi

printf 'name = "nosrc"\nloki = "loki.toon"\n' > "$work/hello/package.tdm"
out=$(cd "$work/hello" && "$loki" publish 0.1.0 --dry-run 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'declares no source'; then
  ok "publish refuses a manifest with no source"
else
  bad "publish without source gave status $status" "$out"
fi



# ------------------------------------------------------- publish, end to end

# Publish a package, serve the exact tarball and catalog line it produced, and
# install it into a clean store through the same fetch path a consumer uses.
out=$(cd "$work/pub" && "$loki" publish 0.2.0 --dry-run 2>&1)
status=$?
pubtar=$(printf '%s\n' "$out" | sed -n 's/^ *tarball  //p' | head -1)
pubsha=$(printf '%s\n' "$out" | sed -n 's/^ *sha256   //p' | head -1)
if [ "$status" -eq 0 ] && [ -n "$pubtar" ] && [ -f "$pubtar" ] && [ -n "$pubsha" ] \
   && [ "$(sha256sum "$pubtar" | cut -d' ' -f1)" = "$pubsha" ]; then
  ok "publish builds a tarball whose sha256 it reports"
else
  bad "publish dry-run build gave status $status" "$out"
fi
cp "$pubtar" "$work/repo/pub-0.2.0.tar.gz"
rm -rf "$(dirname "$pubtar")"
printf 'pub 0.2.0 http://127.0.0.1:%s/pub-0.2.0.tar.gz %s\n' "$port" "$pubsha" > "$work/repo/pubindex.tdm"
mkdir -p "$work/pubconsumer/src"
printf 'name = "pubconsumer"\nloki = "loki.toon"\n' > "$work/pubconsumer/package.tdm"
printf 'entry: src/main.tdm\ndeps: []\ncatalog: "http://127.0.0.1:%s/pubindex.tdm"\nrequire[1]{name,version}:\n  pub,0.2.0\n' "$port" > "$work/pubconsumer/loki.toon"
printf 'import { pub } from "pub";\nprintln(pub());\n' > "$work/pubconsumer/src/main.tdm"
out=$(cd "$work/pubconsumer" && LOKI_HOME="$work/pub-home" "$loki" install 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ -f "$work/pub-home/store/$pubsha/package.tdm" ] \
   && [ -f "$work/pubconsumer/.loki/lib/pub/package.tdm" ] \
   && [ ! -e "$work/pubconsumer/vendor" ]; then
  ok "a published tarball installs into a clean store and link farm"
else
  bad "publish end-to-end install gave status $status" "$out"
fi
out=$(cd "$work/pubconsumer" && LOKI_HOME="$work/pub-home" "$loki" build 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'Finished dev'; then
  ok "the installed published package builds through its link-farm shim"
else
  bad "published package build gave status $status" "$out"
fi

zeroes=$(python3 -c 'print("0" * 64)')
printf 'pub 0.2.0 http://127.0.0.1:%s/pub-0.2.0.tar.gz %s\n' "$port" "$zeroes" > "$work/repo/pubindex-bad.tdm"
mkdir -p "$work/pubtamper/src"
printf 'name = "pubtamper"\nloki = "loki.toon"\n' > "$work/pubtamper/package.tdm"
printf 'entry: src/main.tdm\ndeps: []\ncatalog: "http://127.0.0.1:%s/pubindex-bad.tdm"\nrequire[1]{name,version}:\n  pub,0.2.0\n' "$port" > "$work/pubtamper/loki.toon"
printf 'println("tamper");\n' > "$work/pubtamper/src/main.tdm"
out=$(cd "$work/pubtamper" && LOKI_HOME="$work/pubtamper-home" "$loki" install 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'checksum mismatch' \
   && [ ! -d "$work/pubtamper-home/store/$pubsha" ]; then
  ok "a catalog line whose digest differs from the published tarball is refused before unpacking"
else
  bad "tampered published digest gave status $status" "$out"
fi

mkdir -p "$work/pubver/src"
printf 'name = "pubver"\nversion = "0.1.0"\nsource = "octocat/pubver"\nloki = "loki.toon"\n' > "$work/pubver/package.tdm"
printf 'entry: src/lib.tdm\ndeps: []\n' > "$work/pubver/loki.toon"
printf 'export fn versioned(): string { return "v"; }\n' > "$work/pubver/src/lib.tdm"
out=$(cd "$work/pubver" && "$loki" publish 0.2.0 --dry-run 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "does not match package.tdm's version 0.1.0"; then
  ok "publish refuses a version that disagrees with package.tdm"
else
  bad "publish version mismatch gave status $status" "$out"
fi

mkdir -p "$work/pubsym/src"
printf 'name = "pubsym"\nsource = "octocat/pubsym"\nloki = "loki.toon"\n' > "$work/pubsym/package.tdm"
printf 'entry: src/lib.tdm\ndeps: []\n' > "$work/pubsym/loki.toon"
printf 'export fn sym(): string { return "sym"; }\n' > "$work/pubsym/src/lib.tdm"
ln -s /etc/passwd "$work/pubsym/src/leak"
out=$(cd "$work/pubsym" && "$loki" publish 0.1.0 --dry-run 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'not a regular file or directory'; then
  ok "publish refuses to build a tarball holding a symlink"
else
  bad "publish with a symlink gave status $status" "$out"
fi

# ------------------------------------------------------------ bare deps entries

# A bare `deps` entry names an installed package, resolved the way the compiler
# resolves a bare import: vendor/<name> beside the package upward, or the loki
# prefix. This project's dependency sits in its own vendor directory.
mkdir -p "$work/bareapp/vendor/greeter/src"
printf 'name = "greeter"\nloki = "loki.toon"\n' > "$work/bareapp/vendor/greeter/package.tdm"
printf 'entry: src/lib.tdm\ndeps: []\n' > "$work/bareapp/vendor/greeter/loki.toon"
printf 'export fn hi(): string { return "hi"; }\n' > "$work/bareapp/vendor/greeter/src/lib.tdm"
printf 'name = "bareapp"\nloki = "loki.toon"\n' > "$work/bareapp/package.tdm"
printf 'entry: main.tdm\ndeps[1]: greeter\n' > "$work/bareapp/loki.toon"
printf 'import { hi } from "greeter";\nprintln(hi());\n' > "$work/bareapp/main.tdm"
if [ "$bare_supported" -eq 1 ]; then
  out=$(cd "$work/bareapp" && "$loki" build 2>&1)
  status=$?
  if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q "Finished dev"; then
    ok "a bare deps entry resolves through the loader path"
  else
    bad "bare deps entry gave status $status" "$out"
  fi
else
  skip "a bare deps entry resolves through the loader path" "the selected tandem lacks bare package resolution (#588/#665)"
fi

# -------------------------------------------- the selected compiler version

compver_real=${TANDEM:-$(command -v tandem)}
mkcompver() {
  mkdir -p "$work/$1/bin"
  printf '#!/bin/sh\nif [ "$1" = "--version" ]; then echo "tandem %s"; exit 0; fi\nTANDEM_RUNTIME="%s/runtime"; export TANDEM_RUNTIME\nexec "%s" "$@"\n' \
    "$2" "$(cd "$(dirname "$compver_real")/.." && pwd)" "$compver_real" > "$work/$1/bin/tandem"
  chmod 755 "$work/$1/bin/tandem"
}
mkcompver cv-4.13.1 4.13.1
mkcompver cv-4.13.2 4.13.2
mkdir -p "$work/compver/src"
printf 'name = "compver"\nloki = "loki.toon"\n' > "$work/compver/package.tdm"
printf 'entry: src/main.tdm\ndeps: []\n' > "$work/compver/loki.toon"
printf 'println("compver");\n' > "$work/compver/src/main.tdm"

out=$(cd "$work/compver" && TANDEM="$work/cv-4.13.1/bin/tandem" "$loki" build 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '1 units: 1 rebuilt'; then
  ok "a clean build with one compiler version builds the unit"
else
  bad "clean build with compiler 4.13.1 gave status $status" "$out"
fi

out=$(cd "$work/compver" && TANDEM="$work/cv-4.13.1/bin/tandem" "$loki" build 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'nothing to do'; then
  ok "the same compiler version with unchanged sources rebuilds nothing"
else
  bad "second build with the same compiler version gave status $status" "$out"
fi

out=$(cd "$work/compver" && TANDEM="$work/cv-4.13.2/bin/tandem" "$loki" build 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '1 units: 1 rebuilt'; then
  ok "switching the selected compiler version rebuilds the unit"
else
  bad "build with compiler 4.13.2 gave status $status" "$out"
fi

out=$(cd "$work/compver" && TANDEM="$work/cv-4.13.1/bin/tandem" "$loki" run 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '1 units: 1 rebuilt' \
   && printf '%s' "$out" | grep -q 'compver'; then
  ok "run rebuilds and runs after the selected compiler version changes"
else
  bad "run with compiler 4.13.1 gave status $status" "$out"
fi

out=$(cd "$work/compver" && TANDEM="$work/cv-4.13.2/bin/tandem" "$loki" check 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '1 units: 1 rebuilt'; then
  ok "check builds its check unit with the selected compiler version"
else
  bad "check with compiler 4.13.2 gave status $status" "$out"
fi

out=$(cd "$work/compver" && TANDEM="$work/cv-4.13.1/bin/tandem" "$loki" check 2>&1)
status=$?
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q '1 units: 1 rebuilt'; then
  ok "check rebuilds its unit after the selected compiler version changes"
else
  bad "check with compiler 4.13.1 gave status $status" "$out"
fi

# ----------------------------------------------------------------- the result

printf '\n%d case(s), %d failure(s)\n' "$count" "$fails"
[ "$fails" -eq 0 ]
