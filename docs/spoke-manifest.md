# The first binary package: spoke (historical note)

**Historical note.** This page records spoke's original v1 manifest proposal, when `bin` and
`links` were first asked for and the install and build keys still lived in `package.tdm`. The
manifest has since been split: `package.tdm` holds metadata (`name`, `version`, `source`,
`compiler`, `loki`) and `loki.toon` holds `entry`, `deps`, `targets`, `bin` and `links`. The
catalog exists and spoke 0.1.0 is published in it.

`spoke` (`Unanimous-Inc/spoke`) is a rewrite of `grep` and the core unix utilities in tandem,
installed with `loki add spoke`. One file, one binary, dispatching on the name it was invoked
under, busybox style: the binary installs once and the tool names are symlinks beside it.

Its original `package.tdm` is written down here because it asked the v1 manifest for two keys the
specification did not name — the first package to need an extension.

```toml
# spoke -- grep and the core unix tools in tandem, as a loki package (v1 manifest).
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
2. **`links`** — the tool names to create as symlinks beside that file. It started with `grep`;
   the manifest now names all eighteen tools. The binary reads `argv[0]` and dispatches on the name
   it finds.

`loki` v1 read `name`, `entry`, `deps`, `compiler`, `catalog` and `require`, and spec decision 8
left binary packages out of v1, so a v1 resolver that ignored the two keys would install the source
tree with no tool name on `PATH` at all. That was the gap this proposal closed; `bin` and `links`
are now part of `loki.toon`.

## What installing it needed then, and what is true now

1. **The catalog.** As with `hel`, `Unanimous-Inc/packages` did not exist yet when this proposal was
   written. The catalog now exists and carries spoke 0.1.0.
2. **A tarball.** The specification's addressing is a tarball URL plus its sha256 in the lock,
   never a git revision. spoke now publishes `spoke-0.1.0.tar.gz` and is in the index.
3. **The compiler to read the manifest.** `tandem` 4.12.0 refused `compiler`, `catalog` and
   `require` in `package.tdm` (tandem#542), and refused `bin` and `links` behind them:

   ```
   $ tandem pkg .
   package.tdm:7: unknown key 'compiler' (name, entry, deps)
   ```

   That was tandem#542, since fixed: the metadata keys are accepted, and the install and build keys
   live in `loki.toon`.
4. **The tool names beside the binary.** `spoke` run as `spoke grep ...` and `spoke` run through a
   `grep` symlink are the same code path; a resolver that creates the links needs nothing else from
   the package.
