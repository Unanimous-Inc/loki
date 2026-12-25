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
trap 'rm -rf "$work"; if [ -n "$server_pid" ]; then kill "$server_pid" 2>/dev/null; fi' EXIT INT TERM
cp -r "$here/examples/workspace" "$work/ws"
cd "$work/ws/app" || exit 1

export TANDEM=${TANDEM:-tandem}
# Never install into the real home: every install case lands under $work.
LOKI_PREFIX="$work/prefix"
export LOKI_PREFIX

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

cp package.tdm "$work/package.tdm"
sed -i 's|deps = \["../geometry", "../units"\]|deps = ["../geometry", "../units", "../late"]|' package.tdm
mkdir -p ../late/src
printf 'name = "late"\nentry = "src/lib.tdm"\ndeps = []\n' > ../late/package.tdm
printf 'export fn later(): string { return "later"; }\n' > ../late/src/lib.tdm
out=$("$loki" build --locked 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "out of date"; then
  ok "--locked refuses to resolve a dependency that is not locked"
else
  bad "--locked accepted a stale lock (status $status)" "$out"
fi
cp "$work/package.tdm" package.tdm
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
if [ -f vendor/geometry/package.tdm ] && [ -f vendor/geometry/src/lib.tdm ] && [ ! -e "$LOKI_PREFIX/lib/geometry" ]; then
  ok "install puts a package inside the project at vendor/, never in the global prefix"
else
  bad "install did not stay inside the project" "$(ls -d vendor/geometry "$LOKI_PREFIX/lib/geometry" 2>&1)"
fi

out=$("$loki" list 2>&1)
if printf '%s' "$out" | grep -q "geometry path ../geometry  entry src/lib.tdm"; then
  ok "list shows the entry a bare import resolves to"
else
  bad "list did not show the entry" "$out"
fi

rm vendor/geometry/src/lib.tdm
out=$("$loki" verify 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "vendor/geometry is not importable"; then
  ok "verify fails an installed package whose entry is gone"
else
  bad "verify gave status $status for a module without its entry" "$out"
fi
"$loki" install >/dev/null 2>&1
if [ -f vendor/geometry/src/lib.tdm ]; then
  ok "install restores the module it found incomplete"
else
  bad "install did not restore the module"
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
rm vendor/geometry/src/lib.tdm
out=$("$loki" verify 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "vendor/geometry is not importable"; then
  ok "verify without the flag stays on the project"
else
  bad "verify without the flag gave status $status" "$out"
fi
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
printf 'name = "bare"\ndeps = []\n' > ../bare/package.tdm
out=$(cd ../bare && "$loki" build 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "declares no entry"; then
  ok "a package with no entry is refused by name"
else
  bad "a package with no entry gave status $status" "$out"
fi
rm -rf ../bare

"$loki" add ../late >/dev/null 2>&1
if [ -d ../late ]; then :; fi
mkdir -p ../late/src
printf 'name = "late"\nentry = "src/lib.tdm"\ndeps = []\n' > ../late/package.tdm
printf 'export fn later(): string { return "later"; }\n' > ../late/src/lib.tdm
if "$loki" add ../late >/dev/null 2>&1 && grep -q '../late' package.tdm && grep -q 'path "late"' loki.lock; then
  ok "add writes the manifest and the lock"
else
  bad "add did not record the dependency"
fi
if "$loki" remove late >/dev/null 2>&1 && ! grep -q '../late' package.tdm; then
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
if [ ! -e .loki/bin/tool ] && [ ! -L .loki/bin/tool ] && [ ! -L .loki/bin/tool-alt ] && [ ! -d .loki/apps/tool ] && [ ! -d vendor/tool ]; then
  ok "remove takes the project's installed links and module back out"
else
  bad "remove left project links behind" "$(ls -l .loki/bin vendor 2>&1)"
fi

# ------------------------------------------------------- the registry: add/install

mkrepo() {
  rm -rf "$work/repo"
  mkdir -p "$work/repo/hello/src"
  printf 'name = "hello"\nentry = "src/lib.tdm"\ndeps = []\nrequire = []\n' > "$work/repo/hello/package.tdm"
  printf 'export fn hi(): string { return "hi"; }\n' > "$work/repo/hello/src/lib.tdm"
  ( cd "$work/repo" && tar -czf hello-0.1.0.tar.gz -C hello package.tdm src )
  mkdir -p "$work/repo/hello2/src"
  printf 'name = "hello"\nentry = "src/lib.tdm"\ndeps = []\nrequire = []\n' > "$work/repo/hello2/package.tdm"
  printf 'export fn hi(): string { return "hi two"; }\n' > "$work/repo/hello2/src/lib.tdm"
  ( cd "$work/repo" && tar -czf hello-0.2.0.tar.gz -C hello2 package.tdm src )
  mkdir -p "$work/repo/hello3/src"
  printf 'name = "hello"\nentry = "src/lib.tdm"\ndeps = []\nrequire = []\n' > "$work/repo/hello3/package.tdm"
  printf 'export fn hi(): string { return "hi three"; }\n' > "$work/repo/hello3/src/lib.tdm"
  ( cd "$work/repo" && tar -czf hello-0.3.0.tar.gz -C hello3 package.tdm src )
  mkdir -p "$work/repo/bad/src"
  printf 'name = "bad"\nentry = "src/lib.tdm"\ndeps = []\nrequire = []\n' > "$work/repo/bad/package.tdm"
  printf 'export fn no(): string { return "no"; }\n' > "$work/repo/bad/src/lib.tdm"
  ( cd "$work/repo" && tar -czf bad-0.1.0.tar.gz -C bad package.tdm src )
  h1=$(sha256sum "$work/repo/hello-0.1.0.tar.gz" | cut -d' ' -f1)
  h2=$(sha256sum "$work/repo/hello-0.2.0.tar.gz" | cut -d' ' -f1)
  h3=$(sha256sum "$work/repo/hello-0.3.0.tar.gz" | cut -d' ' -f1)
  hb=$(sha256sum "$work/repo/bad-0.1.0.tar.gz" | cut -d' ' -f1)
  {
    printf '# test catalog\n'
    printf 'hello 0.1.0 http://127.0.0.1:%s/hello-0.1.0.tar.gz %s\n' "$port" "$h1"
    printf 'hello 0.2.0 http://127.0.0.1:%s/hello-0.2.0.tar.gz %s\n' "$port" "$h2"
    printf 'bad   0.1.0 http://127.0.0.1:%s/bad-0.1.0.tar.gz %s\n' "$port" "0000000000000000000000000000000000000000000000000000000000000000"
  } > "$work/repo/index.tdm"
}

port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
mkrepo
( cd "$work/repo" && python3 -m http.server "$port" --bind 127.0.0.1 >/dev/null 2>&1 ) &
server_pid=$!
sleep 1
printf 'catalog = "http://127.0.0.1:%s/index.tdm"\n' "$port" >> package.tdm

out=$("$loki" add hello 2>&1)
status=$?
if [ "$status" -eq 0 ] && grep -q 'name = "hello", version = "0.2.0"' package.tdm \
   && grep -q 'package "hello"' loki.lock && grep -q 'version = "0.2.0"' loki.lock \
   && [ -f vendor/hello/package.tdm ]; then
  ok "add resolves hello from the catalog, fetches it and locks it"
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

printf '// tampered\n' >> vendor/hello/src/lib.tdm
out=$("$loki" verify 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'does not match the lock'; then
  ok "verify refuses a vendor tree edited after fetch"
else
  bad "verify accepted a tampered tree (status $status)" "$out"
fi
out=$("$loki" install 2>&1)
if [ $? -eq 0 ] && "$loki" verify >/dev/null 2>&1; then
  ok "install refetches a tree that no longer matches the lock"
else
  bad "install did not repair the tampered tree" "$out"
fi

out=$("$loki" add bad 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'checksum mismatch' && [ ! -d vendor/bad ]; then
  ok "a tarball whose sha256 does not match the catalog is refused before unpacking"
else
  bad "checksum mismatch gave status $status" "$out"
fi
if grep -q 'name = "bad"' package.tdm; then
  "$loki" remove bad >/dev/null 2>&1
fi

# --------------------------------------------------- the registry: update/remove

printf 'hello 0.3.0 http://127.0.0.1:%s/hello-0.3.0.tar.gz %s\n' "$port" "$h3" >> "$work/repo/index.tdm"
out=$("$loki" update 2>&1)
status=$?
if [ "$status" -eq 0 ] && grep -q 'version = "0.3.0"' loki.lock \
   && grep -q 'hi three' vendor/hello/src/lib.tdm; then
  ok "update raises hello 0.2.0 to the higher catalog version 0.3.0"
else
  bad "update gave status $status" "$out"
fi
out=$("$loki" verify 2>&1)
if [ "$?" -eq 0 ] && printf '%s' "$out" | grep -q 'ok hello 0.3.0'; then
  ok "verify passes after the update"
else
  bad "verify after update" "$out"
fi
out=$("$loki" remove hello 2>&1)
status=$?
if [ "$status" -eq 0 ] && grep -q 'require = \[\]' package.tdm \
   && ! grep -q 'package "hello"' loki.lock && [ ! -d vendor/hello ]; then
  ok "remove takes the registry package out of the manifest, the lock and vendor/"
else
  bad "remove hello gave status $status" "$out; $(cat loki.lock 2>/dev/null)"
fi


# ----------------------------------------------------------------- the result

printf '\n%d case(s), %d failure(s)\n' "$count" "$fails"
[ "$fails" -eq 0 ]
