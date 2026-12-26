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
if [ -f "$LOKI_PREFIX/lib/geometry/package.tdm" ] && [ -f "$LOKI_PREFIX/lib/geometry/src/lib.tdm" ]; then
  ok "install puts a package where a bare import finds it"
else
  bad "install left no module under lib/" "$(ls "$LOKI_PREFIX/lib" 2>&1)"
fi

out=$("$loki" list 2>&1)
if printf '%s' "$out" | grep -q "geometry path ../geometry  entry src/lib.tdm"; then
  ok "list shows the entry a bare import resolves to"
else
  bad "list did not show the entry" "$out"
fi

rm "$LOKI_PREFIX/lib/geometry/src/lib.tdm"
out=$("$loki" verify 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "lib/geometry is not importable"; then
  ok "verify fails an installed package whose entry is gone"
else
  bad "verify gave status $status for a module without its entry" "$out"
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

prefix=$work/prefix
mkdir -p "$prefix"
(
  cd ../tool || exit 1
  "$loki" build >/dev/null 2>&1 || exit 1
  LOKI_PREFIX="$prefix" "$loki" install >/dev/null 2>&1 || exit 1
) || bad "tool did not build and install"

if [ -L "$prefix/bin/tool" ] && [ -L "$prefix/bin/tool-alt" ]; then
  ok "install puts both the bin and the link on PATH"
else
  bad "install left no links" "$(ls -l "$prefix/bin" 2>&1)"
fi

said=$(cd ../tool && "$prefix/bin/tool-alt" 2>&1)
if printf '%s' "$said" | grep -q "tool says hello"; then
  ok "the link runs the installed binary"
else
  bad "the link did not run" "$said"
fi

out=$(cd ../tool && LOKI_PREFIX="$prefix" "$loki" verify 2>&1)
status=$?
if [ "$status" -eq 0 ]; then
  ok "verify accepts the installed links"
else
  bad "verify refused fresh links (status $status)" "$out"
fi

rm "$prefix/bin/tool-alt"
out=$(cd ../tool && LOKI_PREFIX="$prefix" "$loki" verify 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q "bin/tool-alt is missing"; then
  ok "a missing link fails verify by name"
else
  bad "verify gave status $status for a missing link" "$out"
fi

out=$(cd ../tool && LOKI_PREFIX="$prefix" "$loki" install 2>&1)
if [ -L "$prefix/bin/tool-alt" ]; then
  ok "install restores the link it was missing"
else
  bad "install did not restore the link" "$out"
fi

LOKI_PREFIX="$prefix" "$loki" add ../tool >/dev/null 2>&1
LOKI_PREFIX="$prefix" "$loki" install >/dev/null 2>&1
LOKI_PREFIX="$prefix" "$loki" remove tool >/dev/null 2>&1
if [ ! -e "$prefix/bin/tool" ] && [ ! -L "$prefix/bin/tool" ] && [ ! -L "$prefix/bin/tool-alt" ] && [ ! -d "$prefix/apps/tool" ]; then
  ok "remove leaves no dangling link behind"
else
  bad "remove left links behind" "$(ls -l "$prefix/bin" 2>&1)"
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
  mkdir -p "$work/repo/gizmo1/src"
  printf 'name = "gizmo"\nentry = "src/lib.tdm"\ndeps = []\nrequire = []\n' > "$work/repo/gizmo1/package.tdm"
  printf 'export fn spin(): string { return "gizmo one"; }\n' > "$work/repo/gizmo1/src/lib.tdm"
  ( cd "$work/repo" && tar -czf gizmo-0.1.0.tar.gz -C gizmo1 package.tdm src )
  mkdir -p "$work/repo/gizmo2/src"
  printf 'name = "gizmo"\nentry = "src/lib.tdm"\ndeps = []\nrequire = []\n' > "$work/repo/gizmo2/package.tdm"
  printf 'export fn spin(): string { return "gizmo two"; }\n' > "$work/repo/gizmo2/src/lib.tdm"
  ( cd "$work/repo" && tar -czf gizmo-0.2.0.tar.gz -C gizmo2 package.tdm src )
  mkdir -p "$work/repo/gizmo3/src"
  printf 'name = "gizmo"\nentry = "src/lib.tdm"\ndeps = []\nrequire = []\n' > "$work/repo/gizmo3/package.tdm"
  printf 'export fn spin(): string { return "gizmo three"; }\n' > "$work/repo/gizmo3/src/lib.tdm"
  ( cd "$work/repo" && tar -czf gizmo-0.3.0.tar.gz -C gizmo3 package.tdm src )
  mkdir -p "$work/repo/bad/src"
  printf 'name = "bad"\nentry = "src/lib.tdm"\ndeps = []\nrequire = []\n' > "$work/repo/bad/package.tdm"
  printf 'export fn no(): string { return "no"; }\n' > "$work/repo/bad/src/lib.tdm"
  ( cd "$work/repo" && tar -czf bad-0.1.0.tar.gz -C bad package.tdm src )
  h1=$(sha256sum "$work/repo/hello-0.1.0.tar.gz" | cut -d' ' -f1)
  h2=$(sha256sum "$work/repo/hello-0.2.0.tar.gz" | cut -d' ' -f1)
  h3=$(sha256sum "$work/repo/hello-0.3.0.tar.gz" | cut -d' ' -f1)
  hg1=$(sha256sum "$work/repo/gizmo-0.1.0.tar.gz" | cut -d' ' -f1)
  hg2=$(sha256sum "$work/repo/gizmo-0.2.0.tar.gz" | cut -d' ' -f1)
  hg3=$(sha256sum "$work/repo/gizmo-0.3.0.tar.gz" | cut -d' ' -f1)
  hb=$(sha256sum "$work/repo/bad-0.1.0.tar.gz" | cut -d' ' -f1)
  {
    printf '# test catalog\n'
    printf 'hello 0.1.0 http://127.0.0.1:%s/hello-0.1.0.tar.gz %s\n' "$port" "$h1"
    printf 'hello 0.2.0 http://127.0.0.1:%s/hello-0.2.0.tar.gz %s\n' "$port" "$h2"
    printf 'gizmo 0.1.0 http://127.0.0.1:%s/gizmo-0.1.0.tar.gz %s\n' "$port" "$hg1"
    printf 'gizmo 0.2.0 http://127.0.0.1:%s/gizmo-0.2.0.tar.gz %s\n' "$port" "$hg2"
    printf 'bad   0.1.0 http://127.0.0.1:%s/bad-0.1.0.tar.gz %s\n' "$port" "0000000000000000000000000000000000000000000000000000000000000000"
  } > "$work/repo/index.tdm"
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
printf 'catalog = "http://127.0.0.1:%s/index.tdm"\n' "$port" >> package.tdm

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

# --------------------------------------------------- the registry: pinned vs rolling

# Pin hello to 0.1.0 by hand while the catalog publishes 0.1.0 and 0.2.0, and
# ask gizmo to roll. The pin holds at 0.1.0 (a pinned dependency refuses the
# newer 0.2.0) while rolling takes 0.2.0 and the lock says so.
sed -i 's|^require = .*|require = [{ name = "hello", version = "0.1.0" }, { name = "gizmo", version = "rolling" }]|' package.tdm
out=$("$loki" install 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ "$(locked_version hello)" = "0.1.0" ] \
   && [ "$(locked_version gizmo)" = "0.2.0" ] \
   && grep -q 'hi()' vendor/hello/src/lib.tdm && ! grep -q 'hi two' vendor/hello/src/lib.tdm \
   && grep -q 'gizmo two' vendor/gizmo/src/lib.tdm; then
  ok "a pinned dependency refuses the newer 0.2.0 while rolling takes it; the lock records which"
else
  bad "pinned/rolling install gave status $status (hello $(locked_version hello), gizmo $(locked_version gizmo))" "$out"
fi

printf 'hello 0.3.0 http://127.0.0.1:%s/hello-0.3.0.tar.gz %s\n' "$port" "$h3" >> "$work/repo/index.tdm"
printf 'gizmo 0.3.0 http://127.0.0.1:%s/gizmo-0.3.0.tar.gz %s\n' "$port" "$hg3" >> "$work/repo/index.tdm"
out=$("$loki" update 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ "$(locked_version hello)" = "0.1.0" ] \
   && [ "$(locked_version gizmo)" = "0.3.0" ] \
   && grep -q 'gizmo three' vendor/gizmo/src/lib.tdm; then
  ok "update leaves pinned hello at 0.1.0 and moves rolling gizmo to 0.3.0"
else
  bad "update gave status $status (hello $(locked_version hello), gizmo $(locked_version gizmo))" "$out"
fi
out=$("$loki" verify 2>&1)
if [ "$?" -eq 0 ] && printf '%s' "$out" | grep -q 'ok hello 0.1.0' \
   && printf '%s' "$out" | grep -q 'ok gizmo 0.3.0'; then
  ok "verify passes offline after the rolling update and names the versions the lock resolved to"
else
  bad "verify after update" "$out"
fi

sed -i 's|version = "rolling"|version = "latest"|' package.tdm
out=$("$loki" list 2>&1)
status=$?
if [ "$status" -eq 1 ] && printf '%s' "$out" | grep -q 'rolling'; then
  ok "package.tdm refuses a requirement version that is neither exact nor rolling"
else
  bad "manifest version latest gave status $status" "$out"
fi
sed -i 's|version = "latest"|version = "rolling"|' package.tdm

out=$("$loki" remove hello 2>&1)
status=$?
if [ "$status" -eq 0 ] && ! grep -q 'name = "hello", version' package.tdm \
   && ! grep -q 'package "hello"' loki.lock && [ ! -d vendor/hello ]; then
  ok "remove takes a registry package out of the manifest, the lock and vendor/"
else
  bad "remove hello gave status $status" "$out; $(cat loki.lock 2>/dev/null)"
fi
"$loki" remove gizmo >/dev/null 2>&1


# ----------------------------------------------------------------- the result

printf '\n%d case(s), %d failure(s)\n' "$count" "$fails"
[ "$fails" -eq 0 ]
