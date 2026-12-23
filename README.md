# Loki

Loki is the name Tandem gives its package manager. Named after the trickster —
an agent that bends tools to its will.

**Docs status:** this page describes a repository that holds no code, at
`48b4f18`. There is no `loki` binary, no published package and no registry
address, and this page will not name one until there is.

## What works today

Nothing installs through Loki. The compiler already resolves a *local* package
directory on its own:

```sh
tandem pkg examples/packages/geometry   # the package and its load order
tandem run app.tdm                      # a program whose package.tdm names deps
```

A package is a directory with a `package.tdm` beside its sources — `name`,
`entry` and `deps`, where each dependency is a path to another such directory:

```
name  = "myapp"
entry = "main.tdm"
deps  = ["../bell"]
```

That is the whole package story in Tandem today: local directories, resolved
by the compiler, with no download step. Bell's README has a worked example.

## What Loki is for

Fetching a package by name — a registry, a lockfile, a version solve, an
install into a tree the compiler finds — is the job this repository exists for
and does not do yet. When the first command lands, this page will carry the
install line for it and the `--version` it reports; until then, a README that
promised one would be the lie.

## Licence

There is no licence file in this repository.
