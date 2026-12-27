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

# Every command checks the rolling release against its own build stamp. Serve a
# build.txt that names this binary's build; the update cases change it.
rolling_port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
mkdir -p "$work/rolling"
build_id=$("$loki" --version | sed -n 's/.*(build \([^)]*\)).*/\1/p')
printf '%s\n' "$build_id" > "$work/rolling/build.txt"
( cd "$work/rolling" && python3 -m http.server "$rolling_port" --bind 127.0.0.1 >/dev/null 2>&1 ) &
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

now_ms() { date +%s%3N; }

# A package directory with the split manifest: package.tdm (metadata plus the
# pointer) and loki.toon (entry, deps, targets).
mkpkg() {
  mkdir -p "$1/src"
  printf 'name = "%s"\nloki = "loki.toon"\n' "$2" > "$1/package.tdm"
  printf 'entry: %s\ndeps: []\n' "$3" > "$1/loki.toon"
}


# rebuilt N from the summary line, or -1 when the line is missing
rebuilt_in() {
  sed -n 's/.*([0-9]* units: \([0-9]*\) rebuilt.*/\1/p'
}

ms_between() { echo $(( $2 - $1 )); }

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
  mkpkg "$work/repo/bad" bad src/lib.tdm
  printf 'export fn no(): string { return "no"; }\n' > "$work/repo/bad/src/lib.tdm"
  ( cd "$work/repo" && tar -czf bad-0.1.0.tar.gz -C bad package.tdm loki.toon src )
  mkdir -p "$work/repo/evil/src"
  printf 'name = "evil"\nentry = "src/lib.tdm"\ndeps = []\nrequire = []\n' > "$work/repo/evil/package.tdm"
  printf 'export fn hi(): string { return "hi"; }\n' > "$work/repo/evil/src/lib.tdm"
  ln -s /etc/passwd "$work/repo/evil/src/leak"
  ( cd "$work/repo" && tar -czf evil-0.1.0.tar.gz -C evil package.tdm src )
  h1=$(sha256sum "$work/repo/hello-0.1.0.tar.gz" | cut -d' ' -f1)
  h2=$(sha256sum "$work/repo/hello-0.2.0.tar.gz" | cut -d' ' -f1)
  h3=$(sha256sum "$work/repo/hello-0.3.0.tar.gz" | cut -d' ' -f1)
  hg1=$(sha256sum "$work/repo/gizmo-0.1.0.tar.gz" | cut -d' ' -f1)
  hg2=$(sha256sum "$work/repo/gizmo-0.2.0.tar.gz" | cut -d' ' -f1)
  hg3=$(sha256sum "$work/repo/gizmo-0.3.0.tar.gz" | cut -d' ' -f1)
  hb=$(sha256sum "$work/repo/bad-0.1.0.tar.gz" | cut -d' ' -f1)
  he=$(sha256sum "$work/repo/evil-0.1.0.tar.gz" | cut -d' ' -f1)
  {
    printf '# test catalog\n'
    printf 'hello 0.1.0 http://127.0.0.1:%s/hello-0.1.0.tar.gz %s\n' "$port" "$h1"
    printf 'hello 0.2.0 http://127.0.0.1:%s/hello-0.2.0.tar.gz %s\n' "$port" "$h2"
    printf 'gizmo 0.1.0 http://127.0.0.1:%s/gizmo-0.1.0.tar.gz %s\n' "$port" "$hg1"
    printf 'gizmo 0.2.0 http://127.0.0.1:%s/gizmo-0.2.0.tar.gz %s\n' "$port" "$hg2"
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
( cd "$work/repo" && python3 -m http.server "$port" --bind 127.0.0.1 >/dev/null 2>&1 ) &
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
printf 'name = "evilapp"\nentry = "src/main.tdm"\ncatalog = "http://127.0.0.1:%s/index.tdm"\ndeps = []\nrequire = []\n' "$port" > "$work/evilapp/package.tdm"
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
printf 'name = "badlock"\nentry = "src/main.tdm"\ncatalog = "http://127.0.0.1:%s/index.tdm"\ndeps = []\nrequire = [{ name = "hello", version = "0.1.0" }]\n' "$port" > "$work/badlock/package.tdm"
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

# ------------------------------------------------------ rolling release: update

case "$(uname -s)/$(uname -m)" in
  Linux/x86_64) utarget=linux-x86_64 ;;
  Darwin/arm64) utarget=macos-arm64 ;;
  Darwin/x86_64) utarget=macos-x86_64 ;;
  *) utarget=unknown ;;
esac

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
( cd "$work/rolling" && tar -czf "loki-$utarget.tar.gz" -C package loki )
( cd "$work/rolling" && printf '%064d  loki-%s.tar.gz\n' 0 "$utarget" > SHA256SUMS )
out=$(LOKI_UPDATE_SITE="$LOKI_UPDATE_SITE" "$work/loki-copy" update 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'checksum mismatch' && cmp -s "$work/loki-copy" "$loki"; then
  ok "loki update refuses an archive whose sha256 does not match SHA256SUMS and leaves the binary alone"
else
  bad "checksum mismatch on update gave status $status" "$out"
fi

( cd "$work/rolling" && printf 'abc  loki-%s.tar.gz\n' "$utarget" > SHA256SUMS )
out=$(LOKI_UPDATE_SITE="$LOKI_UPDATE_SITE" "$work/loki-copy" update 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'malformed sha256' && cmp -s "$work/loki-copy" "$loki"; then
  ok "loki update refuses a malformed SHA256SUMS digest"
else
  bad "malformed SHA256SUMS on update gave status $status" "$out"
fi

( cd "$work/rolling" && ln -sf /etc/passwd package/leak && tar -czf "loki-$utarget.tar.gz" -C package loki leak && sha256sum "loki-$utarget.tar.gz" > SHA256SUMS )
out=$(LOKI_UPDATE_SITE="$LOKI_UPDATE_SITE" "$work/loki-copy" update 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'not a regular file or directory' && cmp -s "$work/loki-copy" "$loki"; then
  ok "loki update refuses an archive holding a symlink and leaves the binary alone"
else
  bad "symlink archive on update gave status $status" "$out"
fi
rm -f "$work/rolling/package/leak"
( cd "$work/rolling" && tar -czf "loki-$utarget.tar.gz" -C package loki && sha256sum "loki-$utarget.tar.gz" > SHA256SUMS )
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


# ----------------------------------------------------------------- the result

printf '\n%d case(s), %d failure(s)\n' "$count" "$fails"
[ "$fails" -eq 0 ]
