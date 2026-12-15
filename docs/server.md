# workbench — the cross-project MCP server

`[candidate]` · promotion trigger: workbench is registered at user scope and an Enix orchestrator session
edits, commits and pushes only through `mcp__workbench__*` tools, confirmed by re-mining that session's
Bash calls. This repository's `design.md` is `edt`'s design, which this server carries unchanged. The
sibling server is Enix's `enixdev.md` (Enix repo): its protocol-loop, tree-parameter, scope-hook and run
supervisor sections are the direct counterpart and are cited here, not restated. trk's MCP front end is
trk's `design.md` ("MCP front end") and Enix's `issue-tracker.md`. The evidence is the Enix
orchestrator-Bash audit (`2026-09-14-orchestrator-bash`, 16,814 orchestrator and 90,571 lane Bash calls);
its counts are cited, not re-derived. Tracker ids are Enix's tracker, where this server's tasks live.

## Problem & forces

Agents reach git, process control, waiting, Windows executables and scratch cleanup only through Bash, and
the audit shows what the shell costs on exactly those rows: 113 `git push … | tail … || git push` retries
that can never fire, 786 `git commit -m` despite the `-F` rule, 1,535 `git add` with nothing preventing
`-A`, 41 `pkill -f` self-kills, 869 `sleep`s standing in for a condition, a `WSLENV` flag that silently
dropped an environment variable on its way to a Windows process. Scott ruled that orchestrators lose Bash
(01M29V07Q), that house tools speak MCP (01M29TM00), and that the catch-all splits by project-specificity:
everything generic in one server with its own repository, registered at user scope so every project's
sessions get it (01M2G69M9), everything Enix-specific in Enix's in-repo server (01M2GMHVE). The ruled
names are `workbench` for the repository and server, and `edt` for the strict editor it carries
(01M2HKGBM).

Forces:

- **One process serves a whole session, and its cwd is not the caller's.** Claude Code starts one stdio
  server per session with cwd at the session's project root (finding-20260914192932), and subagents share
  that process (measured, 01M2HJC49). A worktree lane's call arrives at a server standing in the main
  checkout, and in a cross-project server the session's project may not be the repository the call is
  about at all.
- **Different agents' calls arrive concurrently; one agent's calls arrive serially** (both measured,
  01M2HJC49). A serial loop lets one lane's wait stall every sibling; a long call always stalls its own
  caller's next call.
- **A stdio call survived 900 s** with no ceiling observed (01M2GTT47). What bounds a blocking verb is the
  caller's held turn, not a transport cap.
- **The server cannot see its caller; the client can.** A PreToolUse hook's input carries `agent_id`
  exactly when a subagent makes the call (Enix's `trk-scope-guard.sh`, measured live).
- **User scope means every project, including ones that have never heard of workbench** — and a
  broken install breaks every project's sessions at once.
- **A Bash-free orchestrator cannot repair its own tools.** If workbench fails to start, the orchestrator
  has lost its editor and git together.
- **Project facts differ.** Enix pushes to two remotes, one with a known transient auth failure; trk pushes
  to one; Enix forbids commit trailers a harness prompt mandates. A cross-project server cannot hardcode
  any of it.
- **Each server imports the code of the tools it carries and never shells out to a house binary**
  (01M29TM00), so `edt`'s schema cannot drift from `edt`'s verb table.
- **Enix's server depends on this repository's primitives by package** (01M2HJBXC). A relative `.path`
  dependency resolves wrongly from every `.claude/worktrees` lane, so the dependency is a URL and a hash.
  Zig accepts an absolute local directory as that URL (measured on 0.16, 01M2HJBXC, and again on 0.17.1:
  `zig fetch <abs dir>` hashes it), and this repository's
  remote is `https://git.bigdumpers.com/the.doc/workbench` (01M2HPM6T); either is a valid `.url`.

## The chosen shape

### One binary, four modes

`workbench` is one Zig executable: **`serve`** (the stdio MCP server), **`scope-check`** (the verb-scope
decision the PreToolUse hook asks for), **`selftest`** (spawns a given binary's `serve` over pipes and
drives `initialize`, `tools/list` and canned `scope-check` calls that must deny a subagent's
orchestrator-only call, bare and in the hook's `mcp__workbench__` form, and allow a subagent-callable one,
so a build that denies everything fails; the two responses are matched by id from everything `serve` printed, so a notification line before them does not count against it, and a serve that times out is reported by what it printed (a malformed response as that, no response as "did not answer"); every leg is bounded by a deadline, and whatever a broken build
prints or however it exits is a failed selftest, never a crash of the installer), and **`install`** (the same code the
`server_install` tool runs, for bootstrapping without a session). The tool table, the scope table and the
config parser come from one build, so the hook and the server can disagree only across an install, and
that case is designed for (below). `edt` stays its own CLI binary on `PATH`; `workbench` has no CLI verbs
for git or processes, because humans have git and the arc's CLI-stays rule protects existing CLIs, not
new ones.

### Registration, install and updates

- **The server runs an installed binary at `~/.local/share/workbench/bin/workbench`**, off `PATH`, outside
  `zig-out` and outside any deletable cache: the session-rag precedent and the same shape `enixdev.md`
  uses (both ruled: 01M2HJCM5 question 2 and 01M2HQBJW question 1). Not `~/.local/bin`, where a human's `zig build --prefix ~/.local` would
  replace the live server's successor without a self-test.
- **Registration is one user-scope entry**, `claude mcp add --scope user workbench -- <that path> serve`,
  which Claude Code stores in `~/.claude.json` (a file Claude Code itself rewrites, so it is never a
  symlink target). Registration and the scope hook's wiring in `~/.claude/settings.json` are
  cross-project artifacts, so by claude-harness's own rule they have one installer: claude-harness's
  `install.sh` makes both idempotently and its `check.sh` reports a missing registration, a missing binary
  or an unwired hook at SessionStart. workbench owns the binary and the tables; claude-harness owns the
  two lines that point at it.
- **A project opts out through its own settings, not through workbench.** `permissions.deny` with
  `mcp__workbench` refuses the whole server in that project; `mcp__workbench__git_push` refuses one tool.
  One tool per verb is what makes the per-tool form possible (trk's argument, `issue-tracker.md`). A
  user-scope server's tools reach sessions as deferred tool names until loaded (observed in the session
  that wrote this doc: the user-scope `session-rag` server's tool was listed by name and its schema
  fetched only on use), so an unused server costs a project a list of names, not their schemas.
- **Updates never touch a running server.** `server_install(source)` (orchestrator-only) builds workbench
  from the named source checkout as `zig build -Doptimize=safe --prefix <prefix>/stage`, moves
  that build's own output to a staging name beside the installed binary (so a concurrent build writing
  the checkout's `zig-out` can never be copied in its place), runs `selftest` against it, keeps the
  current binary as `workbench.prev`, and renames the new one into place. A rename leaves every running server on its old
  inode, so live sessions keep working; a new session or `/mcp` reconnect starts the new build. This is
  why a single static binary replaced by rename is safe where session-rag's in-place publish over lazily
  loaded assemblies was not (finding-20260613224612). A failed self-test leaves the installed binary
  untouched and returns the transcript. An install fails, rather than guessing, when the filesystem refuses to say whether a
  retired-name candidate or the current build's sidecar exists (a permission refusal): only a missing
  sidecar means there is none to carry to `prev`.
- **An install is crash-atomic: `workbench` exists at every instant.** Renaming current to
  `workbench.prev` and then the new build over current left a gap in which a crash removed the binary
  every session in every project starts. So no step removes the current name: current is hard-linked
  (`platform.hardLink`: `linkat`, or `CreateHardLinkW` on Windows) to a temporary name that is renamed over `workbench.prev`, then the staged build is renamed over
  current (both atomic replaces), and `source: "prev"` is `platform.renameExchange` of the
  binaries and another of their sidecars: one `renameat2(RENAME_EXCHANGE)` on Linux, a filesystem
  without it refusing the swap and changing nothing. The staged binary and the sidecars are fsync'd before the rename that publishes them (the staged
  file is opened read-only on Linux, where `fsync` needs no write access and a read-only or running file must still
  sync; Windows opens it read-write because `FlushFileBuffers` refuses a read-only handle), and
  each sidecar is written by temp file and rename. A crash can leave a sidecar describing another
  binary, never a missing binary, and `server_info` reports that as a mismatch (below).
- **On Windows the same promises are kept by other means, and one is weaker.** Windows will not replace
  or delete the file of a running image, only rename it or unlink one of its several names, and NTFS has
  no exchange. Measured on the owner's host (a server running from `workbench.exe`): `MoveFileExW` with
  `REPLACE_EXISTING` over the running name, `DeleteFileW`, `FILE_RENAME_POSIX_SEMANTICS` and `ReplaceFileW`
  each failed (`ERROR_ACCESS_DENIED`, and `ERROR_SHARING_VIOLATION` for `ReplaceFileW`); renaming the running image aside succeeded, and so
  did replacing its name once the image had a second hard link. That is what the install's link already
  provides, so `promote` is unchanged in shape. Three things differ.
  - *Renames go through `platform.rename`* (`MoveFileExW`): std's rename opens its source with delete
    access and answered `FileBusy` for the running image's link, the first failure of a reinstall over a live server.
  - *A `prev` that is itself running* (a session started before the last install, or the server after a
    rollback) cannot be replaced by the next install while it has one name. The install gives it a second
    (`workbench.exe.retired.<n>`, a hard link) and renames the new `prev` over the first, so `prev` is never absent
    and a crash between the two leaves both names (a retry completes it). Only a refused replace
    (`ERROR_ACCESS_DENIED`) is met this way, and a replace that the second name does not unblock (a read-only
    `prev`) removes the retired name again and fails as it is; a sharing violation (`ERROR_SHARING_VIOLATION`, an open handle or a
    scanner) is reported as `FileBusy` and not retried. Each install and swap first deletes the retired names whose
    processes have exited; one still running waits for the next.
  - *The exchange is three renames, not one*: `a` is hard-linked to `b.exchange`, `b` is renamed over `a`, `b.exchange`
    is renamed to `b`. Each step is atomic and none loses a file; `workbench.exe` exists throughout. What is not atomic is the whole:
    between the second and third step `workbench.exe.prev` (or its sidecar) is absent, its content parked at
    `<name>.exchange`. A crash there is finished by the next install or swap (`platform.recoverExchange`, under the
    install lock, before either name is read) rolling the exchange forward. Recovery rolls forward only while the name is
    absent; when it exists, a leftover `<name>.exchange` is just a second name of the other file and is deleted, so
    an old leftover is never taken for a parked build later. A parked file recovery can neither move nor delete stops the install
    as `recovery_failed`, naming it, and changes nothing. A filesystem without hard links
    (`\\wsl.localhost`, FAT) refuses the exchange as on Linux, changing nothing.
- **The build id is the binary's SHA-256.** `server_info` exists to answer whether the running server is
  the installed build, and only a value both sides compute the same way answers it: the running server
  hashes `/proc/self/exe` (the inode it started from, even after an install renamed a new file over its
  name; on Windows a handle opened by file id when `main` starts, `platform.pinSelfImage`, because the loader's
  own mapped-file name goes stale once its link is replaced, and a handle opened by NAME would make that name
  unreplaceable; an image on a share that cannot be opened by id, or whose startup pin failed, is unpinned and `running.build_id` is null: `openSelfImage` never pins late, since the name may by then be another build, so never another file's hash) and hashes the installed and previous files on disk. A compiled-in id and an install-time id are
  two different numbers for one build. The `.build.json` sidecar beside each binary carries what a hash
  cannot, the build's source (commit, tree, whether tracked files were dirty), plus the id it describes,
  and is reported only when that id matches the file's hash. So the binary compiles in no build id:
  `initialize`'s `serverInfo.version` is the package's `build.zig.zon` `.version` (below), which names a
  release rather than a build. A configure-time id also changed the options module on every `zig build`
  configure and recompiled everything importing it; the version is a function of the source.
  `server_info`'s `source_commit` (HEAD of the checkout built from, "unknown" outside a checkout) is
  produced at make time by a host helper (`src/source_commit_main.zig`) that `zig build` reruns every
  build, never by a configure-time `git` call: Zig 0.17 caches the configure phase, and a commit read
  there stays at the HEAD of the last reconfigure. An unchanged commit regenerates identical bytes, so
  nothing importing it recompiles.
- **The install build is bounded, and one install runs at a time.** `zig build` gets `build_s` (`server_install` in Per-tool facts, asserted at compile time to be
  under the `timeout_s` cap, so the self-test fits inside the survivable call), runs in its own process group and is killed as a group at
  the bound, so the compiler processes it spawned die with it, and has its stderr drained continuously
  to a `stderr_tail` tail -- a build that prints more than a pipe holds must never block on it. A second
  concurrent install or swap is refused on an exclusive lock of `<prefix>/install.lock`, since both would
  stage to one name.
- **The mechanism is a package module** (`install`, below), with the binary name, the build command and
  the self-test as parameters, so a second server installs itself the same way instead of carrying a
  copy (Enix's `enixdev`, 01M2JYY2X).
- **Skew between the hook and a running server is expected.** The hook runs the *installed* binary on
  every call, so after an install a still-running old server's calls are checked by the new table. The
  scope table therefore keys on tool names, which are stable across builds (a rename or removal is a
  breaking change the CHANGELOG names), and `scope-check` denies a subagent any tool name it does not
  know, with the reason "restart the session or /mcp reconnect", while passing an orchestrator's call.
- **Recovery without a shell** is `workbench.prev`: `server_install` accepts `source: "prev"` to swap
  back, and when the server cannot start at all, recovery needs a human or a shell-holding lane, the same
  residual `enixdev.md` records for the switch decision (01M2GTWS2).

### The protocol loop, and the package it ships in

The protocol is trk's (`initialize`, `ping`, `tools/list`, `tools/call`; newline-delimited JSON-RPC 2.0;
id-less notifications ignored; a refused argument is a result with `isError`, and only an unknown tool or
a malformed request is a JSON-RPC error), with the concurrency `enixdev.md` ("The protocol loop") argues
for: each `tools/call` runs as its own `std.Io` task, response lines serialize behind one writer lock, and
in-flight calls are tracked in one group. What this server adds:

- **Every call gets its own arena**, freed when its response is written. `edt`'s module leaves every
  allocation reachable from a result to the caller and names this choice as the server's.
- **Mutations of one root serialize.** An in-process lock keyed by the root's real path (the same
  resolution every tool confines against, so `/r`, `/r/`, `/r/./` and a symlink to it share one lock)
  serializes `edt_*` writes and index-changing git verbs on the same root, so two agents'
  validate-then-write sequences on one tree cannot interleave inside this server. A tool declares this
  as `lock = .root`, and its argument struct must then carry a required string `root`: `mcp.def`
  refuses to compile otherwise, and a registry test checks every registered tool's schema the same way.
  The fs verbs name no `root`, so they take no lock. Different roots run in parallel. Across
  sessions (separate server processes) git's own `index.lock` is the arbiter, and `git_commit` holds it
  from staging through the commit (below); two sessions' `edt` writes
  to one file race exactly as two `Edit` calls do.
- **`notifications/cancelled` ends waiting, never a write.** A cancelled `wait` returns nothing and stops
  watching; a cancelled `exe_run` or read terminates its child; a git write or `git_push`, an `edt` apply, an fs verb or
  `server_install` runs to completion or refusal, because an interrupted write is the half-applied state
  those tools exist to prevent, and a cancel that landed after an install had happened would drop the only
  report of it. A tool declares this as `cancel = .runs_to_completion`, independent of whether it locks;
  the response of a cancelable call that was cancelled is dropped. The cancellation is applied as the
  line is read, so a request that carries an `id` and the method `notifications/cancelled` is not one:
  it is answered -32601 like any other unknown method.
- **End of input ends the process.** At stdin EOF the server cancels in-flight waits, terminates `exe_run`
  children, lets in-flight writes finish, and exits. A server whose session died never lingers, which is
  the orphan class that ballooned an orphaned session-rag server to 25.5 GB (finding-20260718054545).
- **The reader never stalls, and a malformed call never reaches a handler.** A request line is capped at
  `request_bytes` (Server facts). At the in-flight cap a further request is answered with a JSON-RPC server error (-32000) at
  once, because a reader that waited for a free slot would leave the cancellations and the end of input
  that could free one unread. A non-absolute `root` is refused (below, "Paths") by the loop, for every
  tool, before any handler or resolver runs. An id names at most one in-flight call: a cancelable call
  reusing a live id is refused -32600, and a `null` id is answered but cannot be cancelled. Each line is
  parsed once, into the call's own arena, and every later stage reads that value. A refusal that echoes a
  received string or number cuts it at `echo_bytes` (Server facts). Running out of memory on one line costs that line,
  never the server: a line with a top-level `"id"` is answered -32603 with a null id, and a notification is not
  answered, and reading continues. This covers a line too large to buffer, which is skipped to its
  newline: if the part buffered shows no decision (it is cut off before its top-level keys end), the line
  is answered, since it may be a request. It is never reported as a parse error.
- **The tool table is the schema.** Each workbench tool declares an argument struct; `tools/list` derives
  its JSON Schema from that type at comptime (a field without a default is required), and a call parses
  into it with unknown fields refused, so validation and schema cannot disagree. The schema also states
  what the parser enforces beyond kind: an integer's range (a `u64` field accepts the whole advertised
  range, 2^63 to 2^64-1 included), and that an optional takes `null`. A
  `union(enum)` is a `oneOf` written externally tagged, `{"<tag>": payload}` with exactly one key, as
  `std.json` writes one; a payload-less variant is its bare tag string, and a union may name one variant
  whose payload is written bare (exe_run's verbatim string beside `{path: ...}`), provided that payload
  is not itself an object or `null`, so every JSON value still selects at most one variant. The parser
  refuses a missing, unknown or second tag and a payload key the chosen variant lacks, naming the JSON
  path. Each entry also carries
  its description, its scope class and its annotations (`readOnlyHint`, `destructiveHint`). `edt`'s tools
  derive from `edt.verb_table` instead (below).
- **Results are JSON in one text content block**, as trk's and Enix's are. Every output that can grow
  (a log, a diff, a file, a process's stdout) takes a bound and reports `truncated: true` when it hits it;
  nothing is silently cut.
- **Every string in a result is valid UTF-8, and a replaced one says so.** JSON text is UTF-8 (RFC 8259
  s8.1), while a file, a filename, a process's output or git's output is whatever bytes it holds; left
  alone, std.json writes such a string as an array of integers, a different JSON type in the same field
  with nothing saying so. The MCP spec's only carrier for bytes is base64, so the shape follows what a
  field is for. **Content retrieval** (`git_show` `mode: file`) carries the exact bytes: the field is
  always a string, beside `encoding: utf8 | base64`, `base64` being standard RFC 4648 s4 (padded, not
  URL-safe) whenever the bytes are not valid UTF-8. **Everything read by a person or a model** (a patch,
  a path, a subject, a process's stdout, a preview) has each invalid sequence replaced by U+FFFD, and the
  record holding it carries `lossy: true`; `lossy` is always present and `false` when nothing was
  replaced, and each table below names the record that carries it. A character a byte bound cut in half
  is dropped, never replaced, so a cut alone is never `lossy`. A plain-text error is replaced the same
  way on the wire. The walk that does this (`mcp.jsonText`) reaches every string of every result, so a
  field with no `lossy` of its own is still valid UTF-8, only unflagged -- and every field that can hold
  outside bytes has one. **The walk accepts exactly what std.json serializes**, since walking a value
  only ever precedes serializing it. A scalar that cannot carry outside bytes is left alone: an enum, an
  enum literal and an **error value** all serialize as `@tagName`/`@errorName`, a Zig identifier out of
  UTF-8 source, so the name is valid by construction; a vector of scalars likewise holds no text. What
  the walk refuses, it refuses because std.json refuses it too -- an error *union*, a `type`, a function,
  an opaque, an untagged union, a non-slice pointer -- so the value could never have reached the wire
  and the fix is the result type (unwrap the error union), not the walk. Each refusal's compile error
  says which. **This rules a RESULT, and an on-disk RECORD's rule is its opposite** -- exact bytes,
  never U+FFFD, because a record is read back by a program rather than by a person; "Long runs" below
  states that half and why the two cannot be one rule.

**The package.** workbench's `build.zig` exposes, with `b.addModule`, exactly the modules a second server
needs and nothing it would re-serve:

| Module | Contents |
|---|---|
| `mcp` | the loop above; tool-table-to-schema derivation; result and refusal helpers, including the UTF-8 result text (`jsonText`, `encodeContent`); the PreToolUse hook's input parsing and fail-closed decision output |
| `roots` | explicit-root validation and confinement (below); trk's two-way gitdir check, for servers whose parameter is a `tree` of one repository |
| `proc` | argv spawn with explicit env and cwd; wait with a deadline; kill by pid or exact name with a count; the process table read; the Windows-exe launcher (WSLENV composition, path translation, the allowlist); every OS primitive through `platform` ("Platforms") |
| `runs` | the generic run substrate (below, "Long runs") |
| `install` | the install above ("Registration, install and updates"): the bounded build, the self-test gate, the crash-atomic promote and `prev` exchange, the install lock, and the hashed binaries and sidecars `server_info` reports; the binary name, the build command and the self-test are the caller's |
| `edt` | the strict editor, as it already is |

The git, fs, wait, host-read and bin_inspect tool implementations, the config schema and the scope table
are workbench's own and not exported: a second server re-serving `git_commit` would be the second surface
the arc exists to prevent.

**Migrating to 1.0.0 (the `install` API).** `binaries` and `runningInfo` took the path to hash the running binary from
(`self_exe_open`, `/proc/self/exe` in real use); they now take `install.RunningImage`. `binaries(gpa, io, target, self_exe, self_exe_open)`
becomes `binaries(gpa, io, target, self_exe, .process)`, and a test that passed a stand-in file for both becomes `.{ .file = path }`.
`.process` hashes the file the process is running from: `/proc/self/exe` on Linux, and on Windows the handle `install.pinSelfImage()`
kept, so a Windows consumer calls `install.pinSelfImage()` first thing in `main` (a consumer that does not reports `running.build_id` null,
never a wrong id). `install.Outcome` also gains `recovery_failed`, and `installOrSwap`'s `prev` request no longer refuses on Windows.

**Migrating to 2.0.0 (the whole-tree review, trk arc `01M945E8J`).** Exported modules whose public API changed:

- `mcp`:
  - `Annotations.is_write` is gone. A tool declares `.cancel` (`.cancelable` or `.runs_to_completion`) and `.lock` (`.none` or `.root`). `def` refuses at compile time a `.lock = .root` tool whose `Args` lacks a required `root: []const u8`.
  - A handler's first parameter is the server's `Ctx`. The `void` form is gone.
  - `Server` takes a `root_key` callback that keys the per-root lock.
- `proc`:
  - Every spawn, read and deadline loop is `runCaptured`, which ends the process group on every exit path. Groups are named by `platform.GroupLeader`, never a bare pid.
  - `WindowsRunResult.group_leader` is a required `GroupLeader`, and `image_name` is a new gpa-owned field the caller frees.
  - `openPidfd(pid, use)` takes a `platform.HandleUse`.
  - `SendFailure.reason` and `KillPidCheckedResult.send_error` are `platform.SignalError` (`.gone`, `.access_denied`, `.invalid`, `.other`) instead of an errno.
  - `KillByNameOutcome` gains `.too_many_matches`.
  - `ProcReadError.ProcessGone` is `Absent`.
  - `StatFields.rss_kb` is `?u64`.
  - `waitDeadlineCancelable` returns `error.ChildAlreadyReaped` for a child reaped elsewhere, and `Captured.term` is null in that case.
  - `listProcesses`, `selfAndAncestors` and `translateWindowsPath` have named error sets.
  - Added: `ProcessInfo.deinit` and `max_timeout_s`.
- `runs`:
  - `start`'s `env` is `[]const EnvVar{ name, value }`.
  - `readExitInfo` returns `?ExitInfo`, and `RunStatus.state` is a union whose `.exited` and `.cancelled` carry the `ExitInfo`.
  - `RunState` gains `.starting`.
  - `FeedServer` has one `deinit` that stops and frees.
  - `CancelOutcome.send_failed` carries `platform.SignalError`.
  - A run id is validated (`error.InvalidRunId`).
- `edt` (`edit`):
  - `Edit` carries `target: Target`. JSON plans go through `PlanEdit`/`planOf`.
  - `Keep` is a union whose `both` carries `flip`.
  - `apply`, `simpleEdit`, `conflictList` and `conflictResolve` have explicit error sets.
  - `ApplyResult` gains `stage_failed`, `write_failed` and `leftover_temps`, and `deinit` frees a non-arena result.
  - `matchCount`, `regionsOf`, `applyToBuf`, `validate`, `hunksOf`, `resolveHunk` and `globFiles` are private.
  - `SegIter` and `isExcludedDir` are public.
  - A glob splits on `\` as well as `/` on every platform.
- `install`: `Build.argv` is `program` plus `args`.
- `roots`:
  - `resolveRoot`, `resolveForContainment` and `resolveForWriteThrough` return `error.RelativePath` instead of asserting.
  - `Resolver.resolve` always returns an arena copy.
  - A `.git` symlink to a directory is a main checkout.
  - Added: `dotGitKind` and `isWithinOrEqual`.

Tool and CLI contracts that changed (no module API, but a client sees them):
- `process_kill`'s arguments are `target: { pid: {pid, start_time?} } | { name: {name, count} }`, and `failed[].error` reads `gone`/`access_denied`/`invalid`/`other`.
- `git_show` `mode: stat` returns numstat entries instead of text.
- `server_install` and `git_push` run to completion (a cancel no longer drops their answer).
- `disk_usage` refuses a symlink `path` and a tree with an unreadable entry.
- `fs_*` refuse a config problem as `config_invalid` and name a failure's error.
- `edt` CLI:
  - exit 3 means a write failed after something was replaced;
  - a flag a verb does not take is a usage error;
  - a plan is parsed strictly.

**Migrating, `edt` match sites (trk `01M9B9CWV`, additive).** `edit.Outcome` gains `sites: []const Site` and `sites_truncated: usize` (both defaulted, so existing literals compile), and every `edt_*` result and the CLI report carry them; nothing else changes shape. `ApplyResult.deinit` now also frees each outcome's sites, and the sites' preview strings are `gpa`-owned like the outcomes. A consumer that built `Outcome` values by hand and passes them to `deinit` must leave `sites` at its default or allocate it from the same `gpa`.

**Migrating, `edit.keepOf` and `Keep.text` (trk `01M9B9CWW`).** `keepOf(side, flip)` is `keepOf(side, flip, to)` with `to: ?[]const u8` (`null` for none); `KeepSide` and `Keep` gain `text`, so a `switch` over either needs the new prong; `KeepError` gains `ArgNotApplicable` and `TextRequired`.

**Migrating, `$` in a regex replacement (trk `01M9B9CWY`, a contract change).** A regex `to`/`replace` containing `$` used to be written literally; now `$&` expands to the match, `$$` is `$`, and any other `$` is refused. A plan with a literal `$` in a regex replacement must write `$$`. A `to` without `$`, and every other op, are unchanged.

**Migrating, `^` and `$` are per line in `edt` regexes (trk `01M9B9FP3`, a contract change).** They anchored the whole input; they now anchor each line (`^` after a `\n`, `$` before a `\n` or `\r\n`), as in sed. A pattern with `^`/`$` that matched once, at the file's start or end, may match on more lines: its `count` assertion then refuses the run, never a silent over-edit. `.` also no longer matches the `\r` of a `\r\n`. `wait`'s `file_line` regex is unaffected: it is applied to one line at a time.

**Migrating to 3.0.0 (the `edt` tool-surface arcs, trk `01M9B9C0E`).** The compile-breaking changes to the exported `edt` module:

- `edit.keepOf(side, flip)` is `keepOf(side, flip, to)`; `KeepSide` and `Keep` gain `text`, so a `switch` over either needs the new prong; `KeepError` gains `ArgNotApplicable` and `TextRequired`.
- `ConflictResolveOutcome` gains `ending_refused: EndingRefused` (`{file, note}`), so a `switch` over it needs the new prong, and `Resolved` gains `note` (defaulted).
- `Outcome` gains `sites` and `sites_truncated` (defaulted), and `ApplyResult.deinit` frees them.
- Behaviour changes with no signature change: a `$` in a regex replacement is interpreted, `^`/`$` anchor per line, replacement text follows the file's line ending (the three sections above).

**Versioning and pinning.** `build.zig.zon` carries a semver `.version`; a breaking change to an exported
module's public API bumps the major. A consumer pins by content, not by version: `.url` names an
immutable commit (`git+https://<host>/<path>#<sha>`), `.hash` is Zig's package hash, `.lazy = true` so a
build that does not need the server never fetches it, and an update is `zig fetch --save=workbench
<url>#<sha>`. The host is 01M2HPM6T's answer and is only ever the value of `.url`: nothing in the
package's layout, module names or build steps depends on where it is hosted. `.path` is refused by
construction (01M2HJBXC).

### Platforms: Linux and Windows behind one layer

workbench builds and runs on `x86_64-linux` and `x86_64-windows-gnu` (Scott ruled this on 2026-11-16, Enix
decision 01M7BCVCC, in place of declaring it Linux-only). A raw `std.os.linux`, `std.posix` or syscall call in a
tool module is the one way to break the second target without noticing, so none is allowed there: every OS
primitive beyond `std.Io` is stated once in `src/platform.zig`, with a Linux implementation (`platform_linux.zig`)
and a Windows one (`platform_windows.zig`) chosen at compile time. `proc`, `install`, `scratch`, `host_tools`,
`wait_tools`, `git_tools` and the `runs` shim call that interface and nothing else, so a module states its need
once and each OS supplies it. `platform` is an internal module of the build, imported by name by each of them,
because one source file may belong to only one module.

| Need | Interface | Linux | Windows |
|---|---|---|---|
| Name a process and wait for it | `openHandle(pid, use)`, `closeHandle`, `waitHandles` | pidfd, `poll` (the `use` needs no rights) | process `HANDLE`, `WaitForMultipleObjects` (a set over the kernel's wait limit, `max_kernel_wait` in `platform_windows.zig`, is probed on a short fixed interval there). `use` is `.wait` (`SYNCHRONIZE` and `PROCESS_QUERY_LIMITED_INFORMATION`: granted for an elevated process too, so `wait`'s `process_exits` works on one, as it does on Linux) or `.signal` (`.wait` plus `PROCESS_TERMINATE`, which a process this user may not terminate refuses: that is `process_kill`'s "another uid" refusal) |
| Signal it | `signal`, `signalGroup` | `pidfd_send_signal`; the group form carries `PIDFD_SIGNAL_PROCESS_GROUP` | `TerminateProcess` for every `Signal`; the group form is `TerminateJobObject` on the job the process leads (the leader alone when it leads none) |
| Supervise a spawned child | `spawnGroupLeader`, `GroupLeader`, `childPid`, `openChildHandle`, `killGroup`, `terminateGroup`, `groupAlive`, `groupMembers`, `killGroupOfChild`, `ownGroupIs`, `own_group` | new process group at spawn, `kill(-pgid)`; `groupMembers` answers null (no group listing) | the child's own handle, and a Job Object formed in the same `spawnGroupLeader` call right after the spawn (`own_group` stays null: Windows has no group spawn option). `spawnGroupLeader` is the one way a group comes into being and returns the child with its `GroupLeader`, the argument every group primitive takes, so a bare pid can never name a group (Linux `kill(-0)` is the server's own group, `kill(-1)` every process it may signal; `GroupLeader.fromPid` refuses pid <= 1). `childPid` and `openChildHandle` form nothing: a child from a plain spawn leads no group. `killGroup`/`terminateGroup` are `TerminateJobObject` (there is no polite stop), `groupAlive` is the job's `ActiveProcesses > 0`, `ownGroupIs` is `IsProcessInJob` on this process. The job handle lives in a fixed-size registry (`max_jobs` in `platform_windows.zig`) keyed by the leader's pid AND creation time (Windows reuses a pid as soon as its last handle closes): a lookup that can see the process now holding the pid (the caller's handle, else one opened by pid) accepts only that process's own entry, confirmed by `IsProcessInJob`, so a reused pid never reaches an earlier group's job; a by-pid lookup whose current holder owns no entry (the leader is reaped, the pid free or reused by a stranger) reaches the newest entry for the pid, so the group is askable after the leader is reaped; `killGroup`/`terminateGroup` never kill a pid by itself (it may be a stranger), only `killGroupOfChild`, called before the reap, falls back to the leader alone. Entries whose job has emptied are dropped whenever a group is formed; the job is also named by the leader's pid and creation time, so another process (the server cancelling a run the shim started) reaches it from a handle to the leader. A name that already exists (`ERROR_ALREADY_EXISTS` from `CreateJobObjectW`) is someone else's job, never adopted: the child then leads no group. `groupMembers` is the job's `JobObjectBasicProcessIdList`: its live processes and no others. No kill-on-close: a group outlives the process that formed it, as a Linux group does |
| File leases | none: `Io.File.lock`/`tryLock`/`unlock` | `flock` | `LockFileEx` |
| The process table | `listProcesses`, `identity`, `statFields`, `startTime`, `selfAndAncestors` | `/proc` | Toolhelp snapshot; uid always 0, state `R`, `start_time` the creation time. `exe`, `start_time` and `state` need only the limited rights; `rss_kb` has its own `PROCESS_VM_READ` open, so a process that refuses it (a protected one) still lists the rest with `rss_kb` null. `argv` and `cwd` come from the target's own memory: `NtQueryInformationProcess(ProcessBasicInformation)` gives the PEB, `ReadProcessMemory` fetches `ProcessParameters`, and `std.process.Args.Iterator.Windows` splits the command line (post-2008 C runtime rules, not `CommandLineToArgvW`'s). The open needs `PROCESS_QUERY_INFORMATION \| PROCESS_VM_READ`: a process that refuses it (another user's, protected, System, elevated when we are not), one that exits mid-read, and a 32-bit WOW64 process (x86_64 PEB only) read as empty `argv` and null `cwd`, which is the platform saying "unreadable", never an invented value; `cwd` loses its trailing separator except at a drive root |
| Atomic path operations | `rename` (with `noreplace`), `renameExchange`, `recoverExchange`, `hardLink`, `syncDir` | `renameat2` (the exchange is `RENAME_EXCHANGE`: atomic, so `recoverExchange` has nothing to do), `linkat`, `fsync` on the directory | `MoveFileExW` with write-through, `CreateHardLinkW` (std 0.17.1 has no Windows `Dir.hardLink`: it answers `OperationUnsupported`). **No atomic exchange**: `renameExchange` is three renames through a hard link (`a` exists throughout, `b` is absent between the second and third, its content parked at `b.exchange`) and `recoverExchange` finishes a crash there; a running image can be renamed or have one of several names replaced, never replaced or deleted whole (see "Registration, install and updates"). A filesystem with no hard links (a `\\wsl.localhost` share, FAT) is refused as `HardLinksUnsupported`, and the exchange as `ExchangeUnsupported`, changing nothing |
| Host status | `loadAverage`, `uptimeSeconds`, `memInfo`, `fsStats` | `/proc`, `statfs` | `GetTickCount64`, `GlobalMemoryStatusEx`, `GetDiskFreeSpaceExW`; **no load average**, so `system_status.load` is null |
| Waiting on a file | `Watcher` | inotify | `ReadDirectoryChangesW`, one overlapped request per watched directory (up to 32) completing into one manual-reset event that `Watcher.handle()` returns, so `waitHandles` waits on it as on the inotify fd. Like inotify it watches the file's parent directory and shares one watch per directory. `.appears` also wakes on a delete or rename-away (the filter cannot tell), and the directory is not watched recursively. Stopping, widening or tearing down a watch cancels its request and then polls its own `OVERLAPPED` until the kernel has completed it (`GetOverlappedResult` without wait answering other than `ERROR_IO_INCOMPLETE`), because the event the requests share can already be set by another watch and a waiting `GetOverlappedResult` would return with the cancel still pending. A directory that cannot be watched is refused (-1) and the condition polls: one that does not exist, past 32 directories, or on a filesystem with no change notification (a `\\wsl.localhost` share answers `ERROR_INVALID_FUNCTION`; the twin of the Linux `/mnt/` refusal) |
| Reading a socket with a bound | `socketReadTimeout` (returns `SocketRead`: `data`, `timed_out`, `closed` -- a read of 0, a reset or, on Windows, the AFD disconnect/abort/local-close/connect-fail events -- or `failed`; `error.Canceled` is the call's own error, never a tag, since a cancellation is one-shot) | `poll`, `read` | `IOCTL_AFD_POLL` with the kernel's own timeout, then a stream `net_read`. std's `Socket.receiveTimeout` is a timed batch operation, and its Windows backend refuses a timed `net_receive` as `ConcurrencyUnavailable` (it never starts the read), so a bounded read through std never delivers; `SO_RCVTIMEO` is not involved, and `ws2_32` calls fail with `WSAENOTSOCK` because std's socket is a bare `\\Device\\Afd` endpoint |
| This process | `selfPid`, `selfUid`, `selfExePath`, `pinSelfImage`, `openSelfImage`, `environBlock`, `seedUserEnvironment` | `getpid`, `/proc/self/exe` (so `openSelfImage` follows the inode and `pinSelfImage` does nothing), `/proc/self/environ`; `seedUserEnvironment` does nothing (interop supplies the Windows default environment) | `GetCurrentProcessId`, the executable path (the name it STARTED from), `GetEnvironmentStringsW`; `pinSelfImage` keeps a handle to the image's file, opened by file id at startup, and `openSelfImage` is `ReOpenFile` of it; `seedUserEnvironment` is `CreateEnvironmentBlock` for the process token |
| Windows-exe interop | `translateWindowsPath`, `crossingEnv` | `wslpath -w`, `WSLENV` | identity, none: a native Windows host spawns the program directly |

Every primitive is declared in `platform.zig` with its full type, `pub const x: fn (...) Set!T = impl.x`, so the two
implementations cannot differ in signature or error set. The sets are named: a failure that is ordinary for the call
is a name in its set, never `error.Unexpected` (which `std.posix.unexpectedErrno` pairs with a stack dump in a Debug
build). `fsStats` answers a missing, unreadable or malformed path as `FileNotFound`, `AccessDenied`, `NotDir`,
`NameTooLong`, `SymLinkLoop` or `InvalidUtf8`, so `system_status` with `mounts=["/nonexistent"]` is a refusal and
prints nothing; `readPositional` answers a DrvFs read that races a Windows-side append (ENODATA) as the retryable
`Unavailable`, which `wait`'s `file_line` retries on its next tick; any other read failure ends the `wait` as an error rather than reading as a file that never matches.

A path longer than 32767 bytes, or one that is not valid UTF-8, has no Windows wide form: every path-taking call refuses it (`NameTooLong` or `Unexpected`; `pathExists` is false) and none panics. The Windows implementation is 64-bit only (a compile-time assertion): the job process-id list and the PEB reader assume the 64-bit layout.

A platform that lacks a primitive says so by name or by an optional result in this interface, never by a silent
no-op. The Windows column's gaps are the contract, not defects: a pid-reuse guard on Windows compares process
creation times, `process_kill` signals terminate rather than ask, and `process_list`'s `argv_contains` finds
nothing in a process whose memory cannot be read (see the process-table row), which is not "no match" but "not
readable".

**The Windows group is formed after the spawn, so one race remains.** `std.process.spawn` does not start a child
suspended: it runs from the moment `CreateProcess` returns until the `AssignProcessToJobObject` in the first
`childPid` call lands, one kernel call later. A grandchild it spawned inside that window is outside the job and a
group kill does not reach it. The window is tens of microseconds and a child needs its image loaded before it can
spawn anything (milliseconds); `platform.zig`'s group-kill test (`cmd.exe /c ping`) put the grandchild in the job on
20 of 20 runs. The race is documented, not closed. A job that cannot be formed (the registry, `max_jobs` in `platform_windows.zig`, holds that many live
groups, or the child is already in a job that forbids nesting, i.e. Windows 7) leaves the child leading nothing:
group operations then reach the leader alone.

**A stopped `exe_run` ends its child, and no pipe reader teardown waits for one.** std issues each Windows pipe read as
`NtReadFile` with an APC completion routine, and `std.Io.Batch.cancel` opens (Threaded.zig `batchCancel`) with an
alertable sleep that has no timeout (`waitForApcOrAlert`): only an APC on the cancelling thread ends it, and a read pending
on a quiet pipe posts its APC only when data arrives or every writer closes. A cancel while a child or descendant still held
the pipe therefore waited out its whole life (20 s against a 20 s `ping`; 29 s for `exe_run`, 30 s for a git hook's
`sleep 30`), and it was not the `NtCancelIoFileEx` that is slow: issued on the same pending read it completes it as
`CANCELLED` in under a millisecond. `MultiReader.deinit` cancels the same way, so every early return from a read loop
had the stall. `proc.cancelReads` queues a no-op APC on the thread first (`platform.wakeBatchCancel`, only when the batch has a
pending read) so the sleep returns at once, and every `MultiReader` user tears down through `proc.deinitReads`. They are all one function,
`proc.runCaptured` (`runWindowsExe`, `git_tools`, `install`'s bounded build, `bin_inspect`, `selftest`): spawn as a group
leader, read each stream under a policy (`discard`, `head`, `stop`, `tail`, `fail`) to one fixed deadline, poll the cancel
every `cancel_check_ms` (Server facts; `proc.Tick`), check the deadline after every read too (a child that never stops writing times out), bound the wait after EOF by the same deadline (EOF is not an exit), end the group while the exited leader is still unreaped (its pid is then still its own), take stdin input only up to a pipe's worth (`error.InputTooLarge`), and end the group on EVERY
way out, an error included, so a build's compiler children and a child that closed its stdio and left a descendant never
outlive the call. This holds with no group to kill (a full job
registry, `max_jobs` in `platform_windows.zig`, leaves the child leading nothing, so `killGroup` by pid is a no-op). A timeout, a cancel or a byte limit also ends the
child's group first (`proc.settleReads`, the child spawned as a group leader on Linux, a Job Object on Windows), because the
stop must end the child anyway, and cancels the pending reads BEFORE the output slices are taken: the kernel owns a pending
read's buffer and `toOwnedSlice` frees it, so a descendant that outlives its leader and holds the pipes would otherwise write
into freed memory. A group id whose leader is already reaped is never signalled; a cancelled `exe_run` returns within the
first `cancel_check_ms` tick.

**The home directory is resolved once, through the platform layer.** `platform.homeDir` takes the first of
`home_env_vars` that is set to an absolute path: `HOME` on Linux; `HOME`, then `USERPROFILE`, on Windows, where a
native shell normally leaves `HOME` unset and a POSIX-flavoured one may set it to `/c/Users/...` (rooted but drive-less, so it is skipped: `HOME` must be
`X:\...` or `\\server\share\...`; `\\x` and the `\\?\` device namespace are not homes). An unset, empty or relative value counts as unset, so no path is ever resolved against
the cwd. `main` calls it once and hands the result to `fs_*`, `exe_run` and the install prefix. The per-user layout is
`~`-relative on both platforms, under that resolved home: `~/.config/workbench/config.json` and
`~/.local/share/workbench/bin/workbench` (`workbench.exe` on Windows; `.prev` and the sidecars follow the file name),
not `%APPDATA%`/`%LOCALAPPDATA%`. When no variable yields an absolute home, nothing asserts: `exe_run` and every `fs_*`
verb refuse with `no absolute home directory: neither HOME nor USERPROFILE is set to an absolute path` (Linux: `HOME
is not set...`) and say which file cannot be located, `server_install` refuses likewise, and `server_info` still
answers with `installed` and `prev` null and `install_unavailable` naming the cause. The server stays up.

**The check.** `zig build check` is the row that says both targets build: the host graph's install step and
`windows-check`, which compiles every executable (`edt`, `workbench`, `doclint`, and the `runs` shim fixture, the
only one that reaches the `runs` module) for `x86_64-windows-gnu` from the same sources. It fails when a module
reachable from an executable stops compiling for Windows, and its host half fails when the host build does, so
neither arm can pass for the other. `zig build windows-check` is the Windows half alone, and a bare
`zig build -Dtarget=x86_64-windows-gnu` builds the host graph for that target.

`windows-check` cannot see a raw `std.os.linux` call, whose syscall wrappers compile for any x86_64 target, so `check`
also runs `doclint linux-reach`: a source scan (comments and string literals ignored) that fails with `file:line` for
any `std.os.linux`, or a `linux.` alias of it, outside `src/platform_linux.zig` and the allowlist in `src/doclint.zig`.
Each allowlist entry states its reason and its scope; today the only entry is the Linux-implementation host tests in `proc.zig`, exempt from the file's first top-level `test` on, so a production `linux.` call above it is refused (the tests declare their own `linux` alias). A tool module goes through `platform` rather than joining the list.

**Tests.** Each primitive has a behaviour test in `platform.zig` that pairs the arm that must succeed with the arm
that must refuse (an existing `noreplace` target, a pid that names nothing, a signal after the process is reaped).
Every other module's inline tests run on both targets: `zig build test` runs the host's, and
`zig build test -Dtarget=x86_64-windows-gnu` compiles every module's tests for Windows and runs them there (through
WSL interop from Linux). A test that exercises a POSIX-only thing (`/bin/sh` scripts, `/proc`, an ELF binutils run,
`chmod`, a non-UTF-8 file name) skips with `error.SkipZigTest` behind an explicit
`builtin.os.tag` check whose comment names that thing; the rest are ported (`cmd.exe`, `ping`, Windows paths,
`src/test_support.zig`). A test that needs a change notification or a git child runs in `test_support.ScratchDir`,
a directory under `%TEMP%` on Windows, because the watcher refuses a `\\wsl.localhost` tree. The runtime proof needs a
drive-letter checkout: a `\\wsl.localhost` checkout cannot run git, take file locks, hard-link or delete open files,
so the tests that need those skip there (`test_support.skipIfUnc`), and the full Windows run is the test binaries
copied to a drive letter.
**Line endings.** A root `.gitattributes` (`* text=auto eol=lf`) keeps every checkout LF, because Git for Windows'
default `core.autocrlf=true` would otherwise hand CRLF to the parsers that read this file (the `edt` doc-parity
test) and to `doclint`'s source scan; both parsers also accept CRLF input themselves, so a clone that predates the
attribute still passes.

**Measured 2026-12-03 (Zig 0.17.1, the owner's Windows host driven through WSL interop).** The cross-built
`workbench.exe serve` answered `initialize`, `tools/list`, `server_info`, `system_status` (`load` null, `C:\` sizes
real), `process_list` (its own `workbench.exe`: state `R`; its `argv` and `cwd` were measured empty and null before the
PEB read described in the process-table row, and `proc`'s Windows test asserts the real values now), `disk_usage` on a
`\\wsl.localhost\...` path and `wait` `file_exists`; `workbench.exe selftest` passed and `edt.exe` printed its usage.
`git_status` and `git_rev_parse` on that UNC worktree reported git's "dubious ownership" refusal (git.exe distrusts a
`\\wsl.localhost` owner; a `safe.directory` entry is the user's to add), which is the host's policy, not a platform-layer
fault. `windows-check` goes red for a raw `std.posix.kill` reachable from `main`, while the host build still passes; a raw
`std.os.linux.getpid()` does **not** turn it red, because `std.os.linux` syscall wrappers compile for any x86_64 target.
`windows-check` catches `std.posix` and libc reach; `doclint linux-reach` (in `check`) catches the `std.os.linux` reach.

**Measured 2026-12-03, `server_install` end to end on native Windows (Zig 0.17.1, a faithful `C:\` layout, a server running from
`%USERPROFILE%\.local\share\workbench\bin\workbench.exe`, the build step a stand-in `zig.exe` that stages a prebuilt binary).**
Before: a first install from a server running elsewhere passed; a reinstall over the running server failed at once as
`server_install: FileBusy` (std's rename of the image's new hard link), leaving `workbench.exe.prev.new` and the staged file behind;
`source: "prev"` answered `exchange_unsupported`. After: install, reinstall over the running server, rollback and rollback again all
succeed and `server_info` is right after each: running B / installed C / prev B (`running_is_prev`), then after the rollback running B =
installed B, then installed C again; a third install while the old server's image sat at `prev` retired it to `workbench.exe.retired.0`
(running neither), and the next install, run after that server exited, removed it. A handle opened on the image by NAME made the install
fail with `AccessDenied` (the name could not be replaced), which is why `pinSelfImage` opens by file id.

### Paths: every path is absolute or relative to an explicit root

**No path is ever resolved against the server's cwd.** Every path a tool accepts is either absolute, or
relative to a `root` parameter on the same call. A relative path with no root, a `~`, or an empty string
is refused. This is trk's `tree` rule generalized: trk's `tree` names a checkout of *the one repository
the server was started in*, which is the right vocabulary for a per-repository server and the wrong one
for a server whose calls may concern any repository, or none.

`root` is an **absolute path to an existing directory**, resolved to its real path. There is no `"main"`
keyword: in a cross-project server "main" would mean "the repository enclosing the session's cwd", which
is the silent cwd dependency the rule removes. A refusal of `"main"` or a relative root names the absolute
path the caller probably meant (the enclosing work tree of the server's cwd), so a caller carrying trk's
vocabulary learns the fix in one round trip; the suggestion is text in a refusal and never an action.

What a root must be, per family:

| Family | `root` | Other path parameters | Refused |
|---|---|---|---|
| `edt_*` | any directory | `file` and `glob` relative to root | an absolute `file` or `glob`; a `file` containing a `..` segment (split on `/`, and on `\` too on Windows); a `glob` containing one (split on both `/` and `\` on every platform); a `file` whose real path (following symlinks) leaves root |
| `git_*` | the top level of a git work tree: a main checkout (`.git` is a directory, or a symlink to one), a linked worktree (validated two ways, as trk does), or a submodule | `paths` relative to root | a subdirectory of a work tree (the refusal names the top level); a bare repository; a path inside `.git`; any `paths` entry that is absolute, contains a `..` segment (either separator on Windows) or starts with `:` (pathspec magic); on a write, a `paths` entry naming a directory |
| `wait`, `process_*`, `system_status`, `disk_usage` | none | absolute paths only; `wait`'s `http_ok` takes a `url` instead of a path (below) | a relative path |
| `exe_run` | none | `exe` and `cwd` absolute Linux paths; a path-valued `args` element or `env` value written `{path: ...}` | a relative `exe`, `cwd` or `path` value |
| `bin_inspect` | none | each `tool` variant's own `path`, an absolute Linux path to the ELF to inspect | a relative `path` |
| `zig_build` | the directory holding `build.zig`, absolute (it need not be a git work tree; `.workbench.json` is found from it like any root) | none | a relative `root` |
| `fs_*` | none; confinement comes from the allowlist, not the caller | absolute paths | any written, removed or moved path outside an allowlisted scratch root (below) |

On Windows both `/` and `\` separate segments everywhere a path is split: the `..` check, the root and scratch
confinement checks, and the glob and scratch entry rules, so a `\`-spelled `..` is refused like a `/`-spelled one.
An `edt` `glob` is the exception that holds on every platform: edt matches it by its own splitter, where `\`
always separates segments, so on Linux too `proj\docs\*.md` is `proj/docs/*.md` (a `\` in a glob used to be an
ordinary character there and never matched a nested path; a file whose name contains a backslash can no longer
be reached by a glob).

The rule that falls out: **reads may name any absolute path; writes are confined**, to the call's root for
`edt` and git, and to the configured scratch roots for fs. Confinement is checked on real paths: the
deepest existing ancestor of a target is resolved, so a target reached through a symlinked directory that
points out of root is refused. A target's own final component is resolved only when the write goes
through it: `edt` opens its `file` by path, so a `file` that is itself a symlink is judged by where it
points (a link out of root, or a dangling one, is refused), while `fs_rm` and `fs_mv` act on the link's own
entry, which lives inside root, and never follow it. It guards against mistakes, not an adversary: a symlink swapped between the check and the write
is not closed, and does not need to be for the failure this rule exists for (a lane's write landing in the
wrong tree).

### Config: one file per project, found from the call's root

- **One per-project file, `.workbench.json`, at the top level of a work tree.** It unifies `edt`'s
  `.edt-exclude.json` (this repository's `design.md`, "`--glob` exclusions"), because a project with two
  config files for tools shipped from one repository has two discovery rules to keep aligned and two
  places an agent must know to look. Keys:
  - `edt.exclude`: the glob-exclude entries, with `design.md`'s matching rule unchanged. An anchored entry
    is anchored at the config file's directory and rebased onto the call's root when root is a
    subdirectory; entries outside root drop out.
  - `git.push.remotes`: the remotes `git_push` pushes to when its call names none, in order.
  - `git.push.retry`: per remote, `{attempts, retry_on: [network | auth], delay_s}`, with `attempts` 1–10
    (including the first try) and `delay_s` 0–60, so a tracked file cannot make `git_push` unbounded.
  - `git.commit.refuse_trailers`: trailer keys a commit message may not carry (Enix: `Co-Authored-By`,
    `Claude-Session`), turning a rule a harness prompt contradicts into a refusal.
  - `scratch`: work-tree-relative scratch directories (Enix: `.claude/tmp-agent`, `zig-out`). An entry is
    judged on its normalized form: one that is absolute, contains `..`, or names the tree top itself
    (`""`, `.`, `./`) is refused, since it would make the whole work tree a scratch root.
  - `exe`: work-tree-relative executables `exe_run` may launch (RULED 01M2VMXA1N, 2026-09-20: an
    allowlist, not a deny-list -- see "exe_run" below). Same well-formedness rule as `scratch` (an
    entry names one file the way a scratch entry names one directory), and the same two-layer shape:
    unioned with the host config's absolute `exe` entries below, each resolved through symlinks before
    it is compared against the launched program's own real path.
  - `scope.subagent_main_checkout_writes`: `allow` (the default) or `deny` (below, "Scope").
  - `zig.exe`, `zig.global_cache_dir`, `zig.lock`: what `zig_build` runs and under (below, "zig_build"). Each is
    an absolute path or a home-relative `~/...` (expanded from `HOME`, `USERPROFILE` on Windows, so a tracked file
    is not tied to one user; refused when that is unset) with no `..` segment. `exe` replaces `zig` from PATH;
    `global_cache_dir` is exported as `ZIG_GLOBAL_CACHE_DIR` and may not lie under `/tmp`, `/var/tmp` or the host's
    temp directory, judged with symlinks resolved; `lock` is the file one
    build at a time is serialized on. A project that sets neither of the last two gets no lock and no cache override.
- **Discovery walks up from the call's explicit path, never from cwd, and stops at the first work tree
  top level.** From `root` (or from an fs target's deepest existing ancestor), the server walks up to the
  first directory containing `.git` (a file, a directory, or a symlink to a directory), and reads `.workbench.json` there only. Outside
  any work tree it reads `.workbench.json` at root only. It never reads above a work tree's top, and never
  merges levels: a linked worktree reads its own tracked copy, which is correct, since a lane's push and
  exclude facts are its tree's. This settles the walk-up question the `edt` extraction left open, the
  same way trk bounds its own discovery at a worktree boundary.
- **Host facts live in one user file, `~/.config/workbench/config.json`**: absolute scratch roots with
  the glob segments `design.md` defines (the harness scratchpad, `/tmp/claude-*/*/*/scratchpad`, and a
  host cache such as `~/.cache/enix`), and absolute `exe` entries (`exe_run`'s allowlist, unioned with
  any enclosing work tree's project-level ones). A host path cannot live in a project file, because an
  fs call on `~/.cache/enix/…` has no enclosing work tree to discover it from. It is a cross-project
  artifact, so claude-harness versions it.
- **Read on every call; strict on every read.** No restart is needed after an edit. An absent file means
  no project facts, and only a path that names nothing (no such file, or a parent that is not a
  directory) is absent: one that cannot be examined (a permission refusal) is an error naming it, never read as "no file". A present file that is not valid JSON, has an unknown key, or has a value of the wrong
  shape is a hard error naming the file and the key, because a typo'd `remote` for `remotes` silently
  ignored is the silent-wrong class `design.md`'s malformed-config ruling already refuses.
  The scratch roots every `fs_*` verb checks and the allowlist `exe_run` checks are read through this same
  strict parser, host file and project file alike: a typo'd `scrach` or `exes` is refused as
  `config <file> (key '<key>'): <detail>` (`fs_*`: reason `config_invalid`), never read as "no entries". A
  document-level failure (invalid JSON) names the file only.
- **No environment presets.** `exe_run`'s environment is the call's `env`, every time. A named preset
  would hide from the call what crossed into the Windows process, which is the exact thing the `WSLENV`
  incident could not see.

### Tool families

Shapes at the level a builder needs. Every result is JSON; every failure of the verb itself is `isError`
with the reason; every `timeout_s` is required and capped (the table below carries the numbers).

#### Per-tool facts

One row per registered tool, in the fixed form the parity test (`src/tool_facts.zig`) reads against the tool's `mcp.Annotations` and the limit constants: a tool with no row, a row naming no tool, or a cell that disagrees fails `zig build test`. `Read-only` is `yes`/`no`; `Cancel` is `cancelable` (a `notifications/cancelled` ends the wait) or `runs_to_completion`; `Lock` is `root` when the loop serializes the call per `root` ("The protocol loop"), else `none`. A limit is `key=value`, bytes with a `KiB`/`MiB` suffix, `-` for none:

| Tool | Read-only | Cancel | Lock | Limits |
|---|---|---|---|---|
| `edt_apply` | no | runs_to_completion | root | `sites=20` |
| `edt_replace` | no | runs_to_completion | root | `sites=20` |
| `edt_regex` | no | runs_to_completion | root | `sites=20` |
| `edt_replace_between` | no | runs_to_completion | root | `sites=20` |
| `edt_append` | no | runs_to_completion | root | - |
| `edt_conflict_list` | yes | cancelable | none | - |
| `edt_conflict_resolve` | no | runs_to_completion | root | - |
| `process_list` | yes | cancelable | none | `argv_bytes=1MiB` |
| `process_kill` | no | cancelable | none | `grace_s=900`, `matches=256` |
| `system_status` | yes | cancelable | none | - |
| `disk_usage` | yes | cancelable | none | `depth=32`, `walk_depth=256`, `walk_s=900` |
| `wait` | yes | cancelable | none | `timeout_s=900`, `any_of_members=16`, `line_bytes=1MiB` |
| `fs_mkdir` | no | runs_to_completion | none | - |
| `fs_rm` | no | runs_to_completion | none | - |
| `fs_cp` | no | runs_to_completion | none | - |
| `fs_mv` | no | runs_to_completion | none | - |
| `server_info` | yes | cancelable | none | - |
| `server_install` | no | runs_to_completion | none | `build_s=600`, `stderr_tail=64KiB` |
| `git_status` | yes | cancelable | none | `bound_s=60` |
| `git_log` | yes | cancelable | none | `bound_s=60` |
| `git_blame` | yes | cancelable | none | `blame_lines=1000`, `bound_s=60` |
| `git_diff` | yes | cancelable | none | `bound_s=60` |
| `git_show` | yes | cancelable | none | `bound_s=60` |
| `git_rev_parse` | yes | cancelable | none | `bound_s=60` |
| `git_branch_list` | yes | cancelable | none | `bound_s=60` |
| `git_worktree_list` | yes | cancelable | none | `bound_s=60` |
| `git_merge_base` | yes | cancelable | none | `bound_s=60` |
| `git_add` | no | runs_to_completion | root | `bound_s=60` |
| `git_unstage` | no | runs_to_completion | root | `bound_s=60` |
| `git_rm` | no | runs_to_completion | root | `bound_s=60` |
| `git_mv` | no | runs_to_completion | root | `bound_s=60` |
| `git_commit` | no | runs_to_completion | root | `bound_s=900` |
| `git_merge` | no | runs_to_completion | root | `bound_s=900` |
| `git_merge_abort` | no | runs_to_completion | root | `bound_s=60` |
| `git_worktree_add` | no | runs_to_completion | root | `bound_s=900` |
| `git_worktree_remove` | no | runs_to_completion | root | `bound_s=900` |
| `git_branch_create` | no | runs_to_completion | root | `bound_s=60` |
| `git_branch_delete` | no | runs_to_completion | root | `bound_s=60` |
| `git_fetch` | no | runs_to_completion | root | `bound_s=60` |
| `git_push` | no | runs_to_completion | none | `bound_s=60` |
| `exe_run` | no | cancelable | none | `timeout_s=900`, `stdout_max_bytes_default=1MiB`, `settle_s=5` |
| `bin_inspect` | yes | cancelable | none | `timeout_s=900`, `max_bytes_default=8MiB`, `max_bytes=64MiB`, `addresses=256` |
| `zig_build` | no | cancelable | none | `timeout_s=900`, `log_tail=64KiB`, `errors=100`, `capture=4MiB` |

- `timeout_s`: the cap on the caller's required `timeout_s`; `grace_s` and `walk_s` carry the same cap, the measured survivable stdio call (01M2GTT47), raised only by measuring a longer one. `bound_s`: the fixed bound on one git invocation (`git_commit` runs hooks, so it is the same cap; the others are one read or one push attempt). These are implementation choices, not measured bounds; raise one the same way, by measuring a real need for more.
- `depth`: `disk_usage`'s `depth` cap; `walk_depth`: directory levels the walk descends before refusing. `any_of_members`: members of a `wait` `any_of`. `addresses`: `addr2line` addresses per call. `argv_bytes`: the command line `process_list` reads per process. `line_bytes`: the part of a `file_line` line that is matched. `matches`: the most processes one `process_kill` `name` call may match. `build_s`: `server_install`'s build bound, `stderr_tail`: the build stderr kept on failure. `settle_s`: how long `exe_run` waits for a timed-out call's Windows descendants to settle.
- `log_tail` (`zig_build`) is the end of the build's output a result carries, `errors` the most parsed error entries, `capture` what is kept of each of stdout and stderr (the last bytes) to parse and tail from.
- `sites`: the most match sites one `edt_*` outcome lists (`edit.max_sites`); `sites_truncated` counts the rest.
- `max_bytes` (`bin_inspect`) is the caller's cap on the `stdout` and `stderr` each, `max_bytes_default` its default; `stdout_max_bytes_default` is `exe_run`'s likewise.

#### Server facts

Limits of the loop itself, not of one tool, likewise parity-tested: `request_bytes` caps one request line (`mcp.max_request_bytes`); `echo_bytes` is where a refusal that echoes a received string or number cuts it; `cancel_check_ms` is how often a blocking wait rechecks its cancellation (`proc.cancel_check_ms`).

| Key | Value |
|---|---|
| `request_bytes` | 16MiB |
| `echo_bytes` | 64 |
| `cancel_check_ms` | 100ms |

#### edt

| Tool | Inputs | Result |
|---|---|---|
| `edt_apply` | `root`, `edits` (the plan's edit objects inline, `count` required on each), `dry_run` | `edt`'s `ApplyResult`: `ok`, `dry_run`, per-edit `outcomes` (`{file, matches, required, ok, note, sites, sites_truncated}`; `sites` is one `{line, col, before, after, truncated}` per match, see below), `empty_globs`, `files_written` (relative to root), `stage_failed`, `write_failed` (`{file, err, leftover_temp}` or null), `leftover_temps`, `lossy` (a glob-expanded file name) |
| `edt_replace`, `edt_regex` | `root`, `file` or `glob`, `find`, `to`, `count` (required), `dry_run` | as `edt_apply` |
| `edt_replace_between` | `root`, `file` or `glob`, `find`, `until`, `to`, `count` (required), `dry_run` | as `edt_apply` |
| `edt_append` | `root`, `file` or `glob`, `to`, `dry_run` (no `count`: an append has no anchor to count) | as `edt_apply` |
| `edt_conflict_list` | `root`, `file`, `count` (optional assertion) | `{hunks: [{index, start, end, head_preview, incoming_preview, lossy}]}` |
| `edt_conflict_resolve` | `root`, `file`, `hunk`, `keep: head \| incoming \| both \| text`, `flip` (only with `both`), `to` (optional; required with `keep: text`, refused with any other keep: the hunk's replacement, written verbatim), `count` (optional assertion), `dry_run` | `{file, hunk, keep, flipped, remaining, dry_run, note}` (`note` records a line-ending translation of `keep: text`), `{file, note}` when `keep: text` is refused for the file's line endings, or `{file, err}` on a failed write |

**The strictness contract is unchanged, and the tool is only its front end** (01M29TNCR): a count mismatch,
a zero-match glob, `flip` without `keep: both`, unbalanced or nested markers are refusals exactly as on the
CLI, and the tool calls `edt.apply`, `edt.simpleEdit`, `edt.conflictList` and `edt.conflictResolve`
directly. `edt_regex`'s dialect is the `rx` subset: literals, `.`, classes (ranges, `^`), `* + ?`, the
line anchors (01M9B9FP3: matches do not overlap, and an empty match starting exactly where the previous non-empty one ended is skipped, as in sed, so `[ \t]*$` is one match per line and `x*` on `axb` is three; `^` matches at the start of the file or right after a `\n` that has a line after it (a file's trailing newline does not start an empty line), `$` once per line: right before a `\n` or before the `\r` of a `\r\n` (never between the CR and LF, never at the end of a file that ends in a newline), or at the end of a file with no trailing newline; the `\r` is not consumed, so a CRLF file behaves like an LF one; each only at the pattern's start/end; `.` stops at a `\n` and at the `\r` of a `\r\n`, a class like `[^\n]` does not; these are pattern anchors and unrelated to the `$&`/`$$` tokens of the replacement), and `\d \D \w \W \s \S \n \t` (also inside a class, where `[^\n]` means "not a newline"); a
punctuation escape is that literal byte, and any other alphanumeric escape (`\b`, `\1`) is refused, as are
groups, alternation, `{m,n}` and a reversed range (`[z-a]`). **The replacement of `edt_regex` (and `op: regex` in `edt_apply`) is the one text edt interprets** (01M9B9CWY): `$&` is the matched text, `$$` a literal `$`, and any other `$` (a `$1` from habit, a trailing `$`) is a per-edit refusal, never a literal; `replace`, `insert_*`, `replace_between` and `append` write `$` verbatim. The template's own newlines follow the file's line ending (above); the bytes `$&` expands to are the file's own and are inserted as they are. The `sites` previews show the expansion. A search has a fixed step budget, so a
pathological pattern on a large file is a per-edit refusal ("too complex") rather than a hang. Conflict
markers are whole tokens (`=======` is the entire line, `<<<<<<<`/`>>>>>>>`/`|||||||` are followed by a
space or end of line, so a setext `=========` is content). A diff3/zdiff3 `|||||||` base section is
recognized and never written: `head_preview` and every `keep` exclude it. A preview collapses each run of whitespace (CR and LF
included) to one space, so a CRLF file previews on one line. One tool per `verb_table` entry, with its description taken from the verb's help text; the one
exception is `conflict`, whose `mode` becomes the identity of two tools, list and resolve. The two
surfaces differ in exactly three declared ways, all about a shell-era affordance: `apply`'s plan is a
file path on the CLI and an inline object over MCP, an edit's `count` defaults to 1 on the CLI and is
required over MCP (conflict's `count` is an optional assertion on both), and `conflict resolve --to-file <path>`
(multi-line `keep: text` content, read by `edt` itself) exists only on the CLI, since `to` is inline over MCP.
**`keep: text`** (01M9B9CWW) resolves one hunk to caller-written content in one atomic step: `to` replaces the whole hunk, markers, both sides and any diff3 base, verbatim (it carries its own final newline). The guards are the other keeps': `hunk`, optional `count`, `dry_run`, the same atomic single-file write. `to` with any other keep (`ArgNotApplicable`), `flip` with `text`, and `text` without `to` are refusals; an empty `to` resolves the hunk to nothing. The result's `keep` reads `text`. A test walks `verb_table` and
asserts that every verb has a tool and that each tool's parameters equal its verb's in name, kind and
requiredness, apart from `root` and those declared differences, which it holds as data, so a new verb or
parameter cannot ship without its tool. Before calling the module, the server
applies the root rule to every `file` and `glob` and loads `edt.exclude` into `ApplyOptions.extra_excludes`.

**Every outcome says where its matches are** (01M9B9CWV), on a refusal and a `dry_run` as well as an apply, so a count mismatch needs no grep and a dry run shows the resulting text. `sites` has one entry per match (per region for `edt_replace_between`, where `before` is the interior between the anchors and the position is the start anchor; none for an append), in file order: 1-based `line` (a line ends at LF, so CRLF counts like LF) and 1-based byte `col`, `before` the matched text and `after` its replacement (an insert shows the anchor plus the inserted text), each whitespace-collapsed and cut near 72 bytes with a trailing `...` (`truncated: true` when either was cut). Positions are in the text the edit ran on, so a second edit on a file an earlier edit of the same plan changed reports against that edit's output, not the file on disk. At most `sites` (Per-tool facts) are listed; `sites_truncated` counts the matches left out. A preview that is not valid UTF-8 is sanitized and sets the result's `lossy`. The CLI prints each as `file:line:col  "before" -> "after"` under its outcome line.

**An edit never writes a mixed line ending** (01M9B9CWX; docs/design.md "Line endings"). Each edit classifies the text it runs on (a chained edit sees the earlier edit's output) as LF, CRLF, mixed or none, and its replacement/inserted/appended text (`to`, for `replace`, `insert_*`, `regex`, `replace_between` and `append`; not `find`/`until`) follows it: an LF or CRLF file gets `to`'s newlines translated to its ending (the outcome `note` says so; a `to` already in that ending is written as is), a file with no newline takes `to` verbatim, and a mixed file refuses an edit whose `to` contains a newline (`ok: false`, a note naming the mix, nothing written). A `to` that itself mixes CRLF and LF is refused. A newline-free `to` is never touched. `edt_conflict_resolve` with `keep: text` follows the same rule against the whole file (a translation is `note` on the result; a refusal is `{file, note}` with `isError`). `find` and `until` are not translated: a `\n` still does not match `\r\n`, so an anchor spanning lines in a CRLF file is a count refusal, as before.

An LF or CRLF file is also never left mixed by a match span: an edit whose result is mixed, or has a CR cut from its LF (a `\s*` or `[^\n]*` that swallowed half a line ending), is refused with a note and writes nothing. A preview of whitespace only reads `(whitespace: N bytes)`; a regex edit with an invalid `$` template still reports its match count and sites, with the template note as the headline.

**Writes are two-phase and atomic per file.** Phase 1 stages a temp file beside every target (a fixed
`.edt-<hex>.tmp` name in the target's directory; created, written, mode copied). Any failure there -- a
read-only file or directory, no space, anything -- deletes every temp and refuses the whole plan: `ok: false`,
`stage_failed` (`{file, err}`) naming the file, nothing written, CLI exit 1. Phase 2 only renames, so a file is
replaced whole or not at all and is never left truncated, and only a rename failing partway can leave the tree
partly changed: `apply` then returns `ok: false` with `write_failed` and `files_written` listing what was
replaced, and the CLI exits 3 (exit 1 if the first rename failed, since nothing changed). A temp that cannot be
removed is reported (`leftover_temps`, and `leftover_temp` on `stage_failed` and `write_failed`), never dropped. Two names in one plan that are the same real file (a symlink and its target, `a` and `d/../a`) are refused as `AliasedTarget` in `stage_failed`, since each name is validated on its own and the second rename would lose the first edit; a `dry_run` applies the same refusal (`ok: false`, `dry_run: true`), so it never says ok to a plan the real apply refuses; an out-of-memory error while staging is a `stage_failed` too. A caller on a non-arena allocator frees an `ApplyResult` with `deinit`. A symlink is written through.
`conflictResolve` replaces one file the same way, so its write failure (`write_failed` in the result, any
error) leaves the file unchanged and is exit 1, as is an unreadable `--file`. CLI exits: 0 ok, 1 refused with
nothing written, 2 usage, 3 write failed with the tree partly changed; the legend is in the usage and in every
verb's help. "Keeping the mode" keeps the permission bits only. On POSIX it does not keep
the owner and group (the file becomes the writer's) or hard links (the result is a separate file, so another
name for the old one keeps the old content); on Windows it keeps nothing, since attributes and the ACL are
those of a new file. Errors are the real ones: a missing or unreadable file is `FileNotFound`, `AccessDenied`
and so on, not a generic `CannotRead`.

**The CLI refuses a flag its verb does not declare** (exit 2), checked against `verb_table`'s `params`:
`apply --count 3`, `append --count 0`, `replace --until X`, `conflict list --keep head` and a stray positional
are errors, not silently dropped. The typed API refuses the same (`ArgNotApplicable`). Messages are not
length-limited: a 300-byte unknown flag or a 2 KB path prints in full. The verb, its flags, its required arguments
and `--flip`'s pairing are all validated before `.workbench.json` is read, so `edt bogusverb` is usage even
when the config is malformed. A plan file is
parsed with the strict parser `edt_apply` uses, so `"op":2`, an unknown key or a mistyped field is refused;
`conflict list` takes `--count` as an assertion like the MCP tool.

#### git

Git runs as `git` by argv, in its own process group, with cwd at the validated root and the server's own
environment (`PATH`, `HOME`, `SSH_AUTH_SOCK`, credential-helper configuration) plus fixed keys:
`GIT_LITERAL_PATHSPECS=1` (a `*` in a path is a character), `GIT_TERMINAL_PROMPT=0` and SSH
batch mode (a credential prompt fails at once instead of holding the call), `LC_ALL=C` (stderr
classification is stable), and `GIT_OPTIONAL_LOCKS=0` on reads (a status never takes the index lock a
concurrent write needs). Every inherited variable that relocates the repository, work tree, index,
object store or discovery bound (`GIT_DIR`, `GIT_WORK_TREE`, `GIT_INDEX_FILE`, `GIT_COMMON_DIR`,
`GIT_OBJECT_DIRECTORY`, `GIT_ALTERNATE_OBJECT_DIRECTORIES`, `GIT_CEILING_DIRECTORIES`, `GIT_NAMESPACE`,
`GIT_QUARANTINE_PATH`, `GIT_IMPLICIT_WORK_TREE`), and the parent-`git -c` config `GIT_CONFIG_PARAMETERS`,
is removed: a server launched from a hook or `git rebase --exec` would otherwise commit into that
repository while the root check looked at another. Batch mode is appended to the SSH command git would
run anyway (an inherited `GIT_SSH_COMMAND`, else `core.sshCommand`, else `GIT_SSH`, else `ssh`), never
substituted for it, and only when that program is `ssh`. Every git invocation is bounded (`bound_s` in Per-tool facts, `git_tools.default_timeout_s`: one push attempt, one read), except `git_commit`'s own, longer bound (below). A call
that outlives its bound, or whose read is cancelled (checked every `cancel_check_ms`, Server facts; every git read passes the call's cancellation, a write or `git_push` runs to completion), has its whole process group ended, so a hook git started ends with it. The group is ended before the output
is taken, and the pipe reads still pending are drained first: on Windows the kernel owns a read's buffer until it completes, and
freeing it earlier made the bytes the dying git or hook wrote next a write after free. Output is read from porcelain and `-z` formats
only. A failure that is not a refusal answers `git_<tool> failed: <error name>`; a `git_add`/`git_unstage` whose final `git status` fails is a refusal, never an empty staged list.

**A rev is never an option.** Every rev, range, `from`/`to`, `a`/`b` and remote is refused when empty or
starting with `-`, and every argv also puts `--end-of-options` before them: `from="--output=<file>"`
would otherwise have `git diff` truncate that file, from a read tool a subagent may call. No ref name git
accepts starts with `-`.

Reads:

| Tool | Inputs | Result |
|---|---|---|
| `git_status` | `root`, `paths` (optional filter) | `{branch, head, upstream, ahead, behind, in_progress: none \| merge \| rebase \| cherry_pick \| revert \| bisect, entries: [{path, orig_path, index, worktree}], unmerged: [path], lossy}`; `lossy` covers every path and branch name; an in-progress marker file that cannot be examined (a permission refusal) fails the call, never reads as the marker being present |
| `git_log` | `root`, `rev` or `range` (both is refused), `max_count` (required, capped), `paths`, `grep`, `pickaxe` (`{string}` or `{regex}`, exactly one, non-empty), `bodies` | `[{sha, parents, author, author_date, subject, body, lossy}]`; read with `-z` and NUL field separators, so no commit body can forge a field or an entry |
| `git_blame` | `root`, `path` (a file, not a directory), `rev` (optional; default the work tree), `lines` `{start, end}` (required, 1-based, at most `blame_lines` lines) | `[{line, sha, author, author_date, summary, orig_path, orig_line, content, lossy}]`; read from `git blame --porcelain` only (`author` is `name <mail>`, `author_date` ISO 8601 as `git_log`'s); `orig_path` is the file's name in the commit that last changed the line, git's C-quoting undone (verbatim, like every path); an `end` past the end of the file is git's own clamp, a `start` past it, an unknown `path` or `rev` refuses with git's stderr; `lossy` covers every string of that entry |
| `git_diff` | `root`; `from`/`to` or `staged`; `paths`; `mode: stat \| patch`; `max_bytes` | `{files: [{path, orig_path, added, removed, binary}], patch, truncated, lossy}`; paths are verbatim (never git's C-quoting) and a rename is its `path` and `orig_path`; `lossy` covers the patch and every path |
| `git_show` | `root`, `rev`, `mode: stat \| patch \| file`, `path` (for `file`), `max_bytes` | `{sha, author, author_date, subject, stat, patch, file, encoding, truncated, lossy}`: the stat (`[{path, orig_path, added, removed, binary}]`, as `git_diff`'s `files`, from `--numstat -z`), patch or file per `mode`; `file` is always a string and `encoding` (`utf8 \| base64`, null outside `mode: file`) says how it carries the bytes; `lossy` covers author, subject, stat and patch, never `file` |
| `git_rev_parse` | `root`, `revs` | `[{rev, sha}]`; an unresolvable rev is a per-entry `null`, not a failure of the call; an entry spelled as an option refuses the call |
| `git_branch_list` | `root`, `remote` | `[{name, sha, upstream, ahead, behind, lossy}]` (git's ref-name rules admit non-UTF-8 bytes) |
| `git_worktree_list` | `root` | `[{path, head, branch, locked, prunable, lossy}]` |
| `git_merge_base` | `root`, `a`, `b` | `{merge_base, a_is_ancestor_of_b, b_is_ancestor_of_a}`; only git's exit 1 means "none" / "not an ancestor" (unrelated histories give `null` and false), and a rev that does not resolve refuses with git's stderr |

`max_bytes` bounds the RAW bytes git printed, and the cut happens before any encoding, so one `max_bytes`
bounds the same repository content in every encoding. A patch past it is cut at the last whole UTF-8
character at or below it; a non-UTF-8 patch (a Latin-1 file git classifies as text -- a genuinely binary
file is git's own "Binary files ... differ") is then made `lossy`, and the file's exact bytes are
`git_show` `mode: file`. A file is `utf8` when its bytes, cut at a whole character, are valid UTF-8, and
otherwise `base64` of a cut on a 3-byte boundary, so the text carries no padding mid-content: base64 is
4/3 the size of the bytes, so a `base64` `file` runs up to 4/3 of `max_bytes`. Either is marked
`truncated`, however large git's output is. A refusal quoting git's stderr is `{detail, lossy}`.

Writes:

| Tool | Inputs | Result | Refuses |
|---|---|---|---|
| `git_add` | `root`, `paths` (required, non-empty) | the staged entries after, `[{path, index, lossy}]` | a directory, a pathspec, `.`, a path neither present nor tracked |
| `git_unstage` | `root`, `paths` | the staged entries after; the working tree is never touched | as `git_add` |
| `git_rm` | `root`, `paths` (required, non-empty) | the staged entries after (each removed file a `D`) | a directory, a pathspec, `.`; an untracked path; a path whose real path leaves root; a path with work tree changes or staged changes (git's own refusal, which removes none of the call's paths); there is no `-f`, `--cached` or `-r` |
| `git_mv` | `root`, `from`, `to` | the staged entries after (rename detection off: the old path a `D`, the new an `A`) | an untracked `from`; an existing `to` of any kind (git would move `from` into an existing directory), except `from` itself under a name differing only in letter case (a case-only rename on a case-insensitive filesystem, judged by file identity); a `to` whose parent directory does not exist (never created) or ends in a separator; `from` equal to `to`; `.`, an absolute or `..` or `:` path; either path's real path outside root; there is no `-f` |
| `git_commit` | `root`, `message`, `paths` (required, non-empty) | `{sha, branch, paths, lossy, leftover_lock, leftover_lock_error}` (the last two null unless the call's own `index.lock` could not be removed: the path to delete and why) | a staged set other than `paths` after staging them (the refusal lists the difference); an empty message; a trailer in `git.commit.refuse_trailers`; an existing `index.lock`; a landed commit whose change set is not `paths` (reported with its sha); a commit that outlives its bound (reported with HEAD before and after); a refusal or error after which the `index.lock` could not be removed names it |
| `git_merge` | `root`, `branch`, `message` | `{merged, up_to_date, sha, conflicts: [path], hook_refused: {stderr_tail} \| null, lossy}`. `merged` is a landed `--no-ff` merge commit (`sha`); `up_to_date` is a `branch` already contained in HEAD (nothing happens); neither with `conflicts` is a merge in progress awaiting resolution; neither with `hook_refused` is a merge applied and staged whose commit a hook (`pre-merge-commit`, `commit-msg`) declined, still in progress | a `branch` spelled as an option or not resolving to a commit; an empty message or one carrying a `git.commit.refuse_trailers` trailer; a detached HEAD; an operation already in progress (any); a dirty tree (any staged, unstaged or unmerged tracked change; untracked files do not count, git refuses by itself a merge that would overwrite one); a merge that fails without conflicts or a hook (git's stderr, e.g. unrelated histories) |
| `git_merge_abort` | `root` | `{aborted, head}` | no merge in progress (a rebase, cherry-pick, revert or bisect is not aborted here) |
| `git_worktree_add` | `root`, `path` (absolute), `branch`, `new_branch` (default false), `base` (only with `new_branch`) | `{path, branch, head}`, `path` the real path | a relative or `..` path, or one holding a control character (a newline would break nothing now that the worktree list is read with `-z`, but is never a path anyone means); an existing path; a path inside any worktree of the repository, the main one included; a missing parent directory (not created); a `branch` or `base` spelled as an option; an invalid branch name; without `new_branch` a branch that is not an existing LOCAL branch (a name only present as `origin/<name>`, a tag or a sha is refused: git would guess a tracking branch or detach) or is checked out elsewhere, with it one that exists; a new branch never tracks, even from a remote-tracking `base` |
| `git_worktree_remove` | `root`, `path` (absolute) | `{removed, path}` | a path that is not a worktree of this repository, the main worktree, the worktree `root` names, a locked worktree, a dirty one (a tracked change, or an untracked file that is not ignored; ignored files do not count and go with the tree), a worktree whose HEAD has commits not reachable from `root`'s HEAD; there is no `--force` |
| `git_branch_create` | `root`, `name`, `base` (optional; default HEAD) | `{name, sha}`; the branch never tracks an upstream | an existing name (never moved), an invalid name, a `name` or `base` spelled as an option, a `base` that does not resolve |
| `git_branch_delete` | `root`, `name` | `{deleted, name, was}` | a missing branch; the current branch; a branch checked out in any worktree; one git's `-d` refuses as not fully merged into its upstream (or HEAD when it has none); there is no `-D`, rename or force |
| `git_fetch` | `root`, `remotes` (optional; default `git.push.remotes`, else the current branch's upstream remote) | per remote `{remote, ok, class, attempts, updated, stderr_tail, lossy}`, `updated` being `[{ref, from, to}]` for each `refs/remotes/<remote>/*` ref the fetch moved (`from` null when created, `to` null when deleted); also carried in the refusal when any remote failed | no remotes named, configured or upstream; a remote absent from the repository's git config, spelled as an option, or with no `remote.<r>.url` (a legacy `remotes/` or `branches/` file, whose `Pull:` refspecs `git_fetch` cannot check); one whose `remote.<r>.fetch` writes outside `refs/remotes/<r>/` or that mirrors |
| `git_push` | `root`, `remotes` (optional; default `git.push.remotes`) | per remote `{remote, ok, class, attempts, from, to, stderr_tail, lossy}`, also carried in the refusal when any remote failed; a tail cut mid-character starts past the cut character | no remotes named or configured; a remote absent from the repository's git config or spelled as an option; a detached HEAD |

- **`git_log`'s `pickaxe`** maps `{string}` to `-S<text>` (commits that change the number of occurrences of
  the literal) and `{regex}` to `-G<text>` (commits whose patch has an added or removed line matching).
  `-G` takes **git's own regex dialect, POSIX extended (ERE)** (`el+o` and `(a|b)c` match; `el\+o` does not), not `edt`'s; `-S` is a literal. The text is
  attached to its flag, so it is never read as an option, and it combines with `rev`/`range`, `paths`
  and `max_count` (applied after the filter) as before. It is **refused together with `grep`**: git applies
  `grep`'s `-i` to the pickaxe too, which would make `{string}` case-insensitive. An empty text or one holding a NUL is refused.
- **Lane primitives (ruling 01M9BAEHG)**: `git_merge`, `git_merge_abort`, `git_worktree_add`,
  `git_worktree_remove`, `git_branch_create` and `git_branch_delete` are plain git under workbench's safety
  rules, for a project with no server of its own; lease, budget, quarantine and drain stay in Enix's lane
  verbs, which may call these.
  - **`git_merge`** runs `merge --no-ff --no-edit -F <private file in the git dir> --cleanup=whitespace
    --end-of-options <branch>`: hooks run, and there is no `--no-verify`, `--squash`, strategy option or
    `--allow-unrelated-histories`. Conflicts are the handoff, not an error: resolve each (`edt_conflict_*`),
    then `git_commit` naming **every** path the merge staged against HEAD (its staged set is the whole merge
    result, which `git_commit`'s assertion commits as a merge commit with both parents), or
    `git_merge_abort`. A `hook_refused` merge is the same state without conflicts.
  - **`git_worktree_add`'s `path`** may be anywhere outside every worktree of the repository; no scratch
    root is special, since a scratch root lives inside a work tree and is covered by that rule.
  - **`git_branch_delete`** is `git branch -d` only; an unmerged branch is the caller's to merge or leave.
  - Windows: the verbs use only argv git and file paths; `zig build check` compiles them and the git tests
    run in the faithful Windows run (a test needing a POSIX hook skips there).
- **`git_blame` is the one git verb without `--end-of-options`**: `git blame` does not honour it (measured on git 2.47.3: it reads the marker as a revision). A `rev` starting with `-` is refused instead and the path follows `--`, so neither can be an option.
- **`git_fetch` refreshes remote-tracking refs and nothing else.** The argv is fixed: `fetch
  --no-recurse-submodules --no-prune --no-tags --end-of-options <remote>`, with auto gc and maintenance off. No
  refspec, no `--force`, no `pull`: a local branch and the work tree are never touched, so `git_status` and
  `git_branch_list` `ahead`/`behind` become true. **`--prune` is off** by decision: a fetch only adds and
  advances remote-tracking refs, and never deletes one; a ref for a branch deleted on the remote stays until
  the caller prunes. It writes `FETCH_HEAD` and the remote-tracking refs, hence the root lock; **tags are not fetched**
  (`--no-tags`, so `updated` is complete). A remote whose `remote.<r>.fetch` has a destination outside
  `refs/remotes/<r>/` (a local branch, a tag), or that sets `remote.<r>.mirror`, is refused before any
  fetch, since git would write those refs and `updated` does not diff them. Transport matches `git_push`: SSH batch mode appended to the command git would
  run, `GIT_TERMINAL_PROMPT=0`, failures classified `network`/`auth`/`rejected`/`unknown` from git's own
  stderr by the same classifier, and retried by the same loop under the remote's `git.push.retry`
  (`attempts`, `retry_on`, `delay_s`); a timeout classifies `network`. `updated` is the before/after diff of
  `refs/remotes/<remote>/` (so it needs no git newer than the one the tool already runs on, not
  `fetch --porcelain`), and is reported for a failed remote too, since a partly landed fetch moved refs.
- **`git_rm` and `git_mv` stage, they do not commit.** Commit with `git_commit` naming every path the
  change touches: a deletion by its path, a rename by both the old and the new path (the staged set is read
  with rename detection off, so naming only one side leaves the other staged and the commit is refused). A
  `git_mv` of a tracked directory (`from` may be one; `to` must not exist) moves the whole directory,
  untracked files inside it included, and `git_commit` then names each file under both prefixes. Both apply
  the `Paths` real-path rule to every path: the entry's own final component is not followed (a tracked
  symlink is removed or moved as itself), but a path reached through a symlinked directory that leaves root
  is refused.
- **`git_commit`'s `paths` is an assertion, not a filter** — `edt`'s `count` applied to staging. The verb
  stages `paths`, then requires the index's staged set to equal `paths` exactly, then commits the index.
  A stray staged file from another agent in a shared checkout fails the commit rather than riding along,
  and the same shape commits a merge (whose resolution is exactly its staged set), which a
  `git commit -- <paths>` filter cannot do. `git_unstage` is the recovery from that refusal. The staged
  set is read with rename detection off, so a staged deletion is its own entry and cannot fold into a
  similar added file; a deletion already staged by `git rm` is committed by naming it.
- **Nothing can be staged between the assertion and the commit.** Staging, the assertion and the commit
  run against a private copy of the index (`GIT_INDEX_FILE`) while the call holds the real index's
  `index.lock`, the shape git's own `commit --only` uses; the private index then replaces the real one.
  A plain `git commit` releases that lock before its pre-commit hook runs, so without this another
  process's `git add` during the hook would ride along. Hooks inherit the private index, so a hook that
  stages lands in the commit; after every commit the verb compares the commit's parent with the HEAD it
  asserted against and its change set with `paths`, and reports a mismatch with the landed sha, since the
  commit cannot be taken back. A failure of any read after `git commit` ran is likewise a refusal carrying HEAD before and after, with the private index published, so the real index never disagrees with a landed commit; if that publish itself fails the refusal says so ("publishing the index failed, the real index is stale").
- **The message goes in a private file** beside the private index (`git commit -F <file>`; never stdin, which git does not read until after the pre-commit hook, so a message and a hook's output past a pipe buffer would block all three processes with no deadline running), with `--cleanup=whitespace` so a Markdown `#` line
  survives. There is no `-m`, no `--no-verify`, no `--amend`; hooks run. `refuse_trailers` keys match as
  git matches trailer keys: case-insensitively, with whitespace allowed before the colon.
- **`git_commit` has its own, longer `bound_s`** (Per-tool facts) than other git invocations, because hooks may
  legitimately run tests. It is a write, so it holds the root lock and is not cancelable; past the bound
  its process group, hooks included, is killed.
- **`git_push` pushes the current branch to the same-named branch** (`refs/heads/<b>:refs/heads/<b>`) on
  each remote, in order, one attempt timeout each. It has no force option of any kind. Each failure is
  classified from git's own stderr lines (` ! [` ref status, `fatal:`, `error:`), never from a hook's or
  the remote's: `rejected` (a rejected ref, or a push that failed with no transport error, such as a
  declining pre-push hook) is never retried; `network` (including an attempt that hit its timeout) and
  `auth` (HTTP 401/403, failed or missing credentials, ssh `Permission denied`) retry only where that
  remote's `retry_on` lists the class, up to its `attempts`; `unknown` never retries. A partial success is
  reported per remote, and the call is `isError` if any remote failed after its retries. The retry is a
  loop in the server over a real exit status, so the dead `| tail || push` retry cannot be expressed.
- **Why argv exec of `git`, not a library:** below, "Rejected alternatives".

The lane half of git is served as plain primitives (ruling 01M9BAEHG; see the lane primitives bullet above and the
Writes table): merge, merge abort, worktree add/remove and branch create/delete. Worktree prune and unlock, and every
Enix policy over them (lease, budget, quarantine, drain), stay Enix's (01M2GTVC5). What workbench does not serve at all (`reset`, `checkout`, `clean`, `stash`, `rebase`, force
push, history rewriting) is not refused per call; it has no tool.

#### Process and host reads

| Tool | Inputs | Result |
|---|---|---|
| `process_list` | filters: `name` (exact; ASCII-case-insensitive on Windows, as `process_kill` matches), `argv_contains`, `ppid`, `descendants_of`, `uid` | `[{pid, ppid, uid, name, comm, argv, argv_truncated, cwd, start_time, rss_kb, state, lossy}]`; `lossy` covers name, comm, argv and cwd, which the kernel holds as bytes |
| `process_kill` | `target`, exactly one of `{"pid": {pid, start_time?}}` or `{"name": {name, count}}` (a `count` with a pid, or a `start_time` with a name, is a schema refusal rather than silently ignored); `signal: term \| int \| kill`; `grace_s` (0 to its Per-tool facts cap) | `{signalled: [{pid, name, lossy}], exited: [pid], still_running: [pid], failed: [{pid, error}], cancelled}` |
| `system_status` | `mounts` (absolute paths) | `{load, uptime_s, mem: {total, available}, swap, disks: [{mount, size, used, available}]}` |
| `disk_usage` | `path` (a directory, or a file for its size; a symlink is refused, since the walk never follows one), `depth` (capped) | `[{path, bytes, lossy}]` sorted descending |

- **A name is the executable's basename, matched exactly** (the resolved `/proc/<pid>/exe`, falling back
  to `argv[0]`'s basename where the link is unreadable), never `comm`, which the kernel truncates at 15
  bytes (the `pkill -x` bite), and never a substring or pattern. "Exactly" is byte for byte on Linux and ASCII-case-insensitive on Windows, where image names are (`platform.processNameEql`). `argv_contains` exists on the list verb
  only, where a match cannot kill anything. **A WSL interop (Windows) process's `exe` resolves to `/init`**
  (the binfmt_misc interpreter registered for an `MZ` header), and its `argv` is `[/init,
  <full-path>.exe, <full-path>.exe, ...]`, so both `exe` and `argv[0]` read "init" -- corrected
  2026-09-15 (Opus review finding 6, measured live against a real interop process): when `exe` is exactly
  `/init` (or an `init` whose `argv[1]` ends in `.exe`, case-insensitively), the name is `argv[1]`'s basename
  instead -- a sysvinit `/sbin/init splash` is still "init", never "splash" -- with a trailing `" (deleted)"` (an
  ordinary replaced-binary marker, unrelated to interop) stripped from whichever path wins either way.
- **`count` is an assertion**, as in `edt`: a `name` kill that matches a different number of processes
  signals none of them and returns the matches. A `count` above `matches` (Per-tool facts), the most exits one call can wait on, is
  refused whole -- before any process is opened or signalled -- rather than signalling them all and then reporting
  a failure for kills that happened. Killing a sibling lane's build by a name that also matches
  your own is expressible only by asserting the larger count on purpose.
- **Refused for every caller:** pid <= 1 (pid 1 itself, but also `-1`, which signals every process the
  caller owns, and `0`, which signals the caller's own process group -- corrected 2026-09-15, Opus review
  finding 3); the server's own pid and every ancestor of it (the session's Claude Code process among them,
  which relocates the old shell self-kill to the session itself); a process of another uid; a `start_time`
  that does not match the pid's. These are applied by the primitive itself (`proc.openCheckedPidfd`),
  not left to each consuming server, so a bare pid cannot be signalled without re-verifying identity
  through the same pidfd the signal is delivered on (Opus review findings 11/12). The order is what
  makes that true: the pidfd is opened first, `/proc/<pid>` is read after, and the pidfd must still be
  unreadable -- the process never exited, so its pid could not have been reused during the reads. A
  process that has already exited is refused as gone.
- **Delivery is reported, never assumed.** A `pidfd_send_signal` that fails lists the pid under
  `failed` with why, one word on both platforms (`gone`, `access_denied`, `invalid`, `other`; a `pid`
  kill refuses instead), never under `signalled`. The `grace_s` wait
  ends early on cancellation, reporting `cancelled` with what it had observed; the signal itself stands.
- **`argv_truncated`** marks a command line longer than the `argv_bytes` bound (Per-tool facts) `process_list` reads; `argv` is then
  the prefix that fit. A process whose `/proc/<pid>/status` does not parse is left out, never listed with
  an invented uid or ppid.
- **`process_list` is a snapshot racing the kernel, and a pid that vanishes mid-walk is SKIPPED** -- not
  an error, not a list that stops there, and not a nameless placeholder row. `/proc` is enumerated
  first and each pid's files are read after, so a process can exit before any one of those reads,
  including after the file was already open (Linux fails the *read* with `ESRCH` then). Every one of
  them treats that as "this pid is gone or not ours" and moves on, so the result holds every other
  process and simply omits this one; two consecutive calls legitimately differ. A pid still present but
  missing an optional field -- `exe`/`cwd` for a kernel thread or another uid's process, `stat`, an
  empty `cmdline` -- is listed with that field null or empty instead. Stated because it is a contract
  and not an implementation detail: `process_kill`'s `count` assertion means what it says only if the
  list omits the departed rather than inventing them. The corresponding case in `process_kill` is the
  opposite by design -- a pid that vanishes between the pidfd open and the identity read is REFUSED as
  gone, never silently accepted, because there the read *is* the identity check.
- **A vanished pid and a failed allocation are different classes, on purpose.** The skip above is a
  claim about the *kernel* racing the walk; it is not a licence to under-report because the process
  running the server ran out of memory. An allocation failure inside a per-pid read therefore
  PROPAGATES -- `process_list` and `process_kill` fail, with no table and no signal -- where a
  vanished pid is skipped and an I/O error on one entry is skipped. Conflated, they were
  indistinguishable in the only place it matters: a table shortened by memory pressure is exactly
  what a quieter machine looks like, and `count` (an assertion, above) would then have been checked
  against that under-count, refusing -- or, with the smaller count asserted, aiming -- a kill on the
  strength of processes that were never absent. The same split holds for the single-pid reads a kill
  goes through: an allocation failure is an error, never the `no such process` refusal, which must
  keep meaning that the process is not there.
- **`disk_usage` refuses rather than reporting a partial total** when it is cancelled, meets a tree
  deeper than its walk bound, or reaches its `walk_s` bound (Per-tool facts). An entry whose kind the filesystem does not report
  (`d_type` unknown) is resolved by statting it, never skipped. An entry that exists but cannot be statted
  or opened (permission, I/O) refuses the call naming it, since the total would leave it out; only an
  entry that vanished mid-walk is skipped.
- **The system reads** cover the audit's `du`/`df`/`free`/`uptime` rows as typed values, so the harmless
  reads that would otherwise argue for a generic command tool have a home.

#### wait

`wait(condition, timeout_s)` blocks until a typed condition holds or the bound passes. A condition is a
tagged union ("The tool table is the schema"): `{"file_line": {"path": ..., "contains": ..., "from": "end"}}`, `from` an
`{"offset": N}` when not `"start"` or `"end"`, and `{"any_of": [condition, ...]}`.

| Condition | Fields | Satisfied when |
|---|---|---|
| `process_exits` | `pid`, optional `start_time` | the process exits (observed through a pidfd, so pid reuse cannot fake it) |
| `file_exists` | `path` | the path exists |
| `file_line` | `path`; `contains` or `regex` (`edt`'s regex subset); `from: start \| end \| {offset}` (required) | a complete line matching appears at or after `from` |
| `http_ok` | `url` (`http://`, host a literal IPv4 address); optional `expect_status` | an HTTP response arrives (`expect_status` given: with exactly that status code) |
| `any_of` | a list of the above | any member is satisfied |

Result: `{satisfied, which, mode, timed_out, elapsed_s, observed}`, where `mode` is how the satisfying
observation was made (`immediate`, `pidfd`, `inotify` or `poll`) and null when nothing was satisfied (a
timeout or a cancel), and `observed` carries each condition's last
state: for `file_line` `{line, offset, lossy}`, the matched line and the byte `offset` after it, so a
following wait passes that offset and never re-reads what it has seen; for `http_ok`, `{http_status}`.

- **A condition that can never become false, or that is false-but-satisfied at call time, cannot be
  expressed.** `process_exits` on a pid that does not exist when the call starts is a refusal ("no such
  process; it may already have exited"), not an instant success, which is the 2026-09-14 failure where a
  predicate naming a non-process returned at once. `from` is required, so whether a stale `PASS` line
  from a previous run counts is the caller's explicit choice.
- **A wait on a log line whose writer died is expressible correctly** as `any_of: [file_line,
  process_exits]`, which is the never-fires case the 2026-08-05 card describes.
- **A timeout is data, not an error**: `timed_out: true` with `observed`, returned at the bound. The bound
  is required and capped, and one agent's calls are serialized (01M2HJC49), so a caller chooses how much
  of its own turn a wait may hold; siblings are unaffected by the concurrent loop.
- Files are watched with inotify where the filesystem delivers events, and polled at a fixed short
  interval where it does not (DrvFs under `/mnt`). A wait holds ONE inotify instance for all of its
  file conditions, since instances are a per-uid limit (default 128) that a wide `any_of` or many
  concurrent waits would otherwise exhaust for every program on the host; `any_of` takes at most `any_of_members`
  members (Per-tool facts). An allocation failure while recording a watch event fails the call with
  `OutOfMemory`; an event is never dropped, which would leave the wait asleep past a change.
- **Only a path that names nothing is "nothing yet".** A missing file (or a parent that is not a directory) keeps `file_exists` and
  `file_line` waiting; a path that cannot be examined or opened (a permission refusal, an I/O error) fails the
  call with that error rather than waiting out the bound.
- **A `file_line` regex that exhausts the matcher's step budget on a line refuses the wait** (`file_line: pattern too complex`); it is never read as "no match".
- **`file_line` reads only what it has not seen**, from its own offset onward, carrying an unterminated
  line forward until its newline arrives; there is no file-size cap. A file that shrank below that
  offset, or whose inode changed (truncated and rewritten, or replaced by rename), is rescanned from
  byte 0, so a `from: end` wait on the previous run's log still sees the new run's line. A line is
  matched against at most its first `line_bytes` bytes (Per-tool facts).
- **`http_ok` retires the DELEGATE curl-poll-loop row** (`01M31E28Y`; every sampled call was
  `curl -s --max-time 2 <local url> >/dev/null && break` on a 1 s retry). It is one more union member,
  not a second wait mechanism: it shares `Cond`/`evalOnce`, composes into `any_of` like the other
  three, and returns through the same result envelope. Deliberately narrow: `host` must be a literal
  IPv4 address (no DNS -- every measured call targeted `127.0.0.1`, and resolution has its own
  unbounded-time failure mode this condition's tight poll cadence must not inherit) and the scheme
  must be `http` (no TLS -- zero measured need). Each attempt is a raw HTTP/1.0 GET; a refused or
  unreachable connection is "not yet satisfied" and keeps polling, matching the sampled curl calls
  (none passed `-f`/`--fail`): `expect_status` omitted means any completed response satisfies it, and
  given, the status must match exactly. The read side (the phase that matters for a health check: a
  listener that accepted but never answers) is bounded per attempt; the connect itself is not given a
  deadline, because this Zig version's `Io` backend panics on one -- a real, disclosed gap for an
  address that is reachable but silently drops the connection, not reopened for the shape this
  condition targets, since a literal-IPv4 local connect either refuses immediately or succeeds in
  microseconds.

#### exe_run

`exe_run(exe, args, cwd, env, timeout_s, stdout_max_bytes)` runs a Windows PE and returns
`{exit_code, stdout, stderr, truncated, timed_out, cancelled, duration_ms, env_passed: [key],
still_running_windows_pids: [pid], lossy}`; `lossy` covers `stdout` and `stderr`, which a Windows
console program writes in its OEM or ANSI code page, not UTF-8. `env` is a list of `{key, value}`. An
argument or `env` entry key outside the schema is refused, never ignored.

- **The environment is the user's default Windows environment, with exactly `env` layered on top.**
  Nothing of the server's own environment crosses (it can carry a parent's tokens, and would be the hidden
  preset "No environment presets" refuses). The base is what a freshly logged-on user's program starts
  with (`SystemRoot`, `windir`, `Path`, `TEMP`, `USERPROFILE`, `ComSpec`, ...): on a WSL host interop
  supplies it, natively `platform.seedUserEnvironment` reads it with `CreateEnvironmentBlock` for the
  process token. A program with no `SystemRoot` is not a clean slate but a broken one (`ping` loses its host
  name: Winsock needs it), so an empty block is never passed. Two `env` entries whose keys differ only in ASCII case are refused as duplicates on both hosts. `env` wins over a base variable of the same
  name: natively case-insensitively, as Windows does; on a WSL host by interop's own rule, which merges a
  `WSLENV` variable under the spelling given. The server composes `WSLENV` itself from `env`'s keys with the
  `/w` flag (the Linux-to-Windows direction; `/u` is the other way, the flag that silently dropped
  `ENIXNET_TFTP_NOOACK` in finding-20260726233657), and a caller-supplied `WSLENV` key is refused.
  `env_passed` echoes what the caller crossed, never the base. If the default block cannot be read, the call
  is refused rather than started without it.
- **Path translation is explicit, never inferred.** An `args` element or `env` value is either a string,
  passed verbatim, or `{path: "<absolute Linux path>"}`, translated to its Windows form by `wslpath -w` run
  by argv; `wslpath` is the authority because the automount root is host configuration. A string that
  happens to look like a path is never rewritten. One union serves both places, so an `env` path is
  `{key, value: {path: ...}}`, and a `{key, path}` entry is refused as an unknown field. `cwd` is not
  translated: interop carries the Linux working directory the child is started in over to the Windows
  process.
- **Refused:** `exe` that is not a PE (no `MZ` header), since a Linux binary through this tool is a generic
  command runner; a host without WSL interop; and (RULED 01M2VMXA1N, 2026-09-20, inverting the deny-list
  ruled at 01M2HQBJW question 3) an `exe` whose REAL resolved path is not on the configured allowlist
  (`exe`/`config.exeAllowlistFor`, above). The deny-list this replaced named five shell-interpreter
  basenames (`powershell.exe`, `pwsh.exe`, `cmd.exe`, `wsl.exe`, `bash.exe`) plus their embedded PE
  `OriginalFilename`, and was retired as unrepairable: `forfiles.exe`, `mshta.exe` and Git-for-Windows
  `sh.exe` each reach a shell with a command argument without ever naming one, and a byte-patched copy
  of a real interpreter defeats identity-by-metadata itself, so no length of deny-list closes either
  hole. The allowlist launches only a program the config explicitly names, checked against its real
  path (a rename, a symlink, or patched metadata cannot launder an unlisted program past it), which
  makes "no shell interpreter is expressible" true by construction rather than by keeping pace with
  new bypasses.
- **Bounded like every other verb.** At `timeout_s` the server terminates the interop child and reports
  `timed_out`; the bound covers the wait for the child's exit after its output closes too, since a PE
  can close its stdio and keep running. Terminating the WSL-side interop process ends the Windows
  process (measured 2026-09-15 against a long-lived `PING.EXE`). For the residue that measurement does
  not cover -- a Windows child of the PE's own -- a timed-out or cancelled call fills
  `still_running_windows_pids`, within the `settle_s` window (Per-tool facts). **Native Windows lists the run's own job**:
  the child leads a Job Object, so `platform.groupMembers` (`JobObjectBasicProcessIdList`) returns exactly the
  processes still in it, and an unrelated process of the same image (a cmd.exe that was already running) is never
  listed and never delays the call. `groupMembers` answers an empty list only for a job it saw empty; if the query fails or the child led no job (none could be formed, or a later group's formation dropped the emptied job after its leader was reaped), it answers null and the call falls back to the image-name list below, never to a confident `[]`. **A WSL host cannot see a Windows job**, so the list there is `tasklist.exe`
  by argv, **matched by image name**: interop exposes no Windows pid for the process it launched, so it is every
  same-named process still running, which can include an unrelated one (a sibling lane's `enixnet.exe`); it is
  never presented as this call's own pid.

#### bin_inspect

`bin_inspect(tool, timeout_s, max_bytes)` inspects an ELF through one of four fixed, typed system
tools (`01M31E24F`, the DELEGATE re-walk's `:49` row): `objdump`, `nm`, `readelf`, `addr2line`. `tool`
is a tagged union, so the caller selects WHICH binary runs by picking a tag, never by naming a
program string -- there is no field anywhere that is "the rest of the command line".

| Variant | Fields | Runs |
|---|---|---|
| `objdump` | `path`; optional `section` (`-j`), `symbol` (`--disassemble=`); `demangle` (default true, `-C`) | disassembly (`-d`), optionally scoped to one section and/or symbol |
| `nm` | `path`; `print_size` (default true, `-S`); `dynamic` (`-D`); `demangle` (default true, `-C`) | the symbol table |
| `readelf` | `path`; `view: header \| sections \| symbols \| program_headers` (`-h`/`-S`/`-s`/`-l`, always `-W`); `demangle` | one fixed view -- never a free-form flag |
| `addr2line` | `path`; `addresses` (at least one, at most the Per-tool facts cap); `functions` (default true, `-f`); `inlines` (`-i`); `demangle` | resolves each address to function/file:line |

Result: `{exit_code, stdout, stderr, truncated, timed_out, cancelled, lossy}`. `path` is absolute per variant, per
the Paths table above. `timeout_s` is required and capped; `max_bytes` (default `max_bytes_default`, capped at
`max_bytes`, Per-tool facts) bounds `stdout` and `stderr` independently and truncates rather than failing -- the default is
larger than `exe_run`'s `stdout_max_bytes_default` because the audited use (a whole-ELF `objdump -d` scan for a stack-frame
sweep, `01M2F8E60`/`01M2MBGSZ`) runs naturally bigger than a captured process stream. A timeout is
data (`timed_out: true`), never an error, matching `wait`/`exe_run`, and a timed-out run keeps the
output read so far, as `git_*` and `exe_run` do. A cancelled call ends the tool the same way
(`cancelled: true`); either way the tool's whole process group is ended, so neither outlives the call.

- **Not `exe_run` for Linux.** Workbench's own self-red-team killed "`exe_run` of any executable" by
  name ("`exe_run` on an ELF is a generic command runner"), and Scott separately ruled (01M2HQBJW
  fork 3) that a shell with a command argument is the generic `run_command` the arc rejected.
  `bin_inspect` avoids both shapes structurally: the closed four-member union picks the program, and
  every field becomes its own argv element, never text handed to a shell.
- **No argument injection.** binutils expands `@file` and reads a leading `-` as an option, so
  `addr2line` `addresses` are parsed to a `u64` (hex, optional `0x`) and passed back as `0x<hex>`
  (anything else is refused), and an `objdump` `section` or `symbol` starting with `-` or `@` is refused.
- **`nm` is not a presence proof.** Inlining hides symbols from `nm`'s table entirely, so a missing
  symbol does not prove code was eliminated or never existed (`docs/debugging.md` rule 5 in the Enix
  corpus this row's evidence comes from) -- the tool's own description carries that caveat.
- **The four binaries are looked up by bare name** (`"objdump"`, `"nm"`, `"readelf"`, `"addr2line"`),
  the same PATH-resolution convention `git_tools.zig` already uses for `"git"`.

#### zig_build

`zig_build(root, steps, options, timeout_s)` runs `zig build <steps...> -D<name>=<value>...` with `root` as the
working directory (`01M9BAFFT`, ruled by `01M9BAEHG`): a build without Bash, with "one build at a time, never
`/tmp`" enforced by the tool instead of by a prompt. `steps` is non-empty; `options` is a list of `{name, value}`.
There is no other flag and no argv field.

- **Refused before anything runs.** A step that is empty or starts with `-` (a step token that reached zig as a
  flag could override the cache directory, Enix `01M33S7R5`); an option `name` that is empty, starts with `-` or holds
  `=` (the value is its own field; an empty value is allowed); a NUL byte in either; a relative `root`; a `timeout_s`
  not above the cap and not positive (zero is refused).
- **The program** is `zig` from PATH (a wrapper such as `~/.local/bin/zig` resolving `minimum_zig_version` works), or
  `.workbench.json` `zig.exe`. The result's `zig` records which: `{exe, source: path | config}`.
- **The lock.** With `zig.lock` set the call takes an exclusive `Io.File` lock on that file (created, with its
  directory, if absent) before starting zig and holds it until zig's whole process group has ended. Waiting for it is a
  `tryLock` poll (50 ms), so it counts against `timeout_s` and a cancel ends it: a call that never got the lock reports
  `started: false` with `timed_out` or `cancelled`. The lock is `flock(2)` on Linux and `LockFileEx` on Windows inside
  `std`, the same primitive `flock(1)` takes, so a Bash `flock <lock> zig build ...` and a `zig_build` call exclude each
  other in both directions (tested, Linux). It is per open file description, so two calls in one server exclude each
  other too. The loop-level lock annotation is `none`: this file lock is the serializer, and it spans every server and
  shell, which the per-root loop lock cannot.
- **The cache.** `zig.global_cache_dir` is exported as `ZIG_GLOBAL_CACHE_DIR`; a path under `/tmp`, `/var/tmp` or one of
  the host's temp directories (`TMPDIR`, `TEMP`, `TMP`) is refused, naming the key, and so is a symlink that leads
  there. With no `zig.global_cache_dir`, an inherited `ZIG_GLOBAL_CACHE_DIR` under a temp directory is refused the same way. No `zig` key: no lock and no cache override, and
  the result says so (`lock: null`, `cache.global_source` `environment` or `default`).
- **Result:** `{ok, exit_code, timed_out, cancelled, started, duration_ms, lock_wait_ms, lock, zig, cache: {global, local,
  global_source}, errors: [{file, line, col, message}], log_tail, truncated, lossy}`. `ok` is exit 0 with no timeout or
  cancel. `lock_wait_ms` is 0 with no lock. `cache.local` is an inherited `ZIG_LOCAL_CACHE_DIR`, else zig's default
  `<root>/.zig-cache`. `log_tail` is the last `log_tail` bytes of stdout then stderr (separate pipes, interleaving not
  kept), cut on a whole character. `errors` is best effort, parsed from `<file>:<line>:<col>: error: <message>` lines
  (at most `errors`): `ok` and `exit_code` decide, and an error with no location is only in `log_tail`. `truncated` is
  true when the tail, the error list or the capture cut something.
- **Timeout and cancel** end the whole process group (`proc.runCaptured`) and are results, never errors.
- **Scope:** subagent-callable. It writes only zig's own outputs, `zig-out` and the local cache under `root` and the
  configured global cache; it publishes nothing and touches no ref. Under `scope.subagent_main_checkout_writes: deny` a subagent's `zig_build` is argument-aware like `git_add`: a `root` in a main checkout (or a subdirectory of one) is denied, since the build writes that tree's `zig-out` and `.zig-cache` and would report a green build of main's sources; a subagent builds in its own worktree.
- **Not `run_command`.** See "Rejected alternatives": steps and `-D` options only, the program fixed, the cache and lock
  taken from the project's file and not from the call.

#### Scratch fs

| Tool | Inputs | Refuses |
|---|---|---|
| `fs_mkdir` | `path`, `parents` | a path outside every scratch root; a missing intermediate directory without `parents` (`missing_parent_without_parents`) |
| `fs_rm` | `path`, `recursive` | outside every scratch root; a scratch root itself; a missing path; a non-empty directory without `recursive` |
| `fs_cp` | `from` (any absolute path: it is a read), `to`, `recursive`, `overwrite` | a `to` outside every scratch root; a `to` that is a scratch root itself; a `from` and `to` that are the same path or one inside the other, a `from` symlink judged by where it points (`source_dest_overlap`); an existing `to` without `overwrite`; a missing `from`; a directory `from` without `recursive` (`recursive_required`); a `from` that is, or contains, a FIFO, device node or socket (`special_file_not_copyable`); a recursive overwrite that committed but could not delete the old `to`, with `detail` naming the destination and the leftover tombstone (`copied_with_residue`); a recursive overwrite that did not happen because another writer recreated `to` mid-copy and the old `to` could not be put back, with `detail` naming the tombstone that preserves it (`raced_with_residue`); a recursive overwrite that did not happen and whose put-back of the old `to` failed for any other reason, with `detail` naming that error and the tombstone that preserves it (`rollback_failed_with_residue`) |
| `fs_mv` | `from`, `to`, `overwrite` | a `from` or `to` outside every scratch root (a move removes its source); a `from` or `to` that is a scratch root itself; a `from` and `to` that are the same path or one inside the other (`source_dest_overlap`); an existing `to` without `overwrite`; a missing `from`; a cross-filesystem move of a tree containing a FIFO, device node or socket (`special_file_not_copyable`); a move that committed but whose cleanup failed, with `detail` naming the destination and each leftover path (`moved_with_residue`); an overwrite that did not happen because another writer recreated `to` mid-move and the old `to` could not be put back, with `detail` naming the tombstone that preserves it (`raced_with_residue`); an overwrite that did not happen and whose put-back of the old `to` failed for any other reason, with `detail` naming that error and the tombstone that preserves it (`rollback_failed_with_residue`) |

Every path must be absolute, and a `..` segment is refused as outside every scratch root, never resolved.
A refusal is `isError` with `{reason, field, path, detail, lossy}`: the reason's name, the argument it is
about, the path as given, and a readable explanation (`lossy` when a residue `detail` names a real path
that is not UTF-8). A failure that is no refusal (a permission error, a full disk) is `isError` text
`<tool>: <error name>`, e.g. `fs_rm: AccessDenied`. Results name only paths derived from the call's own arguments, always UTF-8.

A scratch root is an absolute entry from the user config or a `scratch` entry of the enclosing work tree's
`.workbench.json`; the allowlist is config and never a parameter (01M2GTVYS). `fs_rm` on a symlink removes
the link (a directory symlink or junction included, on Windows too) and never follows it; a recursive
`fs_cp` and the cross-device `fs_mv` copy a directory symlink as a directory symlink. An overwrite never deletes the old `to` before its replacement is in place:
the new content is built beside it (a cross-filesystem move copies to a staged sibling), the old `to` is
renamed aside, the new one renamed in, and only then is the old one deleted; a failure before the new one
is in puts the old `to` back. If that put-back fails, the old `to` cannot go back: its tombstone is kept,
never deleted, since the move or copy did not happen and that tombstone holds the only copy of the old
`to`. The refusal, shared by both verbs, is `raced_with_residue` when another writer has recreated `to`
by then, and `rollback_failed_with_residue` for any other put-back error (a permission or read-only
filesystem refusal, an I/O error), whose `detail` also names that error; either `detail` names the
tombstone's exact path. When the put-back succeeds nothing is left behind, and a `to`
recreated mid-install is refused as `exists_without_overwrite`. A cross-filesystem move likewise renames
its source aside before deleting it, so an interrupted move never leaves a partial tree under the
source's name. A move or copy commits
once the complete entry is at `to`, and nothing after that point is a failed move or copy: an overwrite's
set-aside old `to` is deleted, never restored; a move's source that vanished before it could be renamed
aside leaves nothing to clean, so the move is ok; and any other cleanup failure is `moved_with_residue`
or `copied_with_residue`, whose `detail` names the committed `to` and the leftover path to remove with
`fs_rm`. For a move that path is the source's tombstone, the source itself, or the old `to`'s tombstone;
for a copy, which only reads its source, it is always the old `to`'s tombstone. Results list what was
created, removed, copied or moved. This family is the scratch residue of the audit's fs row after its
other uses route to Enix's build, lane and gate verbs:
a backup copied aside before a sabotage test, a cold-cache directory deleted after its proof, scratchpad
hygiene.

#### Server

`server_info` returns the running binary's path and build id, the commit it was compiled from, the
installed and previous binaries (each present or not, its build id, and its source when the sidecar names
that binary, else `sidecar_mismatch`), whether the running binary is either, and the config files the
last call on a given root read (a project file that exists but cannot be examined is listed, since the read
attempted it and failed), with `lossy` covering every path. `installed` and `prev` are null, and
`install_unavailable` (null on every reply otherwise, on Linux too) names the cause, when no absolute home directory
lets the install prefix be located ("Platforms"); `running` and `source_commit` are answered regardless. `server_install(source)` is above; its
result is the install's outcome, `installed`/`swapped` or the refusal that left the installed binaries
untouched; `installed`, `swapped` and `build_failed` carry `lossy`, and `stage_failed` and
`selftest_failed` (which can quote the candidate binary's own output) are `{detail, lossy}`.

### Long runs: workbench hosts no supervisor; the run substrate lives in its package

**Every workbench verb is bounded, so workbench needs no supervisor.** `edt`, git reads, process and host
reads, fs verbs and `server_info` finish in milliseconds to seconds. `git_push` is bounded by its capped
attempts and per-attempt timeout, `git_commit` by its own `bound_s`. `wait` and `exe_run` take a required, capped `timeout_s` and return at the bound
with what they observed. Nothing a workbench call starts outlives the call: `exe_run` terminates its child
at the bound, and a supervisor's whole reason to exist (`enixdev.md`, "Runs") is a process that must
outlive the server instance that started it. The Windows executables that are long-lived by nature (the
enixnet serve) are a project's runs, started by that project's server.

**The run substrate is generic, and generic code belongs here. Built** (Enix tracker `01M2J0F25`,
branch `runs-module`): `src/runs.zig` and its five files, exported as the `runs` module beside `edt` in
`build.zig`, built on `proc`, with no Enix path or assumption anywhere -- the record root and the
repository key are parameters on every call.

- **`runs_record.zig`** -- the on-disk run record's shape and `start`. A run lives at
  `<root>/<repo_key>/<run_id>/run.json` (immutable: argv, cwd, an env-name *summary* -- the NAMES of a
  caller's `env` entries (`[]const struct{ name, value }`; a name that is empty or holds `=` or NUL is refused
  with `InvalidEnvName` before anything is created), never values, since a run record is read back with no particular trust
  relationship to whatever secrets might be in an environment -- `created_ms`, `repo_key`,
  `format_version`), `events.jsonl`, `exit.json`, a reserved `result.json` slot for a consumer's own
  structured result, `lock`, `logs/{stdout,stderr}.log`, `spawned.json` (below), and the cancel pair
  `process.json` / `cancel.json` (`runs_cancel.zig`, below). A run id is one path segment: every entry
  point that joins one into a path (`status`, `log`, `wait`, `cancel`, the feed's URL) refuses an empty
  id, one holding `/`, `\` or NUL, `.`, and any holding `..` (`InvalidRunId`; the feed serves nothing
  for it). `start(allocator, io, .{root, repo_key,
  argv, cwd, env, shim_exe, shim_prefix_args})` creates that directory, writes `run.json`, and spawns
  `shim_exe shim_prefix_args... <dir>` DETACHED in its own process group (`.pgid = platform.own_group`), returning
  `{run_id, dir, pid, shim_start_time}` as soon as the shim process exists -- it does not wait for the
  shim to acquire its lock or for the run to finish. A failure before the spawn removes the run
  directory it created, so no run is left for `list` to show as crashed; the start time is best
  effort, but a `spawned.json` that cannot be written kills the shim and fails the start with that error
  and the run directory removed, because a run nothing names would read as crashed while it ran. That kill
  orphans nothing: `start` spawns the shim with its stdin a pipe, writes `spawned.json`, then writes one
  go-byte and closes its end; the shim writes `started`, then blocks reading that pipe and launches the
  command only on the byte (the command itself gets no stdin). End of input without the byte (`start`
  failed, gave up or died; the kernel closes the pipe with its holder, on both OSes) ends the run at once
  with the terminal kind `not_announced`, launching nothing. There is no deadline: the pipe's lifetime is
  the bound. A host binary's `run` mode must therefore leave its stdin to `runMain`. Right after the spawn `start` writes `spawned.json` (the
  shim's pid and start time), which is what lets a reader tell a shim that has not taken its lock yet
  from one that died first (`runs_read.zig`). `shim_start_time` is the shim's own `/proc` start
  time, read right after `spawn` returns, so a caller that watches the shim before its lock exists
  anchors identity at spawn rather than at its own first poll, and a pid reused in between cannot pass
  as the shim (`null` when `/proc/<pid>/stat` could not be read at that instant -- either the shim had
  already exited, or the read simply failed for some other reason with the shim still very much
  alive; NIT-4, Enix Opus review 12B -- not "the shim is already gone", which a genuinely unreaped
  zombie shim, still present with a perfectly readable stat, would contradict). A raw, detached
  `std.Thread` reaps the shim process so it can
  never zombie; the run's true outcome is `exit.json` and the lock, written and released by the shim
  itself, never this reaper's wait.

  **An on-disk record carries its EXACT BYTES, never U+FFFD** -- the deliberate opposite of the
  results contract above, and the same rule Enix's `enixdev` applies to its own run sidecar (Enix
  tracker 01M2KK69F, this record 01M2KN4JZ). `run.json`'s argv, cwd, repo key and env names are what
  the OS and the caller handed us, which UTF-8 need not be able to spell. A result is *read* by a
  person or a model, so a byte it cannot show is replaced and `lossy` says so; a record is *parsed
  back* by this module and by another program, and drives what they do -- a run's `cwd` is the tree a
  consumer attributes that run's verdicts to -- so the same replacement would silently change what
  the record says, with no reader able to tell. Refusing is not the alternative: a path the OS gave
  us is not an error. So each string field stays a JSON string -- itself when it is valid UTF-8,
  standard RFC 4648 s4 base64 otherwise, with `"<field>_encoding": "base64"` beside it (one
  discriminator for a whole list, so its elements cannot read back under two rules). A missing or
  unknown discriminator reads as `utf8`, so records written before it existed still parse, and an
  all-UTF-8 record is byte-for-byte what the plain `std.json.Stringify` wrote -- nothing on disk
  changed shape. `encodeRunRecord`/`decodeRunRecord` walk `RunRecord`'s fields at comptime and
  `@compileError` on a type with no rule, so a field added later must state how its bytes travel;
  every other record here (`ExitInfo`, `ProcessIdentity`, `CancelRequest`) is text-free, which
  `writeJsonFileAtomic` asserts at comptime rather than leaving to a reader's care.
- **`runs_shim.zig`** -- `runMain(allocator, io, run_dir)`, what a host binary's `run` mode calls (Enix:
  `enixdev run <dir>`). This process IS the run's own parent for its whole life: it takes an exclusive
  `flock` on `<run-dir>/lock` before anything else and holds it until the run's command exits and
  `exit.json` is written atomically (`writeJsonFileAtomic`: a temp file in the run directory, then a
  no-replace rename; not `std.Io.Dir.createFileAtomic`, whose temp-name loop retries `FileBusy` for ever, so on Windows a
  shim whose run directory was deleted under it never exited and held the inherited stdio of the process that started
  it: the shim now fails with the error and exits).
  **Liveness is the held lock, never a pid** -- a lock is released by the kernel the instant its
  holding process dies for any reason, so "is this run alive" is "can another process take this lock
  right now", with no `/proc` start-time comparison and no pid-reuse hazard. The run's command is
  spawned with stdout/stderr redirected straight to the log files by the OS at spawn time
  (`SpawnOptions.StdIo.file`), not a manual pipe-and-pump loop. The command leads its own process
  group (`.pgid = platform.own_group`); right after spawning it the shim writes `process.json` (its own pid and the
  command's, which is the group id, each with its `/proc` start time from `proc.startTime`), then
  waits on a pidfd (`proc.waitDeadlineCancelable`) rather than a blocking `wait`, so it notices a
  `cancel.json` request on `proc`'s cancel tick. **A cancel drains the whole group, whichever way the
  leader ends**: a leader that dies of the canceller's SIGTERM before the shim has seen the request is
  followed by the same grace, a wait for the rest of the group and a SIGKILL of whatever ignored the
  TERM (a QEMU under a make) as a leader still running when the shim sees the request. Between
  `start` returning and the shim's lock there is a window of an exec plus runtime start-up
  (milliseconds, longer on Windows), which `spawned.json` makes visible as `starting`. Two events are appended to
  `events.jsonl` per run: `started`, then exactly one terminal event (`exited` / `signalled` /
  `unknown` / `spawn_failed` / `not_announced` / `cancelled`) carrying `exit_code`/`signal` as JSON `{seq, ts_ms, kind, terminal,
  exit_code, signal}`, `kind` a Zig enum (`runs.Kind`) rather than a string, which sidesteps the
  string-lifetime hazard of the JSON parser's default `.alloc_if_needed` (a short-lived read buffer
  freed out from under an unparsed string reference) rather than requiring every caller to remember
  `.alloc_always`. The terminal event is appended BEFORE `exit.json` is written, so once `exit.json` exists
  nothing more will be written to the log: a feed that finds `exit.json` and still no terminal event
  (the terminal append failed, `exit.json`'s `events_incomplete`) closes with 1011 instead of polling.
  An append that fails part way (ENOSPC) is cut back to the offset it started at
  (`setLength`) and consumes no `seq`, so the next append overwrites the torn bytes and the file holds
  whole lines plus at most an unterminated tail; a cut-back that itself fails stops further appends and
  sets `exit.json`'s `events_incomplete`. A `cancel.json` that is seen but cannot be read or parsed
  makes the shim use the default grace instead of the caller's, and sets `exit.json`'s
  `cancel_request_unreadable`. A garbled line in the middle of the file is never skipped:
  readers still fail on it.
- **`runs_read.zig`** -- `list(allocator, io, root, repo_key)`, `status(...)`, `log(...,
  stream: .stdout|.stderr, from, max_bytes)`, `wait(..., after_seq, wait_s)`. State is derived, never
  stored: `exit.json` present -> `.cancelled` when its kind is `cancelled`, else `.exited`; absent
  and the lock is held -> `.running`; absent with the lock free or not yet created (a non-blocking
  `tryLock` probe, immediately released, with `exit.json` read again after it so a shim finishing in
  between is not called crashed) -> `.starting` when `spawned.json`'s pid is still a process with the
  recorded start time, else `.crashed`. `RunStatus.state` is a union over those tags whose `.exited`
  and `.cancelled` carry the run's `ExitInfo` (`readExitInfo` returns `?ExitInfo`; it holds no text).
  `events.jsonl` is read as its `\n`-terminated lines only: an unterminated last line (an append in
  flight, or one that died of ENOSPC) is not an event yet and no longer fails `status`, `wait`, the
  feed and `cancel` for that run. `status` also reports `cancel_requested` (`cancel.json`
  exists), which is how a run inside its cancel grace shows. `wait` polls
  `events.jsonl` on a short fixed interval (`poll_ms` in `runs_feed.zig`) up to `wait_s` and returns the events with
  `seq > after_seq`, or `timed_out: true` with none.
- **`runs_feed.zig`** -- `FeedServer.start(allocator, io, root, repo_key)` (which copies `root` and
  `repo_key`; one `deinit()` stops and frees) binds an ephemeral loopback
  port and serves `GET /runs/<run_id>/feed?after=<seq>` as a WebSocket
  (`std.http.Server.Request.upgradeRequested` / `respondWebSocket` / `WebSocket.writeMessage`, Zig's
  own `std/http/Server.zig`, the same API `zig build --webui`'s server uses -- `std.Build.WebServer` in
  0.16, `lib/compiler/Maker/WebServer.zig` in 0.17.1 --
  so nothing here hand-rolls WebSocket framing). On connect it replays every event with `seq > after`
  from `events.jsonl`, then polls for new ones the same way `wait` does. **Only a terminal frame means
  the run is finished**; the server then closes the socket with code 1000. A reconnect whose cursor is
  already at or past the terminal event gets no frames and an immediate close, rather than a poll that
  can never find anything new -- the one case a close needs no terminal frame of its own, because the
  cursor already covers one. A run whose shim died without recording an exit can never produce a
  terminal frame, so once a pass finds nothing new for a crashed run the socket closes with 1011 (not
  1000, which means finished); between passes the connection waits on the socket, so a client that
  disconnects ends it and the run's own end is not needed to free it (the wait is `platform.socketReadTimeout`, so this holds on Windows too; a client that sends anything ends the connection). `deinit` cancels the accept loop
  before the open connections, so a connection accepted in between cannot outlive the free. Any OTHER close carries no such meaning, and replay from any cursor is
  idempotent, so a re-arm after a lost socket (a `ws` watch's 30-minute lifetime, 01M2HJC49) loses
  nothing.
- **`runs_cancel.zig`** -- `cancel(allocator, io, root, repo_key, run_id, .{grace_ms, wait_ms})` stops
  a live run from any process, with no control channel to its shim. **A pid is used to signal, never
  to decide liveness, and is trusted only beside its start time.** An ended run returns
  `already_terminal` with its exit record and is not touched; a run whose shim died is `crashed`; a
  run whose shim has not yet taken its lock (`starting`) or recorded `process.json` is `not_started`. Otherwise both recorded identities are verified
  with `proc.openCheckedPidfd` (pidfd opened first, `/proc` read after, the pidfd confirmed still
  unreadable), so a pid that exited and was reused is `refused` (`start_time_mismatch`,
  `no_such_process`, `other_uid`, ...) with nothing written or signalled. Then `cancel.json` is
  written exclusively (a concurrent second cancel gets `already_requested`), and SIGTERM goes to the
  command's whole process group through the verified pidfd (`pidfd_send_signal` with
  `PIDFD_SIGNAL_PROCESS_GROUP`), so a make's QEMU goes with the make. The request follows the check,
  so the shim never records `cancelled` for a run nobody signalled, and precedes the signal, so it
  never records `signalled` for a cancelled one. **The shim owns everything after the SIGTERM**: from
  when it first sees the request it gives the group `grace_ms`, keeps waiting past the leader's exit
  for the rest of the group, sends SIGKILL to whatever remains when the grace ends, and records
  `cancelled`. The escalation is the shim's because the shim outlives every caller, so a canceller
  that dies mid-grace still leaves a cancel that completes. `process.json` is its own file, not fields
  of `run.json`, because `run.json` is written before either pid exists.

**Deliberately NOT built here, because it is Enix-specific or a future consumer's own concern**:
deriving gate frames from `gate-report.tsv`/`gate-check.sh` lines, admitting boot runs one per host,
the serve's stop sentinel, and the supervisor PROCESS itself (`enixdev supervise`) -- including its
own lock-guarded on-demand start and idle exit, which is that process's lifecycle policy, not a
primitive `runs` hands it. `runs` gives a supervisor the flock primitive and the record format it
needs to build that policy on top; it does not build the policy. The next project with a long-lived
process links the same module instead of re-deriving flock liveness and cursor replay. The Enix-side
consequences are 01M2HQBYF.

**Built on `proc`.** The shim's wait (`waitDeadlineCancelable`, `waitDeadline`), the recorded start
times (`startTime`) and the cancel's identity check (`openCheckedPidfd`) are `proc`'s, imported rather
than duplicated. The two spawns (`runs_record.start`'s detached shim, the shim's command) stay
`std.process.spawn`, because both need `.pgid = platform.own_group` and output to files, which `proc.SpawnOptions`
does not carry.

The measured push facts (Monitor accepts `ws://127.0.0.1`; a `ws` watch lives 30 minutes, 01M2GTT47 and
01M2HJC49) bind `runs`'s consumers, not workbench's own tools, which never hand back a feed.

### Scope and destructive refusals

Scope derives from what a verb does. **Orchestrator-only** is anything whose effect leaves the caller's own
tree or cannot be undone from it: publishing history to a remote, signalling a process the caller may not
own, replacing the server. **Subagent-callable** is every read, and every write confined to a root the call
names.

| Family | Subagent | Orchestrator-only |
|---|---|---|
| edt | every tool | |
| git | every read; `git_add`, `git_unstage`, `git_rm`, `git_mv`, `git_commit`, `git_fetch` (it moves only remote-tracking refs and `FETCH_HEAD`, nothing a lane owns, and publishes nothing), `git_merge`, `git_merge_abort` (a merge changes only the root's own tree and index, like `git_commit`, and is undone by the abort) | `git_push`, `git_worktree_add`, `git_worktree_remove`, `git_branch_create`, `git_branch_delete` (each creates or deletes state shared by every checkout of the repository, outside the caller's own tree: a worktree is a new tree at a path of its own, a branch a ref every lane sees, and a subagent could not undo a delete from its tree) |
| process and host | `process_list`, `system_status`, `disk_usage` | `process_kill` |
| wait | `wait` | |
| Windows | `exe_run` | |
| ELF inspection | `bin_inspect` | |
| build | `zig_build` | |
| fs | every tool | |
| server | `server_info` | `server_install` |

The subagent column is ruled as written (01M2HQBJW question 2).

- **Argument-aware, by project policy.** In a project whose `.workbench.json` sets
  `scope.subagent_main_checkout_writes: deny`, a subagent's `edt_*`, `git_add`, `git_unstage`, `git_rm`, `git_mv`, `git_merge`,
  `git_merge_abort`, `git_commit` or `zig_build` that can write a main checkout (its `.git` a directory, or a symlink to one) is denied: in a fan-out project a
  lane writing main is the false-green `enixdev.md`'s own argument-aware rule exists for. The default is
  `allow`, because a server registered for every project cannot assume worktree fan-out, and in a project
  without it a subagent editing the only checkout is the normal case. "Can write" is decided on where a
  write lands, never on the literal root: the check takes the work tree enclosing the root, so a
  subdirectory of main is main; and because an `edt` root may be any directory, it also takes the tree
  enclosing each `file`, and walks each `glob`'s wildcard part for a main checkout the pattern could
  reach, so a root above a repository does not step around the rule. A `glob` is split by `edt`'s own
  segment splitter (`/` and `\`), so a `\`-separated glob is checked exactly as its `/` spelling. The
  policy read is the one in the main checkout found. A glob too broad to walk within the hook's bound is denied with the reason to
  narrow it.
- **Enforcement is `enixdev.md`'s** ("Verb scope"): a PreToolUse hook keyed on `agent_id`, asking the
  installed binary rather than restating the table, failing closed. workbench ships the decision as its
  own mode, so the hook is one line with no script to drift: matcher `mcp__workbench__.*`, command
  `"$HOME/.local/share/workbench/bin/workbench" scope-check || exit 2`. `scope-check` passes any call
  without `agent_id` untouched, reads the tool name and arguments (up to the server's own `request_bytes`
  cap (Server facts), so no call the server would accept is denied for its size), discovers config from the call's root
  for the argument-aware rule, and prints a deny with its reason. Every failure path it can see denies,
  a relative root included.
  The `|| exit 2` covers the paths it cannot: a crash, or a missing binary, in which case the server is
  missing too, since they are one file. Because the matcher names only this server's tools, a broken hook
  can lock out workbench but never Bash or any other tool, which is the lockout claude-harness's
  `install.sh` records for hooks that match `Bash`.
- **The hook's one trust assumption** is `enixdev.md`'s: a subagent kind the harness failed to label
  with `agent_id` would be over-permitted.
- **Destructive refusals are server-side and apply to every caller**, orchestrator included, because they
  are about the operation rather than the caller: no force push and no push to a remote the repository
  does not define; no commit whose staged set differs from its `paths`; no staging a directory or a
  pathspec; no kill of pid 1, the server's ancestors or another uid's process, and no name kill whose
  match count differs from `count`; no fs write, removal or move outside a scratch root, and no removal of
  a scratch root itself; no `exe_run` of a non-PE; no write outside a call's root. Verbs whose only
  purpose is destruction (`reset --hard`, `clean`, `stash`, `checkout -- .`) have no tool.

## Merge-time doc lint

`[built]` -- Enix decision `01M31EFPH` (ruled 2026-09-21) found that a `workbench/CLAUDE.md` line alone
("the commit that lands a mechanism updates its doc, in that same commit") cannot hold here: 36 merges (34
substantive) landed in this repository across one continuous session with one person before anyone
touched `docs/CHANGELOG.md` again, which refutes any mechanism depending on re-reading a norm between
commits. The ruling was a merge-time GATE, not a norm; this section is that gate's design (Enix tracker
task `01M31GS8R` built it). The norm still gets written -- for the escape-hatch semantics and for a human
reading the repo -- but it is not the enforcement.

**The rule, per commit, never per branch:** a commit whose changed paths include one under `src/` is a
violation unless the SAME commit also changes a path under `docs/` (this repository's whole `docs/` tree
is `CHANGELOG.md` plus the design docs `design.md`/`server.md`, so "any path under `docs/`" is the test
and needs no per-filename allowlist a future new design doc would otherwise have to join), or the commit
message carries a `Doc-Exempt: <reason>` line (a git-trailer shape, `Co-Authored-By:`'s own; a bare
`Doc-Exempt:` with nothing after the colon does not count, so the escape cannot be used as a rubber
stamp). Per-commit, not per-branch or per-merge, because CLAUDE.md's landing-time rule is about the
commit that lands the mechanism -- pairing at branch granularity would let doc and code drift apart
within a multi-commit lane and still pass.

**Where it runs, and why:** a `pre-merge-commit` git hook (`githooks/pre-merge-commit`), enabled once per
clone with `git config core.hooksPath githooks` (git never runs a hook from a tracked directory on its
own -- this is the one manual step, and it is local config, not code). The three candidates the task left
open:

- **A `zig build` step alone** answers "how is the check implemented," not "where does it fire" -- it
  still needs a caller, so it collapses into one of the other two.
- **A check `scripts/merge-lane.sh --repo` invokes** would need an edit to a shared, cross-lane,
  concurrently-used Enix script for a rule that is entirely this repository's own; every lane merging
  ANY repo through that script would carry the dependency, and forgetting to keep the two in sync (a
  workbench-side rename, a moved binary) fails silently for lanes.
- **The `pre-merge-commit` hook** fires for exactly the merge this repository has today:
  `scripts/merge-lane.sh --repo`'s own merge is a plain `git merge --no-ff <branch> -m "merge lane:
  <branch>"` with no `--no-verify`, so the hook covers it with NO Enix-side change and no dependency on a
  lane remembering to invoke anything. `pre-merge-commit` runs with `HEAD` still at the pre-merge tree, and
  a nonzero exit aborts the merge before any merge commit is created, which is what "refuse a merge" has
  to mean. Stated limitation: a merge that stops for manual conflict resolution does not run
  `pre-merge-commit` at all (git runs ordinary commit hooks instead, once someone finishes it by hand) --
  accepted because `merge-lane.sh --repo`'s normal path is conflict-free.
  **MEASURED, not assumed, live against git 2.47.3 (2026-09-22):** the obvious default range,
  `HEAD..MERGE_HEAD`, does NOT work from inside `pre-merge-commit` -- `.git/MERGE_HEAD` is not yet
  written to disk at the instant git invokes the hook (`.git/AUTO_MERGE` and the updated index already
  exist by then; `git rev-parse MERGE_HEAD` fails with "ambiguous argument" at exactly that moment, and
  `.git/MERGE_HEAD` only appears once the hook has already returned). What IS set by then is a
  `GITHEAD_<40-hex-sha>=<branch-name>` environment variable per merge parent -- git's own mechanism for
  telling a merge driver or hook which commit is the other side -- so `doclint check`'s head default
  reads that instead (`doclint.githeadSha`), falling back to the literal ref `MERGE_HEAD` only when no
  such variable is present (a manual `git merge --no-commit` followed by a direct `doclint check`, where
  `.git/MERGE_HEAD` genuinely is on disk). A rule 5 case in miniature: the design assumption was checked
  against a real hook invocation before being trusted, not left as "should work per the docs."

**Built as** `src/doclint.zig` (pure logic: `evaluate(paths, message) Verdict`, unit-tested with no git
child, the same split `git_tools.zig`'s `classifyPush` already uses in this repository) plus
`src/doclint_main.zig` (the `git rev-list`/`diff-tree`/`log` shell around it, and the `doclint check
[<base> <head>]` CLI). A separate executable from both `edt` and `workbench`: `workbench_main.zig`'s own
doc comment states it carries no CLI verbs of its own for git or processes, and this is not an edit `edt`
owns either. `zig build` installs it to `zig-out/bin/doclint` alongside the other two binaries -- the
hook execs that path directly and fails loud (naming the missing binary and the fix) if it is not yet
built, rather than silently passing. The hook, run in a linked worktree that has never been built, falls
back to the main checkout's `zig-out/bin/doclint` (found through `git rev-parse --git-common-dir`, and
only when that directory, asked with git's `GIT_DIR` family cleared, is a work tree other than the worktree itself), saying on stderr which binary it
used and that it may be stale; with no such binary it refuses and names the missing one.

`doclint check` reads each commit's paths with `git diff-tree -z`, so a path is the exact bytes git
stores: under git's default `core.quotePath` a non-ASCII path such as `src/café.zig` is otherwise printed
as a quoted, escaped string that no longer starts with `src/` and would pass the lint unchecked. Any
failure other than a git failure (which prints git's own stderr) is printed as `doclint: check failed:
<error name>` before the exit 2, never a silent one. The `std.os.linux` reach scan and the procfs read
guard share one Zig source masker (`doclint.maskZigSource`), which masks the whole file, so a line of any
length is scanned in full.

## Rejected alternatives

- **A server per tool family** (an `edt` server, a git server, a process server). Server count is
  invisible to an agent, which sees one flat tool list (01M29TM00); each server would need its own
  registration, install, hook matcher and config discovery for no isolation gain, and the families share
  the root rule, the config file and the scope table.
- **A generic `run_command(argv, cwd, env, timeout)`.** Steelmanned below; it loses because the audit's
  damage on these rows is semantic, not syntactic. `git add -A`, `git commit -m` with a forbidden trailer,
  a push with no retry, `pkill -f` matching a sibling lane's build, `rm -rf` outside scratch and a
  `sleep` that stands in for a condition all remain expressible through argv exec, and scope becomes a
  filter over argument strings, which is the command-string guard the hooks already are.
  `zig_build` is not this: it takes step names and `-D` options and nothing else (a step starting with `-` is
  refused), the program is fixed to `zig`, and the cache dir and the build lock come from the project's
  `.workbench.json`, so no flag, no argv and no program is expressible and no semantic hazard is left for scope to
  filter (ruled `01M9BAEHG`).
- **A git library instead of argv exec of `git`.** No maintained pure-Zig implementation covers commit
  hooks, credential helpers and push transports. libgit2, reachable through Zig's C interop, does not run
  hooks at all, so a `git_commit` through it would silently skip every project's pre-commit and
  commit-msg hooks, and its SSH and credential behaviour would differ from the `git` the user configures.
  Exec of `git` keeps the user's git exactly, and what made the shell the hazard (a composed command
  string, quoting, pipes, a masked exit) is absent from an argv exec whose status the server reads.
  Porcelain and `-z` output formats are git's stable parsing contract.
- **Python or C#.** Neither can import `edt`'s module, so every `edt` tool would exec the binary, which
  is the arc's rejected option (b). The measured C# precedent, session-rag, also broke live sessions when
  republished in place (finding-20260613224612) and orphaned servers that grew to 25.5 GB
  (finding-20260718054545); a single static binary replaced by rename, exiting at stdin EOF, has neither
  failure.
- **Keeping trk's `tree` vocabulary, `"main"` included.** Killed in the red-team below.
- **Registering per project in `.mcp.json`.** Every project would carry a copy of the registration, which
  defeats the cross-project goal the split ruled, and a project `.mcp.json` server needs approval per
  project.
- **Separate config files per tool** (`.edt-exclude.json` plus a git file plus an fs file). Two discovery
  rules and several places to look; see "Config".
- **Config discovered from cwd, or walking above a work tree's top.** From cwd it is the silent
  retargeting the root rule removes; above the top it would let a parent directory's file govern a
  nested repository.
- **Environment presets in config for `exe_run`.** See "Config".
- **Server-side scope from a caller identity the hook injects into the arguments.** A PreToolUse hook can
  rewrite a call's input, so it could stamp `caller: <agent_id>` for the server to check, and that would
  let the server enforce run ownership. But the server would then trust an argument the model can also
  write whenever the hook is absent, and the scope table needs no ownership: the kill and push verbs are
  orchestrator-only outright.
- **`git_commit(paths)` as a pathspec filter (`git commit -- <paths>`).** Killed in the red-team below.

## Self-red-team

User-scope registration, the root rule and the scope table were each attacked, and the strongest rejected
option was steelmanned. Recorded: what died, what changed, what survived.

- **Killed: `root: "main"`.** The first draft kept trk's vocabulary so that the flat tool list spoke one
  dialect. Attack: in a session started in `~/dev/claude-harness`, `"main"` means claude-harness, and a
  commit meant for Enix lands there. That is the cwd dependency the rule exists to remove, reintroduced as
  a keyword. Changed to absolute roots, with the dialect cost paid by a refusal that names the absolute
  path.
- **Killed: `git_commit` paths as a pathspec filter.** Attack: `git commit -- <paths>` cannot commit a
  merge, and it silently leaves another agent's stray staged file in the index for the next commit to
  sweep up. Changed to stage-then-assert-equal, with `git_unstage` added so the refusal is recoverable
  without a shell.
- **Killed: directories in `git_add`.** Attack: `git_add(["."])` or `["docs"]` is `git add -A` scoped to a
  directory, and Enix keeps untracked local rigs in its tree. Changed to files only.
- **Killed: `exe_run` of any executable.** Attack: `exe_run("powershell.exe", ["-Command", …])` is a
  generic shell, and `exe_run` on an ELF is a generic command runner. Changed: PE header required, and the
  interpreter refusal filed as Scott's fork, since it moves the audit's powershell calls to DELEGATE.
- **Killed: a hook that fails open when the binary is missing.** Changed to `|| exit 2`, and the matcher
  confined to this server's tools so the fail-closed direction cannot lock out Bash.
- **Killed: an old server's calls checked by a new hook with no rule for unknown tools.** Attack: after
  an install, a renamed tool on a still-running server is unknown to the new table; failing open
  over-permits a subagent, failing closed for everyone locks the orchestrator out of its own session.
  Changed: unknown names are denied to subagents and passed for the orchestrator.
- **Killed: `wait`'s `file_line` defaulting to the start of the file.** Attack: a wait for `PASS` returns
  instantly on the previous run's line. Changed to a required `from`, and an offset in every result.
- **Killed: config discovered from the directory of the call alone** (`edt`'s current rule). Attack: an
  `edt_apply` rooted at Enix's `.claude/` with glob `**/*.md` reads no config there, so the
  `.claude/worktrees` exclude never applies and the walk rewrites every live lane's docs. Changed to the
  bounded walk to the work tree top, with anchored entries rebased onto the root (`.claude/worktrees`
  becomes `worktrees`).
- **Survived, with a named residual: user scope's blast radius.** Attack: one bad install breaks every
  project's sessions at once, and a project that never asked for workbench carries its tools. A rename
  swap never disturbs a running server, a self-test gates the swap, `workbench.prev` is the rollback, a
  deferred tool list costs an uninterested project names only, and one deny rule opts it out. The
  residual: a binary that passes its self-test and still fails at session start in some project's
  environment breaks new sessions everywhere until a human or a shell-holding lane restores the previous
  binary (the switch decision's recovery case, 01M2GTWS2).
- **Survived: absolute roots cost callers nothing they lack.** Attack: an agent must know absolute paths.
  Every agent's environment names its primary working directory, and a lane knows its worktree path.
- **Survived, with a named residual: the scope table's argument-aware rule reads repository content.**
  Attack: `.workbench.json` is tracked, so a subagent could edit the policy it is checked against. The
  rule reads the copy in the main checkout a write would land in, which a lane does not write
  through workbench under `deny`; the `Edit` tool is not covered. Scope here guards against mistakes, as
  every hook in this lineage does.
- **Survived: subagent `git_commit`.** Attack: a lane committing on main in a project without the `deny`
  policy is the Enix false green. That hazard is specific to fan-out projects, which set the policy; a
  default of `deny` would break every single-checkout project for a hazard it does not have.
- **Survived, with a named residual: subagent `fs_rm`.** A subagent can remove another session's
  scratchpad or a sibling lane's cache directory under an allowlisted root. The cost is a cold rebuild or
  lost scratch, not a false result or lost source, so it stays subagent-callable.
- **Steelman of the strongest rejected option, `run_command`:** argv exec with no shell already removes
  quoting, pipes and masked exits; one tool covers the whole long tail (`du`, `objdump`, `powershell`)
  forever, where typed verbs lag each new need; and its surface is one schema instead of thirty. It still
  loses on the damage rows (above), and on scope: a typed `git_push` can be orchestrator-only, while a
  `run_command` whose argv happens to be `git push` can be caught only by parsing argv, the guard that
  already failed. What the steelman changed: the harmless reads it would otherwise win on became typed
  (`system_status`, `disk_usage`), and the long tail it covers is named as the audit's DELEGATE class
  rather than left as a hole.

## Invariants

- **No path is resolved against the server's cwd.** Every path is absolute or relative to a `root` on the
  same call; writes are confined to that root, or to a configured scratch root.
- **Config is discovered from the call's explicit path, bounded at the enclosing work tree's top, re-read
  on every call, and strict:** a present file that cannot be fully read is an error, never an empty config.
- **Assertions, not filters:** `edt`'s `count`, `git_commit`'s `paths`, `process_kill`'s `count`. A
  mismatch changes nothing and says what it found.
- **Every verb is bounded.** A timeout is a result with what was observed; nothing a workbench call starts
  outlives it, and the server exits at end of input.
- **A cancelled write completes or refuses; only waits and child processes are cut short.**
- **No output is silently truncated.** Every bounded output reports `truncated`.
- **The tool table is the single source** of schema, help text, annotations and scope; the hook asks the
  binary. `edt`'s tools derive from `edt.verb_table`, differing only in the declared ways.
- **`edt`'s strictness contract is unchanged by its MCP front end.**
- **No force push, no pattern kill, and no forced or history-rewriting git verb is expressible (the two deleting verbs, `git_worktree_remove` and `git_branch_delete`, are orchestrator-only and refuse unmerged or dirty state, ruling 01M9BAEHG). `exe_run` launches
  only a program on its allowlist** (RULED 01M2VMXA1N, 2026-09-20: inverted from a deny-list, which
  could name a shell interpreter but not exhaust the ways to reach one -- `forfiles /c "cmd /c ..."`,
  `mshta vbscript:...`, Git-for-Windows `sh.exe -c`, and a byte-patched copy of a real interpreter
  were all still expressible under it). The allowlist is checked against the exe's REAL resolved path,
  never its name or embedded PE metadata, so a rename, a symlink, or a byte-patched
  `OriginalFilename` cannot launder an unlisted program past it -- true by construction, not by
  keeping a bypass list current.
- **An install never modifies a running server's file**; it renames, after a self-test, keeping the
  previous binary.
- **A consumer pins the package by URL and hash, never by path.**

## Open questions

- **Carried decision this doc depends on but does not make:** whether a server that fails at session start
  is an acceptable recovery case once Bash is removed from every agent. Bash is removed from orchestrator and
  subagents together by one switch, once subagents can finish all their work through tools (ruled:
  01M2GTTDV, 01M2GTWS2), so the subagent column above is a subagent's complete toolset.
- **Measured when built:** whether terminating a WSL interop child ends its Windows process (it decides
  whether `exe_run`'s bound needs `tasklist.exe`/`taskkill.exe`, not the verb's shape).
