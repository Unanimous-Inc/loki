# Loki

The build half of Tandem's package manager. Resolution decides *what* a project
is made of; loki decides *what to rebuild*, runs it in parallel, and gets out of
the way.

A tandem project has a `package.tdm` beside its sources for metadata and a
`loki.toon` beside it for everything loki installs and builds from. Loki reads
both, consumes `loki.lock` for the dependency graph, and turns the project into
units of work with one content fingerprint each.

## Docs

The full manual is in [docs/](docs/README.md):

- [install](docs/install.md)
- [quick start](docs/quick-start.md)
- [package.tdm](docs/package-tdm.md)
- [loki.toon](docs/loki-toon.md)
- [loki.lock](docs/loki-lock.md)
- [command reference](docs/commands.md)
- [catalog](docs/catalog.md)
- [store](docs/store.md)
- [audit](docs/audit.md)
- [lint](docs/lint.md)
- [fmt](docs/fmt.md)
- [doctor](docs/doctor.md)
- [tandem](docs/tandem.md)
- [troubleshooting](docs/troubleshooting.md)

```
loki build            # every target, or one with --target
loki run              # build a binary target and run it
loki test             # build and run every test target
loki bench            # build and run every benchmark target
loki check            # typecheck everything, link nothing
loki clean            # remove build/ and .loki/ (--profile/--target keep .loki/; --global cleans $LOKI_PREFIX)
loki init [name]      # scaffold a package here or in <name> (--lib for a library)
loki script <name> [args...]  # run a named script from loki.toon
loki publish <version>  # build the tarball, hash it, open the catalog pull request
loki update           # replace this loki with the latest rolling release
loki upgrade          # same as update: replace this loki with the latest rolling release
loki why <name>       # explain why a package is in loki.lock and who requires it
loki tree             # print the resolved dependency tree from loki.lock
loki outdated         # list locked packages with a newer catalog version
loki search [term]    # search the catalog for package names
loki info <name>      # show a package's versions, claim and latest release
loki doctor           # check the compiler, store, links, catalog and lock consistency
loki lint             # check package.tdm and loki.toon for errors and publish hazards
loki fmt              # rewrite loki.toon in canonical TOON form (--check, --stdout)
loki audit            # audit loki.lock, the store and installed links (--strict)
loki store            # list the content-addressed package store (or `loki store clean`)
loki tandem install | list | use | default | current | uninstall
```

Dependency commands read and write the lockfile: `install`, `add <name|path>`,
`remove <name>`, `refresh`; `loki list` and `loki verify` read the manifest and
the lock as they are — a missing or stale lock is refused by name and nothing
is resolved, fetched or written; `loki why <name>` reads the lock
and explains which package requires a name and which lock entry pulls it in;
`loki tree` prints the whole resolved tree from the lock, marking direct,
transitive, path and orphan entries; `loki outdated` compares the lock with the
catalog's latest published versions. `loki search` and `loki info` read the
catalog and its claims ledger; `loki store` shows the shared package store and
`loki store clean` empties it; `loki doctor` checks the compiler, store,
package, path dependencies, lock, locked store trees, links, modules and
catalog and exits non-zero when any check fails; `loki lint` checks
`package.tdm` and `loki.toon` for errors and publish hazards without resolving
or building; `loki fmt` rewrites `loki.toon` in canonical TOON form; `loki audit`
reports every lock, store, link and reproducibility finding in one offline run.

Options everywhere: `--profile <name>` (default `dev`), `--target <name>`,
`-j N` / `--jobs N` (default: one per core), `--locked` (refuse to resolve;
`install --locked` installs from the lock alone), `--offline` (use `loki.lock`
and the shared store only: skip the rolling-release check and refuse commands
that need the network), `--force` (rebuild even when current), `-v` (a unit's
output when it succeeds), `--global` (install into `$LOKI_PREFIX`, the old
`--use-experimental-global-install` spelling is still accepted), `--check` /
`--stdout` (with `fmt`), `--strict` (with `audit`: treat warnings as failures),
`--all` / `--json` (with `outdated`), `--lib` (with `init`: create a library
package instead of a binary).

## The manifest: `package.tdm` and `loki.toon`

A package is two files in its root:

- **`package.tdm`** — the package's metadata: `name`, optional `version`,
  `source` (the GitHub `owner/repo` that owns the name, for publishing),
  `compiler` (the minimum Tandem version), and `loki` — the path to the loki
  manifest, normally `"loki.toon"`.
- **`loki.toon`** — TOON (Tandem's `TOON.stringify`/`TOON.parse`) holding the
  install and build information loki reads: `entry`, `deps` (path
  dependencies), `require` (registry dependencies), `catalog`, `targets`,
  `profiles`, `scripts`, `bin` and `links`.

`package.tdm` is small on purpose: the compiler and the catalog read it, and
everything loki needs has one readable, canonical home. An unknown key in
`package.tdm` is refused with its line number (old fields such as `entry` or
`targets` are refused too and point at `loki.toon`); an unknown key in
`loki.toon` is ignored, and an entry without `loki.toon` beside it is refused
by name.

```toml
# package.tdm
name     = "app"
version  = "0.2.0"
compiler = "4.9.100"
source   = "octocat/app"
loki     = "loki.toon"
```

```yaml
# loki.toon
entry: src/main.tdm
deps[2]: ../geometry,../units
require[1]{name,version}:
  ansi,0.1.0
targets[4]:
  - name: app
    kind: binary
    sources[1]: src/main.tdm
    roots[1]: src
  - name: tests
    kind: test
    sources[2]: tests/one.tdm,tests/two.tdm
    roots[2]: src,tests
  - name: bench
    kind: benchmark
    sources[1]: bench/report.tdm
    roots[2]: src,bench
  - name: lib
    kind: library
    roots[1]: src
profiles[2]{name,flags}:
  dev,"-O0"
  release,"-O3"
scripts[1]:
  - name: hello
    run: "echo hello from app"
```

### Keys in `loki.toon`

 | key | required | type | meaning |
| --- | --- | --- | --- |
| `entry` | yes | string | the module `import … from "<name>"` resolves to; a manifest without one is refused by name |
| `deps` | no | `string[]` | path dependencies, as written relative to the package |
| `require` | no | `{ name, version }[]` | registry dependencies; `version` is an exact pinned version, or `rolling` |
| `catalog` | no | string | the catalog the lock records |
| `targets` | no | `{ name, kind, sources?, roots? }[]` | `kind` is `binary`, `test`, `benchmark` or `library` |
| `profiles` | no | `{ name, flags }[]` | defaults: `dev` = `-O0`, `release` = `-O3` |
| `scripts` | no | `{ name, run }[]` | `loki script <name> [args...]` runs `run` through `sh -c` with arguments as positional parameters |
| `bin` | no | `string[]` | artefacts `loki install` copies to `<project>/.loki/apps/<name>/` (or `$LOKI_PREFIX/apps/<name>/` with `--global`) and links into its `bin/` |
| `links` | no | `string[]` | bare extra names that point at the first `bin` |

`bin` entries are package-relative paths to built artefacts; each `links` name
must be a bare name (no `/`) and needs a `bin` to point at. `loki add` and
`loki remove` rewrite `loki.toon` through `TOON.stringify`, so the file loki
writes is one `TOON.parse` accepts.

- **Kinds.** A `binary`, `test` or `benchmark` target compiles one executable per
  entry in `sources`. A `library` target compiles nothing: each of its files is
  typechecked, and the unit's artefact is a stamp. `roots` are directories whose
  `.tdm` files belong to the target — they are inputs to every unit of it, and
  for a library they are the files that get a check unit each.
- **Profiles.** `flags` are handed to the compiler verbatim (`-O0`…`-O3`, `-g`,
  `--keep`). The profile is part of every fingerprint and every artefact path, so
  dev and release artefacts never collide. With no `profiles` key, `dev` is
  `-O0` and `release` is `-O3`.
- **Scripts.** `loki script <name> [args...]` runs the command in the package
  directory through `sh -c` with this terminal attached. Arguments after the
  name, and anything after `--`, become positional parameters (`$1`, `$@`) so
  `run: "echo hello $1"` answers `loki script greet -- world`; the command
  string itself is not rewritten. `loki script` lists them. A script reads
  `loki.toon` alone: it needs no `loki.lock` (and never resolves or writes one)
  and no compiler, so it runs before `loki install`.

## Starting a package

`loki init [name]` scaffolds a package in the current directory (no name) or
in a new directory `name` (or an explicit path). It writes `package.tdm`, a
canonical `loki.toon`, `src/main.tdm` (or `src/lib.tdm` with `--lib`) and a
`.gitignore` for `build/` and `.loki/` when one is not already there:

```
$ loki init demo
     created demo in /home/you/demo
     next: cd /home/you/demo && loki build
```

`--lib` creates a library package: `entry: src/lib.tdm`, a `library` target
and an exported `hello` function instead of a top-level `println`. `loki init`
refuses to overwrite an existing `package.tdm`, `loki.toon` or source file, and
does not need a compiler.

## Linting the manifest

`loki lint` checks `package.tdm` and `loki.toon` without resolving, building or
writing anything. It reports every finding it can in one run, with the file and
line it came from, and exits 1 when there is an error; warnings alone exit 0:

```
$ loki lint
package.tdm:6: error: unknown key 'foo' (package metadata: name, version, source, compiler, loki; install information lives in loki.toon)
package.tdm:1: warning: no source; loki publish will refuse (add source = "owner/repo")
lint: 1 error(s), 1 warning(s) in package.tdm and loki.toon
```

It checks `package.tdm`'s keys and types, the required `name`, the `version`,
`source` and `compiler` shapes (and warns when `source` is missing, since
`loki publish` requires it), and that `loki` names a file that exists. In
`loki.toon` it checks the required `entry` and that the file exists, the
`catalog` URL shape, duplicate and malformed `require` entries, `deps` entries
(duplicates, missing path dependencies, bare names that are not installed),
every target's kind, sources and roots (and that the files and directories
exist), duplicate script and profile names, and `bin`/`links` shapes. A clean
manifest prints `lint: package.tdm and loki.toon clean`.

## Formatting the manifest

`loki fmt` rewrites `loki.toon` in canonical TOON form through
`TOON.stringify`, without resolving, building or changing what the manifest
means. It reads `package.tdm` to find the manifest path (or takes an explicit
path), preserves keys loki does not know, and leaves an already canonical file
byte-identical:

```
$ loki fmt
     formatted loki.toon

$ loki fmt
     loki.toon is already formatted
```

`loki fmt --check` writes nothing and exits 1 when the file is not canonical,
so CI can enforce it; `loki fmt --stdout` prints the canonical bytes and writes
nothing. Because TOON comments are not part of the value model, a file with
`#` comment lines is refused rather than silently losing them. `loki fmt` does
not need a compiler.

## Units and fingerprints

A unit is one compiler invocation. Its fingerprint is a sha256 over:

- the unit's own file and every `.tdm` file it reaches through `import`
  statements (transitively, resolved on disk),
- the action (`build` or `check`), the target name and the profile's flags,
- the selected Tandem's version (`TANDEM`, `.tandem-version` or the default),
  so switching Tandem rebuilds every unit.

Nothing else. No timestamps, no file sizes, no directory listing order: `touch`
alone rebuilds nothing, and a change to a module rebuilds exactly the units that
compile it and nothing else. The dependent units are not guessed from the package
graph — they are the units whose import closure contains the changed file.

Fingerprints and artefact paths live in `build/<profile>/state.tdm`. A unit is
current when its fingerprint matches **and** its artefact is on disk; a check
unit's artefact is the `.ok` stamp written after the typecheck passes, so a
deleted stamp is a rebuild, not a false cache hit. A build where every unit is
current does no work, prints nothing but one line, and returns in milliseconds.

## Parallelism and failure

Independent units run at once, `-j N` of them (default: one per core). Each
unit's output is captured into its own buffer while it runs and is printed only
if that unit fails, so `-j8` on twelve files never interleaves two compilers'
diagnostics. Failures are printed in unit-key order, each under `error: <unit>`,
with the compiler's own bytes beneath it.

A unit waits for the library units of every package it depends on. When a unit
fails, everything that has not started is skipped and counted, units already
running are allowed to finish, and loki exits 1. A successful build prints one
summary line with what was rebuilt and what was reused.

The first unit of a parallel build runs alone: the compiler caches the runtime
it links against in one directory shared by every process, and two processes
that start on a cold cache write the same files at the same time.

`source` is the publisher's ownership claim: a GitHub `owner/repo` slug naming
the repository the package's source lives in. `loki publish` reads it and the
catalog's CI checks the pull request author against it; an ordinary build only
checks the shape.

## The lockfile

`loki.lock` is what resolution writes and the build reads. Exact versions only,
sorted by name, one fixed field order, one block per dependency:

```
lockfile = 1
catalog = "https://…/index.tdm"

package "utf8" {
  version = "1.2.0"
  url     = "https://…/utf8-1.2.0.tar.gz"
  sha256  = "9f2c…"
  tree    = "a71b…"
  require = []
}
path "geometry" { path = "../geometry" }
```

`build`, `run`, `test`, `bench` and `check` consume it: a locked registry package
is taken from the shared store at `~/.loki/store/<sha256>/` and refused when
its tree digest does not match the lock; a path dependency is resolved from
`deps` and recorded as a marker. A rolling
requirement's block carries the exact version, url, sha256 and tree it resolved
to when it was installed, so `verify` answers from the lock without the network.
When the lock is
missing or out of date, the command rewrites it first — unless `--locked` was
given, in which case loki refuses to resolve and says what is stale and why. With
a current lock, `--locked` writes nothing at all.

`--offline` is the stricter form: it never resolves and never fetches. A
missing or stale `loki.lock`, or a locked store entry that is missing or does
not match the lock, is an error naming what is wrong; `install --offline`
rebuilds the link farm and modules from the store, and `build`, `check`, `run`,
`test` and `bench` build from the same lock and store. `doctor --offline` skips
its catalog check and reports it as skipped. Commands whose job is to fetch
refuse `--offline` by name: `update`, `upgrade`, `refresh`, `add`, `remove`,
`search`, `info`, `outdated` when packages are locked, `publish` without
`--dry-run`, and `tandem install`. `verify`, `list`, `why`, `tree`, `audit`,
`lint`, `fmt`, `init`, `store`, `clean`, `script`, `outdated` with no locked
packages, and `publish --dry-run` work without the network.

`verify` recomputes every locked tree digest from the shared store, checks that
every locked package and path dependency has a module shim in the link farm
whose `entry` is the one its manifest declares and that the file is there, and
says every path dependency is *not verified*, because a directory being edited
is not a fact the lock can hold. A missing shim, or one that points at another
file, fails the run and names the package. It reads the lock as it is — a
missing, stale or unsupported lock is refused and named, never resolved — and
writes nothing: the link farm is left exactly as it stood. It makes no network
call.

## Why a package is locked

`loki why <name>` reads `package.tdm`, `loki.toon` and `loki.lock` as they are
— it never resolves or writes anything — and prints every chain from a direct
requirement to `name`, then the lock entry that pulls it in:

```
$ loki why base
app requires liba 0.1.0
liba 0.1.0 requires base 0.1.0

base 0.1.0 is locked from https://…/base-0.1.0.tar.gz
  sha256 9f2c…
  tree   a71b…
```

A package required by two direct requirements prints both chains, separated by
a blank line. A path dependency is explained from `deps` and its `path` marker:

```
$ loki why geometry
app deps includes ../geometry
geometry is a path dependency at ../geometry (/home/you/geometry)
```

A package that is locked but reachable from no requirement says so
(`orphan 0.1.0 is locked but nothing requires it`) and still shows its lock
entry. `loki why` exits 1 and names the fix when `loki.lock` is missing, when
the name is required in `loki.toon` but not locked, when a path dependency is
in `deps` but not in the lock, and when the name is not in the lock at all.
`loki why <root>` names the project itself.

## The dependency tree

`loki tree` reads `package.tdm`, `loki.toon` and `loki.lock` as they are — it
never resolves or writes anything — and prints the resolved tree from the
root, two spaces per level:

```
$ loki tree
app
  liba 0.1.0  direct
    base 0.1.0  transitive
  geometry  path ../geometry
```

Each line carries its marker: `direct` for a requirement in `loki.toon`,
`transitive` for a package pulled in by another locked package, and `path` for
a path dependency from `deps` (with the path as written). A package reached
again from a second parent prints once with `(seen)` instead of repeating its
subtree, and a cycle prints `(cycle)` and stops. A requirement that is not in
the lock prints `(not locked)`.

Locked packages that nothing reaches are listed under an `orphan` heading, and
a path entry in the lock that is no longer in `deps` is listed there too:

```
orphan
  orphan 0.1.0  orphan
```

`loki tree` exits 1 and names the fix when `loki.lock` is missing.

## Checking for outdated packages

`loki outdated` compares every locked package with the catalog's latest
published version. It reads `package.tdm`, `loki.toon` and `loki.lock` as they
are — it never resolves or writes anything — and fetches the catalog only when
the lock has registry packages:

```
$ loki outdated
hello 0.1.0 0.3.0 direct (pinned)
outdated: 1 package(s) outdated
```

Each line is `name current latest scope`: `direct (pinned)` for a pinned
requirement (`loki refresh` will not move it), `direct (rolling)` for a rolling
one (`refresh` moves it), and `transitive` for a package pulled in by another
locked package. A locked package the catalog does not publish prints `-` and
`(not in catalog)`. `loki outdated` exits 1 when anything is outdated or
missing, and 0 when everything is current.

`loki outdated --all` lists every locked package, current ones included;
`loki outdated --json` prints the selected rows as a JSON array with `name`,
`current`, `latest`, `scope`, `outdated` and `missing` fields. The exit status
still reports whether anything needs attention.

## Installing: the shared store, no `vendor/`, and bare imports

There is **one content-addressed global store**, shared by every project on the
machine:

```
~/.loki/store/<sha256>/      the unpacked package; <sha256> is the catalog's
                             digest of the tarball that produced it
```

`$LOKI_STORE` overrides that location; otherwise it is `$LOKI_HOME/store`, with
`$LOKI_HOME` defaulting to `~/.loki`.

Two projects that use the same package version resolve the same directory; the
package is stored once. A project's tree carries only its manifest and its
lockfile (and loki's own generated `.loki/` and `build/`) — there is no
`vendor/` directory of copied sources.

How a bare import resolves without a copy: loki writes a two-line shim at
`<project>/.loki/lib/<name>/package.tdm` (`name` and an absolute `entry`
pointing into the store, or at a path dependency's source), and runs every
compiler child with `LOKI_PREFIX=<project>/.loki`. The compiler already
resolves `import … from "<name>"` through `$LOKI_PREFIX/lib/<name>/package.tdm`
and follows its `entry`; the project's sources are never duplicated. The tree
digest is always computed over the store entry, so verification works straight
through the link. A pre-existing `vendor/<name>` directory is still readable by
the compiler and by the bare-`deps` resolver for older projects, but loki never
writes one.

A package is either **local** (project only: its shim and any `bin` links live
under `<project>/.loki/`, and the project's `loki.lock` is the only place that
names it) or **global** (`loki install --global`: its shim goes in
`$LOKI_PREFIX/lib/<name>/`, so any project on the machine resolves it without
listing it, and its binaries are linked in `$LOKI_PREFIX/bin/`). In both cases
the package's bytes live once in the shared store.

A package's manifest names the modules a bare import resolves to and the
binaries it installs:

```
entry: src/lib.tdm            # required: `import { connect } from "redis"`
bin[1]: build/dev/redis/redis/src-main.bin
links[1]: redis-cli           # extra names that answer to that binary
```

`entry` is required — a manifest without one is refused by name rather than
guessed at. A consumer writes `import { connect } from "redis"`, or
`"redis.tdm"`, or `"redis/src/sub.tdm"` for a subpath, never
`"redis/src/main.tdm"`.

For a package that declares `bin`, each artefact is copied to
`<project>/.loki/apps/<name>/` and symlinked into `<project>/.loki/bin/`: the
first under the package's own name, any further one as `<package>-<file>` — and
every name in `links` is symlinked to the first, so one binary answers to
several names. `loki install` rewrites these links from the current manifests,
so a changed `bin` or `links` list cannot leave an old name behind. `loki list`
prints each package's entry so you can see what a bare import resolves to, and
`loki verify` fails when a module shim or a link is missing, when a shim points
at a file other than the package's declared entry, or when that entry is gone;
`loki audit` and `loki doctor` report the same shim findings. `loki remove`
takes the shim and every link back out, leaving no dangling name on `PATH`; the
store entry stays because another project may be using it.

`loki clean` removes `build/` and `.loki/` — the project link farm with its bin
links, app binaries and module shims — while leaving `loki.lock`, `loki.toon`
and the shared store untouched; it works outside a package too, cleaning the
current directory, while `--target` still needs a package to look the target
up. `loki clean --profile <name>` removes only
`build/<name>` and leaves `.loki/` alone; `loki clean --target <name>` removes
only `build/<profile>/<package>/<name>` for that target, leaves the rest of
`build/` and `.loki/` alone, and refuses an unknown target by name. `loki clean
--global` removes the global link farm under `$LOKI_PREFIX` (default `~/.loki`)
— the bin links that point into `apps/`, `apps/` itself and the module shims
under `lib/` — leaving the project's `build/` and `.loki/` and any other files
in the prefix alone, and works outside a package. `loki build` recreates the
module shims it needs, and `loki install` restores the links.

The commands that never run the compiler — `clean`, `install`, `publish`,
`list`, `verify`, `script`, `add` and `remove` — answer before the toolchain is
resolved, so a missing or unsupported Tandem does not block them.

```
$ loki store
store /home/you/.loki/store
9f2c… a71b… ok

$ loki store clean
     Removed 1 store entry(ies) from /home/you/.loki/store
```

`loki store` lists each entry's sha256, tree digest and whether it still
verifies (`ok` or `corrupt`); `loki store clean` removes every entry and any
temporary download or staging directory.

## The catalog and the registry

A registry package is named in `loki.toon` under `require` and resolved
against the catalog in `catalog`:

```yaml
# loki.toon
entry: src/main.tdm
catalog: "https://raw.githubusercontent.com/Unanimous-Inc/packages/main/index.tdm"
deps: []
require[1]{name,version}:
  ansi,0.1.0
```

The catalog is one `name version url sha256` line per published version.

### Pinned and rolling dependencies

A dependency is **pinned to an exact version by default**: `version = "1.2.0"`
is the only version that satisfies it. A newer version appearing in the catalog
does not move it, and asking for a version the catalog does not publish is an
error naming the versions that exist. `loki add <name>` writes the highest
published version as that exact pin; `loki add <name>@<version>` pins a version
you choose.

A dependency is **rolling** when its version is the word `rolling` — the one
spelling loki accepts for it (`latest` is refused):

```yaml
# loki.toon
require[2]{name,version}:
  ansi,0.1.0
  gizmo,rolling
```

`loki add gizmo@rolling` writes that line. Resolution takes the highest
published version of a rolling package, and `loki.lock` records the exact
version it resolved to at install time (with its url, sha256 and tree), so
`verify` still answers offline and `install`/`build` reinstall exactly what was
locked. Only `loki refresh` moves a rolling dependency on to the catalog's
highest published version; it leaves pinned dependencies where they are.

**Rolling is experimental and not recommended for production; it is fine for
development.** A rolling dependency can change under a build without anything
in your repository changing, which is the opposite of what a reproducible
production build needs.

```
$ loki add ansi
     Added ansi 0.1.0 from https://…/index.tdm

$ loki install
     Wrote loki.lock: 0 path dependency(ies), 1 locked package(s)
```

`add <name>` records the resolved version in `require`, downloads the tarball
into the shared store, checks its bytes against the catalog's sha256 **before**
anything is unpacked, and writes the version, url, sha256, unpacked tree digest
and the package's own requirements into `loki.lock`. A tarball whose checksum
does not match is refused and leaves the store untouched; so is a lock entry
whose sha256 is not a 64-digit hex digest, and a tarball holding a symlink,
hardlink or device node, or a path outside the package directory. `install`
fetches every locked requirement whose store entry is missing or no longer
matches the lock; `install --locked` does the same from `loki.lock` alone,
without consulting the catalog. `install --offline` goes one step further: it
uses only the lock and the shared store, refuses a missing or stale lock or a
missing or corrupt store entry, and never fetches a tarball. `install` also
reconciles what it installed: when a locked package's version, `bin` or `links`
list changes, or a path dependency's or the root package's `bin`/`links`
changes, the old app binaries and links are removed before the new ones are
written. `install --locked` and `install --offline` do the same for the root
package and path dependencies.

```
$ loki install --offline
     Installed 2 locked package(s) from loki.lock (offline)

$ loki refresh
     Updated loki.lock: 0 path dependency(ies), 2 locked package(s)

$ loki remove ansi
     Removed ansi
```

`refresh` looks only rolling requirements up in the catalog again, moves each
to the highest published version, fetches any store entry that is missing or
changed and rewrites the lock; a pinned requirement stays at its exact version.
`remove <name>` takes a registry requirement out of `loki.toon`, removes its
shim and links, and rewrites the lock.

`verify` itself is still offline: it recomputes each store entry's tree digest
and refuses a tree that was edited after it was fetched. Apart from the
rolling-release check below (which `--offline` skips), the only network calls
are the catalog and tarball fetches named above.

### What a fetch checks, and what it does not

Every fetch does these steps in this order, and keeps the store entry only if
all of them pass:

1. **Size cap** — a download over 64 MiB is refused before it is written
   (`LOKI_MAX_DOWNLOAD` can lower the cap; it is a testing knob).
2. **sha256 before anything is written** — the downloaded bytes must hash to
   the catalog's digest; a mismatch is refused, exit 1, one sentence naming
   expected and got.
3. **Tar listing checked** — `tar -tzf` and `tar -tvzf` are both read: an
   absolute path, a `..` component, a symlink, a hard link, or any entry that
   is not a regular file or a directory is refused.
4. **Unpack to staging** — the tarball is unpacked into
   `store/.unpack-<sha256>/`, never straight into the final directory.
5. **Manifest required** — a top-level `package.tdm` must exist (a legacy
   tarball carries its install information inline; a split package carries
   `loki.toon` beside it).
6. **Tree digest** — the unpacked tree is hashed in path order and compared
   with the lock's `tree` when there is one. If the store entry already
   existed and no longer matches, it is removed and fetched again; if the fresh
   unpack still does not match the lock, it is refused and nothing is used.
7. **Atomic move** — only then is the staged directory renamed to
   `store/<sha256>/`.

**On every reuse** — every `build`, `run`, `test`, `bench`, `check` and
`verify` — the store entry's tree digest is recomputed and compared with
`loki.lock`. A store entry that fails verification is never built from: the
command refuses with a sentence naming the entry, the expected digest and the
one it got, and says to run `loki install`, which replaces the entry through
the same seven checks above.

**What is covered:** integrity against the catalog's sha256 and the lock's tree
digest, path runaway, links in the tarball, oversized downloads, a missing
manifest, and a tampered store entry on reuse.

**What is not covered:** there is **no signature**. The catalog is the trust
root: whoever can change `index.tdm` can name any tarball and its sha256, so a
compromised catalog (or a compromised GitHub account that can push to it) is
not detected here. `loki publish` checks name ownership through GitHub, but
that is an authorisation rule, not a signature over the bytes at install time.



## Searching the catalog

`loki search [term]` lists the catalog's package names matching `term`
(case-insensitive substring; no term lists every package), with the latest
published version and the repository that claims the name:

```
$ loki search an
ansi 0.3.0 octocat/ansi
```

`loki info <name>` shows the claim, the latest version and every published
version with its url and sha256; the latest is marked `*`:

```
$ loki info ansi
name    ansi
claim   octocat/ansi
latest  0.3.0
versions:
   0.1.0  https://…/ansi-0.1.0.tar.gz  …
  * 0.3.0  https://…/ansi-0.3.0.tar.gz  …
```

Both commands use the `catalog` named by the project's `loki.toon`, or the
default catalog outside a package. The claims ledger is read from `claims.tdm`
beside the catalog; a catalog without one shows `-` in search and
`(unclaimed)` in info. `loki info` refuses a name the catalog does not publish
and names the catalog it asked.

## Diagnostics

`loki doctor` checks the pieces a project depends on and prints one line per
check, `ok`, `skip` or `FAIL`, with a detail that names what is broken and the command
that repairs it. It exits 1 when any check fails:

```
$ loki doctor
ok   compiler  4.13.0 (TANDEM=/usr/local/bin/tandem) at /usr/local/bin/tandem
ok   store  2 entry(ies) in /home/you/.loki/store
ok   package  app in /home/you/app
ok   deps  2 path dependency(ies) load
ok   lock  0 package(s), 2 path dependency(ies)
ok   locked  no locked packages
ok   links  no installed binaries
ok   modules  installed modules are importable
ok   catalog  11 entries at https://raw.githubusercontent.com/Unanimous-Inc/packages/main/index.tdm
doctor: 9 check(s) ok
```

The checks are: `compiler` (the selected Tandem resolves and is supported),
`store` (no corrupt entry in the content-addressed store), `package` (the
manifest loads), `deps` (every path dependency loads), `lock` (loki.lock exists,
reads, and matches loki.toon and the catalog), `locked` (every locked package's
store tree matches the lock), `links` (every declared binary has its link),
`modules` (every locked package and path dependency has a module shim whose
entry is the one its manifest declares, and the file is there), and `catalog` (the catalog
named by the project, or the default, is reachable when the project has
registry requirements or names a catalog; with `--offline` the check is
reported as `skipped (--offline)` instead of fetching). A missing lock skips
the locked check; a missing package skips every project check. A missing or
unsupported Tandem prints `skip compiler …; build commands need a supported
Tandem` and does not fail the run, because none of the other checks needs a
compiler; the summary counts it as skipped (`doctor: 8 check(s) ok, 1
skipped`). `loki doctor` does not resolve or write anything.

## Auditing the lock and store

`loki audit` is an offline audit of `loki.lock`, the shared store, the
installed link farm and the manifest's reproducibility. It never resolves,
fetches or writes anything, reports every finding it can in one run with a
stable code, and exits 1 when there is an error; warnings alone exit 0 unless
`--strict` is given:

```
$ loki audit
warning: url-insecure: hello 0.2.0 url is not https: http://127.0.0.1:8080/hello-0.2.0.tar.gz
warning: rolling: gizmo is rolling (locked 0.2.0); a rolling dependency can change under a build
warning: path: geometry is a path dependency at ../geometry; its tree is not verified
audit: 0 error(s), 3 warning(s)
```

It checks:

- **manifest load** — a missing or unreadable `package.tdm`/`loki.toon` is an
  `error: manifest` finding rather than a bare exception;
- **lock consistency** — catalog mismatch, every direct and transitive
  requirement present and satisfied, no locked package that nothing requires,
  and path markers that match `deps`;
- **lock form** — a warning when `loki.lock` is not in canonical form
  (`loki install` rewrites it);
- **digest and URL shapes** — `X.Y.Z` versions, 64-hex `sha256` and `tree`
  digests, a url on every package, and a warning for a non-https url;
- **store integrity** — every locked package has a verifying store entry whose
  tree matches the lock, corrupt entries are named, and unreferenced entries or
  leftover staging directories are warnings;
- **reproducibility** — rolling requirements, path dependencies whose trees
  cannot be verified, locked packages whose own requirements roll, and a
  warning when the catalog URL is not https;
- **installed links and modules** — every declared binary link resolves, and
  every module shim points at the package's declared entry, which is there;
- **manifest form** — a warning when `loki.toon` is not canonical (`loki fmt`),
  or has comment lines that `loki fmt` will not rewrite.

`loki audit --strict` fails on warnings too, so CI can require a clean audit.

## Rolling release: there is no old loki

loki is rolling release and is never pinned. It is a package manager, so a
security fix has to reach every user once, in the latest build; keeping old
releases installable would keep the old bug installable too. This build stamps
the commit it was built from into the binary (`loki --version` prints it, along
with the Tandem releases it supports). Before answering any command except
`update`, `help` and `--version`, loki reads `build.txt` from the rolling
`latest` release:

- same build: the command runs;
- a different build: loki says so plainly and stops, and `loki update` is the
  one command it still runs;
- the release site cannot be reached: the command runs, because an offline box
  cannot learn that it is old;
- `--offline` was given: the check is skipped, so an offline command never
  waits on the release site.

```text
loki: this loki (build bb53d874c164) is out of date: the latest release is build 7e1c9a0f… . Loki is rolling, so no other command runs until you run `loki update`.
```

`loki update` downloads `loki-<version>-<target>.tar.gz` and `SHA256SUMS` from the
latest release, refuses a checksum mismatch or a malformed digest before writing
anything, refuses an archive holding a symlink, hardlink or device node or a
path outside its directory, unpacks to a staging directory beside the running
binary, runs `loki --version` on the staged binary, and `rename`s it over itself
in one step. There is no version argument: `loki update 4.12.0` is refused with
"loki is rolling: there is no version to pin". The release is the single tag
`latest`, replaced on every push to main; no versioned loki release is kept.
`LOKI_UPDATE_SITE` points the check and the update at a mirror or a local
fixture.

## Tandem versions

Tandem keeps its releases, and loki manages them the way fnm manages Node:

```
loki tandem install <version|latest>   # into ~/.loki/tandem/<version>/ (or $LOKI_HOME)
loki tandem list                       # installed, with default and project markers
loki tandem use <version>              # write .tandem-version at the project root
loki tandem default <version>          # default for projects without a version file
loki tandem current                    # what this directory resolves to
loki tandem uninstall <version>
```

Selection order for a build is the `TANDEM` environment variable, then
`.tandem-version` in this directory or the nearest parent, then the default
file `~/.loki/tandem/default`, then `tandem` on `PATH`. `loki tandem use`
writes `.tandem-version` at the project root — the nearest ancestor holding a
`package.tdm` — so running it from a subdirectory applies to the whole project;
outside a package it writes in the current directory. `loki tandem current` and
the build commands name a `TANDEM` path that cannot answer `--version` instead
of printing an empty version.

Installs download `tandem-<version>-<target>.tar.gz`, check it against the
release's `SHA256SUMS`, refuse a malformed digest, refuse an archive holding a
symlink, hardlink or device node or a path outside its directory, require a
`runtime/` directory and a regular `tandem` binary, and smoke-test the staged
launcher's `--version` against the requested version before moving it into
place. The launcher finds its runtime beside itself, so a `LOKI_HOME` with
spaces or quotes works. An existing directory that is missing the binary or
runtime is repaired rather than reported as installed. `LOKI_TANDEM_SITE` and
`LOKI_TANDEM_API` point the manager at a mirror or a local fixture.

Every Tandem release installs, including ones that predate loki support (before
4.12.0): they are selectable, and `loki tandem list` and `current` describe
them. Tandem is rolling release too, like Arch: there is no LTS, and the latest
Tandem is the supported one. A person may pin an older Tandem in a project for
their own reasons, but that pin is unsupported. loki's build and package
commands refuse a Tandem it does not support with a sentence naming the floor
(4.12.0 today, stated by `loki --version` and the release notes) and the fix:

```text
loki: selected tandem 4.11.0 is older than the 4.12.0 that this loki supports: releases before 4.12.0 predate the manifest keys and bare imports loki needs. Install a newer one with `loki tandem install latest` and select it with `loki tandem use <version>`.
```

## Publishing

A publish is a pull request against the catalog. `loki publish <version>` does
the whole of it from the package's repository:

```toml
# package.tdm
name   = "demo"
source = "octocat/demo"    # the GitHub repository that owns the name
loki   = "loki.toon"
```

```yaml
# loki.toon
entry: src/lib.tdm
```

```
$ loki publish 0.2.0 --dry-run
     tarball  /tmp/loki-publish-…/demo-0.2.0.tar.gz
     sha256   …
     index    demo 0.2.0 https://raw.githubusercontent.com/Unanimous-Inc/packages/main/dist/demo-0.2.0.tar.gz …
     claim    demo octocat/demo
     dry run: nothing was sent

$ loki publish 0.2.0
     Published demo 0.2.0 (demo-0.2.0.tar.gz, sha256 …)
Opened Unanimous-Inc/packages pull request: https://github.com/Unanimous-Inc/packages/pull/…
```

It tars `package.tdm`, `loki.toon`, `src/` and `tests/` at the top level, checks
the archive's listing with the same rule `install` uses (no absolute path, `..`,
symlink, hard link or special entry, and the top-level `package.tdm` and
`loki.toon` present), computes the sha256, and — signed in through `gh auth
login` (GitHub's device flow) — forks
`Unanimous-Inc/packages` if needed, commits the tarball to `dist/`, the index
line to `index.tdm` and (for a new name) the claim `<name> <owner>/<repo>` to
`claims.tdm` on a branch of the fork, and opens the pull request with the hash
and `source` filled in. `--repo owner/name` names another catalog; `--dry-run`
stops after the hash and leaves the tarball in a temporary directory.

It refuses a version already in the index, a version that disagrees with the
`version` in `package.tdm`, a tarball that would fail the install checks, a
manifest without `source`, and a name claimed by a different repository (moving
a name is an explicit transfer pull request). The catalog's CI recomputes the sha256 over the committed
tarball and verifies the pull request author owns `source`; `Unanimous-Inc/packages`
`docs/publishing.md` is the full rule.

## Proof

`examples/workspace` is four packages: `geometry` and `units` (leaves, one
library target each), `tool` (a binary installed under two names), and `app`,
whose binary depends on both leaves, with a test target of two units and a
benchmark. Measured on the development box (2 cores, load 2.4), `tandem 4.12.0`:

```
$ cd examples/workspace/app && loki build -j2      # from nothing
    Finished dev in 1.15s (6 units: 6 rebuilt, 0 cached)

$ loki build -j2                                  # no change
    Finished dev in 0.00s (nothing to do, 6 units up to date)

$ echo "// edit" >> ../geometry/src/rounding.tdm  # a leaf only the bench imports
$ loki build -j2
    Finished dev in 1.06s (6 units: 1 rebuilt, 5 cached)

$ echo "// edit" >> ../geometry/src/lib.tdm       # a leaf three units import
$ loki build -j2
    Finished dev in 2.00s (6 units: 4 rebuilt, 2 cached)
```

`-j1` and `-j4` produce byte-identical artefacts; a broken file exits 1 with one
`error:` line naming the unit and the compiler's diagnostic beneath it. Those
cases, and the rest of the command surface, are `tests/cli.sh`.

## Building loki

Loki is written in tandem and builds itself once a compiler exists:

```
make            # tandem build src/main.tdm -o bin/loki
make test       # tandem run tests/data.tdm && sh tests/cli.sh bin/loki
```

`make` uses the compiler directly only for bootstrapping; `loki build` in this
repository builds loki with loki's own manifest.

## Logo

The Cyanotype 01 logo assets live in `assets/`: `logo.svg` for dark grounds,
`logo-light.svg` for light grounds, `logo-on-field.svg` for Field Cobalt
grounds, `logo-mono.svg` and `mark-mono.svg` in `currentColor`, plus `mark.svg`
and `wordmark.svg`.

