# Changelog

## Unreleased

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
