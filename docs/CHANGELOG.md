# Changelog

## 2026-09-15

- **`edt` extracted from the Enix monorepo (`tools/enixedit/`) into this standalone `workbench`
  repository, and renamed `enixedit` → `edt`** (Enix tracker `01M2GMJN0`, ruled name `01M2HKGBM`),
  following the same shape `trk` took out of the same monorepo. History for the three moved source
  files (`edit.zig`, `main.zig`, `rx.zig`) preserved via `git filter-repo` on a throwaway clone (8
  commits, `2026-07-xx`–`2026-09-14`), then restructured into `src/` with a module root (`src/edt.zig`,
  re-exporting `edit.zig`/`rx.zig`) so a future consumer (the workbench MCP server, `01M29TNCR`) can
  import `edt`'s code as a Zig module the same way `main.zig`'s thin CLI shell does, rather than
  shelling out to a binary.
- **Project-specific glob-excludes became repo config, not a built-in constant.** `default_excluded_dirs`
  keeps only the VCS/build-cache set true of essentially any repo (`.git`, `.zig-cache`, `zig-out`); an
  optional per-repo `.edt-exclude.json` (`{"exclude": [...]}`) supplies the rest, matched with the same
  bare-vs-slash `.gitignore`-style anchoring rule as the built-in set. Enix's own project-specific
  entries (`.claude/worktrees`, `.claude/tmp-agent`, `.claude/gate-preserved`) moved into Enix's own
  `.edt-exclude.json`, landed in the same commit that removed them from this tool, so Enix's own
  behaviour is unchanged by the extraction.
- Test count: 41 (the pre-extraction split's count, unchanged in substance) + 4 new (the exclude-config
  feature's two-direction glob test, an `isExcludedDir` extra-excludes test, and two `loadExcludeConfig`
  tests) = 45, all passing (`zig build test`).
- Behaviour otherwise byte-identical to pre-extraction `enixedit`: verified across 7 real invocations
  (correct-count replace, wrong-count refusal, dry-run, `help apply`, `conflict list`, `conflict
  resolve`, an unknown verb) with only the tool name and its design-doc citation differing.
