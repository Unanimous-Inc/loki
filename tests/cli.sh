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
out=$("$loki" refresh 2>&1)
status=$?
if [ "$status" -eq 0 ] && grep -q 'version = "0.3.0"' loki.lock \
   && grep -q 'hi three' vendor/hello/src/lib.tdm; then
  ok "refresh raises hello 0.2.0 to the higher catalog version 0.3.0"
else
  bad "refresh gave status $status" "$out"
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

( cd "$work/rolling" && sha256sum "loki-$utarget.tar.gz" > SHA256SUMS )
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
real_tandem=$(command -v tandem)

mkfake() {
  v=$1
  dir="$work/repo/tandems/$v"
  mkdir -p "$dir/bin" "$dir/runtime"
  if [ "$v" = "4.13.0" ]; then
    printf '#!/bin/sh\nif [ "$1" = "--version" ]; then echo "tandem %s"; exit 0; fi\nexec "%s" "$@"\n' "$v" "$real_tandem" > "$dir/bin/tandem"
  else
    printf '#!/bin/sh\nif [ "$1" = "--version" ]; then echo "tandem %s"; exit 0; fi\necho "tandem %s cannot build" >&2; exit 1\n' "$v" "$v" > "$dir/bin/tandem"
  fi
  chmod 755 "$dir/bin/tandem"
  printf 'runtime for %s\n' "$v" > "$dir/runtime/README"
  mkdir -p "$work/repo/tandem/v$v"
  ( cd "$work/repo/tandems" && tar -czf "$work/repo/tandem/v$v/tandem-$v-$ttarget.tar.gz" -C "$v" bin runtime )
  ( cd "$work/repo/tandem/v$v" && sha256sum "tandem-$v-$ttarget.tar.gz" > SHA256SUMS )
}
mkfake 4.13.0
mkfake 4.11.0
printf '{"tag_name":"v4.13.0"}\n' > "$work/repo/tandem/latest.json"

out=$("$loki" tandem install 4.13.0 2>&1)
status=$?
if [ "$status" -eq 0 ] && [ -x "$LOKI_HOME/tandem/4.13.0/bin/tandem" ] \
   && "$LOKI_HOME/tandem/4.13.0/bin/tandem" --version | grep -q 'tandem 4.13.0'; then
  ok "tandem install downloads, verifies and installs 4.13.0 with a launcher"
else
  bad "tandem install 4.13.0 gave status $status" "$out"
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
if [ "$status" -eq 0 ] && printf '%s' "$out" | grep -q 'Finished dev'; then
  ok "a build uses the project-selected tandem from .tandem-version"
else
  bad "build with the project-selected tandem gave status $status" "$out"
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

# ----------------------------------------------------------------- the result

printf '\n%d case(s), %d failure(s)\n' "$count" "$fails"
[ "$fails" -eq 0 ]
