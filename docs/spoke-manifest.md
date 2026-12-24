# The first binary package: spoke

`spoke` (`Unanimous-Inc/spoke`) is a rewrite of `grep` and the core unix utilities in tandem,
intended to be installed with `loki add spoke`. One file, one binary, dispatching on the name it
was invoked under, busybox style: the binary installs once and the tool names are symlinks beside
it.

Its `package.tdm` is written down here because it asks the v1 manifest for two keys the
specification does not name — the first package to need an extension.

```tandem
# spoke -- grep and the core unix tools in tandem, as a loki package.
name     = "spoke"
entry    = "src/main.tdm"
compiler = "4.12.0"
catalog  = "https://raw.githubusercontent.com/Unanimous-Inc/packages/main/index.tdm"
deps     = []
require  = []
bin      = "bin/spoke"
links    = ["grep"]
```

## What the extension asks for

1. **`bin`** — the one file that lands on `PATH`: a relative path inside the unpacked tree holding
   the compiled multicall binary.
2. **`links`** — the tool names to create as symlinks beside that file. `grep` today; `sort`,
   `wc`, `head` and the rest as they land. The binary reads `argv[0]` and dispatches on the name it
   finds.

`loki` v1 reads `name`, `entry`, `deps`, `compiler`, `catalog` and `require`, and spec decision 8
leaves binary packages out of v1, so a v1 resolver that ignores the two keys installs the source
tree with no tool name on `PATH` at all. That is the gap: `spoke` ships as a branch and a manifest
until an extension decision says how `bin` and `links` are read, just as `hel` ships as a branch
until the catalog and a tarball exist.

## What installing it needs

1. **The catalog.** As with `hel`, `Unanimous-Inc/packages` does not exist yet, so `loki add
   spoke` has nowhere to resolve `spoke` to a `url` and a `sha256`.
2. **A tarball.** The specification's addressing is a tarball URL plus its sha256 in the lock,
   never a git revision. Publishing a release asset is the owner's call, so `spoke` ships as a
   branch and a manifest until then.
3. **The compiler to read the manifest.** `tandem` 4.12.0 refuses `compiler`, `catalog` and
   `require` in `package.tdm` (tandem#542), and refuses `bin` and `links` behind them:

   ```
   $ tandem pkg .
   package.tdm:7: unknown key 'compiler' (name, entry, deps)
   ```

   The binary builds directly (`tandem build src/main.tdm -o bin/spoke`) and passes its own test
   suite, so the package works; only `tandem pkg` refuses the file.
4. **The tool names beside the binary.** `spoke` run as `spoke grep ...` and `spoke` run through a
   `grep` symlink are the same code path; a resolver that creates the links needs nothing else from
   the package.
