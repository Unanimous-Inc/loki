# Changelog

## Unreleased

- `loki list` reads the manifest and `loki.lock` as they are: it no longer
  resolves a stale lock, fetches the catalog or writes `.loki/lib` shims, and
  refuses a missing or stale lock by name.
- `loki verify`, `loki audit` and `loki doctor` fail when a locked package or
  path dependency has no module shim, or a shim that points at any file other
  than the entry the package declares; `loki install` rewrites a shim that
  points elsewhere and leaves a correct one alone. `loki verify` now reads the
  lock as it is and never rebuilds the link farm, so a missing or wrong shim is
  reported instead of silently fixed first; a missing, stale or unsupported
  `loki.lock` is refused by name instead of resolved.
- `loki script` reads `loki.toon` alone: it needs no `loki.lock`, never
  resolves or writes one, and works without a compiler.
- Unit fingerprints carry the selected Tandem version (`TANDEM`, `.tandem-version`
  or the default) instead of the runtime that built loki, so switching Tandem
  rebuilds every unit.
- `loki doctor` reports a missing or unsupported Tandem as `skip compiler` and
  still exits 0 when every other check passes, because none of the other checks
  needs a compiler; the summary counts skipped checks.
- `loki clean` works outside a package, removing the current directory's
  `build/` and `.loki/`; `loki clean --target` still needs a package to look
  the target up.
- `loki clean`, `loki install`, `loki publish`, `loki refresh`, `loki add`,
  `loki remove`, `loki list`, `loki verify` and `loki script` no longer resolve
  the compiler first, so a missing or unsupported Tandem does not block a
  command that never runs it; `loki clean --global` also works outside a
  package.
- `loki publish` checks the tarball it built with the install tar-listing
  rule (no links, special entries or escaping paths, with top-level
  `package.tdm` and `loki.toon`) and refuses a version that disagrees with
  `package.tdm`'s `version` before sending anything; the command is exercised
  end to end by installing its published tarball into a clean store and by
  refusing a tampered catalog digest.
- `loki clean --global` removes the global link farm under `$LOKI_PREFIX` — the
  bin links that point into `apps/`, `apps/` itself and the module shims under
  `lib/` — and leaves the project's `build/`, `.loki/` and any other files in
  the prefix alone.
- `loki clean --target <name>` removes only `build/<profile>/<package>/<name>`
  for that target, leaves the rest of `build/` and `.loki/` alone, and refuses
  an unknown target by name.
- `loki clean` removes `build/` and `.loki/` (bin links, app binaries and
  module shims) while leaving `loki.lock`, `loki.toon` and the shared store
  untouched; `loki clean --profile <name>` removes only `build/<name>` and
  leaves `.loki/` alone.
- `loki script <name> [args...]` passes arguments after the script name, and
  anything after `--`, to `sh -c` as positional parameters (`$1`, `$@`) without
  rewriting the command string.
- `loki install` reconciles installed links and app binaries when a locked
  package's version, `bin` or `links` list changes, or when a path dependency's
  or the root package's `bin`/`links` changes, instead of leaving stale names
  behind; `install --locked` and `install --offline` reconcile the root package
  and path dependencies too.
- `loki --offline` and `loki install --offline` use an existing `loki.lock` and
  the shared store without network: they skip the rolling-release check, refuse
  a missing or stale lock and missing or corrupt store entries, and refuse
  commands that must fetch (`update`, `upgrade`, `refresh`, `add`, `remove`,
  `search`, `info`, `outdated` with locked packages, `publish` without
  `--dry-run`, `tandem install`); `doctor --offline` skips its catalog check.
- `loki init [name]` scaffolds a binary or `--lib` library package with a
  canonical `loki.toon`, source file and `.gitignore`, refusing to overwrite
  existing files.
- `loki outdated` compares every locked package with the catalog's latest
  version, marking direct pinned/rolling and transitive requirements, with
  `--all` and `--json`.
- `loki audit` reports every lock, store, link and reproducibility finding in
  one offline run, with `--strict` to fail on warnings.
- `loki fmt` rewrites `loki.toon` in canonical TOON form, with `--check` for CI
  and `--stdout` for editors; a file with comment lines is refused rather than
  silently losing them.
- The repository's own `package.tdm` is split into metadata plus `loki.toon`,
  so `loki build` builds loki from its own manifest.
- Logo assets live under `assets/`.
