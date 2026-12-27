# Loki

The build half of Tandem's package manager. Resolution decides *what* a project
is made of; loki decides *what to rebuild*, runs it in parallel, and gets out of
the way.

A tandem project is a `package.tdm` beside its sources. Loki reads that file
(it is the one the compiler already reads, extended rather than replaced),
consumes `loki.lock` for the dependency graph, and turns the project into units
of work with one content fingerprint each.

```
loki build            # every target, or one with --target
loki run              # build a binary target and run it
loki test             # build and run every test target
loki bench            # build and run every benchmark target
loki check            # typecheck everything, link nothing
loki clean            # remove the build directory
loki script <name>    # run a named script from package.tdm
loki publish <version>  # build the tarball, hash it, open the catalog pull request
loki update           # replace this loki with the latest rolling release
loki upgrade          # same as update: replace this loki with the latest rolling release
loki why <name>       # explain why a package is in loki.lock and who requires it
loki tree             # print the resolved dependency tree from loki.lock
loki search [term]    # search the catalog for package names
loki info <name>      # show a package's versions, claim and latest release
loki doctor           # check the compiler, store, links, catalog and lock consistency
loki lint             # check package.tdm for errors and publish hazards
loki store            # list the content-addressed package store (or `loki store clean`)
loki tandem install | list | use | default | current | uninstall
```

Dependency commands read and write the lockfile: `install`, `add <path>`,
`remove <name>`, `refresh`, `list`, `verify`; `loki why <name>` reads the lock
and explains which package requires a name and which lock entry pulls it in;
`loki tree` prints the whole resolved tree from the lock, marking direct,
transitive, path and orphan entries.
`loki search` and `loki info` read the catalog and its claims ledger; `loki
store` shows the shared package cache and `loki store clean` empties it; `loki
doctor` checks the compiler, store, package, path dependencies, lock, vendor
trees, links, modules and catalog and exits non-zero when any check fails;
`loki lint` checks `package.tdm` for errors and publish hazards without
resolving or building.

Options everywhere: `--profile <name>` (default `dev`), `--target <name>`,
`-j N` / `--jobs N` (default: one per core), `--locked` (refuse to resolve;
`install --locked` installs from the lock alone), `--force` (rebuild even when
current), `-v` (a unit's output when it succeeds),
`--use-experimental-global-install` (install into `$LOKI_PREFIX` instead of the
project).

## The manifest

`package.tdm` keeps `name`, `entry` and `deps` exactly as `tandem pkg` defines
them, and adds `compiler`, `catalog`, `require` from the package-manager spec
plus the three keys the build needs.

```toml
name     = "app"
entry    = "src/main.tdm"
compiler = "4.9.100"
deps     = ["../geometry", "../units"]

targets = [
  { name = "app",   kind = "binary",    sources = ["src/main.tdm"], roots = ["src"] },
  { name = "tests", kind = "test",      sources = ["tests/one.tdm", "tests/two.tdm"], roots = ["src", "tests"] },
  { name = "bench", kind = "benchmark", sources = ["bench/report.tdm"], roots = ["src", "bench"] },
  { name = "lib",   kind = "library",   roots = ["src"] },
]

profiles = [
  { name = "dev",     flags = ["-O0"] },
  { name = "release", flags = ["-O3"] },
]

scripts = [
  { name = "hello", run = "echo hello from app" },
]
```

A `deps` entry that is a bare name (`deps = ["redis"]`) is an installed package,
resolved through the same search the compiler uses for a bare import: the loki
prefix, then `vendor/<name>` and `<name>` from the package directory upward.

### Keys

Every key loki reads, and nothing else — an unknown key is refused with its line
number:

| key | required | type | meaning |
| --- | --- | --- | --- |
| `name` | yes | string | the package name a bare import and the lock use |
| `entry` | yes | string | the module `import … from "<name>"` resolves to; a manifest without one is refused by name |
| `deps` | no | `string[]` | path dependencies (relative to the package) or bare installed package names |
| `require` | no | `{ name, version }[]` | dependencies; `version` is an exact pinned version, or `rolling` |
| `compiler` | no | string | the compiler version the package expects |
| `catalog` | no | string | the catalog the lock records |
| `source` | no | string | the GitHub repository that owns the package name, as `"owner/repo"`; `loki publish` requires it |
| `targets` | no | `{ name, kind, sources?, roots? }[]` | `kind` is `binary`, `test`, `benchmark` or `library` |
| `profiles` | no | `{ name, flags }[]` | defaults: `dev` = `-O0`, `release` = `-O3` |
| `scripts` | no | `{ name, run }[]` | `loki script <name>` runs `run` through `sh -c` |
| `bin` | no | `string[]` | artefacts `loki install` copies to `<install root>/apps/<name>/` and links into `<install root>/bin/` (the project's `.loki/` by default, `$LOKI_PREFIX` behind the global flag) |
| `links` | no | `string[]` | bare extra names that point at the first `bin` |

`bin` entries are package-relative paths to built artefacts; each `links` name
must be a bare name (no `/`) and needs a `bin` to point at.

- **Kinds.** A `binary`, `test` or `benchmark` target compiles one executable per
  entry in `sources`. A `library` target compiles nothing: each of its files is
  typechecked, and the unit's artefact is a stamp. `roots` are directories whose
  `.tdm` files belong to the target — they are inputs to every unit of it, and
  for a library they are the files that get a check unit each.
- **Profiles.** `flags` are handed to the compiler verbatim (`-O0`…`-O3`, `-g`,
  `--keep`). The profile is part of every fingerprint and every artefact path, so
  dev and release artefacts never collide. With no `profiles` key, `dev` is
  `-O0` and `release` is `-O3`.
- **Scripts.** `loki script <name>` runs the command in the package directory
  through `sh -c` with this terminal attached; `loki script` lists them.
- Unknown keys are refused with a line number rather than ignored, because a
  misspelled `targets` that silently did nothing would be worse.

## Linting the manifest

`loki lint` checks `package.tdm` without resolving, building or writing
anything. It reports every finding it can in one run, with the line it came
from, and exits 1 when there is an error; warnings alone exit 0:

```
$ loki lint
package.tdm:12: error: unknown key 'foo' (name, entry, deps, require, compiler, catalog, source, targets, scripts, profiles, bin, links)
package.tdm:1: warning: no source; loki publish will refuse (add source = "owner/repo")
lint: 1 error(s), 1 warning(s) in package.tdm
```

It checks the keys and their types, the required `name` and `entry` (and that
the entry file exists), the `source` shape (and warns when it is missing, since
`loki publish` requires it), the `compiler` version and `catalog` URL shapes,
duplicate and malformed `require` entries, `deps` entries (duplicates, missing
path dependencies, bare names that are not installed), every target's kind,
sources and roots (and that the files and directories exist), duplicate script
and profile names, and `bin`/`links` shapes. A clean manifest prints
`lint: package.tdm is clean`.

## Units and fingerprints

A unit is one compiler invocation. Its fingerprint is a sha256 over:

- the unit's own file and every `.tdm` file it reaches through `import`
  statements (transitively, resolved on disk),
- the action (`build` or `check`), the target name and the profile's flags,
- the compiler version.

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
sorted by name, one fixed field order, one block per dependency. The file is
read as lockfile version 1; any other version, and two package or path blocks
with the same name, are refused by name:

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
is taken from `vendor/<name>` and refused when it is not installed; a path
dependency is resolved from `deps` and recorded as a marker. A rolling
requirement's block carries the exact version, url, sha256 and tree it resolved
to when it was installed, so `verify` answers from the lock without the network.
When the lock is
missing or out of date, the command rewrites it first — unless `--locked` was
given, in which case loki refuses to resolve and says what is stale and why.
With a current lock, `--locked` resolves nothing and rewrites no lock; `loki
install --locked` installs from the lock alone — taking any missing or
mismatched vendor tree from the content-addressed store when it has a verified
copy, otherwise fetching it from the url and sha256 the lock records, and
installing its bins and modules — without reading the catalog. A lock resolved
against a different `catalog` than the manifest names (or the default when it
names none) is out of date, and `--locked` refuses it.

`verify` recomputes every locked tree digest from `vendor/` (direct and
transitive packages alike), checks that every installed package's entry is
where a bare import will look for it, and says every path dependency is *not
verified*, because a directory being edited is not a fact the lock can hold. It
makes no network call.

## Why a package is locked

`loki why <name>` reads `package.tdm` and `loki.lock` as they are — it never
resolves or writes anything — and prints every chain from a direct requirement
to `name`, then the lock entry that pulls it in:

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
the name is required in `package.tdm` but not locked, when a path dependency is
in `deps` but not in the lock, and when the name is not in the lock at all.
`loki why <root>` names the project itself.

## The dependency tree

`loki tree` reads `package.tdm` and `loki.lock` as they are — it never resolves
or writes anything — and prints the resolved tree from the root, two spaces per
level:

```
$ loki tree
app
  liba 0.1.0  direct
    base 0.1.0  transitive
  geometry  path ../geometry
```

Each line carries its marker: `direct` for a requirement in `package.tdm`,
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

## Installing: `bin`, `links` and bare imports

A package's manifest names the modules a bare import resolves to and the
binaries it installs:

```toml
name  = "redis"
entry = "src/lib.tdm"          # required: `import { connect } from "redis"`
bin   = ["build/dev/redis/redis/src-main.bin"]
links = ["redis-cli"]          # extra names that answer to that binary
```

`entry` is required — a manifest without one is refused by name rather than
guessed at. A consumer writes `import { connect } from "redis"` (or
`"redis.tdm"`), which resolves to the package's `entry`. A specifier that
contains a slash is a path relative to the importer, not a package subpath, so
`"redis/src/sub.tdm"` does not reach into the installed package.

Packages are **project-level**: a package is a `package.tdm` in its project,
and `loki install` installs into that project and nowhere else. Each path
dependency is copied to `<project>/vendor/<name>/` (a locked package is already
there from the fetch), which is the `vendor/` directory the loader walks upward
from the importer and reads `package.tdm` from, following its `entry`. For a
package that declares `bin`, each artefact is copied to
`<project>/.loki/apps/<name>/` and symlinked into `<project>/.loki/bin/`: the
first under the package's own name, any further one as `<package>-<file>` — and
every name in `links` is symlinked to the first, so one binary answers to
several names. `loki list` and `loki verify` print the entry
so you can see what a bare import resolves to, and `verify` fails when an
installed entry or link is missing or points somewhere else. `loki remove`
takes the module and every link back out, leaving no dangling name on `PATH`.

A **global** install — modules under `$LOKI_PREFIX/lib/<name>/` and binaries
under `$LOKI_PREFIX/apps/` and `$LOKI_PREFIX/bin/`, `$LOKI_PREFIX` defaulting to
`~/.loki` — is experimental and happens only when
`--use-experimental-global-install` is passed on `install`, `verify` or
`remove`. Without the flag `LOKI_PREFIX` is not read and nothing is written
outside the project.

## The catalog and the registry

A registry package is named in `package.tdm` under `require` and resolved
against the catalog in `catalog`:

```toml
name     = "app"
entry    = "src/main.tdm"
compiler = "4.12.0"
catalog  = "https://raw.githubusercontent.com/Unanimous-Inc/packages/main/index.tdm"
deps     = []
require  = [{ name = "ansi", version = "0.1.0" }]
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

```toml
require = [
  { name = "ansi",  version = "0.1.0" },     # pinned: stays at 0.1.0
  { name = "gizmo", version = "rolling" },   # rolling: latest published
]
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
to `vendor/<name>`, checks its bytes against the catalog's sha256 **before**
anything is unpacked, and writes the version, url, sha256, unpacked tree digest
and the package's own requirements into `loki.lock`. Transitive requirements
are resolved and locked beside the direct one, and `list` and `verify` show
them too. A tarball whose checksum does not match is refused and leaves
`vendor/<name>` untouched; so is a lock entry whose sha256 is not a 64-digit
hex digest, and a tarball holding a symlink, hardlink or device node, or a path
outside the package directory. `add` resolves and installs the new package
before writing `package.tdm` or `loki.lock`, so a failed add leaves the
manifest, lock and existing vendor trees as they were; a successful add also
installs the package's bins and module. `install` fetches every locked
requirement whose vendor tree is missing or no longer matches the lock, and
removes vendor trees, modules and links for packages the manifest no longer
requires. Two requirements that cannot agree on a version are refused with an
error naming both, never resolved by overwriting one with the other.

```
$ loki refresh
     Updated loki.lock: 0 path dependency(ies), 2 locked package(s)

$ loki remove ansi
     Removed ansi
```

`refresh` looks only rolling requirements up in the catalog again, moves each
to the highest published version, replaces `vendor/<name>`, reinstalls the
package's bins and module, drops links an older version installed, and rewrites
the lock; a pinned requirement stays at its exact version. `remove <name>` takes
a dependency out of `package.tdm`, rewrites the lock, and deletes the vendor
tree, installed module and bin links of every package that is no longer
required — including transitive packages that only the removed one needed.

`verify` itself is still offline: it recomputes each `vendor/<name>` tree digest
and refuses a tree that was edited after it was fetched. The only network call
any command makes before it runs is the rolling-release check below.

## Content-addressed store

Every verified unpack is also copied into a shared store keyed by the tarball's
sha256, under `$LOKI_STORE` (default `$LOKI_HOME/store`, or `~/.loki/store`).
The store holds the unpacked tree and a sidecar with its tree digest. Before a
package is downloaded, loki looks for a store entry whose tree still hashes to
the recorded digest and, when the lock names an expected tree, to that digest
too; a match is copied into `vendor/<name>` with no network call, and a corrupt
entry is removed and fetched again. A fresh unpack is added to the store after
its checksum and tree digest pass, so a package is downloaded and unpacked once
across every project on the machine. A failed store write never fails an
install: the store is a cache.

```
$ loki store
store /home/you/.loki/store
9f2c… a71b… ok

$ loki store clean
     Removed 1 store entry(ies) from /home/you/.loki/store
```

`loki store` lists each entry's sha256, tree digest and whether it still
verifies; `loki store clean` removes every entry and any temporary staging
directories.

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

Both commands use the `catalog` named by the project's `package.tdm`, or the
default catalog outside a package. The claims ledger is read from `claims.tdm`
beside the catalog; a catalog without one shows `-` in search and
`(unclaimed)` in info. `loki info` refuses a name the catalog does not publish
and names the catalog it asked.

## Diagnostics

`loki doctor` checks the pieces a project depends on and prints one line per
check, `ok` or `FAIL`, with a detail that names what is broken and the command
that repairs it. It exits 1 when any check fails:

```
$ loki doctor
ok   compiler  4.13.0 (TANDEM=/usr/local/bin/tandem) at /usr/local/bin/tandem
ok   store  2 entry(ies) in /home/you/.loki/store
ok   package  app in /home/you/app
ok   deps  2 path dependency(ies) load
ok   lock  0 package(s), 2 path dependency(ies)
ok   vendor  no locked packages
ok   links  no installed binaries
ok   modules  installed modules are importable
ok   catalog  11 entries at https://raw.githubusercontent.com/Unanimous-Inc/packages/main/index.tdm
doctor: 9 check(s) ok
```

The checks are: `compiler` (the selected Tandem resolves and is supported),
`store` (no corrupt entry in the content-addressed store), `package` (the
manifest loads), `deps` (every path dependency loads), `lock` (loki.lock exists,
reads, and matches package.tdm and the catalog), `vendor` (every locked package
is in vendor/ and its tree digest matches the lock), `links` (every declared
binary has its link), `modules` (every installed module's entry exists), and
`catalog` (the catalog named by the project, or the default, is reachable when
the project has registry requirements or names a catalog). A missing lock skips
the vendor check; a missing package skips every project check. `loki doctor`
does not resolve or write anything.

## Rolling release: there is no old loki

loki is rolling release and is never pinned. It is a package manager, so a
security fix has to reach every user once, in the latest build; keeping old
releases installable would keep the old bug installable too. This build stamps
the commit it was built from into the binary (`loki --version` prints it, along
with the Tandem releases it supports). Before answering any command except
`update`, `upgrade`, `help` and `--version`, loki reads `build.txt` from the
rolling `latest` release:

- same build: the command runs;
- a different build: loki says so plainly and stops, and `loki update` (or its
  alias `loki upgrade`) is the one command it still runs;
- the release site cannot be reached: the command runs, because an offline box
  cannot learn that it is old.

```text
loki: this loki (build bb53d874c164) is out of date: the latest release is build 7e1c9a0f… . Loki is rolling, so no other command runs until you run `loki update`.
```

`loki update` (also spelled `loki upgrade`) downloads `loki-<target>.tar.gz` and
`SHA256SUMS` from the latest release, refuses a checksum mismatch or a malformed
digest before writing anything, refuses an archive holding a symlink, hardlink
or device node or a path outside its directory, unpacks to a staging directory
beside the running binary, runs `loki --version` on the staged binary, and
`rename`s it over itself in one step. There is no version argument: `loki update
4.12.0` and `loki upgrade 4.12.0` are refused with "loki is rolling: there is no
version to pin". The release is the single tag `latest`, replaced on every push
to main; no versioned loki release is kept. `LOKI_UPDATE_SITE` points the check
and the update at a mirror or a local fixture.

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
name   = "demo"
entry  = "src/lib.tdm"
source = "octocat/demo"    # the GitHub repository that owns the name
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

It tars `package.tdm`, `src/` and `tests/` at the top level, computes the
sha256, and — signed in through `gh auth login` (GitHub's device flow) — forks
`Unanimous-Inc/packages` if needed, commits the tarball to `dist/`, the index
line to `index.tdm` and (for a new name) the claim `<name> <owner>/<repo>` to
`claims.tdm` on a branch of the fork, and opens the pull request with the hash
and `source` filled in. `--repo owner/name` names another catalog; `--dry-run`
stops after the hash and leaves the tarball in a temporary directory.

It refuses a version already in the index, a manifest without `source`, and a
name claimed by a different repository (moving a name is an explicit transfer
pull request). The catalog's CI recomputes the sha256 over the committed
tarball and verifies the pull request author owns `source`; `Unanimous-Inc/packages`
`docs/publishing.md` is the full rule.

## Proof

`examples/workspace` is three packages: `geometry` and `units` (leaves, one
library target each) and `app`, whose binary depends on both, with a test target
of two units and a benchmark. Measured on the development box (2 cores, load
2.4), `tandem 4.12.0`:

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
make release-check  # package bin/loki and verify SHA256SUMS the way the release workflow does
```

`make` uses the compiler directly only for bootstrapping; `loki build` in this
repository builds loki with loki's own manifest.
