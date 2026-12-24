# The first package manifest: hel

`hel` (`Unanimous-Inc/hel`) is a confined, resumable JavaScript runtime written in tandem, intended to
be installed with `loki add hel`. Its `package.tdm` is the first manifest to use every key the v1
specification names, so it is written down here as the shape the package manager has to resolve.

```tandem
# hel -- a confined, resumable JavaScript runtime, as a loki package.
name     = "hel"
entry    = "src/main.tdm"
compiler = "4.12.0"
catalog  = "https://raw.githubusercontent.com/Unanimous-Inc/packages/main/index.tdm"
deps     = []
require  = []
```

## What installing it needs

1. **A catalog.** `Unanimous-Inc/packages` does not exist yet, so `loki add hel` has nowhere to
   resolve `hel` to a `url` and a `sha256`. The manifest names the catalog the specification fixes;
   the repository itself is still an empty slot.
2. **A tarball.** The specification's addressing is a tarball URL plus its sha256 in the lock, never
   a git revision. Publishing a release asset is the owner's call, so hel ships as a branch and a
   manifest until then.
3. **The compiler to read the manifest.** `tandem` 4.12.0 refuses `compiler`, `catalog` and
   `require` in `package.tdm`:

   ```
   $ tandem pkg .
   package.tdm:4: unknown key 'compiler' (name, entry, deps)
   ```

   That is tandem#542, still open. Until it lands, `loki add hel` can resolve and unpack the tree but
   `tandem run <dir>` inside it fails on the manifest's own keys. hel's entry builds directly
   (`tandem build src/main.tdm`), so the package works; only `tandem pkg` refuses the file.
4. **`hel`'s own requirements.** None: `require` is empty, and the entry needs only the tandem
   runtime (`os`, `fs`, `JSON`, `Math`), so a compiler at or above the 4.12.0 floor is the whole
   dependency set.
