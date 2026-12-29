# The first package manifest: hel (historical note)

**Historical note.** This page records hel's original v1 manifest proposal: one `package.tdm`
carrying both the package metadata and the install, build and dependency keys. The manifest has
since been split: `package.tdm` holds metadata (`name`, `version`, `source`, `compiler`, `loki`) and
`loki.toon` holds `entry`, `deps`, `require`, `catalog` and the targets. The catalog exists and hel
0.1.0 is published in it.

`hel` (`Unanimous-Inc/hel`) is a confined, resumable JavaScript runtime written in tandem, installed
with `loki add hel`. Its `package.tdm` was the first manifest to use every key the v1 specification
named, so it is recorded here as the shape the package manager started from.

```toml
# hel -- a confined, resumable JavaScript runtime, as a loki package (v1 manifest).
name     = "hel"
entry    = "src/main.tdm"
compiler = "4.12.0"
catalog  = "https://raw.githubusercontent.com/Unanimous-Inc/packages/main/index.tdm"
deps     = []
require  = []
```

## What installing it needed then, and what is true now

1. **A catalog.** `Unanimous-Inc/packages` did not exist yet when this manifest was written, so
   `loki add hel` had nowhere to resolve `hel` to a `url` and a `sha256`. The catalog now exists and
   carries hel 0.1.0.
2. **A tarball.** The specification's addressing is a tarball URL plus its sha256 in the lock, never
   a git revision. hel now publishes `hel-0.1.0.tar.gz` and is in the index.
3. **The compiler to read the manifest.** `tandem` 4.12.0 refused `compiler`, `catalog` and
   `require` in `package.tdm`:

   ```
   $ tandem pkg .
   package.tdm:4: unknown key 'compiler' (name, entry, deps)
   ```

   That was tandem#542, since fixed: the metadata keys are accepted, and a package manifest is now
   split between `package.tdm` and `loki.toon`.
4. **`hel`'s own requirements.** None: `require` is empty, and the entry needs only the tandem
   runtime (`os`, `fs`, `JSON`, `Math`), so a compiler at or above the 4.12.0 floor is the whole
   dependency set.
