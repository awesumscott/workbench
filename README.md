# edt — strict bulk edits for the things a native `Edit` tool can't express

A small, strict Zig host tool for file edits a single-site edit tool structurally cannot do:
multi-file, regex-driven, programmatic, and per-hunk merge-conflict repair. It replaces reaching for a
hand-rolled shell/Python heredoc, whose failure mode is silent — a `str.replace` that matches zero or
nine times when you expected one just does the wrong thing and says nothing.

Why it exists: `count` is an **assertion**, not a limit. An edit whose anchor matches any other number
of times than asserted fails the **whole** run and writes **nothing** — no partial edits, no silent
no-op, no silent over-write. See [`docs/design.md`](docs/design.md) for the full argument (the
measured shell-heredoc corpus, the transport ruling, and every rejected alternative).

`edt` is a rename + extraction of Enix's `enixedit` into its own repository, following the same shape
`trk` took out of the same monorepo — its own repo means both `trk` and `edt` are consumable from any
project, and the future `workbench` MCP server (this repo) imports `edt`'s code as a Zig module rather
than shelling out to it.

## Install

`edt` needs only a [Zig](https://ziglang.org) 0.17.1 toolchain (`build.zig.zon`'s `minimum_zig_version`)
and builds native for Linux, macOS, and Windows (`edt.exe`, chosen automatically from the build target).

```
git clone <this-repo> workbench && cd workbench
zig build -Doptimize=safe     # -> zig-out/bin/edt
```

Install onto your PATH with Zig's built-in `--prefix` (installs to `<prefix>/bin`):

```
zig build --prefix ~/.local -Doptimize=safe   # Linux/macOS -> ~/.local/bin/edt
zig build --prefix C:\Tools -Doptimize=safe   # Windows     -> C:\Tools\bin\edt.exe
```

If your PATH directory is *flat* (no trailing `bin`), drop the binary straight in with
`--prefix-exe-dir .`:

```
zig build --prefix <dir> --prefix-exe-dir . -Doptimize=safe   # -> <dir>/edt
```

Re-run the same command to redeploy after pulling changes. Run `zig build test` to run the host test
suite.

## Quick start

```
edt replace --file build.zig --find old_name --to new_name --count 3
edt replace --glob "src/**/*.zig" --find old_name --to new_name --count 1
edt apply --plan plan.json --dry-run
edt conflict list --file Makefile
edt conflict resolve --file Makefile --hunk 0 --keep both --flip
```

Every verb self-documents: `edt help [<verb>]` (or `<verb> --help`) prints its synopsis, flags, and an
example; bare `edt` prints the overview.

## Verbs

`apply` (run a JSON plan) · `replace` · `regex` · `replace_between` · `append` · `conflict list` ·
`conflict resolve` — see `docs/design.md` for what each op does and why the regex subset excludes
capture groups, alternation, and `{m,n}`.

## Project-specific glob excludes

`--glob` always prunes `.git`, `.zig-cache`, and `zig-out`. A repo can add its own excludes (an agent
harness's own worktree/scratch directories, say) via the `edt.exclude` key of an optional
`.workbench.json` at its work tree top (docs/server.md "Config"):

```json
{ "edt": { "exclude": [".claude/worktrees", ".claude/tmp-agent", ".claude/gate-preserved"] } }
```

Discovered by walking up from the call's own root (the `--glob` directory, or a single `--file`'s own
directory) to the enclosing work tree's top level. Matching follows `.gitignore`'s own anchoring rule: a
bare name matches at any depth, a `/`-bearing entry is anchored to the config file's directory and
rebased onto the call's own root when that root is a subdirectory. No config file means no
project-specific excludes — see `docs/design.md`'s "`--glob` exclusions" section for the full design and
the two-direction test. (A dedicated `.edt-exclude.json` predated this unification; a lone one is no
longer read at all.)

## Design

The full rationale — the measured shell-heredoc corpus, the transport ruling, the strictness
invariants, the code shape (`edt.zig` as the importable module `main.zig` is a thin CLI shell over),
and every rejected alternative — is in [`docs/design.md`](docs/design.md).

## License

GPL-3.0-or-later — see [`LICENSE`](LICENSE). Copyright (C) 2026 Scott Lowe.
