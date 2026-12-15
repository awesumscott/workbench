# Changelog

## 2026-12-15

- **edt regex matches follow sed's empty-match rule; the line-ending guard covers every result** (review round 2). An empty match right after a non-empty one is skipped (one shared walk for the count, the rewrite and the sites), so `[ \t]*$` is one match per line; an edit that leaves a lone CR is refused even when no LF remains; a refused `$` template previews faithfully and the CLI refusal footer no longer says only "did not match exactly".
- **workbench 3.0.0**: the tool-surface gap arcs (trk `01M9B9ZRD`, `01M9B9C0E`), below. The major bump is the `edt` module's compile-breaking API (`keepOf` takes `to`; `KeepSide`/`Keep` gain `text`; `ConflictResolveOutcome` gains `ending_refused`; docs/server.md "Migrating to 3.0.0"), plus three contract changes to `edt regex`: `$` in a replacement is interpreted (`$&`, `$$`; any other `$` refused), `^`/`$` anchor per line, and replacement text follows the file's line ending.
- **Lane primitives** (trk `01M9BAFFN`, ruling `01M9BAEHG`): `git_merge`, `git_merge_abort` (subagent-callable, main-checkout policy applies), `git_worktree_add`, `git_worktree_remove`, `git_branch_create`, `git_branch_delete` (orchestrator-only). No force, `--no-verify`, squash, strategy options or `-D`. Additive.
- **`git_blame` and `git_log` `pickaxe`** (trk `01M9BA0EA`): a bounded (`blame_lines`) porcelain blame of a line range, and `-S`/`-G` history search in `git_log`. Read-only, cancelable. Additive.
- **git review fixes (round 2)**: the worktree list is read with `-z` so a path with a newline parses; `git_worktree_add` refuses control characters in `path`; `git_fetch` refuses a remote with no `remote.<r>.url` (legacy `remotes/`/`branches/` files).
- **git review fixes**: `git_worktree_add` without `new_branch` accepts only an existing local branch and a new branch never tracks; `git_log` refuses `pickaxe` with `grep` and `-G` is documented as extended regex; `git_blame` `orig_path` is unquoted; `git_fetch` passes `--no-tags` and refuses a remote whose refspec writes outside `refs/remotes/<r>/` or that mirrors; `git_mv` allows a case-only rename; path-resolve errors are reported as themselves.
- **`git_fetch`** (trk `01M9BA0E7`): refreshes remote-tracking refs so `ahead`/`behind` are true; no prune, force, refspec or local-branch update; the `git_push` classifier and retry loop, now shared. Subagent-callable. Additive.
- **`git_rm` and `git_mv`** (trk `01M9BA0E4`): delete or rename tracked files inside a root. Root-locked, `runs_to_completion`, subagent-callable and covered by `scope.subagent_main_checkout_writes` like `git_add`. Neither forces, recurses or creates directories; commit with `git_commit` naming a deletion's path or both sides of a rename (docs/server.md "git"). Additive.
- **`zig_build`** (trk `01M9BAFFT`): `zig build <steps...> -D<name>=<value>...` without Bash, from a root, bounded by a required `timeout_s` and cancelable (the whole process group ends). Only step names and `-D` options are expressible: a step starting with `-`, or an option name that is empty, starts with `-` or holds `=`, is refused before anything runs. New `.workbench.json` `zig` keys: `exe`, `global_cache_dir` (exported as `ZIG_GLOBAL_CACHE_DIR`; `/tmp` and the temp dir refused) and `lock` (an exclusive file lock held for the whole build, `flock(1)`-compatible, waited for inside `timeout_s`). The result carries `errors` parsed from zig's `file:line:col: error:` lines, `log_tail`, `lock_wait_ms`, which zig ran and the cache dirs used. Subagent-callable, and argument-aware under `scope.subagent_main_checkout_writes: deny` (a `root` in a main checkout is denied). The `zig` paths may be `~/`-relative; temp-dir checks resolve symlinks, cover `/var/tmp` and an inherited `ZIG_GLOBAL_CACHE_DIR`; `timeout_s` must be positive. Additive. This repository's own `.workbench.json` sets the cache dir and lock the build rule names.
- **edt regex anchors are per line** (trk `01M9B9FP3`). `^` matches at the file start or after a `\n`, `$` at the file end or before a `\n`/`\r\n` (the `\r` is not consumed), and `.` no longer matches the `\r` of a `\r\n`. Contract change: a `^`/`$` pattern that matched once may now match per line; `count` refuses it rather than over-editing. `wait`'s `file_line` is unchanged (it matches one line at a time). docs/server.md "Migrating, `^` and `$` are per line".
- **edt regex replacement: `$&`** (trk `01M9B9CWY`). In `op: regex` only, `$&` in the replacement is the matched text and `$$` a literal `$`; any other `$` is refused. Contract change: a regex replacement that contained a literal `$` must now write `$$`. Capture groups stay refused; literal ops never interpret `$`. docs/server.md "Migrating, `$` in a regex replacement".
- **edt never writes mixed line endings** (trk `01M9B9CWX`). Replacement, inserted and appended text follows the file's ending: in an LF or CRLF file its newlines are translated (and the outcome `note` says so), a file with no newline takes it verbatim, and an edit whose text contains a newline is refused in a mixed file, or when the text itself mixes CRLF and LF. `find` matching is unchanged (a `\n` does not match `\r\n`). Behaviour change: a CRLF file edited with LF `to` now stays CRLF; LF files are byte-identical to before. `edit.Ending` and `edit.endingOf` are new. docs/server.md "#### edt", docs/design.md "Line endings".
- **`edt conflict resolve` gains `keep: text`** (trk `01M9B9CWW`): `to` (or, CLI only, `--to-file <path>`) replaces the whole hunk, markers and diff3 base included, atomically; `to` with another keep, `flip` with `text`, or `text` without `to` is refused. API: `KeepSide` gains `text`, `Keep` gains `text: []const u8`, and `keepOf` takes a third argument `to: ?[]const u8` (a call `keepOf(side, flip)` becomes `keepOf(side, flip, null)`); `KeepError` gains `ArgNotApplicable` and `TextRequired`; `ConflictResolveOutcome` gains `ending_refused` and `Resolved` gains `note` (line endings, below). docs/server.md "#### edt".
- **edt reports where each match is** (trk `01M9B9CWV`). Every outcome of `edt_apply`, `edt_replace`, `edt_regex` and `edt_replace_between`, and the CLI report, lists `sites`: 1-based line and byte column plus a whitespace-collapsed `before`/`after` preview per match (per region for `replace_between`), at most `sites=20` per outcome with `sites_truncated` counting the rest. Refusals and dry runs carry them, so a count mismatch needs no grep. Positions are in the text the edit ran on, so a chained same-file edit reports against the earlier edit's output. Additive result shape; docs/server.md "Migrating, `edt` match sites".
- **No inheritable `/dev/null` in any spawned child** (trk `01M9WC7YP`). Zig 0.17.1's `Io.Threaded` serves `.ignore` by opening `/dev/null` without `O_CLOEXEC` and caching it for the life of the `Io`, so after one `.ignore` spawn every later child of that process (the supervised command of a `runs` shim included) inherited a stray `/dev/null` fd.
  - `platform.spawn`, `platform.spawnGroupLeader` and the new `platform.run` (std's `process.run`, whose stdin is an `.ignore`) pass one process-wide `O_RDWR|O_CLOEXEC` `/dev/null` as `.file` for every `.ignore` stream; the child's `dup2` onto 0-2 clears the flag on the copy, so it sees fds 0-2 and what was passed deliberately.
  - Every spawn in `src/` goes through them, tests and the `doclint` and `source-commit` helpers included. `doclint spawn-reach`, part of `zig build check`, refuses a `std.process.spawn` or `std.process.run` anywhere but `src/platform.zig`, with no allowlist, because one raw `.ignore` anywhere in the process re-opens the leak for every later child.
  - Windows is unchanged: std's NUL handle there is inherited by the handle-inheriting `CreateProcess` this tree already documents (docs/upstream/zig-0.17.1-windows-std.md, entry 4), a separate fix.
  - Upstream report text: docs/upstream/zig-0.17.1-devnull-leak.md.

## 2026-12-06

- **workbench 2.0.0: the whole-tree review** (trk arc `01M945E8J`, 12 tasks; docs/server.md "Migrating to 2.0.0").
  A six-lane read of all of `src/` was filed as an arc and landed in 12 lanes, each checked by a batch review.
  - *Bugs fixed:*
    - edt regex:
      - `[^\n]` and the other class escapes match what they say;
      - `\b` and `\1` are refused;
      - a step budget refuses runaway patterns, which are refused in `edt_*` and in `wait`'s `file_line`.
    - edt conflicts:
      - diff3 conflicts never write their base;
      - conflict markers must be whole tokens.
    - edt apply:
      - is two-phase (every temp staged before any rename), so a foreseeable failure writes nothing;
      - two names for one real file are refused;
      - exit 3 means a write failed after something was replaced.
    - runs:
      - cancel drains group members that ignore SIGTERM;
      - `cancel` right after `start` is `not_started`;
      - a torn event append is cut back;
      - the shim launches its command only after `start` announces it;
      - feed shutdown, disconnects and crashed runs are handled.
    - git:
      - `git_commit` passes its message as a file, so a chatty hook can no longer deadlock it;
      - a commit that landed is always reported with its sha;
      - `merge_base` refuses a bad revision;
      - `log` and `show` use `-z` formats;
      - reads are cancelable.
    - mcp:
      - `server_install` and `git_push` run to completion;
      - each request line is parsed once;
      - u64 arguments above 2^63 parse;
      - running out of memory costs a line, never the server.
    - Config is read strictly on every path.
    - One process-run loop (`proc.runCaptured`) ends the child's process group on every exit path.
    - On Windows:
      - globs and path checks split on `\`;
      - directory links are removed and copied correctly;
      - `wait` works on an elevated process.
    - Errors that were swallowed now propagate: disk walks, file waits, the watcher on OOM, `.git` stats and `index.lock` removal.
  - *API hardening:*
    - `cancel`/`lock` annotations with a compile-time root check;
    - `platform.GroupLeader`;
    - every platform primitive declared with its full type and a named error set;
    - test seams are `void` outside tests.
  - *Derived, not declared:* one constant per limit, and docs/server.md "Per-tool facts" and "Server facts" tables checked against the code by `tool_facts.zig`.
  - *Build:* `zig build check` compiles every Windows test artifact.
  - *Breaking:* `mcp`, `proc`, `runs`, `edt`, `install` and `roots` APIs, plus the `process_kill` arguments, `git_show` `stat`, and edt exit codes (see the migration paragraph). Enix's `enixdev` picks this up when it re-pins.
- **docs/upstream/zig-0.17.1-windows-std.md** gains std bugs 6-8: `Permissions.readOnly` doesn't compile, `setFilePermissions` panics, and `Stat.permissions` is always the default on Windows.

## 2026-12-03

- **workbench 1.0.0: `server_install` works on native Windows** (trk `01M8YTDC9`; docs/server.md "Registration,
  install and updates", "Migrating to 1.0.0").
  - *Measured on Windows first.* A running image can't be overwritten or deleted (`MoveFileExW` replace and
    `DeleteFileW` give 5, `ReplaceFileW` gives 32), so reinstalling over the running server failed (`FileBusy`), and
    `source:"prev"` answered `exchange_unsupported`.
  - *Now:*
    - Every install rename goes through `platform.rename`.
    - A running `prev` is hard-linked to `<name>.retired.<n>` and then replaced, so `prev` is never missing.
      Retired images are deleted at the start of a later install once their process has exited.
    - On Windows, the `prev` swap is three renames through a hard link. It is not atomic as a whole, but
      `workbench.exe` exists throughout, and an interrupted swap is finished under the install lock.
    - The running image is pinned by file id at startup, so `server_info` hashes the file actually running even
      after its name has been replaced.
  - *Breaking (hence 1.0.0).* `install.binaries` and `runningInfo` take a `RunningImage` (`.process` or
    `.{ .file = path }`) instead of the path to hash. A Windows consumer calls `install.pinSelfImage()` first in
    `main`. Enix's `enixdev` (`binaries(..., self_exe, self_exe_open)`) needs this change when it re-pins.
- **A `MultiReader` teardown no longer blocks on a quiet child on Windows** (trk `01M8YTDCA`). std 0.17.1's
  Windows `Batch.cancel` waits for an APC before it cancels anything, so cancelling reads that a live, silent
  writer still holds took the writer's whole life (20 s measured). `proc.deinitReads` and `cancelReads` queue a
  no-op APC first, and every `MultiReader` goes through them.
- **docs/upstream/zig-0.17.1-windows-std.md**: five std bugs found on Windows, with their upstream status and
  ready-to-file reports with minimal reproductions.

- **The Windows port is complete and proven on the owner's Windows host** (trk `01M8X1RY2`, `01M8X1S36`,
  `01M8XD3A9`, `01M8XD3AB`; docs/server.md "Platforms").
  - *Gaps closed.* A Job Object is a child's process group: kill, terminate and alive by group, reachable from
    another process by its name, with the registry keyed by (pid, creation time). A ReadDirectoryChangesW
    watcher replaces the fixed-interval poll. `process_list` reads argv and cwd from the target's PEB.
    `platform.hardLink` (CreateHardLinkW) lets `install.promote` run. `process_kill` and `process_list` match
    image names case-insensitively. `socketReadTimeout` polls AFD itself, because std's timed receive is
    unsupported there.
  - *Bugs the Windows run found.*
    - A timed-out git, exe_run, `runBounded` or binutils child left overlapped reads pending into a buffer
      that `toOwnedSlice` then freed (a write-after-free). `proc.settleReads` now ends the group and cancels
      the reads first.
    - The `runs` shim spun forever writing `exit.json` into a delete-pending run directory. std 0.17.1's
      `createFileAtomic` retries `FileBusy` without bound; `writeJsonFileAtomic` now creates its own temp
      file.
    - git's group was formed after the hook had started, so the hook escaped it.
  - *Found by a native Windows run* (Windows Zig building a C: clone; trk `01M8YMWRT`). The server panicked when
    `HOME` was unset, which is normal on Windows: the home directory now comes from `platform.homeDir` (`HOME`,
    then `USERPROFILE`), and with no absolute home the dependent tools refuse instead of asserting. A
    Git-for-Windows CRLF checkout failed the edt doc-parity tests: a root `.gitattributes` keeps every file LF,
    and the parser accepts CRLF. Native `exe_run` gave the program a literally empty environment, so even
    `ping` misbehaved; it now starts from the user's default environment (`CreateEnvironmentBlock`), as WSL
    interop already provides, with `env` on top. `still_running_windows_pids` lists the run's own Job Object
    natively instead of every process sharing the image name. `env` keys differing only in case are refused
    as duplicates.
  - *Tests.* Every module's tests compile and run for `x86_64-windows-gnu`, and the separate `test-platform`
    step is gone. A test that needs a POSIX-only thing skips behind a named `builtin.os.tag` check, and tests
    that need a drive letter skip on a `\\wsl.localhost` checkout. The flaky `processKill` test's 1 s grace
    is now 60 s (`01M8X3J6T`).
  - *Check.* `zig build windows-check` stays green with a raw `std.os.linux` call, because those wrappers
    compile for any x86_64 target (measured by sabotage). `zig build check` now runs `doclint linux-reach`,
    which fails on `std.os.linux` outside `platform_linux.zig` and proc.zig's test section.
  - *Verified.* `zig build test` passes on Linux, and `zig build test -Dtarget=x86_64-windows-gnu` passes
    with 0 failures. A faithful drive-letter run of every module's Windows test binary also passed. Two Opus
    batch reviews checked the branch, and their findings are fixed.

## 2026-12-02

- **workbench builds with Zig 0.17.1** (trk arc `01M8X1S4V`; never 0.17.0, whose compiler-rt cannot build
  soft-float x86). `build.zig.zon`'s `minimum_zig_version` is `0.17.1`, which the `zig` wrapper resolves as
  an exact install. Dealbreaker gate clear: no dependencies, no `@cImport`, no exports, no soft-float or
  freestanding target; the upstream issues still open after 0.17.1 (#31277, #31421, #36269, #36375,
  #36986) touch nothing workbench builds, with #36269 (`SafeAllocator`/`SmpAllocator` lock spin) the one to
  suspect first if a threaded test ever hangs.
  - *Build system.* `b.args` → `run.addPassthruArgs()`; `std.builtin.OptimizeMode` → `std.lang.Optimize`;
    the procfs guard's `src_dir` is an `addOptionPathDirectory`, so any edit under `src/` reruns it; every
    `-Doptimize=ReleaseSafe` (README, `server_install`'s build argv) is now `-Doptimize=safe`.
  - *`source_commit` moved to the make phase* (docs/server.md "Versioning and pinning"). 0.17 caches the
    configure phase, so the old configure-time `git rev-parse` would have kept the commit of the last
    reconfigure; a host helper (`src/source_commit_main.zig`) now runs every build, and reports "unknown"
    unless the build root is itself a git checkout, so a package unpacked inside another repository no
    longer reports that repository's HEAD.
  - *Language and std.* `a ** b` → `@splat`; `@typeInfo` walks use the struct-of-arrays fields;
    `@intFromEnum`/`@enumFromInt` → `@backingInt`/`@fromBackingInt`; `std.mem.indexOf*` → `find*`;
    `std.fmt.allocPrint`/`bufPrint` → `Allocator.print`/`std.mem.print`; `std.fs.path`/`max_path_bytes`
    → `std.Io.Dir.*`; `dupeZ` → `dupeSentinel`; the zon manifest test uses the arena `fromSlice`;
    `DebugAllocator` → `SafeAllocator`; `builtin.os`/`cpu` → `builtin.target.*`. No 0.17-deprecated name
    is left (checked against every `/// Deprecated` decl in 0.17.1's std).
  - *Workarounds.* Retired: the bin_inspect tests' hand readlink of `/proc/self/exe`, for
    `std.process.executablePathAlloc` (present in 0.16 too). Kept, each re-measured on 0.17.1 and cited at
    its site: the pidfd-based `waitDeadline` (a cancelled `child.wait` still nulls `child.id` unreaped),
    the procfs read guard (`readFileAlloc` still reads 0 bytes of `/proc/self/stat`),
    `PIDFD_SIGNAL_PROCESS_GROUP` (still absent from `std.os.linux`) and the `kernel32` externs.
  - *Adopted* (owner rulings): `config.zig`'s server-wide config-file record allocates from
    `std.heap.smp_allocator`, not `page_allocator`, which spent an mmap'd page per small string
    (`01M8X1VZCM`). Not adopted: `zig build -fincremental --watch` as the documented dev loop, since a
    resident watch build breaks the shared host's one-build-at-a-time rule (`01M8X1VZD`).
  - *Verified on 0.17.1:* `zig build` and `zig build test` (503/503) in debug and `-Doptimize=safe`;
    `zig build check`; `zig build test-platform -Dtarget=x86_64-windows-gnu` (9/9, run through WSL
    interop); the cross-built `.exe`s import every declared `kernel32` function from `KERNEL32.dll`.
  - *For packages that follow* (prism, then Enix): a consumer still on 0.16 cannot configure this package,
    so Enix's workbench pin moves only with Enix's own upgrade; `-Doptimize=ReleaseSafe` still parses on
    0.17 but is spelled `safe` here.

- **`zig build windows-check` builds** (trk `01M8X2A4Y`). The 2026-11-16 Windows port landed unbuilt and
  its cross-build had never passed: measured on Zig 0.16.0 at `c66153e`, every executable's `main` called
  `std.process.Args.iterate`, a compile error on Windows (the command line must be decoded into an
  allocated buffer, so `iterateAllocator`), and `exe_run`'s refusal switch named
  `error.PathTranslationFailed`, which the Windows `translateWindowsPath` never declared. The four `main`s
  now use `iterateAllocator` on their arena, and the Windows `translateWindowsPath` declares the same error
  set as the Linux one (docs/server.md "Platforms": one interface). Cross-built only: no Windows host or Wine
  has run the result.

## 2026-11-16

- **workbench is a supported `x86_64-windows-gnu` target** (Scott, Enix decision `01M7BCVCC`; carrier
  `01M2Z0EH5`). It had never been wired for Windows, so its raw Linux calls (`pidfd_open`, `renameat2`,
  `fsync` on a directory, `statfs`, inotify, `kill(-pgid)`, `/proc/self/*`) were scattered through eight
  modules. They now live behind one layer, `src/platform.zig`, with a Linux implementation (the code that was
  scattered, moved) and a Windows one (process handles and `WaitForMultipleObjects`, `TerminateProcess`,
  Toolhelp, `MoveFileExW`); `proc`, `install`, `scratch`, `host_tools`, `wait_tools`, `git_tools` and the `runs`
  shim call only that interface. Where Windows has no equivalent the layer says so by name or by an optional
  result (`renameExchange` is `ExchangeUnsupported`, `system_status.load` is null, a file watch is refused) —
  docs/server.md "Platforms". `zig build check` builds the host graph and cross-compiles every executable for
  Windows in the same run; `zig build test-platform` is the step a Windows host runs.
  *Landed unbuilt:* this change was written without a compile; neither build has run on it yet.

## 2026-09-20

- **`exe_run` switched from a deny-list to an allowlist of Windows executables, checked by real resolved
  path** (RULED `01M2VMXA1N`, inverting the deny-list ruled at `01M2HQBJW` question 3). The deny-list it
  replaced named five shell-interpreter basenames (`powershell.exe`, `pwsh.exe`, `cmd.exe`, `wsl.exe`,
  `bash.exe`) plus their embedded PE `OriginalFilename`, and was retired as unrepairable: `forfiles.exe`,
  `mshta.exe` and Git-for-Windows `sh.exe` each reach a shell with a command argument without ever naming
  one, and a byte-patched copy of a real interpreter defeats identity-by-metadata itself — no length of
  deny-list closes either hole. The allowlist (`.workbench.json`'s project-level `exe` entries, unioned
  with the host config's absolute ones) launches only a program a config explicitly names, checked against
  its REAL resolved path, so a rename, a symlink or patched metadata cannot launder an unlisted program
  past it — true by construction rather than by keeping pace with new bypasses.

## 2026-09-15

- **`process_list`/`process_kill` fixed on the two edges of a `/proc` walk, and the two are now
  distinguished on purpose.** A pid that exits mid-walk is SKIPPED (`01M2KQQP8`) rather than surfaced as
  an unexpected errno; an allocation failure inside a per-pid read now PROPAGATES as a call failure
  instead of silently shortening the table (`01M2KRTY7`). The two had been indistinguishable, which
  mattered because `process_kill`'s `count` is an assertion: a table shortened by memory pressure looks
  exactly like a quieter machine, so a `count` checked against an under-counted table could refuse — or,
  worse, aim — a kill on the strength of processes that were never actually absent.
- **The on-disk run record (`run.json`) now carries its exact bytes, never U+FFFD** — the deliberate
  opposite of every MCP *result*'s encoding rule below (`01M2KN4JZ`). argv, cwd, repo key and env-name
  entries are each written as themselves when valid UTF-8, else standard base64 with a
  `"<field>_encoding": "base64"` discriminator beside them; a missing or unknown discriminator reads as
  `utf8`, so records written before this change still parse unchanged. The reasoning: a *result* is shown
  to a person or a model, so a byte it can't display is lossily replaced; a *record* is read back by a
  program and drives what it does (a run's `cwd` is the tree a consumer attributes that run's verdict to),
  so a silent U+FFFD there would silently corrupt what the record says.
- **Every MCP tool-result string became guaranteed valid UTF-8**, with the sanitizing walk itself
  hardened in a same-day follow-up. A walk (`mcp.jsonText`) now reaches every string in every result,
  replacing invalid byte sequences with U+FFFD and flagging the record `lossy: true` (present and `false`
  when nothing was replaced); `git_show mode: file` instead carries a file's exact bytes as `utf8` or
  standard base64 depending on validity, since file content is read back byte-for-byte rather than shown
  to a reader. The follow-up (`01M2JST7B`'s walk) made the walk pass an **error value** through untouched
  (an error name is a Zig identifier, valid UTF-8 by construction) and made every refusal of a
  wire-incompatible type (an error *union*, a `type`, a function, an opaque, an untagged union, a
  non-slice pointer) name which type it refused and why it could never have reached the wire, instead of
  a bare compile error.
- **`killPidChecked`'s cancellation test de-flaked**: it now waits for the SIGSTOP it sends to actually
  take effect before asserting on it, instead of racing signal delivery (`01M2K803M`).
- **Git subprocesses now inherit the server's real environment.** Before this fix, `git_tools`' spawned
  git processes were missing environment the server itself had; the fix streams the server's own
  `/proc/self/environ` into the child's env, with a `zig build test` guard added specifically to catch a
  regression in that procfs read (`01M2K666T`).
- **`serverInfo.version` is now the package's `build.zig.zon` `.version`, not a configure-timestamp build
  id.** The old scheme recompiled everything importing the options module on every `zig build` configure;
  the version is now a function of the source, matching `server_info`'s separate SHA-256 build-id
  mechanism rather than duplicating it (`01M2K2W12`).
- **`install` exported as its own package module** (`01M2JYY2X`), so a second server (Enix's `enixdev`)
  installs itself through the same mechanism instead of carrying a copy: SHA-256 build ids, group-kill of
  a bounded build, an exclusive install lock, and the `workbench`/`workbench.prev` sidecar exchange.
- **Run cancellation hardened**: `cancel()` now verifies both recorded identities (the shim's pid and the
  command's own process-group id) through a checked pidfd — opened before `/proc` is read, and confirmed
  still unreadable after — before signalling anything, so a pid that exited and was reused can't be
  cancelled by mistake. SIGTERM goes to the whole process group; only the run's own shim escalates to
  SIGKILL after `grace_ms`, because the shim outlives every caller, including one that dies mid-grace
  (`01M2JPTD5`).
- **`fs_mv`/`fs_cp` gained a full crash-atomic commit-point contract**, built up over five lanes on top of
  the wave-2 review's initial tombstone-swap ordering (below): a move or copy now COMMITS the instant the
  new content is at `to`, and everything after that point is cleanup, never a failed move/copy. A cleanup
  failure after commit is reported as *residue* — `moved_with_residue`/`copied_with_residue`, naming the
  destination and the exact leftover path to remove with `fs_rm` — rather than as an error implying the
  operation didn't happen. Two more refusal classes cover the two ways putting the OLD `to` back can fail
  after a pre-commit interruption: `raced_with_residue` (another writer recreated `to` before the put-back
  could run) and `rollback_failed_with_residue` (the put-back failed for any other reason — EPERM, EROFS,
  EIO — with the underlying error and the tombstone's path both named). A cross-device move tombstones its
  source before deleting it, proven by an injectable source-remover test exercising that exact ordering; a
  sabotage-proof (a planted `installReplacing` failure) confirms the old `to` survives a failed install.
  (`01M2JT63B`, `01M2JZ4RA`, `01M2JZH7Y`, `01M2K1TDW`, `01M2K2SDZ`, `01M2K32NH`; the last lane also made
  the `scratchRootsFor` "outside every work tree" test root its target under `/var/tmp` instead of
  trusting the invoking cwd.)
- **Tagged unions landed in the MCP schema and its parser** (`01M2JS639`): `exe_run`'s path-vs-string
  argument/env values and `wait`'s `condition`/`from` are now `union(enum)`, written externally tagged
  (`oneOf`, `{"<tag>": payload}`) the way `std.json` writes one, so each variant's fields are `required`
  in its own JSON Schema branch instead of every field being optional across a loosely-typed object.
- **A round of small correctness/polish fixes**: `scope-check`'s deny line now names the actual server
  instead of a hardcoded one (`01M2JS4FC`); a `.workbench.json` parse refusal now frees everything it had
  allocated instead of leaking it (`01M2JST1S`); `server.md`'s edt/git/fs tables were reconciled against
  the tools as actually landed, with a test walking the edt table added so the doc and the code can't
  drift apart again (`01M2JS5XC`).
- **A two-wave external ("wave-2") review closed roughly thirty correctness gaps across every tool
  family before the server's first real use.** The concrete, symptom-worthy ones: a relative or empty
  `root` used to panic the whole server rather than being refused (every tool, `01M2JQXPS`); an empty
  `exe_run` `env` was passed as `null`, which inherits this server's ENTIRE environment (`WSLENV`
  included) into the child instead of a genuinely empty one; `translateWindowsPath` double-freed
  `run.stdout` on every `wslpath` failure; `git_diff`'s `from`/`to` accepted an option-like value
  (`from="--output=<file>"`), so a subagent-callable read tool could truncate a file outside its root —
  every rev/range/remote is now refused when it starts with `-`, with `--end-of-options` in every argv
  regardless (`01M2JQXA8`); `fs_mv` overwrote its destination by deleting it first (a crash lost both
  sides), replaced by the tombstone-swap ordering the later fs lanes above completed; `fs_mv`'s
  exists-check-then-rename had a TOCTOU, closed with `RENAME_NOREPLACE`; process/name kills now open a
  pidfd BEFORE reading `/proc` and re-verify it's still unreadable after, so a signal is never delivered
  on the strength of a since-reused pid (`01M2JQYBV`); an `install` build could leave no binary at all if
  interrupted mid-swap, replaced by a hard-link-and-rename-only sequence with no step that removes the
  current name (crash-atomic promote); `edt`'s `file` root check now follows a final-component symlink
  (a link out of root, or dangling, is refused) while `fs_rm`/`fs_mv` act on their own entry and never
  follow it (`01M2JQY05`). Full per-family detail lives in the review commits
  (`01M2JQXPS`/`01M2JQXA8`/`01M2JQYBV`/`01M2JQY05`), cited here so a symptom search lands on the fix.
- **Tagged-union parsing and MCP argument validation replaced `std.json.parseFromValue`** with a strict
  parser that names the JSON path of a refused argument — a missing, unknown, or wrong-shape field is
  refused with where it went wrong, not a generic parse error (`01M2JFWYJ`); Windows executables are now
  identified as shell interpreters by their embedded PE version-resource `OriginalFilename` rather than
  basename alone (`01M2JJYDS` — later fully superseded by the allowlist above, 2026-09-20); `edt` did a
  hard cutover to reading excludes only from `.workbench.json`'s `edt.exclude`, dropping
  `.edt-exclude.json` support entirely (`01M2HQBYF`/`01M2JMMNH`); two Zig-0.16-specific `cwd`/`realPath`
  bugs in `edt` were fixed (the `AT_FDCWD` sentinel always failing `realPath`, and `Io.Dir.realPath`
  returning a length rather than a slice).
- **The workbench MCP server itself shipped**: one Zig binary, four modes (`serve` the stdio server,
  `scope-check` the PreToolUse verb-scope decision, `selftest`, `install`), registering its first tool
  families — `edt` (the strict editor, as an MCP front end over the same verb table the CLI already had),
  `git` (status/log/diff/show/rev-parse/branch-list/worktree-list/merge-base reads, plus
  add/unstage/commit/push writes), process and host reads, `wait`, the Windows `exe_run` launcher, and
  the scratch `fs_*` family — behind one per-project `.workbench.json` config (unifying `edt`'s old
  `.edt-exclude.json` with git-push and scratch-root policy) and a host-level
  `~/.config/workbench/config.json`. Registered at Claude Code user scope so every project's sessions get
  it, per Scott's ruling that generic cross-project tooling lives in one server outside Enix
  (`01M2G69M9`, `01M29TNCR`, `01M2GTVYS`, `01M2HJBXC`, `01M2JCA4H`, `01M2JDZ00`).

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
- **`runs` -- the generic run substrate, built as a package module beside `edt`** (Enix tracker
  `01M2J0F25`, branch `runs-module`; `docs/server.md`, "Long runs"): a process shim (`runs_shim.zig`)
  that is its own run's parent and holds a `flock` on the run directory for liveness (never a pid); an
  on-disk run record (`runs_record.zig`) with `run.json`, an append-only `events.jsonl` (monotonic
  `seq`), and an atomically-written `exit.json`; the `list`/`status`/`log`/`wait` read shapes
  (`runs_read.zig`); and a loopback WebSocket feed (`runs_feed.zig`, std's own `std/http/Server.zig`
  WebSocket support) that replays from any `seq` cursor and reports a run finished only by its
  terminal event frame, never a socket close. Record root and repository key are parameters
  throughout -- no Enix path or assumption anywhere. Deliberately not built: MCP tools, and a
  supervisor process (Enix's `enix-mcp supervise` links `runs` for that). Test count: 53 (45
  pre-existing `edt`/`main` tests, unchanged, + 8 new: exit-0, non-zero exit, a killed shim leaving
  the lock free and reporting `crashed` with no `exit.json`, `run_wait`'s cursor and timeout
  behaviour, `run_log` tailing by byte offset, and the feed's replay/reconnect protocol driven by a
  raw-socket WebSocket test client), all passing (`zig build test`).
