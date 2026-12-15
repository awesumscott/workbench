// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The `git` tool family (`docs/server.md`, "Tool families -> git"): every read and write in that
//! section's tables, run as `git` by argv (never a library, never a shell) with cwd at a validated
//! `root` and the section's fixed environment. `tool_table` below is registered by `registry.zig`,
//! built with `mcp.def` exactly like `wait_tools`/`host_tools`.
//!
//! **A rev is never an option** (`docs/server.md`): every caller-supplied rev, range, `a`/`b` and
//! remote is refused when empty or starting with `-` (`checkRev`), AND every argv places
//! `--end-of-options` before them -- two independent layers, so neither a missed check nor a git
//! subcommand that parses options after a positional turns `from="--output=<file>"` into a write.
//!
//! **Root validation** (`docs/server.md` "Paths"): a `git_*` `root` must be the TOP LEVEL of a git
//! work tree -- a main checkout (`.git` a directory), a linked worktree, or a submodule -- never a
//! subdirectory (the refusal names the true top level), a bare repository, or a path inside `.git`.
//! `validateRoot` below reuses `roots.Resolver`'s own two-way linked-worktree check (built for
//! trk's `tree` keyword) by resolving `root_abs` itself as if it were a `tree` argument against a
//! `Resolver` anchored AT `root_abs`: `Resolver.init` walks upward from its start looking for
//! `.git`, so starting exactly at `root_abs` means `resolve(root_abs)` validates root_abs itself
//! (as "main", a linked worktree, or a submodule root) without re-deriving that two-way check.
//!
//! **The fixed environment** (`docs/server.md` "git" section): `GIT_LITERAL_PATHSPECS=1` (a `*` in
//! a path is a literal character, never pathspec-glob magic), `GIT_TERMINAL_PROMPT=0`, `LC_ALL=C`
//! (stderr classification is stable across locales), and `GIT_OPTIONAL_LOCKS=0` on READS ONLY (a
//! status never takes the index lock a concurrent write needs). Built by `buildEnv` as the CURRENT
//! process environment (read from `/proc/self/environ`, never `std.c.environ` -- this codebase stays
//! libc-free, `host_tools.zig`'s own `statfsPath` raw-syscalls for the same reason) with those keys
//! overridden and `scrubbed_git_env` REMOVED (a `GIT_DIR`/`GIT_INDEX_FILE`/... inherited from, say, a
//! hook environment the server was launched under would otherwise redirect git away from the
//! validated root entirely). PATH, HOME, SSH_AUTH_SOCK and every other inherited variable a real
//! `git`/`ssh` invocation needs (credential helpers, global config location) survive untouched. SSH
//! batch mode is a push-only APPEND, never an override: `batchSshCommand` adds `-oBatchMode=yes` to
//! the command git would have run anyway (inherited `GIT_SSH_COMMAND`, else `core.sshCommand`, else
//! `GIT_SSH`, else `ssh`), so a user's `ssh -i <key>` survives. `docs/server.md`'s own "No environment presets" rule
//! (`exe_run`'s section) is about a NAMED preset hiding what crossed into a WINDOWS process; git's
//! fixed environment is not a caller-visible preset at all -- it is this family's own constant
//! contract, identical on every call, the same way `edt`'s strictness is constant regardless of
//! caller.
//!
//! **Output parsing**: porcelain and `-z` formats only (`docs/server.md`), never git's
//! human-readable default. `git_status` parses porcelain v2 `-z` records by hand (`parseStatusZ`);
//! everything else that needs one field per line (`git_branch_list`, `git_worktree_list`,
//! `git_rev_parse`) uses a stable `--format`/porcelain flag rather than scraping prose.
//!
//! **`git_commit`'s `paths` is an assertion, not a filter** (`docs/server.md`): stage `paths`, then
//! require the resulting staged set to equal `paths` exactly (order-independent, `--no-renames` so a
//! rename cannot fold a stray deletion into an asserted path), then commit the index with the message in a
//! private file (`-F <file>`, never stdin) and `--cleanup=whitespace`. No `-m`, `--no-verify`, or `--amend` is ever constructible -- there is no
//! code path that appends any of the three. The stage/assert/commit sequence runs against a PRIVATE
//! index (`GIT_INDEX_FILE`) while this call holds the real index's `index.lock` -- the shape git's
//! own `commit --only` uses -- so no other process can stage between the assertion and the commit
//! (see `gitCommit`).
//!
//! **`git_push`'s retry loop is a loop over a real exit status** (`docs/server.md`): `runPushRemote`
//! is generic over a `runner: anytype` seam (`fn run(self, attempt_idx: usize) !PushAttempt`) so the
//! retry/classify logic is unit-testable with a canned attempt sequence, with no process spawned at
//! all; `GitRunner` is the production runner that shells out to `git push` for real. `classifyPush`
//! is a pure function over `(exit_code, stderr)` with no I/O, tested directly against canned stderr
//! text.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mcp = @import("mcp");
const Ctx = @import("ctx").Ctx;
const roots = @import("roots");
const config = @import("config");
const proc = @import("proc");
const platform = @import("platform");

// ── shared result shape (this codebase's usual Outcome/Refused convention: scratch.zig,
// host_tools.zig, wait_tools.zig each keep their own small copy rather than a shared cross-family
// module -- see scratch.zig's own comment on why) ──────────────────────────────────────────────────

pub fn Outcome(comptime Ok: type) type {
    return union(enum) { ok: Ok, refused: Refused };
}

pub const Refused = struct {
    detail: []const u8,
    /// `detail` quotes git's stderr, which can carry a non-UTF-8 path or message (`mcp.jsonText`).
    lossy: bool = false,

    pub fn deinit(self: Refused, gpa: Allocator) void {
        gpa.free(self.detail);
    }
};

fn refusedFmt(gpa: Allocator, comptime fmt: []const u8, args: anytype) !Refused {
    return .{ .detail = try gpa.print(fmt, args) };
}

fn refusedStatic(text: []const u8) Refused {
    return .{ .detail = text };
}

// Every string git prints -- a path, a branch name, an author, a subject, a patch -- is whatever
// bytes the repository holds, so results go through `mcp.jsonText`, and each record that can carry
// such a string declares `lossy` (docs/server.md "Results are JSON in one text content block").
const jsonOk = mcp.jsonOk;
const jsonErr = mcp.jsonErr;

// ── root validation (docs/server.md "Paths": the git_* row) ───────────────────────────────────────

fn hasDotGitEntry(io: Io, abs: []const u8) !bool {
    return try roots.dotGitKind(io, abs) != null;
}

/// A directory looks like a BARE repository iff it has `HEAD` (a regular file), `objects/`, and
/// `refs/` directly inside it, and no `.git` entry of its own (a bare repo's own top level never has
/// a `.git`; that would make it a work tree instead).
fn isBareRepo(gpa: Allocator, io: Io, abs: []const u8) !bool {
    if (try hasDotGitEntry(io, abs)) return false;
    const head_path = try Io.Dir.path.joinZ(gpa, &.{ abs, "HEAD" });
    defer gpa.free(head_path);
    const head_st = Io.Dir.cwd().statFile(io, head_path, .{ .follow_symlinks = true }) catch return false;
    if (head_st.kind != .file) return false;
    const objects_path = try Io.Dir.path.joinZ(gpa, &.{ abs, "objects" });
    defer gpa.free(objects_path);
    const objects_st = Io.Dir.cwd().statFile(io, objects_path, .{ .follow_symlinks = true }) catch return false;
    if (objects_st.kind != .directory) return false;
    const refs_path = try Io.Dir.path.joinZ(gpa, &.{ abs, "refs" });
    defer gpa.free(refs_path);
    const refs_st = Io.Dir.cwd().statFile(io, refs_path, .{ .follow_symlinks = true }) catch return false;
    return refs_st.kind == .directory;
}

fn containsDotGitSegment(path: []const u8) bool {
    var it = std.mem.splitAny(u8, path, roots.path_seps);
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".git")) return true;
    }
    return false;
}

/// Validates `root_abs` per `docs/server.md`'s git_* Paths row: null when it is the top level of a
/// git work tree, else the refusal, arena-owned, naming the true top level when `root_abs` is a
/// subdirectory of one.
pub fn validateRoot(gpa: Allocator, io: Io, arena: Allocator, root_abs: []const u8) !?Refused {
    if (!Io.Dir.path.isAbsolute(root_abs)) return refusedStatic("root must be an absolute path");

    const st = Io.Dir.cwd().statFile(io, root_abs, .{ .follow_symlinks = true }) catch |e| switch (e) {
        error.FileNotFound, error.NotDir => return refusedStatic("root does not exist"),
        else => return e,
    };
    if (st.kind != .directory) return refusedStatic("root is not a directory");

    if (containsDotGitSegment(root_abs)) return refusedStatic("root lies inside a .git directory");

    if (try hasDotGitEntry(io, root_abs)) {
        // root_abs has its own .git entry: validate it as main / a linked worktree / a submodule by
        // resolving it as a "tree" against a Resolver anchored at root_abs's REAL path: anchored at
        // a symlinked spelling instead, the Resolver's main_root would be the link while `resolve`
        // compares the real path against it, so a symlinked main checkout read as "not main" and
        // was refused as "a separate repository".
        const real_root = try roots.resolveRoot(io, gpa, root_abs);
        defer gpa.free(real_root);
        var r = try roots.Resolver.init(gpa, io, real_root);
        defer r.deinit();

        var msg: std.ArrayList(u8) = .empty;
        _ = r.resolve(arena, io, real_root, &msg) catch {
            return try refusedFmt(arena, "root '{s}' is not a valid git work tree top: {s}", .{ root_abs, msg.items });
        };
        return null;
    }

    if (try isBareRepo(gpa, io, root_abs)) return refusedStatic("root is a bare repository");

    // No .git of its own: either a subdirectory of an existing work tree (name the true top level),
    // or not inside a git repository at all.
    if (try config.findWorkTreeTop(io, root_abs)) |top| {
        // `top` borrows root_abs's own bytes -- nothing to free.
        return try refusedFmt(arena, "root '{s}' is not the top level of its work tree; the top level is '{s}'", .{ root_abs, top });
    }
    return refusedStatic("root is not a git work tree");
}

// ── paths validation (docs/server.md "Paths": paths relative to root) ─────────────────────────────

/// One `paths` entry's own refusal reason, or `null` if it is well-formed relative to `root_abs`.
/// `require_not_directory` is docs/server.md's write-only rule ("on a write, a paths entry naming a
/// directory"); a read (`git_status`'s optional filter, `git_log`/`git_diff`/`git_show`'s `paths`)
/// passes `false`.
fn checkPathEntry(gpa: Allocator, io: Io, root_abs: []const u8, entry: []const u8, require_not_directory: bool) !?[]const u8 {
    if (entry.len == 0) return "a paths entry must not be empty";
    if (Io.Dir.path.isAbsolute(entry)) return "a paths entry must not be absolute";
    if (entry[0] == ':') return "a paths entry must not start with ':' (pathspec magic)";
    var it = std.mem.splitAny(u8, entry, roots.path_seps);
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return "a paths entry must not contain a '..' segment";
    }
    if (require_not_directory) {
        const joined = try Io.Dir.path.join(gpa, &.{ root_abs, entry });
        defer gpa.free(joined);
        const st = Io.Dir.cwd().statFile(io, joined, .{ .follow_symlinks = false }) catch null;
        if (st) |s| if (s.kind == .directory) return "a paths entry must not name a directory";
    }
    return null;
}

fn checkPathEntries(gpa: Allocator, io: Io, root_abs: []const u8, entries: []const []const u8, require_not_directory: bool) !?struct { path: []const u8, reason: []const u8 } {
    for (entries) |e| {
        if (try checkPathEntry(gpa, io, root_abs, e, require_not_directory)) |reason| return .{ .path = e, .reason = reason };
    }
    return null;
}

// ── rev validation (a rev is never an option) ─────────────────────────────────────────────────────

/// One caller-supplied rev/range/remote's refusal reason, or `null` when it may be placed in argv.
/// This is the first of two layers (the module doc comment): the argv itself also carries
/// `--end-of-options` before every such value. No ref name git accepts starts with `-`
/// (`git check-ref-format` refuses it), so the refusal loses nothing.
fn checkRev(rev: []const u8) ?[]const u8 {
    if (rev.len == 0) return "must not be empty";
    if (rev[0] == '-') return "must not start with '-' (a rev is never an option)";
    return null;
}

fn refuseRev(arena: Allocator, name: []const u8, rev: []const u8) !?Refused {
    const reason = checkRev(rev) orelse return null;
    return try refusedFmt(arena, "{s} '{s}': {s}", .{ name, rev, reason });
}

// ── the fixed environment ──────────────────────────────────────────────────────────────────────────

pub const EnvKind = enum { read, write };

/// Inherited variables REMOVED before git runs live in `git_env.scrubbed_git_env`, shared with the
/// `source_commit` build helper.
const git_env = @import("git_env");

fn buildEnv(gpa: Allocator, io: Io, kind: EnvKind) !std.process.Environ.Map {
    // Inherit the CURRENT process environment (PATH, HOME, SSH_AUTH_SOCK, credential-helper
    // config, ...) from `platform.environBlock` -- never std.c.environ (libc-free). On Linux that is
    // /proc/self/environ read STREAMED, never `readFileAlloc`: procfs reports st_size 0, and a
    // stat-sized read returns an empty slice with no error -- measured, every git child then
    // inherited nothing but git's own fallback PATH (A12b). The bound is above the kernel's exec-time
    // ceiling for argv + envp (3/4 of an 8 MiB stack); were it ever hit, the cut entry after the last
    // NUL is dropped rather than inherited mangled.
    const read = try platform.environBlock(gpa, io);
    defer if (read) |r| gpa.free(r.bytes);
    return buildEnvFrom(gpa, if (read) |r| wholeEntries(r) else null, kind);
}

/// The complete NUL-terminated entries of an environment block: a truncated read ends mid-entry,
/// so everything after its last NUL is dropped.
fn wholeEntries(r: platform.BoundedRead) []const u8 {
    if (!r.truncated) return r.bytes;
    return r.bytes[0..(std.mem.findScalarLast(u8, r.bytes, 0) orelse 0)];
}

/// `buildEnv` over an explicit NUL-separated environment block, so the scrub and the fixed keys are
/// testable without mutating the test process's own environment.
fn buildEnvFrom(gpa: Allocator, inherited: ?[]const u8, kind: EnvKind) !std.process.Environ.Map {
    var map = std.process.Environ.Map.init(gpa);
    errdefer map.deinit();
    if (inherited) |text| {
        var it = std.mem.splitScalar(u8, text, 0);
        while (it.next()) |entry| {
            if (entry.len == 0) continue;
            const eq = std.mem.findScalar(u8, entry, '=') orelse continue;
            try map.put(entry[0..eq], entry[eq + 1 ..]);
        }
    }
    for (git_env.scrubbed_git_env) |key| _ = map.swapRemove(key);

    try map.put("GIT_LITERAL_PATHSPECS", "1");
    try map.put("GIT_TERMINAL_PROMPT", "0");
    try map.put("LC_ALL", "C");
    if (kind == .read) try map.put("GIT_OPTIONAL_LOCKS", "0");
    return map;
}

/// The `GIT_SSH_COMMAND` a push runs with, or `null` to leave the environment as inherited. Batch
/// mode is APPENDED to the command git would have chosen itself -- git's own precedence, inherited
/// `GIT_SSH_COMMAND`, then `core.sshCommand`, then `GIT_SSH` (a program path, run without a shell),
/// then `ssh` -- never substituted for it. Appended only when that command's program is `ssh`:
/// `plink`/`tortoiseplink` and wrapper scripts do not take `-o`, so they are left exactly as
/// configured (null) rather than broken. Caller owns the result.
fn batchSshCommand(gpa: Allocator, env_ssh_command: ?[]const u8, core_ssh_command: ?[]const u8, env_git_ssh: ?[]const u8) !?[]const u8 {
    const nonEmpty = struct {
        fn f(v: ?[]const u8) ?[]const u8 {
            const s = v orelse return null;
            return if (std.mem.trim(u8, s, " \t").len == 0) null else s;
        }
    }.f;
    const command: []const u8 = nonEmpty(env_ssh_command) orelse nonEmpty(core_ssh_command) orelse {
        if (nonEmpty(env_git_ssh)) |program| {
            if (!isSshProgram(program)) return null;
            // GIT_SSH is a bare program path, so quote it into a shell command before appending.
            var quoted: std.ArrayList(u8) = .empty;
            errdefer quoted.deinit(gpa);
            try quoted.append(gpa, '\'');
            for (program) |c| if (c == '\'') try quoted.appendSlice(gpa, "'\\''") else try quoted.append(gpa, c);
            try quoted.appendSlice(gpa, "' -oBatchMode=yes");
            return try quoted.toOwnedSlice(gpa);
        }
        return try gpa.dupe(u8, "ssh -oBatchMode=yes");
    };
    var words = std.mem.tokenizeAny(u8, command, " \t");
    const program = words.next() orelse return null;
    if (!isSshProgram(program)) return null;
    return try gpa.print("{s} -oBatchMode=yes", .{std.mem.trimEnd(u8, command, " \t")});
}

fn isSshProgram(program: []const u8) bool {
    const base = Io.Dir.path.basename(program);
    return std.mem.eql(u8, base, "ssh") or std.ascii.eqlIgnoreCase(base, "ssh.exe");
}

// ── running git by argv ────────────────────────────────────────────────────────────────────────────

pub const GitRunResult = struct {
    /// How git ended: its exit code, the signal that ended (or stopped) it, or `timed_out` -- the
    /// deadline passed before git closed its output and its process group was killed (no status
    /// was observed).
    term: Term,
    stdout: []const u8,
    stderr: []const u8,
    /// `stdout` was cut at `RunOpts.stdout_cap` (the rest was read and discarded, so `term`
    /// is still git's own).
    truncated: bool = false,

    pub const Term = union(enum) { exited: i32, signal: u32, timed_out };

    pub fn timedOut(self: GitRunResult) bool {
        return self.term == .timed_out;
    }

    pub fn exitedWith(self: GitRunResult, code: i32) bool {
        return switch (self.term) {
            .exited => |c| c == code,
            else => false,
        };
    }

    /// git exited with status 0.
    pub fn ok(self: GitRunResult) bool {
        return self.exitedWith(0);
    }

    pub fn deinit(self: GitRunResult, gpa: Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
    }
};

/// The per-attempt timeout for one `git` invocation (every read, and each `git_push` attempt), as
/// `docs/server.md`'s git section states. An implementation choice, not a measured bound, like
/// `host_tools.zig`'s `max_disk_usage_list_depth`.
pub const default_timeout_s: f64 = 60;

/// `git commit`'s own bound: it runs the project's hooks, which may legitimately take minutes (a
/// test-running pre-commit), so the 60 s read bound would kill real commits. It is still finite
/// because a write holds the per-root lock and is not cancelable; the family-wide cap
/// `wait`/`exe_run` use.
pub const commit_timeout_s: f64 = proc.max_timeout_s;

/// Retained stdout for a call with no `stdout_cap`: past it the call fails (`error.StreamTooLong`)
/// rather than returning a silently partial parse input.
const stdout_hard_limit: usize = 16 << 20;
/// Retained stderr: past it only the TAIL is kept (git's own verdict lines come last).
const stderr_keep: usize = 4 << 20;

const RunOpts = struct {
    kind: EnvKind = .read,
    timeout_s: f64 = default_timeout_s,
    /// Keep at most this many stdout bytes and report `truncated` instead of failing.
    stdout_cap: ?usize = null,
    /// `GIT_INDEX_FILE` for this one invocation (`gitCommit`'s private index).
    index_file: ?[]const u8 = null,
    /// Append SSH batch mode (`batchSshCommand`) given the root's `core.sshCommand`.
    ssh_batch: ?struct { core_ssh_command: ?[]const u8 } = null,
    /// A reader's cancellation: the git child and its group are ended and the run fails with `error.Cancelled`.
    cancel: ?proc.CancelCheck = null,
};

/// `runGitOpts` with the default options, failing (`error.Timeout`) when the deadline passes -- the
/// shape every read wants.
fn runGit(gpa: Allocator, io: Io, root_abs: []const u8, args: []const []const u8, kind: EnvKind, timeout_s: f64, cancel: ?proc.CancelCheck) !GitRunResult {
    const r = try runGitOpts(gpa, io, root_abs, args, .{ .kind = kind, .timeout_s = timeout_s, .cancel = cancel });
    if (r.timedOut()) {
        r.deinit(gpa);
        return error.Timeout;
    }
    return r;
}

/// Runs `git <args>` in its own process group with the fixed environment. On the deadline the
/// WHOLE group is killed (SIGTERM, then SIGCONT so a stopped member can act on it) before git itself
/// is reaped: a hook git spawned is in that group, so neither a slow hook nor a hook holding the
/// output pipes can keep the call (or the per-root lock a write holds) open past its bound. Output
/// already read is returned with `term == .timed_out`, never discarded.
fn runGitOpts(gpa: Allocator, io: Io, root_abs: []const u8, args: []const []const u8, opts: RunOpts) !GitRunResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, "git");
    try argv.appendSlice(gpa, args);

    var env = try buildEnv(gpa, io, opts.kind);
    defer env.deinit();
    if (opts.index_file) |f| try env.put("GIT_INDEX_FILE", f);
    var ssh_owned: ?[]const u8 = null;
    defer if (ssh_owned) |s| gpa.free(s);
    if (opts.ssh_batch) |sb| {
        ssh_owned = try batchSshCommand(gpa, env.get("GIT_SSH_COMMAND"), sb.core_ssh_command, env.get("GIT_SSH"));
        if (ssh_owned) |s| try env.put("GIT_SSH_COMMAND", s);
    }

    // Clamped before the float->int conversion: an out-of-range f64 would panic in @intFromFloat.
    const ms: i64 = @intFromFloat(std.math.clamp(opts.timeout_s * 1000.0, 0, 86_400_000));
    // SIGTERM, not SIGKILL, for the group (a git releases its locks on it); the group's own hooks are in it.
    const run = try proc.runCaptured(gpa, io, argv.items, .{
        .cwd = root_abs,
        .env = &env,
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } },
        .stdout = if (opts.stdout_cap) |cap| .{ .head = cap } else .{ .fail = stdout_hard_limit },
        .stderr = .{ .tail = stderr_keep },
        .end = .terminate,
        .cancel = opts.cancel,
    });
    errdefer run.deinit(gpa);

    // A cancelled read is an error, not a result: only a read passes a cancel, and its caller has no use for
    // what git had printed. (A push passes none, so its `Term` switch never sees this.)
    if (run.cancelled) return error.Cancelled;
    const term: GitRunResult.Term = if (run.timed_out) .timed_out else switch (run.term.?) {
        .exited => |c| .{ .exited = c },
        .signal, .stopped => |sig| .{ .signal = @intCast(@backingInt(sig)) },
        .unknown => return error.UnknownTermination,
    };
    return .{
        .term = term,
        .stdout = run.stdout,
        .stderr = run.stderr,
        .truncated = run.stdout_dropped > 0,
    };
}

const Capped = union(enum) { ok: struct { raw: []const u8, more: bool }, failed: []const u8 };

/// A read whose output is bounded by a caller's `max_bytes` (`git_diff` patch, `git_show`): output
/// past the bound is cut rather than a failure however large it is. `raw` holds up to 4 bytes past
/// `max_bytes`, so the cut (`textCut`, `fileContent`) can see whether it lands inside a character;
/// `more` says git printed past even that. Results are arena-owned.
fn runCapped(gpa: Allocator, io: Io, arena: Allocator, root_abs: []const u8, args: []const []const u8, max_bytes: u32, cancel: ?proc.CancelCheck) !Capped {
    const r = try runGitOpts(gpa, io, root_abs, args, .{ .stdout_cap = @as(usize, max_bytes) + 4, .cancel = cancel });
    defer r.deinit(gpa);
    if (r.timedOut()) return error.Timeout;
    if (!r.ok()) return .{ .failed = try arena.dupe(u8, r.stderr) };
    return .{ .ok = .{ .raw = try arena.dupe(u8, r.stdout), .more = r.truncated } };
}

const Cut = struct { bytes: []const u8, truncated: bool };

/// A patch, read by a person or a model: `max_bytes` bounds the RAW bytes, cut at the last whole UTF-8
/// character at or below it. A non-UTF-8 patch (a Latin-1 file git classifies as text) keeps its
/// bytes here; `mcp.jsonText` replaces each invalid sequence with U+FFFD and sets the result's `lossy`.
fn textCut(raw: []const u8, more: bool, max_bytes: u32) Cut {
    const kept = mcp.utf8Prefix(raw, max_bytes);
    return .{ .bytes = kept, .truncated = more or kept.len < raw.len };
}

const FileContent = struct { text: []const u8, encoding: mcp.Encoding, truncated: bool };

/// `git_show mode:file`'s content, carried exactly (docs/server.md git table). `max_bytes` bounds the
/// RAW bytes and the cut happens before encoding, so one `max_bytes` bounds the same repository content
/// in either encoding: bytes that are valid UTF-8 (after a cut backed off to a whole character) are
/// `utf8`; anything else is standard base64 of a cut on a 3-byte boundary, so the text carries no
/// padding mid-content and is at most 4/3 of `max_bytes`.
fn fileContent(arena: Allocator, raw: []const u8, more: bool, max_bytes: u32) !FileContent {
    const max: usize = max_bytes;
    if (!more and raw.len <= max) {
        const whole = try mcp.encodeContent(arena, raw);
        return .{ .text = whole.text, .encoding = whole.encoding, .truncated = false };
    }
    const as_text = mcp.utf8Prefix(raw, max);
    if (std.unicode.utf8ValidateSlice(as_text)) return .{ .text = as_text, .encoding = .utf8, .truncated = true };
    return .{ .text = try mcp.base64Encode(arena, raw[0 .. max - max % 3]), .encoding = .base64, .truncated = true };
}

// ── reads ──────────────────────────────────────────────────────────────────────────────────────────

pub const InProgress = enum { none, merge, rebase, cherry_pick, revert, bisect };

pub const StatusEntry = struct {
    path: []const u8,
    orig_path: ?[]const u8 = null,
    index: u8,
    worktree: u8,
};

pub const StatusArgs = struct {
    root: []const u8,
    paths: []const []const u8 = &.{},
};

pub const StatusResult = struct {
    branch: ?[]const u8,
    head: ?[]const u8,
    upstream: ?[]const u8,
    ahead: u32,
    behind: u32,
    in_progress: InProgress,
    entries: []const StatusEntry,
    unmerged: []const []const u8,
    /// A path or branch name in this result was not valid UTF-8 and has U+FFFD in place of each
    /// invalid sequence (`mcp.sanitizeUtf8`); such a path cannot be named back to a tool exactly.
    lossy: bool = false,
};

fn gitDir(gpa: Allocator, io: Io, root_abs: []const u8, cancel: ?proc.CancelCheck) ![]const u8 {
    const r = try runGit(gpa, io, root_abs, &.{ "rev-parse", "--git-dir" }, .read, default_timeout_s, cancel);
    defer r.deinit(gpa);
    const trimmed = std.mem.trim(u8, r.stdout, " \t\r\n");
    if (!r.ok() or trimmed.len == 0) return error.GitDirUnavailable;
    if (Io.Dir.path.isAbsolute(trimmed)) return gpa.dupe(u8, trimmed);
    return Io.Dir.path.join(gpa, &.{ root_abs, trimmed });
}

fn detectInProgress(gpa: Allocator, io: Io, root_abs: []const u8, cancel: ?proc.CancelCheck) !InProgress {
    // Only "this is not a git dir" is `.none`; a timeout, a cancel or an OOM is not a clean repository.
    const gd = gitDir(gpa, io, root_abs, cancel) catch |e| switch (e) {
        error.GitDirUnavailable => return .none,
        else => return e,
    };
    defer gpa.free(gd);
    return inProgressIn(gpa, io, gd);
}

/// Which operation the markers in git dir `gd` say is in progress.
fn inProgressIn(gpa: Allocator, io: Io, gd: []const u8) !InProgress {
    // A stat that fails any way but "not there" (AccessDenied, I/O) is an error, never a marker's presence.
    const has = struct {
        fn f(a: Allocator, iox: Io, dir: []const u8, name: []const u8) !bool {
            const p = try Io.Dir.path.join(a, &.{ dir, name });
            defer a.free(p);
            return platform.pathExists(iox, p);
        }
    }.f;
    if (try has(gpa, io, gd, "MERGE_HEAD")) return .merge;
    if (try has(gpa, io, gd, "CHERRY_PICK_HEAD")) return .cherry_pick;
    if (try has(gpa, io, gd, "REVERT_HEAD")) return .revert;
    if (try has(gpa, io, gd, "rebase-merge") or try has(gpa, io, gd, "rebase-apply")) return .rebase;
    if (try has(gpa, io, gd, "BISECT_LOG")) return .bisect;
    return .none;
}

const StatusFields = struct { fields: [9][]const u8, rest: []const u8 };

/// Splits the first `n` space-separated fields off `line` (`n` a RUNTIME value, since a "1 " vs
/// "2 " porcelain-v2 record needs a different field count decided from the record's own first
/// byte); `fields` is always sized for the largest record shape (9, a "2"/"u" record), with entries
/// beyond `n` left undefined and never read by any caller.
fn splitFieldsN(n: usize, line: []const u8) ?StatusFields {
    var fields: [9][]const u8 = undefined;
    var rest = line;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const sp = std.mem.findScalar(u8, rest, ' ') orelse return null;
        fields[i] = rest[0..sp];
        rest = rest[sp + 1 ..];
    }
    return .{ .fields = fields, .rest = rest };
}

fn parseStatusZ(arena: Allocator, output: []const u8) !StatusResult {
    var branch: ?[]const u8 = null;
    var head: ?[]const u8 = null;
    var upstream: ?[]const u8 = null;
    var ahead: u32 = 0;
    var behind: u32 = 0;
    var entries: std.ArrayList(StatusEntry) = .empty;
    var unmerged: std.ArrayList([]const u8) = .empty;

    var it = std.mem.splitScalar(u8, output, 0);
    while (it.next()) |tok| {
        if (tok.len == 0) continue;
        if (std.mem.startsWith(u8, tok, "# branch.oid ")) {
            const v = tok["# branch.oid ".len..];
            if (!std.mem.eql(u8, v, "(initial)")) head = try arena.dupe(u8, v);
        } else if (std.mem.startsWith(u8, tok, "# branch.head ")) {
            const v = tok["# branch.head ".len..];
            if (!std.mem.eql(u8, v, "(detached)")) branch = try arena.dupe(u8, v);
        } else if (std.mem.startsWith(u8, tok, "# branch.upstream ")) {
            upstream = try arena.dupe(u8, tok["# branch.upstream ".len..]);
        } else if (std.mem.startsWith(u8, tok, "# branch.ab ")) {
            const v = tok["# branch.ab ".len..];
            var parts = std.mem.tokenizeScalar(u8, v, ' ');
            if (parts.next()) |a| ahead = std.fmt.parseInt(u32, std.mem.trimStart(u8, a, "+"), 10) catch 0;
            if (parts.next()) |b| behind = std.fmt.parseInt(u32, std.mem.trimStart(u8, b, "-"), 10) catch 0;
        } else if (tok[0] == '#') {
            continue; // an unrecognized header line: ignored
        } else if (std.mem.startsWith(u8, tok, "1 ")) {
            // "1 <XY> <sub> <mH> <mI> <mW> <hH> <hI> <path>" -- 7 space-separated fields before path.
            const parsed = splitFieldsN(7, tok[2..]) orelse continue;
            try entries.append(arena, .{ .path = try arena.dupe(u8, parsed.rest), .index = parsed.fields[0][0], .worktree = parsed.fields[0][1] });
        } else if (std.mem.startsWith(u8, tok, "2 ")) {
            // "2 <XY> <sub> <mH> <mI> <mW> <hH> <hI> <X-score> <path>\0<origPath>" -- 8 fields before path.
            const parsed = splitFieldsN(8, tok[2..]) orelse continue;
            const path = try arena.dupe(u8, parsed.rest);
            const orig = it.next() orelse "";
            try entries.append(arena, .{ .path = path, .orig_path = try arena.dupe(u8, orig), .index = parsed.fields[0][0], .worktree = parsed.fields[0][1] });
        } else if (std.mem.startsWith(u8, tok, "u ")) {
            const parsed = splitFieldsN(9, tok[2..]) orelse continue;
            try unmerged.append(arena, try arena.dupe(u8, parsed.rest));
            try entries.append(arena, .{ .path = try arena.dupe(u8, parsed.rest), .index = 'U', .worktree = 'U' });
        } else if (std.mem.startsWith(u8, tok, "? ")) {
            try entries.append(arena, .{ .path = try arena.dupe(u8, tok[2..]), .index = '?', .worktree = '?' });
        }
    }

    return .{
        .branch = branch,
        .head = head,
        .upstream = upstream,
        .ahead = ahead,
        .behind = behind,
        .in_progress = .none, // filled in by the caller (needs a second git-dir read)
        .entries = entries.items,
        .unmerged = unmerged.items,
    };
}

pub fn gitStatus(gpa: Allocator, io: Io, arena: Allocator, args: StatusArgs, cancel: ?proc.CancelCheck) !Outcome(StatusResult) {
    if (try validateRoot(gpa, io, arena, args.root)) |r| return .{ .refused = r };
    if (try checkPathEntries(gpa, io, args.root, args.paths, false)) |bad|
        return .{ .refused = try refusedFmt(arena, "paths entry '{s}': {s}", .{ bad.path, bad.reason }) };

    var git_args: std.ArrayList([]const u8) = .empty;
    defer git_args.deinit(gpa);
    try git_args.appendSlice(gpa, &.{ "status", "--porcelain=v2", "--branch", "-z" });
    if (args.paths.len != 0) {
        try git_args.append(gpa, "--");
        try git_args.appendSlice(gpa, args.paths);
    }
    const r = try runGit(gpa, io, args.root, git_args.items, .read, default_timeout_s, cancel);
    defer r.deinit(gpa);
    if (!r.ok()) return .{ .refused = try refusedFmt(arena, "git status failed: {s}", .{r.stderr}) };

    var result = try parseStatusZ(arena, r.stdout);
    result.in_progress = try detectInProgress(gpa, io, args.root, cancel);
    return .{ .ok = result };
}

pub const LogArgs = struct {
    root: []const u8,
    rev: ?[]const u8 = null,
    range: ?[]const u8 = null,
    max_count: u32,
    paths: []const []const u8 = &.{},
    grep: ?[]const u8 = null,
    /// Commits that change the number of occurrences of a string (`-S`) or whose patch has a changed
    /// line matching a regex (`-G`). Exactly one form, by the union.
    pickaxe: ?Pickaxe = null,
    bodies: bool = false,
};

/// `string` is `-S<s>` (a literal); `regex` is `-G<re>` in GIT's regex dialect (POSIX extended, ERE:
/// `el+o` and `(a|b)c` work, `el\+o` does not), not `edt`'s. Refused together with `grep`: git applies
/// `grep`'s `-i` to the pickaxe too, which would make `string` case-insensitive.
pub const Pickaxe = union(enum) { string: []const u8, regex: []const u8 };

pub const LogEntry = struct {
    sha: []const u8,
    parents: []const []const u8,
    author: []const u8,
    author_date: []const u8,
    subject: []const u8,
    body: ?[]const u8 = null,
    /// The author, subject or body was not valid UTF-8 (a commit message written in another encoding
    /// with no `encoding` header, which git prints as stored) and has U+FFFD in place of each invalid
    /// sequence.
    lossy: bool = false,
};

/// `git log -z` with `%x00` between fields: a NUL is the one byte a commit message cannot hold, so
/// no author, subject or body can fabricate a field or a record. Every record is this many fields.
const log_fields = 6;

pub fn gitLog(gpa: Allocator, io: Io, arena: Allocator, args: LogArgs, cancel: ?proc.CancelCheck) !Outcome([]LogEntry) {
    if (try validateRoot(gpa, io, arena, args.root)) |r| return .{ .refused = r };
    if (try checkPathEntries(gpa, io, args.root, args.paths, false)) |bad|
        return .{ .refused = try refusedFmt(arena, "paths entry '{s}': {s}", .{ bad.path, bad.reason }) };
    if (args.max_count == 0) return .{ .refused = refusedStatic("max_count must be at least 1") };
    if (args.range != null and args.rev != null) return .{ .refused = refusedStatic("rev and range cannot be combined") };
    if (args.range) |rg| if (try refuseRev(arena, "range", rg)) |r| return .{ .refused = r };
    if (args.rev) |rv| if (try refuseRev(arena, "rev", rv)) |r| return .{ .refused = r };
    const capped = @min(args.max_count, 10_000);
    if (args.pickaxe) |px| {
        if (args.grep != null) return .{ .refused = refusedStatic("pickaxe cannot be combined with grep (git applies grep's -i to the pickaxe too)") };
        const text = switch (px) {
            .string => |t| t,
            .regex => |t| t,
        };
        if (text.len == 0) return .{ .refused = refusedStatic("pickaxe must not be empty") };
        if (std.mem.findScalar(u8, text, 0) != null) return .{ .refused = refusedStatic("pickaxe must not contain a NUL byte") };
    }

    var git_args: std.ArrayList([]const u8) = .empty;
    defer git_args.deinit(gpa);
    try git_args.appendSlice(gpa, &.{ "log", "-z" });
    const n_arg = try gpa.print("-n{d}", .{capped});
    defer gpa.free(n_arg);
    try git_args.append(gpa, n_arg);
    try git_args.append(gpa, "--format=%H%x00%P%x00%an <%ae>%x00%aI%x00%s%x00%b");
    if (args.grep) |g| {
        try git_args.append(gpa, "-i");
        try git_args.append(gpa, try arena.print("--grep={s}", .{g}));
    }
    // The text is attached to its flag (`-S<s>`), so it is never a separate argv element git could
    // read as an option.
    if (args.pickaxe) |px| try git_args.append(gpa, switch (px) {
        .string => |t| try arena.print("-S{s}", .{t}),
        .regex => |t| try arena.print("-G{s}", .{t}),
    });
    try git_args.append(gpa, "--end-of-options");
    if (args.range) |rg| {
        try git_args.append(gpa, rg);
    } else if (args.rev) |rv| {
        try git_args.append(gpa, rv);
    }
    if (args.paths.len != 0) {
        try git_args.append(gpa, "--");
        try git_args.appendSlice(gpa, args.paths);
    }

    const r = try runGit(gpa, io, args.root, git_args.items, .read, default_timeout_s, cancel);
    defer r.deinit(gpa);
    if (!r.ok()) return .{ .refused = try refusedFmt(arena, "git log failed: {s}", .{r.stderr}) };

    // `-z` ends every record with a NUL, so the split's last token is the empty remainder.
    var tokens = std.mem.splitScalar(u8, r.stdout, 0);
    var all: std.ArrayList([]const u8) = .empty;
    defer all.deinit(gpa);
    while (tokens.next()) |t| try all.append(gpa, t);
    if (all.items.len != 0 and all.items[all.items.len - 1].len == 0) _ = all.pop();
    if (all.items.len % log_fields != 0) return .{ .refused = refusedStatic("git log output is malformed: a record does not have its fields") };

    var out: std.ArrayList(LogEntry) = .empty;
    var i: usize = 0;
    while (i < all.items.len) : (i += log_fields) {
        const f = all.items[i..][0..log_fields];
        var parents: std.ArrayList([]const u8) = .empty;
        var pit = std.mem.tokenizeScalar(u8, f[1], ' ');
        while (pit.next()) |p| try parents.append(arena, try arena.dupe(u8, p));
        try out.append(arena, .{
            .sha = try arena.dupe(u8, f[0]),
            .parents = parents.items,
            .author = try arena.dupe(u8, f[2]),
            .author_date = try arena.dupe(u8, f[3]),
            .subject = try arena.dupe(u8, f[4]),
            .body = if (args.bodies) try arena.dupe(u8, std.mem.trim(u8, f[5], "\n")) else null,
        });
    }
    return .{ .ok = out.items };
}

pub const max_blame_lines: u32 = 1000;

pub const BlameLines = struct { start: u32, end: u32 };
pub const BlameArgs = struct { root: []const u8, path: []const u8, rev: ?[]const u8 = null, lines: BlameLines };

pub const BlameEntry = struct {
    line: u32,
    sha: []const u8,
    author: []const u8,
    author_date: []const u8,
    summary: []const u8,
    /// The file's name in the commit that last changed the line (differs from `path` across a rename).
    orig_path: []const u8,
    orig_line: u32,
    content: []const u8,
    /// A string in this entry was not valid UTF-8 and has U+FFFD in place of each invalid sequence.
    lossy: bool = false,
};

const BlameMeta = struct { author: []const u8, author_date: []const u8, summary: []const u8, filename: []const u8 };

/// `author-time` (epoch seconds) and `author-tz` (`+hhmm`) as the ISO 8601 `%aI` shape `git_log` uses.
fn blameDate(arena: Allocator, time: []const u8, tz: []const u8) ![]const u8 {
    const secs = std.fmt.parseInt(i64, time, 10) catch return arena.dupe(u8, time);
    var off_min: i64 = 0;
    if (tz.len == 5 and (tz[0] == '+' or tz[0] == '-')) {
        const hh = std.fmt.parseInt(i64, tz[1..3], 10) catch 0;
        const mm = std.fmt.parseInt(i64, tz[3..5], 10) catch 0;
        off_min = (hh * 60 + mm) * (if (tz[0] == '-') @as(i64, -1) else 1);
    }
    const local: u64 = @intCast(@max(0, secs + off_min * 60));
    const es: std.time.epoch.EpochSeconds = .{ .secs = local };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    const sign: u8 = if (off_min < 0) '-' else '+';
    const abs: u64 = @intCast(@abs(off_min));
    return arena.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}{c}{d:0>2}:{d:0>2}", .{
        yd.year,              md.month.numeric(),      md.day_index + 1,
        ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
        sign,                 abs / 60,                abs % 60,
    });
}

/// git's C-quoting undone: a value that starts with `"` is `"..."` with `\"`, `\\`, `\a \b \t \n \v \f \r`
/// and 3-digit octal escapes (how `blame --porcelain` writes a `filename` with a non-ASCII or special
/// byte); anything else is verbatim. A malformed quoted value is returned as given.
fn cUnquote(arena: Allocator, v: []const u8) ![]const u8 {
    if (v.len < 2 or v[0] != '"' or v[v.len - 1] != '"') return arena.dupe(u8, v);
    const body = v[1 .. v.len - 1];
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        const c = body[i];
        if (c != '\\') {
            try out.append(arena, c);
            continue;
        }
        i += 1;
        if (i >= body.len) return arena.dupe(u8, v);
        const e = body[i];
        switch (e) {
            'a' => try out.append(arena, 7),
            'b' => try out.append(arena, 8),
            't' => try out.append(arena, 9),
            'n' => try out.append(arena, 10),
            'v' => try out.append(arena, 11),
            'f' => try out.append(arena, 12),
            'r' => try out.append(arena, 13),
            '"', '\\' => try out.append(arena, e),
            '0'...'3' => {
                if (i + 2 >= body.len) return arena.dupe(u8, v);
                const oct = std.fmt.parseInt(u8, body[i .. i + 3], 8) catch return arena.dupe(u8, v);
                try out.append(arena, oct);
                i += 2;
            },
            else => return arena.dupe(u8, v),
        }
    }
    return out.items;
}

/// `git blame --porcelain` over `-L start,end`. The porcelain form is read line by line: a header
/// `<sha> <orig_line> <final_line> [<group>]`, the commit's `author`/`summary`/`filename` lines (only
/// the first time that commit appears), then the content as the one line that starts with a TAB. No
/// metadata line starts with a TAB and none holds a newline, so file content cannot forge a header.
pub fn gitBlame(gpa: Allocator, io: Io, arena: Allocator, args: BlameArgs, cancel: ?proc.CancelCheck) !Outcome([]BlameEntry) {
    if (try validateRoot(gpa, io, arena, args.root)) |r| return .{ .refused = r };
    if (try checkPathEntries(gpa, io, args.root, &.{args.path}, true)) |bad|
        return .{ .refused = try refusedFmt(arena, "path '{s}': {s}", .{ bad.path, bad.reason }) };
    if (args.rev) |rv| if (try refuseRev(arena, "rev", rv)) |r| return .{ .refused = r };
    const ln = args.lines;
    if (ln.start == 0 or ln.end < ln.start) return .{ .refused = refusedStatic("lines must be 1-based with end >= start") };
    if (ln.end - ln.start >= max_blame_lines)
        return .{ .refused = try refusedFmt(arena, "lines spans {d} lines; the most one call blames is {d}", .{ @as(u64, ln.end) - ln.start + 1, max_blame_lines }) };

    // No `--end-of-options`: measured on git 2.47, `git blame` reads it as a revision ("bad revision
    // 'f'"). `rev` is refused when it starts with `-` above, and the path follows a `--`.
    const range = try arena.print("{d},{d}", .{ ln.start, ln.end });
    var git_args: std.ArrayList([]const u8) = .empty;
    defer git_args.deinit(gpa);
    try git_args.appendSlice(gpa, &.{ "blame", "--porcelain", "-L", range });
    if (args.rev) |rv| try git_args.append(gpa, rv);
    try git_args.appendSlice(gpa, &.{ "--", args.path });

    const r = try runGit(gpa, io, args.root, git_args.items, .read, default_timeout_s, cancel);
    defer r.deinit(gpa);
    if (!r.ok()) return .{ .refused = try refusedFmt(arena, "git blame failed: {s}", .{r.stderr}) };

    var metas: std.StringHashMapUnmanaged(BlameMeta) = .empty;
    defer metas.deinit(gpa);
    var out: std.ArrayList(BlameEntry) = .empty;
    var lines = std.mem.splitScalar(u8, r.stdout, '\n');
    const malformed = Outcome([]BlameEntry){ .refused = refusedStatic("git blame output is malformed") };
    while (lines.next()) |header| {
        if (header.len == 0) continue;
        var h = std.mem.tokenizeScalar(u8, header, ' ');
        const sha = h.next() orelse return malformed;
        const orig_line = std.fmt.parseInt(u32, h.next() orelse return malformed, 10) catch return malformed;
        const final_line = std.fmt.parseInt(u32, h.next() orelse return malformed, 10) catch return malformed;
        var author: ?[]const u8 = null;
        var mail: []const u8 = "";
        var time: []const u8 = "";
        var tz: []const u8 = "";
        var summary: ?[]const u8 = null;
        var filename: ?[]const u8 = null;
        var content: ?[]const u8 = null;
        while (lines.next()) |l| {
            if (l.len != 0 and l[0] == '\t') {
                content = l[1..];
                break;
            }
            if (std.mem.startsWith(u8, l, "author ")) {
                author = l["author ".len..];
            } else if (std.mem.startsWith(u8, l, "author-mail ")) {
                mail = l["author-mail ".len..];
            } else if (std.mem.startsWith(u8, l, "author-time ")) {
                time = l["author-time ".len..];
            } else if (std.mem.startsWith(u8, l, "author-tz ")) {
                tz = l["author-tz ".len..];
            } else if (std.mem.startsWith(u8, l, "summary ")) {
                summary = l["summary ".len..];
            } else if (std.mem.startsWith(u8, l, "filename ")) {
                filename = l["filename ".len..];
            }
        }
        const text = content orelse return malformed;
        if (author != null) {
            const who = if (mail.len != 0) try arena.print("{s} {s}", .{ author.?, mail }) else try arena.dupe(u8, author.?);
            try metas.put(gpa, try arena.dupe(u8, sha), .{
                .author = who,
                .author_date = try blameDate(arena, time, tz),
                .summary = try arena.dupe(u8, summary orelse ""),
                .filename = if (filename) |f| try cUnquote(arena, f) else try arena.dupe(u8, args.path),
            });
        }
        const meta = metas.get(sha) orelse return malformed;
        try out.append(arena, .{
            .line = final_line,
            .sha = try arena.dupe(u8, sha),
            .author = meta.author,
            .author_date = meta.author_date,
            .summary = meta.summary,
            .orig_path = meta.filename,
            .orig_line = orig_line,
            .content = try arena.dupe(u8, text),
        });
    }
    return .{ .ok = out.items };
}

pub const DiffArgs = struct {
    root: []const u8,
    from: ?[]const u8 = null,
    to: ?[]const u8 = null,
    staged: bool = false,
    paths: []const []const u8 = &.{},
    mode: enum { stat, patch } = .stat,
    max_bytes: u32 = 1 << 20,
};

pub const DiffFile = struct {
    path: []const u8,
    orig_path: ?[]const u8 = null,
    added: ?u32 = null,
    removed: ?u32 = null,
    binary: bool = false,
};

pub const DiffResult = struct {
    files: []const DiffFile,
    patch: ?[]const u8 = null,
    truncated: bool = false,
    /// The patch or a path was not valid UTF-8 (a Latin-1 file git classifies as text reaches the patch
    /// as its raw bytes) and has U+FFFD in place of each invalid sequence; false on valid UTF-8. The
    /// exact bytes of a file are `git_show` `mode: file`.
    lossy: bool = false,
};

pub fn gitDiff(gpa: Allocator, io: Io, arena: Allocator, args: DiffArgs, cancel: ?proc.CancelCheck) !Outcome(DiffResult) {
    if (try validateRoot(gpa, io, arena, args.root)) |r| return .{ .refused = r };
    if (try checkPathEntries(gpa, io, args.root, args.paths, false)) |bad|
        return .{ .refused = try refusedFmt(arena, "paths entry '{s}': {s}", .{ bad.path, bad.reason }) };
    if (args.staged and (args.from != null or args.to != null))
        return .{ .refused = refusedStatic("staged cannot be combined with from/to") };
    if (args.from) |f| if (try refuseRev(arena, "from", f)) |r| return .{ .refused = r };
    if (args.to) |t| if (try refuseRev(arena, "to", t)) |r| return .{ .refused = r };

    var git_args: std.ArrayList([]const u8) = .empty;
    defer git_args.deinit(gpa);
    try git_args.append(gpa, "diff");
    if (args.staged) try git_args.append(gpa, "--staged");
    try git_args.append(gpa, "--end-of-options");
    if (args.from) |f| try git_args.append(gpa, f);
    if (args.to) |t| try git_args.append(gpa, t);
    if (args.paths.len != 0) {
        try git_args.append(gpa, "--");
        try git_args.appendSlice(gpa, args.paths);
    }

    // Stat summary first, always, cheap and used for `files` regardless of `mode`.
    var stat_args: std.ArrayList([]const u8) = .empty;
    defer stat_args.deinit(gpa);
    try stat_args.appendSlice(gpa, git_args.items);
    // `-z`: paths verbatim, never C-quoted (without it git prints a non-ASCII name as
    // `"caf\303\251.txt"`, quotes included), and a rename as its own two paths.
    try stat_args.insertSlice(gpa, 1, &.{ "--numstat", "-z" });
    const stat_r = try runGit(gpa, io, args.root, stat_args.items, .read, default_timeout_s, cancel);
    defer stat_r.deinit(gpa);
    if (!stat_r.ok()) return .{ .refused = try refusedFmt(arena, "git diff failed: {s}", .{stat_r.stderr}) };

    const files = try parseNumstatZ(arena, stat_r.stdout);

    var patch: ?[]const u8 = null;
    var truncated = false;
    if (args.mode == .patch) {
        const capped = try runCapped(gpa, io, arena, args.root, git_args.items, args.max_bytes, cancel);
        switch (capped) {
            .failed => |stderr| return .{ .refused = try refusedFmt(arena, "git diff failed: {s}", .{stderr}) },
            .ok => |c| {
                const cut = textCut(c.raw, c.more, args.max_bytes);
                patch = cut.bytes;
                truncated = cut.truncated;
            },
        }
    }

    return .{ .ok = .{ .files = files, .patch = patch, .truncated = truncated } };
}

/// `git diff --numstat -z`: `<added>\t<removed>\t<path>\0` per file, or for a rename
/// `<added>\t<removed>\t\0<old>\0<new>\0`; a binary file's counts are `-`. Arena-owned.
fn parseNumstatZ(arena: Allocator, output: []const u8) ![]const DiffFile {
    var files: std.ArrayList(DiffFile) = .empty;
    var it = std.mem.splitScalar(u8, output, 0);
    while (it.next()) |tok| {
        if (tok.len == 0) continue;
        var fields = std.mem.splitScalar(u8, tok, '\t');
        const added_s = fields.next() orelse continue;
        const removed_s = fields.next() orelse continue;
        const rest = fields.rest();
        var orig_path: ?[]const u8 = null;
        const path = if (rest.len != 0) rest else blk: {
            orig_path = try arena.dupe(u8, it.next() orelse continue);
            break :blk it.next() orelse continue;
        };
        const binary = std.mem.eql(u8, added_s, "-");
        try files.append(arena, .{
            .path = try arena.dupe(u8, path),
            .orig_path = orig_path,
            .added = if (binary) null else std.fmt.parseInt(u32, added_s, 10) catch null,
            .removed = if (binary) null else std.fmt.parseInt(u32, removed_s, 10) catch null,
            .binary = binary,
        });
    }
    return files.items;
}

pub const ShowArgs = struct {
    root: []const u8,
    rev: []const u8,
    mode: enum { stat, patch, file } = .stat,
    path: ?[]const u8 = null,
    max_bytes: u32 = 1 << 20,
};

pub const ShowResult = struct {
    sha: []const u8,
    author: []const u8,
    author_date: []const u8,
    subject: []const u8,
    /// `mode: stat`: the commit's files, as `git_diff` reports them (`--numstat -z`, paths verbatim).
    stat: ?[]const DiffFile = null,
    patch: ?[]const u8 = null,
    /// `mode: file` only: the file's bytes, always a JSON string, carried as `encoding` says.
    file: ?[]const u8 = null,
    /// `mode: file` only: `utf8` when `file` is the bytes themselves, `base64` (RFC 4648 s4, standard
    /// alphabet, padded) when the bytes are not valid UTF-8 (`fileContent`).
    encoding: ?mcp.Encoding = null,
    truncated: bool = false,
    /// The author, subject, stat or patch was not valid UTF-8 and has U+FFFD in place of each invalid
    /// sequence; false on valid UTF-8. `file` is never lossy: see `encoding`.
    lossy: bool = false,
};

pub fn gitShow(gpa: Allocator, io: Io, arena: Allocator, args: ShowArgs, cancel: ?proc.CancelCheck) !Outcome(ShowResult) {
    if (try validateRoot(gpa, io, arena, args.root)) |r| return .{ .refused = r };
    if (args.mode == .file and args.path == null) return .{ .refused = refusedStatic("mode:file requires path") };
    if (args.path) |p| if (try checkPathEntry(gpa, io, args.root, p, false)) |reason|
        return .{ .refused = try refusedFmt(arena, "path '{s}': {s}", .{ p, reason }) };
    if (try refuseRev(arena, "rev", args.rev)) |r| return .{ .refused = r };

    const meta_fmt = "%H%x00%an <%ae>%x00%aI%x00%s";
    const meta_r = try runGit(gpa, io, args.root, &.{ "show", "-s", "-z", "--format=" ++ meta_fmt, "--end-of-options", args.rev }, .read, default_timeout_s, cancel);
    defer meta_r.deinit(gpa);
    if (!meta_r.ok()) return .{ .refused = try refusedFmt(arena, "git show failed: {s}", .{meta_r.stderr}) };
    var mfields = std.mem.splitScalar(u8, meta_r.stdout, 0);
    const sha = try arena.dupe(u8, mfields.next() orelse "");
    const author = try arena.dupe(u8, mfields.next() orelse "");
    const date = try arena.dupe(u8, mfields.next() orelse "");
    const subject = try arena.dupe(u8, mfields.next() orelse "");

    var result: ShowResult = .{ .sha = sha, .author = author, .author_date = date, .subject = subject };

    switch (args.mode) {
        .stat => {
            const r = try runGit(gpa, io, args.root, &.{ "show", "--numstat", "-z", "--format=", "--end-of-options", args.rev }, .read, default_timeout_s, cancel);
            defer r.deinit(gpa);
            if (!r.ok()) return .{ .refused = try refusedFmt(arena, "git show failed: {s}", .{r.stderr}) };
            result.stat = try parseNumstatZ(arena, r.stdout);
        },
        .patch => switch (try runCapped(gpa, io, arena, args.root, &.{ "show", "--format=", "--end-of-options", args.rev }, args.max_bytes, cancel)) {
            .failed => |stderr| return .{ .refused = try refusedFmt(arena, "git show failed: {s}", .{stderr}) },
            .ok => |c| {
                const cut = textCut(c.raw, c.more, args.max_bytes);
                result.patch = cut.bytes;
                result.truncated = cut.truncated;
            },
        },
        .file => {
            const spec = try gpa.print("{s}:{s}", .{ args.rev, args.path.? });
            defer gpa.free(spec);
            switch (try runCapped(gpa, io, arena, args.root, &.{ "show", "--end-of-options", spec }, args.max_bytes, cancel)) {
                .failed => |stderr| return .{ .refused = try refusedFmt(arena, "git show failed: {s}", .{stderr}) },
                .ok => |c| {
                    const content = try fileContent(arena, c.raw, c.more, args.max_bytes);
                    result.file = content.text;
                    result.encoding = content.encoding;
                    result.truncated = content.truncated;
                },
            }
        },
    }
    return .{ .ok = result };
}

pub const RevParseArgs = struct { root: []const u8, revs: []const []const u8 };
pub const RevParseEntry = struct { rev: []const u8, sha: ?[]const u8 };

pub fn gitRevParse(gpa: Allocator, io: Io, arena: Allocator, args: RevParseArgs, cancel: ?proc.CancelCheck) !Outcome([]RevParseEntry) {
    if (try validateRoot(gpa, io, arena, args.root)) |r| return .{ .refused = r };
    for (args.revs) |rev| if (try refuseRev(arena, "revs entry", rev)) |r| return .{ .refused = r };
    var out = try arena.alloc(RevParseEntry, args.revs.len);
    for (args.revs, 0..) |rev, i| {
        const r = try runGit(gpa, io, args.root, &.{ "rev-parse", "--verify", "-q", "--end-of-options", rev }, .read, default_timeout_s, cancel);
        defer r.deinit(gpa);
        const sha = std.mem.trim(u8, r.stdout, " \t\r\n");
        out[i] = .{ .rev = try arena.dupe(u8, rev), .sha = if (r.ok() and sha.len != 0) try arena.dupe(u8, sha) else null };
    }
    return .{ .ok = out };
}

pub const BranchListArgs = struct { root: []const u8, remote: bool = false };
/// `lossy`: a ref name holding bytes that are not UTF-8 (git's ref-name rules allow them) has U+FFFD
/// in place of each invalid sequence.
pub const BranchEntry = struct { name: []const u8, sha: []const u8, upstream: ?[]const u8, ahead: u32, behind: u32, lossy: bool = false };

pub fn gitBranchList(gpa: Allocator, io: Io, arena: Allocator, args: BranchListArgs, cancel: ?proc.CancelCheck) !Outcome([]BranchEntry) {
    if (try validateRoot(gpa, io, arena, args.root)) |r| return .{ .refused = r };
    // A ref name cannot hold a control character, so `%00` between fields is unambiguous.
    const fmt = "%(refname:short)%00%(objectname)%00%(upstream:short)%00%(upstream:track)";
    var git_args: std.ArrayList([]const u8) = .empty;
    defer git_args.deinit(gpa);
    try git_args.appendSlice(gpa, &.{ "for-each-ref", "--format=" ++ fmt });
    try git_args.append(gpa, if (args.remote) "refs/remotes" else "refs/heads");
    const r = try runGit(gpa, io, args.root, git_args.items, .read, default_timeout_s, cancel);
    defer r.deinit(gpa);
    if (!r.ok()) return .{ .refused = try refusedFmt(arena, "git for-each-ref failed: {s}", .{r.stderr}) };

    var out: std.ArrayList(BranchEntry) = .empty;
    var lines = std.mem.splitScalar(u8, r.stdout, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var f = std.mem.splitScalar(u8, line, 0);
        const name = f.next() orelse continue;
        const sha = f.next() orelse continue;
        const upstream_raw = f.next() orelse "";
        const track = f.next() orelse "";
        var ahead: u32 = 0;
        var behind: u32 = 0;
        // track looks like "[ahead 2, behind 1]", "[ahead 2]", "[behind 1]", or "" / "[gone]"
        if (std.mem.find(u8, track, "ahead ")) |ai| {
            var it = std.mem.tokenizeAny(u8, track[ai + "ahead ".len ..], ", ]");
            if (it.next()) |n| ahead = std.fmt.parseInt(u32, n, 10) catch 0;
        }
        if (std.mem.find(u8, track, "behind ")) |bi| {
            var it = std.mem.tokenizeAny(u8, track[bi + "behind ".len ..], ", ]");
            if (it.next()) |n| behind = std.fmt.parseInt(u32, n, 10) catch 0;
        }
        try out.append(arena, .{
            .name = try arena.dupe(u8, name),
            .sha = try arena.dupe(u8, sha),
            .upstream = if (upstream_raw.len != 0) try arena.dupe(u8, upstream_raw) else null,
            .ahead = ahead,
            .behind = behind,
        });
    }
    return .{ .ok = out.items };
}

pub const WorktreeListArgs = struct { root: []const u8 };
/// `lossy`: the path or branch was not valid UTF-8 and has U+FFFD in place of each invalid sequence.
pub const WorktreeEntry = struct { path: []const u8, head: ?[]const u8, branch: ?[]const u8, locked: bool, prunable: bool, lossy: bool = false };

pub fn gitWorktreeList(gpa: Allocator, io: Io, arena: Allocator, args: WorktreeListArgs, cancel: ?proc.CancelCheck) !Outcome([]WorktreeEntry) {
    if (try validateRoot(gpa, io, arena, args.root)) |r| return .{ .refused = r };
    const r = try runGit(gpa, io, args.root, &.{ "worktree", "list", "--porcelain", "-z" }, .read, default_timeout_s, cancel);
    defer r.deinit(gpa);
    if (!r.ok()) return .{ .refused = try refusedFmt(arena, "git worktree list failed: {s}", .{r.stderr}) };

    var out: std.ArrayList(WorktreeEntry) = .empty;
    var cur: WorktreeEntry = .{ .path = "", .head = null, .branch = null, .locked = false, .prunable = false };
    var have_entry = false;
    // `-z`: every field ends in a NUL and a record in one more, so a path holding a newline stays one field.
    var lines = std.mem.splitScalar(u8, r.stdout, 0);
    while (lines.next()) |line| {
        if (line.len == 0) {
            if (have_entry) {
                try out.append(arena, cur);
                have_entry = false;
                cur = .{ .path = "", .head = null, .branch = null, .locked = false, .prunable = false };
            }
            continue;
        }
        if (std.mem.startsWith(u8, line, "worktree ")) {
            cur.path = try arena.dupe(u8, line["worktree ".len..]);
            have_entry = true;
        } else if (std.mem.startsWith(u8, line, "HEAD ")) {
            cur.head = try arena.dupe(u8, line["HEAD ".len..]);
        } else if (std.mem.startsWith(u8, line, "branch ")) {
            cur.branch = try arena.dupe(u8, line["branch ".len..]);
        } else if (std.mem.eql(u8, line, "locked") or std.mem.startsWith(u8, line, "locked ")) {
            cur.locked = true;
        } else if (std.mem.eql(u8, line, "prunable") or std.mem.startsWith(u8, line, "prunable ")) {
            cur.prunable = true;
        }
    }
    if (have_entry) try out.append(arena, cur);
    return .{ .ok = out.items };
}

pub const MergeBaseArgs = struct { root: []const u8, a: []const u8, b: []const u8 };
pub const MergeBaseResult = struct { merge_base: ?[]const u8, a_is_ancestor_of_b: bool, b_is_ancestor_of_a: bool };

pub fn gitMergeBase(gpa: Allocator, io: Io, arena: Allocator, args: MergeBaseArgs, cancel: ?proc.CancelCheck) !Outcome(MergeBaseResult) {
    if (try validateRoot(gpa, io, arena, args.root)) |r| return .{ .refused = r };
    if (try refuseRev(arena, "a", args.a)) |r| return .{ .refused = r };
    if (try refuseRev(arena, "b", args.b)) |r| return .{ .refused = r };
    // Exit 1 is git's answer "no merge base" / "not an ancestor"; any other status (128 for a rev that
    // does not resolve) is the call failing, not an answer.
    const mb = try runGit(gpa, io, args.root, &.{ "merge-base", "--end-of-options", args.a, args.b }, .read, default_timeout_s, cancel);
    defer mb.deinit(gpa);
    if (!mb.ok() and !mb.exitedWith(1)) return .{ .refused = try refusedFmt(arena, "git merge-base failed: {s}", .{mb.stderr}) };
    const merge_base: ?[]const u8 = if (mb.ok()) try arena.dupe(u8, std.mem.trim(u8, mb.stdout, " \t\r\n")) else null;

    const a_anc = try runGit(gpa, io, args.root, &.{ "merge-base", "--is-ancestor", "--end-of-options", args.a, args.b }, .read, default_timeout_s, cancel);
    defer a_anc.deinit(gpa);
    if (!a_anc.ok() and !a_anc.exitedWith(1)) return .{ .refused = try refusedFmt(arena, "git merge-base failed: {s}", .{a_anc.stderr}) };
    const b_anc = try runGit(gpa, io, args.root, &.{ "merge-base", "--is-ancestor", "--end-of-options", args.b, args.a }, .read, default_timeout_s, cancel);
    defer b_anc.deinit(gpa);
    if (!b_anc.ok() and !b_anc.exitedWith(1)) return .{ .refused = try refusedFmt(arena, "git merge-base failed: {s}", .{b_anc.stderr}) };

    return .{ .ok = .{
        .merge_base = merge_base,
        .a_is_ancestor_of_b = a_anc.ok(),
        .b_is_ancestor_of_a = b_anc.ok(),
    } };
}

// ── writes ─────────────────────────────────────────────────────────────────────────────────────────

/// Every path the index at `index_file` (the default index when null) changes relative to HEAD.
/// `--no-renames` is load-bearing: with rename detection a staged deletion of `old` plus an added
/// `new` of similar content collapse into the single name `new`, so an asserted `paths = [new]` would
/// pass while the deletion rode along.
fn stagedPaths(gpa: Allocator, io: Io, root_abs: []const u8, index_file: ?[]const u8) !std.ArrayList([]const u8) {
    const r = try runGitOpts(gpa, io, root_abs, &.{ "diff", "--cached", "--no-renames", "--name-only", "-z" }, .{ .index_file = index_file });
    defer r.deinit(gpa);
    if (r.timedOut()) return error.Timeout;
    if (!r.ok()) return error.GitDiffFailed;
    return splitZOwned(gpa, r.stdout);
}

/// A `-z` name list as gpa-owned strings (free with `freeOwnedStrings`).
fn splitZOwned(gpa: Allocator, text: []const u8) !std.ArrayList([]const u8) {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer freeOwnedStrings(gpa, &out);
    var it = std.mem.splitScalar(u8, text, 0);
    while (it.next()) |p| {
        if (p.len == 0) continue;
        const owned = try gpa.dupe(u8, p);
        out.append(gpa, owned) catch |e| {
            gpa.free(owned);
            return e;
        };
    }
    return out;
}

fn freeOwnedStrings(gpa: Allocator, list: *std.ArrayList([]const u8)) void {
    for (list.items) |s| gpa.free(s);
    list.deinit(gpa);
}

pub const AddArgs = struct { root: []const u8, paths: []const []const u8 };
/// `lossy`: a staged path that is not valid UTF-8 (every staged path is listed, not only `paths`) has
/// U+FFFD in place of each invalid sequence.
pub const StagedEntry = struct { path: []const u8, index: u8, lossy: bool = false };

/// The entries the index stages, read from the same porcelain-v2 parse `git_status` uses. Untracked
/// (`?`) and unmerged (`U`) entries are not staged changes. A failed status is a refusal, never `[]`.
fn stagedEntries(gpa: Allocator, arena: Allocator, io: Io, root_abs: []const u8) !Outcome([]StagedEntry) {
    // `--no-renames` for the same reason as `stagedPaths`: a staged deletion is its own entry.
    const r = try runGit(gpa, io, root_abs, &.{ "status", "--porcelain=v2", "--no-renames", "-z" }, .read, default_timeout_s, null);
    defer r.deinit(gpa);
    if (!r.ok()) return .{ .refused = try refusedFmt(arena, "git status failed: {s}", .{r.stderr}) };
    const status = try parseStatusZ(arena, r.stdout);
    var out: std.ArrayList(StagedEntry) = .empty;
    for (status.entries) |e| {
        if (e.index == '.' or e.index == '?' or e.index == 'U') continue;
        try out.append(arena, .{ .path = e.path, .index = e.index });
    }
    return .{ .ok = out.items };
}

pub fn gitAdd(gpa: Allocator, io: Io, arena: Allocator, args: AddArgs) !Outcome([]StagedEntry) {
    if (try validateRoot(gpa, io, arena, args.root)) |r| return .{ .refused = r };
    if (args.paths.len == 0) return .{ .refused = refusedStatic("paths must be non-empty") };
    for (args.paths) |p| if (std.mem.eql(u8, p, ".")) return .{ .refused = refusedStatic("refusing to add '.'") };
    if (try checkPathEntries(gpa, io, args.root, args.paths, true)) |bad|
        return .{ .refused = try refusedFmt(arena, "paths entry '{s}': {s}", .{ bad.path, bad.reason }) };

    // "a path neither present nor tracked": verified up front, per-entry, before staging anything.
    for (args.paths) |p| {
        const joined = try Io.Dir.path.join(gpa, &.{ args.root, p });
        defer gpa.free(joined);
        const exists = platform.fileExists(io, joined);
        if (!exists) {
            const tracked = try runGit(gpa, io, args.root, &.{ "ls-files", "--error-unmatch", "--", p }, .read, default_timeout_s, null);
            defer tracked.deinit(gpa);
            if (!tracked.ok()) return .{ .refused = try refusedFmt(arena, "'{s}' is neither present nor tracked", .{p}) };
        }
    }

    var git_args: std.ArrayList([]const u8) = .empty;
    defer git_args.deinit(gpa);
    try git_args.appendSlice(gpa, &.{"add"});
    try git_args.append(gpa, "--");
    try git_args.appendSlice(gpa, args.paths);
    const r = try runGit(gpa, io, args.root, git_args.items, .write, default_timeout_s, null);
    defer r.deinit(gpa);
    if (!r.ok()) return .{ .refused = try refusedFmt(arena, "git add failed: {s}", .{r.stderr}) };

    return stagedEntries(gpa, arena, io, args.root);
}

pub const UnstageArgs = struct { root: []const u8, paths: []const []const u8 };

pub fn gitUnstage(gpa: Allocator, io: Io, arena: Allocator, args: UnstageArgs) !Outcome([]StagedEntry) {
    if (try validateRoot(gpa, io, arena, args.root)) |r| return .{ .refused = r };
    if (args.paths.len == 0) return .{ .refused = refusedStatic("paths must be non-empty") };
    for (args.paths) |p| if (std.mem.eql(u8, p, ".")) return .{ .refused = refusedStatic("refusing to unstage '.'") };
    if (try checkPathEntries(gpa, io, args.root, args.paths, false)) |bad|
        return .{ .refused = try refusedFmt(arena, "paths entry '{s}': {s}", .{ bad.path, bad.reason }) };

    var git_args: std.ArrayList([]const u8) = .empty;
    defer git_args.deinit(gpa);
    try git_args.appendSlice(gpa, &.{ "restore", "--staged", "--" });
    try git_args.appendSlice(gpa, args.paths);
    const r = try runGit(gpa, io, args.root, git_args.items, .write, default_timeout_s, null);
    defer r.deinit(gpa);
    if (!r.ok()) return .{ .refused = try refusedFmt(arena, "git restore --staged failed: {s}", .{r.stderr}) };

    return stagedEntries(gpa, arena, io, args.root);
}

/// `entry` under `root_abs`, resolved through its parent chain (the entry's own final component is
/// never followed: `git rm` and `git mv` act on the directory entry, which lives inside root even
/// when it is a symlink), as a refusal reason when that real path is not inside the root's real path.
/// Docs/server.md "Paths": confinement is checked on real paths.
fn entryEscapesRoot(gpa: Allocator, io: Io, root_abs: []const u8, entry: []const u8) !?[]const u8 {
    const joined = try Io.Dir.path.join(gpa, &.{ root_abs, entry });
    defer gpa.free(joined);
    const resolved = roots.resolveForContainment(io, gpa, joined) catch |e| switch (e) {
        error.DotDotSegment => return "a paths entry must not contain a '..' segment",
        else => return e,
    };
    defer gpa.free(resolved);
    const real_root = try roots.resolveRoot(io, gpa, root_abs);
    defer gpa.free(real_root);
    if (!roots.isWithinOrEqual(real_root, resolved)) return "its real path is outside the root";
    return null;
}

/// Whether `path` is tracked (a literal pathspec; a directory prefix of tracked files counts).
fn isTracked(gpa: Allocator, io: Io, root_abs: []const u8, path: []const u8) !bool {
    const r = try runGit(gpa, io, root_abs, &.{ "ls-files", "--error-unmatch", "--", path }, .read, default_timeout_s, null);
    defer r.deinit(gpa);
    return r.ok();
}

pub const RmArgs = struct { root: []const u8, paths: []const []const u8 };

pub fn gitRm(gpa: Allocator, io: Io, arena: Allocator, args: RmArgs) !Outcome([]StagedEntry) {
    if (try validateRoot(gpa, io, arena, args.root)) |r| return .{ .refused = r };
    if (args.paths.len == 0) return .{ .refused = refusedStatic("paths must be non-empty") };
    for (args.paths) |p| if (std.mem.eql(u8, p, ".")) return .{ .refused = refusedStatic("refusing to remove '.'") };
    if (try checkPathEntries(gpa, io, args.root, args.paths, true)) |bad|
        return .{ .refused = try refusedFmt(arena, "paths entry '{s}': {s}", .{ bad.path, bad.reason }) };
    for (args.paths) |p| {
        if (try entryEscapesRoot(gpa, io, args.root, p)) |reason|
            return .{ .refused = try refusedFmt(arena, "paths entry '{s}': {s}", .{ p, reason }) };
        if (!try isTracked(gpa, io, args.root, p))
            return .{ .refused = try refusedFmt(arena, "'{s}' is not tracked", .{p}) };
    }

    // No `-f`, `-r` or `--cached`: git's own refusal of a modified work tree file or a staged change
    // stands, and it checks every path before removing any.
    var git_args: std.ArrayList([]const u8) = .empty;
    defer git_args.deinit(gpa);
    try git_args.appendSlice(gpa, &.{ "rm", "-q", "--" });
    try git_args.appendSlice(gpa, args.paths);
    const r = try runGit(gpa, io, args.root, git_args.items, .write, default_timeout_s, null);
    defer r.deinit(gpa);
    if (!r.ok()) return .{ .refused = try refusedFmt(arena, "git rm failed: {s}", .{r.stderr}) };

    return stagedEntries(gpa, arena, io, args.root);
}

/// `from` and `to` name one existing file (`same_file`, by identity) and differ only in letter case.
fn isCaseOnlyRename(from: []const u8, to: []const u8, same_file: bool) bool {
    return same_file and !std.mem.eql(u8, from, to) and std.ascii.eqlIgnoreCase(from, to);
}

pub const MvArgs = struct { root: []const u8, from: []const u8, to: []const u8 };

pub fn gitMv(gpa: Allocator, io: Io, arena: Allocator, args: MvArgs) !Outcome([]StagedEntry) {
    if (try validateRoot(gpa, io, arena, args.root)) |r| return .{ .refused = r };
    const names = [_]struct { label: []const u8, path: []const u8 }{
        .{ .label = "from", .path = args.from },
        .{ .label = "to", .path = args.to },
    };
    for (names) |n| {
        if (std.mem.eql(u8, n.path, ".")) return .{ .refused = try refusedFmt(arena, "{s}: refusing '.'", .{n.label}) };
        // A directory `from` is allowed (git moves the tracked directory); `to` never names one, as
        // an existing `to` is refused below.
        if (try checkPathEntry(gpa, io, args.root, n.path, false)) |reason|
            return .{ .refused = try refusedFmt(arena, "{s} '{s}': {s}", .{ n.label, n.path, reason }) };
        if (try entryEscapesRoot(gpa, io, args.root, n.path)) |reason|
            return .{ .refused = try refusedFmt(arena, "{s} '{s}': {s}", .{ n.label, n.path, reason }) };
    }
    if (std.mem.eql(u8, args.from, args.to)) return .{ .refused = refusedStatic("from and to are the same path") };
    if (args.to[args.to.len - 1] == '/' or args.to[args.to.len - 1] == '\\')
        return .{ .refused = refusedStatic("to must not end in a separator (name the new file or directory itself)") };
    if (!try isTracked(gpa, io, args.root, args.from))
        return .{ .refused = try refusedFmt(arena, "'{s}' is not tracked", .{args.from}) };

    const to_abs = try Io.Dir.path.join(gpa, &.{ args.root, args.to });
    defer gpa.free(to_abs);
    // Any existing entry, a dangling symlink included (git would move `from` INTO an existing
    // directory, which is not what a caller naming a new path means).
    if (Io.Dir.cwd().statFile(io, to_abs, .{ .follow_symlinks = false })) |to_st| {
        // On a case-insensitive filesystem a case-only rename finds `from` itself at `to`: the same
        // file, so not an existing destination.
        const from_abs = try Io.Dir.path.join(gpa, &.{ args.root, args.from });
        defer gpa.free(from_abs);
        const from_st = Io.Dir.cwd().statFile(io, from_abs, .{ .follow_symlinks = false }) catch null;
        const same = from_st != null and from_st.?.inode == to_st.inode and from_st.?.kind == to_st.kind;
        if (!isCaseOnlyRename(args.from, args.to, same))
            return .{ .refused = try refusedFmt(arena, "to '{s}' already exists", .{args.to}) };
    } else |e| switch (e) {
        error.FileNotFound, error.NotDir => {},
        else => return e,
    }
    // The parent directory is never created: a typo'd directory would otherwise silently become one.
    if (Io.Dir.path.dirname(to_abs)) |parent| {
        const pst = Io.Dir.cwd().statFile(io, parent, .{}) catch |e| switch (e) {
            error.FileNotFound, error.NotDir => return .{ .refused = try refusedFmt(arena, "the parent directory of to '{s}' does not exist (it is not created)", .{args.to}) },
            else => return e,
        };
        if (pst.kind != .directory) return .{ .refused = try refusedFmt(arena, "the parent of to '{s}' is not a directory", .{args.to}) };
    }

    const r = try runGit(gpa, io, args.root, &.{ "mv", "--", args.from, args.to }, .write, default_timeout_s, null);
    defer r.deinit(gpa);
    if (!r.ok()) return .{ .refused = try refusedFmt(arena, "git mv failed: {s}", .{r.stderr}) };

    return stagedEntries(gpa, arena, io, args.root);
}

pub const CommitArgs = struct { root: []const u8, message: []const u8, paths: []const []const u8 };
/// `lossy`: the branch name was not valid UTF-8 and has U+FFFD in place of each invalid sequence
/// (`paths` are the caller's own, and JSON strings are always UTF-8).
///
/// `leftover_lock` and `leftover_lock_error`: the commit is done but its `index.lock` could not be removed;
/// the path to delete by hand, and why the delete failed. Null on a clean exit.
pub const CommitResult = struct {
    sha: []const u8,
    branch: ?[]const u8,
    paths: []const []const u8,
    lossy: bool = false,
    leftover_lock: ?[]const u8 = null,
    leftover_lock_error: ?[]const u8 = null,
};

/// A trailer key is present in `message` iff some line reads `<Key>:` with the key matched the way
/// git's own trailer parser matches it: case-insensitively, and with whitespace allowed before the
/// colon (`Co-authored-by: …` and `Co-Authored-By : …` are both the `Co-Authored-By` trailer). The
/// line must start with the key; an indented line is a continuation, not a trailer. Deliberately
/// anywhere in the message (not full trailer-block detection): the job is refusing a KNOWN-forbidden
/// key a harness prompt might append, not validating trailer syntax.
fn messageHasTrailer(message: []const u8, key: []const u8) bool {
    const want = std.mem.trim(u8, key, " \t");
    if (want.len == 0) return false;
    var lines = std.mem.splitScalar(u8, message, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        const line_key = std.mem.trimEnd(u8, line[0..colon], " \t");
        if (std.ascii.eqlIgnoreCase(line_key, want)) return true;
    }
    return false;
}

pub fn gitCommit(gpa: Allocator, io: Io, arena: Allocator, args: CommitArgs) !Outcome(CommitResult) {
    return gitCommitBounded(gpa, io, arena, args, .{});
}

/// Seams `gitCommit` fixes and tests move.
/// Test-only fault injection; an empty struct outside tests, so production carries no seam.
const Inject = if (builtin.is_test) struct {
    /// Raised right after `git commit` ran, standing in for a failing read after the commit landed.
    post_commit_fault: ?anyerror = null,
    /// Raised by the index publish on the post-landing error path.
    publish_fault: ?anyerror = null,
    /// Raised in place of removing the index lock once the call is done.
    lock_delete_fault: ?anyerror = null,
} else struct {};

const CommitOpts = struct {
    /// The bound on the `git commit` invocation itself (tests exercise the timeout path with a short
    /// one, and bound a regression that would otherwise block forever).
    timeout_s: f64 = commit_timeout_s,
    inject: Inject = .{},
};

fn gitCommitBounded(gpa: Allocator, io: Io, arena: Allocator, args: CommitArgs, opts: CommitOpts) !Outcome(CommitResult) {
    if (try validateRoot(gpa, io, arena, args.root)) |r| return .{ .refused = r };
    if (args.message.len == 0) return .{ .refused = refusedStatic("message must not be empty") };
    if (args.paths.len == 0) return .{ .refused = refusedStatic("paths must be non-empty") };
    if (try checkPathEntries(gpa, io, args.root, args.paths, true)) |bad|
        return .{ .refused = try refusedFmt(arena, "paths entry '{s}': {s}", .{ bad.path, bad.reason }) };

    if (try refuseTrailers(gpa, io, arena, args.root, args.message)) |r| return .{ .refused = r };

    // ── The private index, under the real index's lock ──
    // Staging, the assertion and the commit all run against a PRIVATE copy of the index
    // (`GIT_INDEX_FILE`) while this call holds the real index's `index.lock`, exactly the lock
    // every git that stages or commits through that index takes. So between the assertion and the
    // commit -- a window that includes every hook's run time, because a plain `git commit` releases
    // the index lock before running pre-commit -- no other process can stage a file that then rides
    // along: its `git add` fails on the lock instead. This is the shape git's own
    // `commit --only <paths>` uses. Hooks still run, and inherit `GIT_INDEX_FILE`, so a hook that
    // stages (a formatter) stages into the commit, which the post-commit check below reports.
    const index_path = blk: {
        const r = try runGit(gpa, io, args.root, &.{ "rev-parse", "--path-format=absolute", "--git-path", "index" }, .read, default_timeout_s, null);
        defer r.deinit(gpa);
        const p = std.mem.trim(u8, r.stdout, " \t\r\n");
        if (!r.ok() or !Io.Dir.path.isAbsolute(p))
            return .{ .refused = try refusedFmt(arena, "cannot locate this work tree's index: {s}", .{r.stderr}) };
        break :blk try arena.dupe(u8, p);
    };
    const lock_path = try arena.print("{s}.lock", .{index_path});
    const private_path = try arena.print("{s}.workbench-commit", .{index_path});
    const private_lock_path = try arena.print("{s}.lock", .{private_path});
    const message_path = try arena.print("{s}.workbench-commit-msg", .{index_path});

    const cwd = Io.Dir.cwd();
    const lock_file = cwd.createFile(io, lock_path, .{ .exclusive = true }) catch |e| switch (e) {
        error.PathAlreadyExists => return .{ .refused = try refusedFmt(
            arena,
            "'{s}' exists: another git process is using this index (if none is running, a crashed one left the lock; remove it)",
            .{lock_path},
        ) },
        else => return e,
    };
    lock_file.close(io);

    const outcome = commitUnderLock(gpa, io, arena, args, opts, index_path, private_path, private_lock_path, message_path) catch |e| {
        // The call ends in an error either way; a lock that cannot then be removed must still be said.
        if (removeIndexLock(io, lock_path, opts)) |lock_err| return .{ .refused = try refusedFmt(
            arena,
            "{s}; and the index lock '{s}' could not be removed ({s}): delete it by hand",
            .{ @errorName(e), lock_path, @errorName(lock_err) },
        ) };
        return e;
    };
    if (removeIndexLock(io, lock_path, opts)) |lock_err| return switch (outcome) {
        .ok => |r| blk: {
            var with_lock = r;
            with_lock.leftover_lock = lock_path;
            with_lock.leftover_lock_error = @errorName(lock_err);
            break :blk .{ .ok = with_lock };
        },
        .refused => |r| .{ .refused = .{
            .detail = try arena.print("{s}; the index lock '{s}' could not be removed ({s}): delete it by hand", .{ r.detail, lock_path, @errorName(lock_err) }),
            .lossy = r.lossy,
        } },
    };
    return outcome;
}

/// Removes the index lock this call took; the error when that fails (a missing lock is gone, not an error).
fn removeIndexLock(io: Io, lock_path: []const u8, opts: CommitOpts) ?anyerror {
    if (builtin.is_test) if (opts.inject.lock_delete_fault) |e| return e;
    Io.Dir.cwd().deleteFile(io, lock_path) catch |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    };
    return null;
}

/// Everything after the real index's lock is held; the caller removes the lock whatever this returns.
fn commitUnderLock(
    gpa: Allocator,
    io: Io,
    arena: Allocator,
    args: CommitArgs,
    opts: CommitOpts,
    index_path: []const u8,
    private_path: []const u8,
    private_lock_path: []const u8,
    message_path: []const u8,
) !Outcome(CommitResult) {
    const cwd = Io.Dir.cwd();

    // A leftover private index from a crashed call is stale by definition; start from the real one.
    for ([_][]const u8{ private_path, private_lock_path, message_path }) |p| cwd.deleteFile(io, p) catch |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    };
    defer for ([_][]const u8{ private_path, private_lock_path, message_path }) |p| cwd.deleteFile(io, p) catch {};
    Io.Dir.copyFileAbsolute(index_path, private_path, io, .{}) catch |e| switch (e) {
        error.FileNotFound => {}, // no index yet: `git add` creates the private one
        else => return e,
    };

    // Stage `paths`, then assert the staged set equals `paths` exactly (docs/server.md: "an
    // assertion, not a filter").
    // A path absent from both the work tree and the index is a deletion that is already staged (a
    // `git rm`): `git add` refuses it ("did not match any files"), and there is nothing left to stage,
    // so it is left to the assertion, which fails it as missing if it is not really a staged change.
    var add_args: std.ArrayList([]const u8) = .empty;
    defer add_args.deinit(gpa);
    try add_args.appendSlice(gpa, &.{ "add", "--" });
    const n_fixed = add_args.items.len;
    for (args.paths) |p| {
        const joined = try Io.Dir.path.join(gpa, &.{ args.root, p });
        defer gpa.free(joined);
        if (!platform.fileExists(io, joined)) {
            const tracked = try runGitOpts(gpa, io, args.root, &.{ "ls-files", "--error-unmatch", "--", p }, .{ .index_file = private_path });
            defer tracked.deinit(gpa);
            if (!tracked.ok()) continue;
        }
        try add_args.append(gpa, p);
    }
    if (add_args.items.len > n_fixed) {
        const add_r = try runGitOpts(gpa, io, args.root, add_args.items, .{ .kind = .write, .index_file = private_path });
        defer add_r.deinit(gpa);
        if (add_r.timedOut()) return error.Timeout;
        if (!add_r.ok()) return .{ .refused = try refusedFmt(arena, "git add failed: {s}", .{add_r.stderr}) };
    }

    {
        var staged = try stagedPaths(gpa, io, args.root, private_path);
        defer freeOwnedStrings(gpa, &staged);
        if (try pathSetDifference(arena, staged.items, args.paths)) |diff| {
            // Publish the staging, as a direct `git add` would have left it: the refusal's recovery
            // is `git_unstage` of the extra entries, which needs them visible in the real index.
            try publishIndex(io, private_path, index_path);
            return .{ .refused = try refusedFmt(arena, "the staged set differs from paths -- extra: [{s}], missing: [{s}]", .{ diff.extra, diff.missing }) };
        }
    }

    const branch: ?[]const u8 = blk: {
        const r = try runGit(gpa, io, args.root, &.{ "symbolic-ref", "--short", "-q", "HEAD" }, .read, default_timeout_s, null);
        defer r.deinit(gpa);
        break :blk if (r.ok()) try arena.dupe(u8, std.mem.trim(u8, r.stdout, " \t\r\n")) else null;
    };
    const head_before = try revSha(gpa, io, arena, args.root, "HEAD");

    // The message goes to a private file beside the private index (`-F <file>`) with
    // `--cleanup=whitespace`; there is no -m, --no-verify or --amend anywhere in this argv, and none
    // can be appended by a caller (message/paths are the only inputs this function accepts). Not
    // stdin: git runs the pre-commit hook BEFORE it reads `-F -`, so a message past the pipe buffer
    // and a hook printing past its own would block the write, the hook and git on each other with no
    // deadline yet running, while this call holds the root lock and the index lock.
    try cwd.writeFile(io, .{ .sub_path = message_path, .data = args.message });

    const landing: Landing = .{
        .gpa = gpa,
        .io = io,
        .arena = arena,
        .args = args,
        .opts = opts,
        .private_path = private_path,
        .index_path = index_path,
        .message_path = message_path,
        .branch = branch,
        .head_before = head_before,
    };
    return landing.run() catch |e| {
        // Once `git commit` has started the commit may have landed, and the private index (the real
        // one plus the staging, plus exactly the new HEAD for `paths` when it did) is what the real
        // index must become: publish it, then report where HEAD is. A bare error here would leave the
        // index disagreeing with a landed commit and say nothing of its sha.
        const publish_failure: ?anyerror = blk: {
            if (builtin.is_test) if (opts.inject.publish_fault) |pe| break :blk pe;
            publishIndex(io, private_path, index_path) catch |pe| break :blk pe;
            break :blk null;
        };
        const head_after = revSha(gpa, io, arena, args.root, "HEAD") catch null;
        const landed = head_after != null and !(head_before != null and std.mem.eql(u8, head_before.?, head_after.?));
        return .{ .refused = try refusedFmt(
            arena,
            "git commit failed or was followed by {s}; HEAD was {s} and is now {s} ({s}){s}{s}",
            .{
                @errorName(e),
                head_before orelse "(none)",
                head_after orelse "(unknown)",
                if (landed) "the commit LANDED" else "no commit landed",
                if (publish_failure != null) "; publishing the index failed, the real index is stale: " else "",
                if (publish_failure) |pe| @errorName(pe) else "",
            },
        ) };
    };
}

/// Everything from running `git commit` on: any error out of `run` is converted by `gitCommitBounded`
/// into a refusal that still reports the landed sha.
const Landing = struct {
    gpa: Allocator,
    io: Io,
    arena: Allocator,
    args: CommitArgs,
    opts: CommitOpts,
    private_path: []const u8,
    index_path: []const u8,
    message_path: []const u8,
    branch: ?[]const u8,
    head_before: ?[]const u8,

    fn run(self: Landing) !Outcome(CommitResult) {
        const gpa = self.gpa;
        const io = self.io;
        const arena = self.arena;
        const args = self.args;
        const head_before = self.head_before;
        const timeout_s = self.opts.timeout_s;

        const commit_r = try runGitOpts(gpa, io, args.root, &.{ "commit", "-F", self.message_path, "--cleanup=whitespace" }, .{
            .kind = .write,
            .index_file = self.private_path,
            .timeout_s = timeout_s,
        });
        defer commit_r.deinit(gpa);
        if (builtin.is_test) if (self.opts.inject.post_commit_fault) |e| return e;
        const head_after = try revSha(gpa, io, arena, args.root, "HEAD");
        const landed = head_after != null and !(head_before != null and std.mem.eql(u8, head_before.?, head_after.?));

        // The private index is the real index plus this call's staging plus whatever a hook staged, and
        // (when the commit landed) exactly the new HEAD for `paths`: publish it on every outcome, so the
        // real index agrees with HEAD after a landed commit and keeps the staging after a declined one.
        try publishIndex(io, self.private_path, self.index_path);

        if (commit_r.timedOut()) return .{ .refused = try refusedFmt(
            arena,
            "git commit did not finish within {d}s and its process group was killed; HEAD was {s} and is now {s} ({s})",
            .{ timeout_s, head_before orelse "(none)", head_after orelse "(none)", if (landed) "the commit LANDED" else "no commit landed" },
        ) };
        if (!commit_r.ok()) return .{ .refused = try refusedFmt(
            arena,
            "git commit failed ({s}): {s}",
            .{ if (landed) "yet HEAD moved" else "no commit landed", commit_r.stderr },
        ) };
        const sha = head_after orelse return .{ .refused = refusedStatic("git commit exited 0 but HEAD does not resolve") };
        if (!landed) return .{ .refused = try refusedFmt(arena, "git commit exited 0 but HEAD did not move from {s}", .{sha}) };

        // ── Post-commit check: the commit that landed is the one that was asserted ──
        // The lock rules out other stagers, but not a hook that stages (it inherits the private index)
        // nor a process that moves the branch ref without the index (`update-ref`). Either would make the
        // landed commit differ from `paths`; the commit cannot be taken back, so it is REPORTED.
        const parent = try revSha(gpa, io, arena, args.root, "HEAD^1");
        if (head_before) |hb| if (parent == null or !std.mem.eql(u8, parent.?, hb)) return .{ .refused = try refusedFmt(
            arena,
            "commit {s} landed on parent {s}, not on {s}, the HEAD the staged set was asserted against -- another process moved the branch",
            .{ sha, parent orelse "(none)", hb },
        ) };
        const tree_diff_args: []const []const u8 = if (head_before) |hb|
            &.{ "diff-tree", "-r", "--no-renames", "--no-commit-id", "--name-only", "-z", hb, sha }
        else
            &.{ "diff-tree", "-r", "--root", "--no-renames", "--no-commit-id", "--name-only", "-z", sha };
        const tree_r = try runGit(gpa, io, args.root, tree_diff_args, .read, default_timeout_s, null);
        defer tree_r.deinit(gpa);
        if (!tree_r.ok()) return .{ .refused = try refusedFmt(arena, "commit {s} landed, but reading its change set failed: {s}", .{ sha, tree_r.stderr }) };
        var changed = try splitZOwned(gpa, tree_r.stdout);
        defer freeOwnedStrings(gpa, &changed);
        if (try pathSetDifference(arena, changed.items, args.paths)) |diff| return .{ .refused = try refusedFmt(
            arena,
            "commit {s} landed, but its change set differs from paths (a hook staged or unstaged files) -- extra: [{s}], missing: [{s}]",
            .{ sha, diff.extra, diff.missing },
        ) };

        var out_paths = try arena.alloc([]const u8, args.paths.len);
        for (args.paths, 0..) |p, i| out_paths[i] = try arena.dupe(u8, p);

        return .{ .ok = .{ .sha = sha, .branch = self.branch, .paths = out_paths } };
    }
};

/// Replaces the real index with the private one. Called only while this process holds the real
/// index's `index.lock`, so the rename is the same atomic replacement git's own lockfile commit
/// performs. A private index that was never created (nothing was ever staged) leaves the real one
/// untouched.
fn publishIndex(io: Io, private_path: []const u8, index_path: []const u8) !void {
    Io.Dir.renameAbsolute(private_path, index_path, io) catch |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    };
}

/// `rev`'s commit sha, or null when it does not resolve. `rev` is a constant spelling from this
/// module, never caller input.
fn revSha(gpa: Allocator, io: Io, arena: Allocator, root_abs: []const u8, comptime rev: []const u8) !?[]const u8 {
    const r = try runGit(gpa, io, root_abs, &.{ "rev-parse", "-q", "--verify", rev ++ "^{commit}" }, .read, default_timeout_s, null);
    defer r.deinit(gpa);
    const sha = std.mem.trim(u8, r.stdout, " \t\r\n");
    return if (r.ok() and sha.len != 0) try arena.dupe(u8, sha) else null;
}

/// `have` against `want` as sets: null when equal, else the two differences comma-joined.
fn pathSetDifference(arena: Allocator, have: []const []const u8, want: []const []const u8) !?struct { extra: []const u8, missing: []const u8 } {
    var extra: std.ArrayList([]const u8) = .empty;
    var missing: std.ArrayList([]const u8) = .empty;
    for (have) |h| if (!containsString(want, h)) try extra.append(arena, h);
    for (want) |w| if (!containsString(have, w)) try missing.append(arena, w);
    if (extra.items.len == 0 and missing.items.len == 0) return null;
    return .{ .extra = try std.mem.join(arena, ", ", extra.items), .missing = try std.mem.join(arena, ", ", missing.items) };
}

fn containsString(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

// ── git_push: classification, retry, and the tool itself ──────────────────────────────────────────

pub const PushClass = enum { ok, rejected, network, auth, unknown };

/// A PURE function over `(exit_code, stderr)` -- no I/O, no allocation, unit-tested directly against
/// canned stderr text (`docs/server.md`: "classified from stderr"). `exit_code == 0` is always `.ok`
/// regardless of stderr content (git can write warnings to stderr on a successful push).
///
/// Only text git itself authored is evidence: its ` ! [` per-ref status lines and its `fatal:` /
/// `error:` lines. Everything else on stderr is a hook's, the remote's (`remote: ...`) or ssh's, and a
/// pre-push hook that prints "Connection refused" must not make a declined push read as a retryable
/// network failure. The one exception is ssh: when git's verdict is the causeless
/// `fatal: Could not read from remote repository`, the connection never came up (so no hook ran), and
/// the lines before it are ssh's own account of why.
/// - `rejected`: a ` ! [` status line, or `error: failed to push some refs` with no `fatal:` at all
///   (the transport worked and something local -- a pre-push hook -- declined).
/// - `auth`: HTTP `error: 401`/`error: 403` exactly, `Authentication failed`, or no credentials
///   (`could not read Username/Password`); over ssh, `Permission denied`.
/// - `network`: a connection-level failure in git's `unable to access` line or ssh's account.
pub fn classifyPush(exit_code: i32, stderr: []const u8) PushClass {
    if (exit_code == 0) return .ok;
    var rejected_line = false;
    var failed_to_push = false;
    var have_fatal = false;
    var remote_unreadable = false;
    var auth = false;
    var network = false;
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, " ! [")) {
            rejected_line = true;
        } else if (std.mem.startsWith(u8, line, "error: failed to push some refs")) {
            failed_to_push = true;
        } else if (std.mem.startsWith(u8, line, "fatal: ") or std.mem.startsWith(u8, line, "error: ")) {
            if (line[0] == 'f') have_fatal = true;
            if (contains(line, "Could not read from remote repository")) remote_unreadable = true;
            if (hasHttpError(line, "401") or hasHttpError(line, "403") or contains(line, "Authentication failed") or
                contains(line, "could not read Username") or contains(line, "could not read Password"))
            {
                auth = true;
            } else if (isNetworkText(line) or contains(line, "unable to access")) {
                network = true;
            }
        }
    }
    if (rejected_line) return .rejected;
    if (auth) return .auth;
    if (network) return .network;
    if (remote_unreadable) {
        var ssh_lines = std.mem.splitScalar(u8, stderr, '\n');
        while (ssh_lines.next()) |line| {
            if (contains(line, "Permission denied")) return .auth;
            if (isNetworkText(line)) return .network;
        }
        return .unknown;
    }
    if (failed_to_push and !have_fatal) return .rejected;
    return .unknown;
}

fn isNetworkText(line: []const u8) bool {
    const needles = [_][]const u8{
        "Could not resolve host", "Connection timed out", "Connection refused",      "Network is unreachable",
        "Failed to connect",      "Operation timed out",  "Empty reply from server", "No route to host",
    };
    for (needles) |n| if (contains(line, n)) return true;
    return false;
}

/// `error: <code>` with no further digit after the code (so `error: 403` but not `error: 4031`),
/// whatever follows -- git ends the line right after it.
fn hasHttpError(line: []const u8, code: []const u8) bool {
    var start: usize = 0;
    while (std.mem.findPos(u8, line, start, "error: ")) |i| {
        const at = i + "error: ".len;
        if (std.mem.startsWith(u8, line[at..], code)) {
            const after = at + code.len;
            if (after == line.len or !std.ascii.isDigit(line[after])) return true;
        }
        start = at;
    }
    return false;
}

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, hay, needle) != null;
}

fn retryOnContains(list: []const config.RetryOn, class: PushClass) bool {
    const want: config.RetryOn = switch (class) {
        .network => .network,
        .auth => .auth,
        else => return false,
    };
    for (list) |r| if (r == want) return true;
    return false;
}

/// One `git push` attempt. `timed_out`: the attempt hit its bound and was killed -- a hung transport
/// or a credential helper blocked on a prompt -- which classifies as `network`, so it is retried
/// where the remote retries network failures and the call still reports every remote.
pub const PushAttempt = struct { exit_code: i32, stderr: []const u8, timed_out: bool = false };

pub const PushRemoteReport = struct {
    remote: []const u8,
    ok: bool,
    class: PushClass,
    attempts: u32,
    from: []const u8,
    to: []const u8,
    stderr_tail: []const u8,
    /// `stderr_tail` (a remote's own messages, or a path) or the branch in `from`/`to` was not valid
    /// UTF-8 and has U+FFFD in place of each invalid sequence.
    lossy: bool = false,
};

/// The retry loop over a real exit status (`docs/server.md`): tries `runner.run(attempt_idx)`
/// (1-based) until it succeeds, hits a class that never retries (`rejected`/`unknown`), or exhausts
/// `retry.attempts`. `runner` need only implement `fn run(self, attempt_idx: u32) !PushAttempt` --
/// production code passes one that shells out to `git push`; tests pass a canned-sequence fake with
/// no process spawned at all, so the loop itself (attempt counting, class-based stop/retry) is
/// tested independent of git or the network.
/// The report is built in `arena`. `runner.run` transfers ownership of `PushAttempt.stderr` to THIS function on every call (this
/// module's own `GitPushRunner`, and every test fake below, gpa-allocate it fresh each attempt) --
/// each iteration frees the PREVIOUS attempt's stderr before overwriting `last_stderr`, and the
/// final one is freed on return, once its tail has been copied into the report.
pub fn runPushWithRetry(gpa: Allocator, arena: Allocator, io: Io, remote: []const u8, branch: []const u8, retry: config.RemoteRetry, runner: anytype) !PushRemoteReport {
    const done = try runWithRetry(gpa, io, retry, runner);
    defer gpa.free(done.stderr);
    return .{
        .remote = try arena.dupe(u8, remote),
        .ok = done.class == .ok,
        .class = done.class,
        .attempts = done.attempts,
        .from = try arena.print("refs/heads/{s}", .{branch}),
        .to = try arena.print("refs/heads/{s}", .{branch}),
        .stderr_tail = try arena.dupe(u8, stderrTail(done.stderr)),
    };
}

/// What `runWithRetry` ended on. `stderr` is the last attempt's, gpa-owned by the caller.
const RetryDone = struct { attempts: u32, class: PushClass, stderr: []const u8 };

/// The last 2000 bytes of `stderr`. A tail cut mid-character starts past that character's orphaned
/// continuation bytes, so the cut itself is never reported `lossy`.
fn stderrTail(stderr: []const u8) []const u8 {
    return if (stderr.len > 2000) mcp.utf8CutHead(stderr[stderr.len - 2000 ..]) else stderr;
}

/// The attempt/classify/retry loop shared by `git_push` and `git_fetch` (a remote's `retry_on`,
/// `attempts` and `delay_s` come from the same `git.push.remotes` config for both): tries
/// `runner.run(attempt_idx)` (1-based) until it succeeds, hits a class that never retries
/// (`rejected`/`unknown`), or exhausts `retry.attempts`.
fn runWithRetry(gpa: Allocator, io: Io, retry: config.RemoteRetry, runner: anytype) !RetryDone {
    var attempt: u32 = 0;
    var last_stderr: []const u8 = &.{};
    errdefer gpa.free(last_stderr);
    var last_class: PushClass = .unknown;
    // `config.zig` refuses out-of-range values; clamped again here so a `RemoteRetry` built any
    // other way can neither loop unboundedly nor overflow the float->int sleep conversion.
    const max_attempts = std.math.clamp(retry.attempts, 1, config.max_push_retry_attempts);
    const delay_s = if (std.math.isNan(retry.delay_s)) 0 else std.math.clamp(retry.delay_s, 0, config.max_push_retry_delay_s);
    while (true) {
        attempt += 1;
        const res = try runner.run(attempt);
        gpa.free(last_stderr);
        last_stderr = res.stderr;
        last_class = if (res.timed_out) .network else classifyPush(res.exit_code, res.stderr);
        if (last_class == .ok) break;
        if (last_class == .rejected or last_class == .unknown) break; // never retried
        if (!retryOnContains(retry.retry_on, last_class)) break; // this remote does not retry this class
        if (attempt >= max_attempts) break; // attempts exhausted
        if (delay_s > 0) {
            Io.sleep(io, .fromMilliseconds(@intFromFloat(delay_s * 1000.0)), .awake) catch {};
        }
    }
    return .{ .attempts = attempt, .class = last_class, .stderr = last_stderr };
}

const GitPushRunner = struct {
    gpa: Allocator,
    io: Io,
    root: []const u8,
    remote: []const u8,
    branch: []const u8,
    /// The root's `core.sshCommand`, which SSH batch mode is appended to (`batchSshCommand`).
    core_ssh_command: ?[]const u8,
    timeout_s: f64 = default_timeout_s,

    /// `PushAttempt.stderr`'s ownership transfers to the caller (`runPushWithRetry` frees each
    /// attempt's stderr once it has extracted what it needs) -- this function frees only `stdout`,
    /// which the caller never sees at all.
    fn run(self: GitPushRunner, attempt_idx: u32) !PushAttempt {
        _ = attempt_idx;
        const refspec = try self.gpa.print("refs/heads/{s}:refs/heads/{s}", .{ self.branch, self.branch });
        defer self.gpa.free(refspec);
        // No force option of any kind is constructible here: the argv below is fixed at
        // `push --end-of-options <remote> <refspec>`, nothing else.
        const r = try runGitOpts(self.gpa, self.io, self.root, &.{ "push", "--end-of-options", self.remote, refspec }, .{
            .kind = .write,
            .timeout_s = self.timeout_s,
            .ssh_batch = .{ .core_ssh_command = self.core_ssh_command },
        });
        self.gpa.free(r.stdout);
        const exit_code: i32 = switch (r.term) {
            .exited => |c| c,
            .signal => |sig| -@as(i32, @intCast(sig)),
            .timed_out => {
                defer self.gpa.free(r.stderr);
                return .{
                    .exit_code = -1,
                    .timed_out = true,
                    .stderr = try self.gpa.print("{s}workbench: git push did not finish within {d}s; its process group was killed\n", .{ r.stderr, self.timeout_s }),
                };
            },
        };
        return .{ .exit_code = exit_code, .stderr = r.stderr };
    }
};

/// The root's project config into `out` (caller deinits), or the refusal for an invalid one.
/// `config.loadProjectConfigForRoot` (see `gitCommit`'s own comment on this seam): also records the
/// config file(s) this call's own read touched against `root_real`.
fn loadProjectConfig(gpa: Allocator, io: Io, arena: Allocator, root: []const u8, out: *?config.ProjectConfig) !?Refused {
    const root_real = try roots.resolveRoot(io, gpa, root);
    defer gpa.free(root_real);
    switch (try config.loadProjectConfigForRoot(io, gpa, root_real)) {
        .invalid => |p| {
            defer p.deinit(gpa);
            return try refusedFmt(arena, "{f}", .{p});
        },
        .ok => |c| out.* = c,
    }
    return null;
}

/// The refusal for `remotes` when it is empty, names a remote spelled as an option, or names one this
/// repository does not configure. `git remote add` refuses a name like `--receive-pack=<cmd>`, but a
/// hand-written `[remote "--receive-pack=<cmd>"]` config section is listed by `git remote` all the same,
/// so being configured does not make a name safe to place in argv.
fn checkRemotes(gpa: Allocator, io: Io, arena: Allocator, root: []const u8, remotes: []const []const u8) !?Refused {
    if (remotes.len == 0) return refusedStatic("no remotes named or configured");
    for (remotes) |rm| if (try refuseRev(arena, "remote", rm)) |r| return r;

    const configured_r = try runGit(gpa, io, root, &.{"remote"}, .read, default_timeout_s, null);
    defer configured_r.deinit(gpa);
    for (remotes) |wanted| {
        var found = false;
        var cit = std.mem.tokenizeScalar(u8, configured_r.stdout, '\n');
        while (cit.next()) |name| if (std.mem.eql(u8, name, wanted)) {
            found = true;
        };
        if (!found) return try refusedFmt(arena, "remote '{s}' is not configured in this repository", .{wanted});
    }
    return null;
}

/// The root's `core.sshCommand` (arena-owned), which SSH batch mode is appended to, or null.
fn coreSshCommand(gpa: Allocator, io: Io, arena: Allocator, root: []const u8) !?[]const u8 {
    const r = try runGit(gpa, io, root, &.{ "config", "--get", "core.sshCommand" }, .read, default_timeout_s, null);
    defer r.deinit(gpa);
    const v = std.mem.trim(u8, r.stdout, "\r\n");
    return if (r.ok() and v.len != 0) try arena.dupe(u8, v) else null;
}

pub const PushArgs = struct { root: []const u8, remotes: []const []const u8 = &.{} };

pub fn gitPush(gpa: Allocator, io: Io, arena: Allocator, args: PushArgs) !Outcome([]PushRemoteReport) {
    if (try validateRoot(gpa, io, arena, args.root)) |r| return .{ .refused = r };

    const branch_r = try runGit(gpa, io, args.root, &.{ "symbolic-ref", "--short", "-q", "HEAD" }, .read, default_timeout_s, null);
    defer branch_r.deinit(gpa);
    const branch = std.mem.trim(u8, branch_r.stdout, " \t\r\n");
    if (!branch_r.ok() or branch.len == 0)
        return .{ .refused = refusedStatic("refusing to push a detached HEAD") };
    const branch_owned = try arena.dupe(u8, branch);

    var project_cfg: ?config.ProjectConfig = null;
    defer if (project_cfg) |c| c.deinit(gpa);
    if (try loadProjectConfig(gpa, io, arena, args.root, &project_cfg)) |r| return .{ .refused = r };

    var remotes = args.remotes;
    if (remotes.len == 0) {
        if (project_cfg) |c| remotes = c.git.push.remotes;
    }
    if (try checkRemotes(gpa, io, arena, args.root, remotes)) |r| return .{ .refused = r };
    const core_ssh_command = try coreSshCommand(gpa, io, arena, args.root);

    var reports = try arena.alloc(PushRemoteReport, remotes.len);
    var any_failed = false;
    for (remotes, 0..) |remote, i| {
        const retry: config.RemoteRetry = if (project_cfg) |c| (c.git.push.retryFor(remote) orelse .{}) else .{};
        const runner: GitPushRunner = .{ .gpa = gpa, .io = io, .root = args.root, .remote = remote, .branch = branch_owned, .core_ssh_command = core_ssh_command };
        const rep = try runPushWithRetry(gpa, arena, io, remote, branch_owned, retry, runner);
        reports[i] = rep;
        if (!rep.ok) any_failed = true;
    }

    // The reports are formatted into the refusal's text below, past the reach of the result's own
    // `mcp.jsonText`: made valid UTF-8 here, so an embedded report is never an integer array either.
    _ = try mcp.sanitizeUtf8(arena, &reports);

    // The refusal CARRIES the per-remote reports (it previously pointed at reports it did not
    // include, so an `isError` push lost every remote's class, attempts and stderr).
    if (any_failed) return .{ .refused = try refusedFmt(arena, "one or more remotes failed to push; per-remote reports: {f}", .{std.json.fmt(reports, .{})}) };
    return .{ .ok = reports };
}

// ── git_fetch ──────────────────────────────────────────────────────────────────────────────────────

/// One remote-tracking ref `git_fetch` moved. `from` is null for a ref the fetch created and `to` null
/// for one it deleted (never, while `--prune` is off, but the shape is the ref diff's).
pub const FetchUpdate = struct { ref: []const u8, from: ?[]const u8, to: ?[]const u8 };

pub const FetchRemoteReport = struct {
    remote: []const u8,
    ok: bool,
    class: PushClass,
    attempts: u32,
    updated: []const FetchUpdate,
    stderr_tail: []const u8,
    /// A `stderr_tail`, or a ref name in `updated`, was not valid UTF-8 and has U+FFFD in place of each
    /// invalid sequence.
    lossy: bool = false,
};

const GitFetchRunner = struct {
    gpa: Allocator,
    io: Io,
    root: []const u8,
    remote: []const u8,
    core_ssh_command: ?[]const u8,
    timeout_s: f64 = default_timeout_s,

    /// Same ownership as `GitPushRunner.run`: the caller frees `stderr`.
    fn run(self: GitFetchRunner, attempt_idx: u32) !PushAttempt {
        _ = attempt_idx;
        // The argv is fixed: no refspec, `--force`, `--prune` or `--recurse-submodules`; auto gc and
        // maintenance are off so no background process outlives the call's process group.
        const r = try runGitOpts(self.gpa, self.io, self.root, &.{
            "-c",               "gc.auto=0",
            "-c",               "maintenance.auto=false",
            "fetch",            "--no-recurse-submodules",
            "--no-prune",       "--no-tags",
            "--end-of-options", self.remote,
        }, .{
            .kind = .write,
            .timeout_s = self.timeout_s,
            .ssh_batch = .{ .core_ssh_command = self.core_ssh_command },
        });
        self.gpa.free(r.stdout);
        const exit_code: i32 = switch (r.term) {
            .exited => |c| c,
            .signal => |sig| -@as(i32, @intCast(sig)),
            .timed_out => {
                defer self.gpa.free(r.stderr);
                return .{
                    .exit_code = -1,
                    .timed_out = true,
                    .stderr = try self.gpa.print("{s}workbench: git fetch did not finish within {d}s; its process group was killed\n", .{ r.stderr, self.timeout_s }),
                };
            },
        };
        return .{ .exit_code = exit_code, .stderr = r.stderr };
    }
};

/// `refs/remotes/<remote>/*` as `<ref> <sha>` lines, an arena-owned list of pairs.
const RefSnap = std.StringArrayHashMapUnmanaged([]const u8);

fn snapshotRemoteRefs(gpa: Allocator, io: Io, arena: Allocator, root: []const u8, remote: []const u8) !RefSnap {
    const prefix = try arena.print("refs/remotes/{s}/", .{remote});
    const r = try runGit(gpa, io, root, &.{ "for-each-ref", "--format=%(refname) %(objectname)", "--end-of-options", prefix }, .read, default_timeout_s, null);
    defer r.deinit(gpa);
    var snap: RefSnap = .empty;
    if (!r.ok()) return snap;
    var it = std.mem.splitScalar(u8, r.stdout, '\n');
    while (it.next()) |line| {
        const sp = std.mem.findScalarLast(u8, line, ' ') orelse continue;
        try snap.put(arena, try arena.dupe(u8, line[0..sp]), try arena.dupe(u8, line[sp + 1 ..]));
    }
    return snap;
}

fn diffSnaps(arena: Allocator, before: RefSnap, after: RefSnap) ![]FetchUpdate {
    var out: std.ArrayList(FetchUpdate) = .empty;
    var it = after.iterator();
    while (it.next()) |e| {
        const old = before.get(e.key_ptr.*);
        if (old != null and std.mem.eql(u8, old.?, e.value_ptr.*)) continue;
        try out.append(arena, .{ .ref = e.key_ptr.*, .from = old, .to = e.value_ptr.* });
    }
    var bit = before.iterator();
    while (bit.next()) |e| {
        if (!after.contains(e.key_ptr.*)) try out.append(arena, .{ .ref = e.key_ptr.*, .from = e.value_ptr.*, .to = null });
    }
    return out.items;
}

/// A refusal when `remote`'s configuration would make `git fetch <remote>` write anything but its
/// remote-tracking refs: `remote.<r>.mirror`, or a `remote.<r>.fetch` refspec whose destination is not
/// under `refs/remotes/<r>/` (a local branch or a tag). Tags are not fetched at all (`--no-tags`).
fn fetchConfigRefusal(gpa: Allocator, io: Io, arena: Allocator, root: []const u8, remote: []const u8) !?Refused {
    // A remote with no `remote.<r>.url` is a legacy `$GIT_DIR/remotes/<r>` or `branches/<r>` file, whose
    // `Pull:` refspecs git honours and this check cannot read: refused.
    const ukey = try arena.print("remote.{s}.url", .{remote});
    const u = try runGit(gpa, io, root, &.{ "config", "--get", ukey }, .read, default_timeout_s, null);
    defer u.deinit(gpa);
    if (!u.ok()) return try refusedFmt(arena, "remote '{s}' has no remote.{s}.url in git config (a legacy remotes/ or branches/ file is not supported)", .{ remote, remote });
    const mkey = try arena.print("remote.{s}.mirror", .{remote});
    const m = try runGit(gpa, io, root, &.{ "config", "--type=bool", "--get", mkey }, .read, default_timeout_s, null);
    defer m.deinit(gpa);
    if (m.ok() and std.mem.eql(u8, std.mem.trim(u8, m.stdout, " \t\r\n"), "true"))
        return try refusedFmt(arena, "remote '{s}' is configured as a mirror, so a fetch would overwrite local refs", .{remote});
    const fkey = try arena.print("remote.{s}.fetch", .{remote});
    const f = try runGit(gpa, io, root, &.{ "config", "--get-all", fkey }, .read, default_timeout_s, null);
    defer f.deinit(gpa);
    if (!f.ok()) return null;
    const allowed = try arena.print("refs/remotes/{s}/", .{remote});
    var it = std.mem.splitScalar(u8, f.stdout, '\n');
    while (it.next()) |raw| {
        var spec = std.mem.trim(u8, raw, " \t\r");
        if (spec.len == 0) continue;
        if (spec[0] == '+' or spec[0] == '^') spec = spec[1..];
        const colon = std.mem.findScalar(u8, spec, ':') orelse continue; // no destination: FETCH_HEAD only
        const dst = spec[colon + 1 ..];
        if (dst.len == 0) continue;
        if (!std.mem.startsWith(u8, dst, allowed))
            return try refusedFmt(arena, "remote.{s}.fetch '{s}' writes outside {s}*; git_fetch only updates remote-tracking refs", .{ remote, raw, allowed });
    }
    return null;
}

pub const FetchArgs = struct { root: []const u8, remotes: []const []const u8 = &.{} };

pub fn gitFetch(gpa: Allocator, io: Io, arena: Allocator, args: FetchArgs) !Outcome([]FetchRemoteReport) {
    if (try validateRoot(gpa, io, arena, args.root)) |r| return .{ .refused = r };

    var project_cfg: ?config.ProjectConfig = null;
    defer if (project_cfg) |c| c.deinit(gpa);
    if (try loadProjectConfig(gpa, io, arena, args.root, &project_cfg)) |r| return .{ .refused = r };

    // Default: `git.push.remotes`, else the current branch's upstream remote.
    var remotes = args.remotes;
    var upstream: [1][]const u8 = undefined;
    if (remotes.len == 0) {
        if (project_cfg) |c| remotes = c.git.push.remotes;
    }
    if (remotes.len == 0) {
        const b = try runGit(gpa, io, args.root, &.{ "symbolic-ref", "--short", "-q", "HEAD" }, .read, default_timeout_s, null);
        defer b.deinit(gpa);
        const branch = std.mem.trim(u8, b.stdout, " \t\r\n");
        if (b.ok() and branch.len != 0) {
            const key = try gpa.print("branch.{s}.remote", .{branch});
            defer gpa.free(key);
            const u = try runGit(gpa, io, args.root, &.{ "config", "--get", key }, .read, default_timeout_s, null);
            defer u.deinit(gpa);
            const name = std.mem.trim(u8, u.stdout, "\r\n");
            // "." is a branch tracking a local branch: no remote to fetch.
            if (u.ok() and name.len != 0 and !std.mem.eql(u8, name, ".")) {
                upstream[0] = try arena.dupe(u8, name);
                remotes = &upstream;
            }
        }
    }
    if (try checkRemotes(gpa, io, arena, args.root, remotes)) |r| return .{ .refused = r };
    for (remotes) |rm| if (try fetchConfigRefusal(gpa, io, arena, args.root, rm)) |r| return .{ .refused = r };
    const core_ssh_command = try coreSshCommand(gpa, io, arena, args.root);

    var reports = try arena.alloc(FetchRemoteReport, remotes.len);
    var any_failed = false;
    for (remotes, 0..) |remote, i| {
        const retry: config.RemoteRetry = if (project_cfg) |c| (c.git.push.retryFor(remote) orelse .{}) else .{};
        const before = try snapshotRemoteRefs(gpa, io, arena, args.root, remote);
        const runner: GitFetchRunner = .{ .gpa = gpa, .io = io, .root = args.root, .remote = remote, .core_ssh_command = core_ssh_command };
        const done = try runWithRetry(gpa, io, retry, runner);
        defer gpa.free(done.stderr);
        // Refs a failed attempt left moved are still reported: the diff is what is on disk.
        const after = try snapshotRemoteRefs(gpa, io, arena, args.root, remote);
        reports[i] = .{
            .remote = try arena.dupe(u8, remote),
            .ok = done.class == .ok,
            .class = done.class,
            .attempts = done.attempts,
            .updated = try diffSnaps(arena, before, after),
            .stderr_tail = try arena.dupe(u8, stderrTail(done.stderr)),
        };
        if (done.class != .ok) any_failed = true;
    }

    _ = try mcp.sanitizeUtf8(arena, &reports);
    if (any_failed) return .{ .refused = try refusedFmt(arena, "one or more remotes failed to fetch; per-remote reports: {f}", .{std.json.fmt(reports, .{})}) };
    return .{ .ok = reports };
}

// ── lane primitives: git_merge, git_merge_abort, git_worktree_add/remove, git_branch_create/delete ──
// Ruling 01M9BAEHG. Plain git under workbench's safety rules; no lease, budget or quarantine policy.

/// A refusal when the root is mid-operation (merge, rebase, ...), else null.
fn refuseInProgress(gpa: Allocator, io: Io, arena: Allocator, root: []const u8) !?Refused {
    const ip = try detectInProgress(gpa, io, root, null);
    if (ip == .none) return null;
    return try refusedFmt(arena, "a {s} is in progress in this work tree", .{@tagName(ip)});
}

/// The current branch's short name, or null on a detached HEAD.
fn currentBranch(gpa: Allocator, io: Io, arena: Allocator, root: []const u8) !?[]const u8 {
    const r = try runGit(gpa, io, root, &.{ "symbolic-ref", "--short", "-q", "HEAD" }, .read, default_timeout_s, null);
    defer r.deinit(gpa);
    const b = std.mem.trim(u8, r.stdout, " \t\r\n");
    return if (r.ok() and b.len != 0) try arena.dupe(u8, b) else null;
}

/// A refusal naming the first tracked changes (staged, unstaged or unmerged) of the work tree at
/// `dir`; with `untracked`, untracked files that are not ignored count too.
fn dirtyRefusal(gpa: Allocator, io: Io, arena: Allocator, dir: []const u8, untracked: bool) !?Refused {
    const r = try runGit(gpa, io, dir, &.{ "status", "--porcelain=v2", "--no-renames", "-z", if (untracked) "--untracked-files=normal" else "--untracked-files=no" }, .read, default_timeout_s, null);
    defer r.deinit(gpa);
    if (!r.ok()) return try refusedFmt(arena, "git status failed: {s}", .{r.stderr});
    const st = try parseStatusZ(arena, r.stdout);
    if (st.entries.len == 0) return null;
    var names: std.ArrayList([]const u8) = .empty;
    for (st.entries[0..@min(st.entries.len, 5)]) |e| try names.append(arena, e.path);
    return try refusedFmt(arena, "the work tree has {d} uncommitted {s} ({s}{s})", .{
        st.entries.len,
        if (untracked) "changes or untracked files" else "tracked changes",
        try std.mem.join(arena, ", ", names.items),
        if (st.entries.len > 5) ", ..." else "",
    });
}

/// `<git dir>/<name>` for the root's work tree, absolute.
fn gitPathIn(gpa: Allocator, io: Io, arena: Allocator, root: []const u8, name: []const u8) !?[]const u8 {
    const r = try runGit(gpa, io, root, &.{ "rev-parse", "--path-format=absolute", "--git-path", name }, .read, default_timeout_s, null);
    defer r.deinit(gpa);
    const p = std.mem.trim(u8, r.stdout, " \t\r\n");
    return if (r.ok() and Io.Dir.path.isAbsolute(p)) try arena.dupe(u8, p) else null;
}

/// A refusal when `message` carries a trailer `git.commit.refuse_trailers` forbids, or the root's
/// config is invalid (the seam `gitCommit` has always used).
fn refuseTrailers(gpa: Allocator, io: Io, arena: Allocator, root: []const u8, message: []const u8) !?Refused {
    const root_real = try roots.resolveRoot(io, gpa, root);
    defer gpa.free(root_real);
    switch (try config.loadProjectConfigForRoot(io, gpa, root_real)) {
        .invalid => |p| {
            defer p.deinit(gpa);
            return try refusedFmt(arena, "{f}", .{p});
        },
        .ok => |c| {
            defer c.deinit(gpa);
            for (c.git.commit.refuse_trailers) |trailer| {
                if (messageHasTrailer(message, trailer))
                    return try refusedFmt(arena, "message carries a refused trailer: '{s}'", .{trailer});
            }
        },
    }
    return null;
}

/// `name` as a branch name argument: never an option, and git's own ref-format rules.
fn refuseBranchName(gpa: Allocator, io: Io, arena: Allocator, root: []const u8, label: []const u8, name: []const u8) !?Refused {
    if (try refuseRev(arena, label, name)) |r| return r;
    const r = try runGit(gpa, io, root, &.{ "check-ref-format", "--branch", name }, .read, default_timeout_s, null);
    defer r.deinit(gpa);
    if (!r.ok()) return try refusedFmt(arena, "{s} '{s}' is not a valid branch name", .{ label, name });
    return null;
}

pub const MergeArgs = struct { root: []const u8, branch: []const u8, message: []const u8 };
pub const HookRefused = struct { stderr_tail: []const u8 };
/// `merged`: a merge commit landed (`sha`). `up_to_date`: `branch` was already merged, nothing happened.
/// Neither, with `conflicts` non-empty: the merge is in progress, awaiting resolution. Neither, with
/// `hook_refused`: the merge applied cleanly and is staged, but a hook declined the commit; the merge is
/// still in progress (fix what the hook names and `git_commit`, or `git_merge_abort`).
pub const MergeResult = struct {
    merged: bool,
    up_to_date: bool = false,
    sha: ?[]const u8,
    conflicts: []const []const u8,
    hook_refused: ?HookRefused,
    lossy: bool = false,
};

pub fn gitMerge(gpa: Allocator, io: Io, arena: Allocator, args: MergeArgs) !Outcome(MergeResult) {
    if (try validateRoot(gpa, io, arena, args.root)) |r| return .{ .refused = r };
    if (args.message.len == 0) return .{ .refused = refusedStatic("message must not be empty") };
    if (try refuseTrailers(gpa, io, arena, args.root, args.message)) |r| return .{ .refused = r };
    if (try refuseRev(arena, "branch", args.branch)) |r| return .{ .refused = r };
    if (try currentBranch(gpa, io, arena, args.root) == null) return .{ .refused = refusedStatic("refusing to merge into a detached HEAD") };
    if (try refuseInProgress(gpa, io, arena, args.root)) |r| return .{ .refused = r };
    if (try dirtyRefusal(gpa, io, arena, args.root, false)) |r| return .{ .refused = r };

    const spec = try arena.print("{s}^{{commit}}", .{args.branch});
    const resolved = try runGit(gpa, io, args.root, &.{ "rev-parse", "-q", "--verify", spec }, .read, default_timeout_s, null);
    defer resolved.deinit(gpa);
    if (!resolved.ok()) return .{ .refused = try refusedFmt(arena, "branch '{s}' does not resolve to a commit", .{args.branch}) };

    const msg_path = (try gitPathIn(gpa, io, arena, args.root, "workbench-merge-msg")) orelse
        return .{ .refused = refusedStatic("cannot locate this work tree's git directory") };
    const cwd = Io.Dir.cwd();
    try cwd.writeFile(io, .{ .sub_path = msg_path, .data = args.message });
    defer cwd.deleteFile(io, msg_path) catch {};

    const head_before = try revSha(gpa, io, arena, args.root, "HEAD");
    // The argv is fixed: no `--no-verify` (the pre-merge-commit and commit-msg hooks run), `--squash`,
    // `-s`/`-X` strategy or `--allow-unrelated-histories`; the message comes from a private file.
    const r = try runGitOpts(gpa, io, args.root, &.{ "merge", "--no-ff", "--no-edit", "-F", msg_path, "--cleanup=whitespace", "--end-of-options", args.branch }, .{
        .kind = .write,
        .timeout_s = commit_timeout_s,
    });
    defer r.deinit(gpa);
    const head_after = try revSha(gpa, io, arena, args.root, "HEAD");
    if (r.timedOut()) return .{ .refused = try refusedFmt(
        arena,
        "git merge did not finish within {d}s and its process group was killed; HEAD was {s} and is now {s}; a merge may be in progress (git_status, then git_merge_abort)",
        .{ commit_timeout_s, head_before orelse "(none)", head_after orelse "(none)" },
    ) };

    if (r.ok()) {
        const moved = head_after != null and !(head_before != null and std.mem.eql(u8, head_before.?, head_after.?));
        return .{ .ok = .{ .merged = moved, .up_to_date = !moved, .sha = if (moved) head_after else null, .conflicts = &.{}, .hook_refused = null } };
    }

    const unmerged = try runGit(gpa, io, args.root, &.{ "diff", "--name-only", "--diff-filter=U", "-z" }, .read, default_timeout_s, null);
    defer unmerged.deinit(gpa);
    if (unmerged.ok()) {
        var list = try splitZOwned(gpa, unmerged.stdout);
        defer freeOwnedStrings(gpa, &list);
        if (list.items.len != 0) {
            const conflicts = try arena.alloc([]const u8, list.items.len);
            for (list.items, 0..) |p, i| conflicts[i] = try arena.dupe(u8, p);
            return .{ .ok = .{ .merged = false, .sha = null, .conflicts = conflicts, .hook_refused = null } };
        }
    }
    // No conflict yet MERGE_HEAD stands: git applied the merge, stopped before committing, and said
    // so (a hook declined it).
    if ((try inProgressOf(gpa, io, args.root)) == .merge) {
        return .{ .ok = .{ .merged = false, .sha = null, .conflicts = &.{}, .hook_refused = .{ .stderr_tail = try arena.dupe(u8, stderrTail(r.stderr)) } } };
    }
    return .{ .refused = try refusedFmt(arena, "git merge failed: {s}", .{r.stderr}) };
}

fn inProgressOf(gpa: Allocator, io: Io, root: []const u8) !InProgress {
    return detectInProgress(gpa, io, root, null);
}

pub const MergeAbortArgs = struct { root: []const u8 };
pub const MergeAbortResult = struct { aborted: bool, head: ?[]const u8 };

pub fn gitMergeAbort(gpa: Allocator, io: Io, arena: Allocator, args: MergeAbortArgs) !Outcome(MergeAbortResult) {
    if (try validateRoot(gpa, io, arena, args.root)) |r| return .{ .refused = r };
    if ((try inProgressOf(gpa, io, args.root)) != .merge) return .{ .refused = refusedStatic("no merge is in progress") };
    const r = try runGit(gpa, io, args.root, &.{ "merge", "--abort" }, .write, default_timeout_s, null);
    defer r.deinit(gpa);
    if (!r.ok()) return .{ .refused = try refusedFmt(arena, "git merge --abort failed: {s}", .{r.stderr}) };
    return .{ .ok = .{ .aborted = true, .head = try revSha(gpa, io, arena, args.root, "HEAD") } };
}

pub const BranchCreateArgs = struct { root: []const u8, name: []const u8, base: ?[]const u8 = null };
pub const BranchCreateResult = struct { name: []const u8, sha: []const u8 };

pub fn gitBranchCreate(gpa: Allocator, io: Io, arena: Allocator, args: BranchCreateArgs) !Outcome(BranchCreateResult) {
    if (try validateRoot(gpa, io, arena, args.root)) |r| return .{ .refused = r };
    if (try refuseBranchName(gpa, io, arena, args.root, "name", args.name)) |r| return .{ .refused = r };
    if (args.base) |b| if (try refuseRev(arena, "base", b)) |r| return .{ .refused = r };
    // `--no-track`: a created branch never gets an upstream from `branch.autoSetupMerge`. No `-f`:
    // an existing branch is git's refusal, never moved.
    var git_args: std.ArrayList([]const u8) = .empty;
    defer git_args.deinit(gpa);
    try git_args.appendSlice(gpa, &.{ "branch", "--no-track", "--end-of-options", args.name });
    if (args.base) |b| try git_args.append(gpa, b);
    const r = try runGit(gpa, io, args.root, git_args.items, .write, default_timeout_s, null);
    defer r.deinit(gpa);
    if (!r.ok()) return .{ .refused = try refusedFmt(arena, "git branch failed: {s}", .{r.stderr}) };
    const ref = try arena.print("refs/heads/{s}^{{commit}}", .{args.name});
    const sha = try runGit(gpa, io, args.root, &.{ "rev-parse", "-q", "--verify", ref }, .read, default_timeout_s, null);
    defer sha.deinit(gpa);
    return .{ .ok = .{ .name = try arena.dupe(u8, args.name), .sha = try arena.dupe(u8, std.mem.trim(u8, sha.stdout, " \t\r\n")) } };
}

pub const BranchDeleteArgs = struct { root: []const u8, name: []const u8 };
pub const BranchDeleteResult = struct { deleted: bool, name: []const u8, was: []const u8 };

pub fn gitBranchDelete(gpa: Allocator, io: Io, arena: Allocator, args: BranchDeleteArgs) !Outcome(BranchDeleteResult) {
    if (try validateRoot(gpa, io, arena, args.root)) |r| return .{ .refused = r };
    if (try refuseBranchName(gpa, io, arena, args.root, "name", args.name)) |r| return .{ .refused = r };
    const ref = try arena.print("refs/heads/{s}", .{args.name});
    const sha_spec = try arena.print("{s}^{{commit}}", .{ref});
    const sha_r = try runGit(gpa, io, args.root, &.{ "rev-parse", "-q", "--verify", sha_spec }, .read, default_timeout_s, null);
    defer sha_r.deinit(gpa);
    if (!sha_r.ok()) return .{ .refused = try refusedFmt(arena, "branch '{s}' does not exist", .{args.name}) };
    const was = try arena.dupe(u8, std.mem.trim(u8, sha_r.stdout, " \t\r\n"));

    if (try currentBranch(gpa, io, arena, args.root)) |cur| if (std.mem.eql(u8, cur, args.name))
        return .{ .refused = try refusedFmt(arena, "'{s}' is the current branch", .{args.name}) };
    const wts = try gitWorktreeList(gpa, io, arena, .{ .root = args.root }, null);
    switch (wts) {
        .refused => |r| return .{ .refused = r },
        .ok => |list| for (list) |w| if (w.branch) |b| if (std.mem.eql(u8, b, ref))
            return .{ .refused = try refusedFmt(arena, "'{s}' is checked out in the worktree {s}", .{ args.name, w.path }) },
    }
    // `-d`, never `-D`: git refuses a branch not merged into its upstream or HEAD, and that refusal
    // is the whole safety of this verb.
    const r = try runGit(gpa, io, args.root, &.{ "branch", "-d", "--end-of-options", args.name }, .write, default_timeout_s, null);
    defer r.deinit(gpa);
    if (!r.ok()) return .{ .refused = try refusedFmt(arena, "git branch -d failed: {s}", .{r.stderr}) };
    return .{ .ok = .{ .deleted = true, .name = try arena.dupe(u8, args.name), .was = was } };
}

pub const WorktreeAddArgs = struct { root: []const u8, path: []const u8, branch: []const u8, new_branch: bool = false, base: ?[]const u8 = null };
pub const WorktreeAddResult = struct { path: []const u8, branch: []const u8, head: ?[]const u8 };

/// The real path of `path`, resolved through its parent chain (the final component may not exist).
fn realTarget(gpa: Allocator, io: Io, arena: Allocator, path: []const u8) !Outcome([]const u8) {
    const p = roots.resolveForContainment(io, gpa, path) catch |e| return .{ .refused = switch (e) {
        error.DotDotSegment => refusedStatic("path must not contain a '..' segment"),
        error.RelativePath => refusedStatic("path must be absolute"),
        else => try refusedFmt(arena, "cannot resolve path '{s}': {s}", .{ path, @errorName(e) }),
    } };
    defer gpa.free(p);
    return .{ .ok = try arena.dupe(u8, p) };
}

pub fn gitWorktreeAdd(gpa: Allocator, io: Io, arena: Allocator, args: WorktreeAddArgs) !Outcome(WorktreeAddResult) {
    if (try validateRoot(gpa, io, arena, args.root)) |r| return .{ .refused = r };
    if (!Io.Dir.path.isAbsolute(args.path)) return .{ .refused = refusedStatic("path must be absolute") };
    for (args.path) |c| if (c < 0x20 or c == 0x7f) return .{ .refused = refusedStatic("path must not contain a control character") };
    if (try refuseBranchName(gpa, io, arena, args.root, "branch", args.branch)) |r| return .{ .refused = r };
    if (args.base != null and !args.new_branch) return .{ .refused = refusedStatic("base is only meaningful with new_branch") };
    if (args.base) |b| if (try refuseRev(arena, "base", b)) |r| return .{ .refused = r };
    if (!args.new_branch) {
        // An existing LOCAL branch only: `git worktree add <path> <name>` would otherwise guess a
        // remote-tracking branch into a new local one, or detach at a tag or sha, while the result
        // still said `branch`.
        const ref = try arena.print("refs/heads/{s}", .{args.branch});
        const have = try runGit(gpa, io, args.root, &.{ "rev-parse", "-q", "--verify", ref }, .read, default_timeout_s, null);
        defer have.deinit(gpa);
        if (!have.ok()) return .{ .refused = try refusedFmt(arena, "branch '{s}' does not exist (pass new_branch to create it)", .{args.branch}) };
    }

    const target = switch (try realTarget(gpa, io, arena, args.path)) {
        .refused => |r| return .{ .refused = r },
        .ok => |t| t,
    };
    if (try platform.pathExists(io, target)) return .{ .refused = try refusedFmt(arena, "path '{s}' already exists", .{args.path}) };
    if (Io.Dir.path.dirname(target)) |parent| {
        const st = Io.Dir.cwd().statFile(io, parent, .{}) catch return .{ .refused = try refusedFmt(arena, "the parent directory of '{s}' does not exist (it is not created)", .{args.path}) };
        if (st.kind != .directory) return .{ .refused = try refusedFmt(arena, "the parent of '{s}' is not a directory", .{args.path}) };
    }
    // Anywhere outside every existing worktree of this repository, the main one included: a worktree
    // nested in another is swept up by that tree's `git status`, `clean` and builds. A scratch root
    // lives inside a work tree, so it is covered by this rule and needs none of its own.
    switch (try gitWorktreeList(gpa, io, arena, .{ .root = args.root }, null)) {
        .refused => |r| return .{ .refused = r },
        .ok => |list| for (list) |w| {
            const wp = roots.resolveRoot(io, gpa, w.path) catch continue;
            defer gpa.free(wp);
            if (roots.isWithinOrEqual(wp, target))
                return .{ .refused = try refusedFmt(arena, "path '{s}' is inside the worktree {s}", .{ args.path, w.path }) };
        },
    }

    var git_args: std.ArrayList([]const u8) = .empty;
    defer git_args.deinit(gpa);
    try git_args.appendSlice(gpa, &.{ "worktree", "add", "--no-guess-remote" });
    // `--no-track`: a new branch never gets an upstream from `branch.autoSetupMerge`, as `git_branch_create`.
    if (args.new_branch) try git_args.appendSlice(gpa, &.{ "-b", args.branch, "--no-track" });
    try git_args.appendSlice(gpa, &.{ "--end-of-options", target });
    if (args.new_branch) {
        if (args.base) |b| try git_args.append(gpa, b);
    } else try git_args.append(gpa, args.branch);
    const r = try runGitOpts(gpa, io, args.root, git_args.items, .{ .kind = .write, .timeout_s = commit_timeout_s });
    defer r.deinit(gpa);
    if (r.timedOut()) return .{ .refused = try refusedFmt(arena, "git worktree add did not finish within {d}s; check git_worktree_list for a half-made worktree", .{commit_timeout_s}) };
    if (!r.ok()) return .{ .refused = try refusedFmt(arena, "git worktree add failed: {s}", .{r.stderr}) };
    const head = try revSha(gpa, io, arena, target, "HEAD");
    return .{ .ok = .{ .path = target, .branch = try arena.dupe(u8, args.branch), .head = head } };
}

pub const WorktreeRemoveArgs = struct { root: []const u8, path: []const u8 };
pub const WorktreeRemoveResult = struct { removed: bool, path: []const u8 };

pub fn gitWorktreeRemove(gpa: Allocator, io: Io, arena: Allocator, args: WorktreeRemoveArgs) !Outcome(WorktreeRemoveResult) {
    if (try validateRoot(gpa, io, arena, args.root)) |r| return .{ .refused = r };
    if (!Io.Dir.path.isAbsolute(args.path)) return .{ .refused = refusedStatic("path must be absolute") };
    const target = switch (try realTarget(gpa, io, arena, args.path)) {
        .refused => |r| return .{ .refused = r },
        .ok => |t| t,
    };
    const root_real = try roots.resolveRoot(io, gpa, args.root);
    defer gpa.free(root_real);
    if (std.mem.eql(u8, target, root_real)) return .{ .refused = refusedStatic("refusing to remove the worktree this call's root names") };

    const list = switch (try gitWorktreeList(gpa, io, arena, .{ .root = args.root }, null)) {
        .refused => |r| return .{ .refused = r },
        .ok => |l| l,
    };
    var found: ?usize = null;
    for (list, 0..) |w, i| {
        const wp = roots.resolveRoot(io, gpa, w.path) catch continue;
        defer gpa.free(wp);
        if (std.mem.eql(u8, wp, target)) found = i;
    }
    const idx = found orelse return .{ .refused = try refusedFmt(arena, "'{s}' is not a worktree of this repository", .{args.path}) };
    if (idx == 0) return .{ .refused = refusedStatic("refusing to remove the main worktree") };
    const wt = list[idx];
    if (wt.locked) return .{ .refused = refusedStatic("the worktree is locked") };

    // Dirty: a tracked change, or an untracked file that is not ignored. Ignored files (build output,
    // caches) are disposable by definition and do not count; git itself removes them with the tree.
    if (!wt.prunable) {
        if (try dirtyRefusal(gpa, io, arena, target, true)) |r| return .{ .refused = r };
    }
    // Unmerged work: commits of the worktree's HEAD that the root's current HEAD does not contain.
    if (wt.head) |h| {
        const cnt = try runGit(gpa, io, args.root, &.{ "rev-list", "--count", "--end-of-options", h, "^HEAD" }, .read, default_timeout_s, null);
        defer cnt.deinit(gpa);
        if (!cnt.ok()) return .{ .refused = try refusedFmt(arena, "cannot compare the worktree's commits with HEAD: {s}", .{cnt.stderr}) };
        const n = std.fmt.parseInt(u32, std.mem.trim(u8, cnt.stdout, " \t\r\n"), 10) catch 0;
        if (n != 0) return .{ .refused = try refusedFmt(arena, "the worktree has {d} commit(s) not reachable from this root's HEAD", .{n}) };
    }

    const r = try runGit(gpa, io, args.root, &.{ "worktree", "remove", "--end-of-options", wt.path }, .write, commit_timeout_s, null);
    defer r.deinit(gpa);
    if (!r.ok()) return .{ .refused = try refusedFmt(arena, "git worktree remove failed: {s}", .{r.stderr}) };
    return .{ .ok = .{ .removed = true, .path = target } };
}

/// The `mcp.def` handler of one tool: runs `f` (`fn (gpa, io, arena, args) !Outcome(T)`) and renders its
/// result. A refusal is `{detail, lossy}`; a failure that is not a refusal names `name` and the error.
/// (A partial-failure `git_push` refusal carries its per-remote reports inside `detail`.)
/// A read: cancelable, so its function takes the call's `?proc.CancelCheck` and ends its git child on it.
const read_ann: mcp.Annotations = .{ .read_only = true };
/// A write under the per-root lock: runs to completion, so its function takes no cancellation.
const write_ann: mcp.Annotations = .{ .destructive = false, .cancel = .runs_to_completion, .lock = .root };
/// A write that deletes shared repository state (a worktree, a branch): under the per-root lock, and
/// orchestrator-only (docs/server.md "Scope").
const destructive_write_ann: mcp.Annotations = .{ .destructive = true, .cancel = .runs_to_completion, .lock = .root };
const push_ann: mcp.Annotations = .{ .destructive = true, .cancel = .runs_to_completion };

/// The `tools/call` handler for `f`. `annotations` is the same value the tool's `mcp.def` gets, so the
/// cancelability the server enforces and the signature `f` must have cannot disagree: a `.cancelable`
/// tool's `f` takes a trailing `?proc.CancelCheck` (and receives the call's cancellation), a
/// `.runs_to_completion` tool's `f` takes none.
fn handler(comptime name: []const u8, comptime annotations: mcp.Annotations, comptime f: anytype) type {
    const params = @typeInfo(@TypeOf(f)).@"fn".param_types;
    const Args = params[3].?;
    const takes_cancel = params.len == 5;
    if (annotations.cancel == .cancelable and !takes_cancel)
        @compileError(name ++ " is cancelable but its function takes no `?proc.CancelCheck`: a cancelled call would not end its git child");
    if (annotations.cancel == .runs_to_completion and takes_cancel)
        @compileError(name ++ " runs to completion but its function takes a `?proc.CancelCheck` it would never be given");
    if (takes_cancel and params[4].? != ?proc.CancelCheck)
        @compileError(name ++ ": the fifth parameter must be `?proc.CancelCheck`");
    return struct {
        fn call(_: Ctx, gpa: Allocator, io: Io, arena: Allocator, args: Args, cancel: *const mcp.Cancel) mcp.Outcome {
            const result = (if (takes_cancel)
                f(gpa, io, arena, args, proc.CancelCheck.of(cancel))
            else
                f(gpa, io, arena, args)) catch |e| return mcp.Outcome.err(
                arena.print(name ++ " failed: {s}", .{@errorName(e)}) catch name ++ " failed",
            );
            return switch (result) {
                .ok => |v| jsonOk(arena, v),
                .refused => |r| jsonErr(arena, r),
            };
        }
    };
}

// ── tool table ─────────────────────────────────────────────────────────────────────────────────────

/// One git tool's def. `ann` goes to BOTH `mcp.def` and `handler`, so the cancelability the server enforces
/// and the signature of `f` are checked against one value.
fn gitDef(comptime Args: type, comptime name: []const u8, comptime description: []const u8, comptime ann: mcp.Annotations, comptime f: anytype) mcp.Tool(Ctx) {
    return mcp.def(Ctx, Args, name, description, ann, handler(name, ann, f).call);
}

pub const tool_table = [_]mcp.Tool(Ctx){
    gitDef(StatusArgs, "git_status", "Branch, upstream, ahead/behind, in-progress operation (merge/rebase/cherry-pick/revert/bisect), and every changed/untracked/unmerged entry.", read_ann, gitStatus),
    gitDef(LogArgs, "git_log", "Commit history for a rev or range, with sha/parents/author/date/subject and optionally bodies.", read_ann, gitLog),
    gitDef(BlameArgs, "git_blame", "Who last changed each line of `path` in `lines` (1-based start..end, at most 1000 lines), at `rev` (default the work tree): sha, author, date, summary, original path and line, content.", read_ann, gitBlame),
    gitDef(DiffArgs, "git_diff", "File-level stat, and optionally a full patch, between two revs, staged vs HEAD, or the working tree vs HEAD.", read_ann, gitDiff),
    gitDef(ShowArgs, "git_show", "One commit's metadata plus its stat, patch, or one file's content at that commit.", read_ann, gitShow),
    gitDef(RevParseArgs, "git_rev_parse", "Resolves each of `revs` to a sha, or null per-entry when unresolvable.", read_ann, gitRevParse),
    gitDef(BranchListArgs, "git_branch_list", "Local or remote-tracking branches with sha and upstream ahead/behind.", read_ann, gitBranchList),
    gitDef(WorktreeListArgs, "git_worktree_list", "Every worktree registered to this repository, with head/branch/locked/prunable.", read_ann, gitWorktreeList),
    gitDef(MergeBaseArgs, "git_merge_base", "The merge base of two revs, and whether either is an ancestor of the other.", read_ann, gitMergeBase),
    gitDef(AddArgs, "git_add", "Stages files by explicit path (never a directory, `.`, or a pathspec). Refuses an untracked, nonexistent path.", write_ann, gitAdd),
    gitDef(UnstageArgs, "git_unstage", "Unstages files by explicit path; the working tree is never touched.", write_ann, gitUnstage),
    gitDef(RmArgs, "git_rm", "Removes tracked files from the work tree and the index, by explicit path (never a directory, `.`, or a pathspec). Refuses an untracked path or one with local or staged changes; no force.", write_ann, gitRm),
    gitDef(MvArgs, "git_mv", "Renames a tracked file or directory (`from`) to a new path (`to`) in the work tree and the index. Refuses an untracked `from`, an existing `to`, or a `to` whose parent directory does not exist.", write_ann, gitMv),
    gitDef(CommitArgs, "git_commit", "Stages `paths`, asserts the staged set equals `paths` exactly, then commits (message from a private file) with --cleanup=whitespace. No -m, --no-verify, or --amend. Refuses a stray staged file, an empty message, or a message carrying a configured refused trailer.", write_ann, gitCommit),
    gitDef(MergeArgs, "git_merge", "Merges `branch` into the root's current branch with --no-ff and the given message (hooks run, no --no-verify/--squash/strategy). Refuses a dirty tracked tree, a merge already in progress, a detached HEAD. Conflicts are returned as a list, not an error; a declining hook is `hook_refused`.", write_ann, gitMerge),
    gitDef(MergeAbortArgs, "git_merge_abort", "Aborts the merge in progress (`git merge --abort`); refuses when none is.", write_ann, gitMergeAbort),
    gitDef(WorktreeAddArgs, "git_worktree_add", "Adds a linked worktree at the absolute `path` for `branch` (existing, or created from `base` with new_branch). Refuses an existing path, a path inside any worktree of the repository, or a missing parent directory.", write_ann, gitWorktreeAdd),
    gitDef(WorktreeRemoveArgs, "git_worktree_remove", "Removes a linked worktree. Refuses the main worktree, a locked or dirty one (tracked changes or untracked non-ignored files), and one with commits not reachable from the root's HEAD. No force.", destructive_write_ann, gitWorktreeRemove),
    gitDef(BranchCreateArgs, "git_branch_create", "Creates local branch `name` at `base` (default HEAD), without tracking. Refuses an existing name.", write_ann, gitBranchCreate),
    gitDef(BranchDeleteArgs, "git_branch_delete", "Deletes a local branch with `git branch -d` only (merged into its upstream or HEAD). Refuses the current branch and one checked out in any worktree. Never force.", destructive_write_ann, gitBranchDelete),
    gitDef(FetchArgs, "git_fetch", "Fetches each remote (default: `git.push.remotes`, else the current branch's upstream remote) to refresh its remote-tracking refs. Never updates a local branch or the work tree, never prunes, forces, takes a refspec or recurses into submodules. Classifies a failure (network/auth/rejected/unknown) and retries per the remote's configured policy.", write_ann, gitFetch),
    gitDef(PushArgs, "git_push", "Pushes the current branch to the same-named branch on each remote (default: configured remotes), never with any force. Classifies a failure (rejected/network/auth/unknown) and retries only network/auth per the remote's configured policy.", push_ann, gitPush),
};

// ── tests ──────────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;
const ts = @import("test_support");

const TestRepo = struct {
    tmp: testing.TmpDir,
    root: []const u8,

    fn init(gpa: Allocator, io: Io) !TestRepo {
        var repo = try ts.GitTestRepo.init(io);
        errdefer repo.deinit();
        const tmp = repo.tmp;
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const n = try tmp.dir.realPath(io, &buf);
        const root = try gpa.dupe(u8, buf[0..n]);
        return .{ .tmp = tmp, .root = root };
    }

    fn deinit(self: *TestRepo, gpa: Allocator) void {
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    /// A bare repository inside this repo's tmp dir (`remote.git`, ignored by nothing -- tests that
    /// commit name their paths), added as remote `name`. Caller frees the returned path.
    fn addBareRemote(self: *TestRepo, gpa: Allocator, io: Io, name: []const u8) ![]const u8 {
        const bare_path = try Io.Dir.path.join(gpa, &.{ self.root, ".git", "test-remote.git" });
        errdefer gpa.free(bare_path);
        try ts.runGit(self.tmp.dir, io, &.{ "git", "init", "-q", "--bare", bare_path });
        try ts.runGit(self.tmp.dir, io, &.{ "git", "remote", "add", name, bare_path });
        return bare_path;
    }

    fn writeHook(self: *TestRepo, io: Io, name: []const u8, script: []const u8) !void {
        var buf: [256]u8 = undefined;
        const sub = try std.mem.print(&buf, ".git/hooks/{s}", .{name});
        try self.tmp.dir.writeFile(io, .{ .sub_path = sub, .data = script });
        // Git for Windows runs a hook by its shebang, whatever its mode; there is no chmod to run.
        if (!ts.is_windows) try ts.runGit(self.tmp.dir, io, &.{ "chmod", "+x", sub });
    }

    fn removeHook(self: *TestRepo, io: Io, name: []const u8) !void {
        var buf: [256]u8 = undefined;
        try self.tmp.dir.deleteFile(io, try std.mem.print(&buf, ".git/hooks/{s}", .{name}));
    }

    /// `git <args>` in this repo; stdout trimmed, gpa-owned. Fails the test on a nonzero exit.
    fn gitOut(self: *TestRepo, gpa: Allocator, io: Io, args: []const []const u8) ![]const u8 {
        const r = try runGit(gpa, io, self.root, args, .read, default_timeout_s, null);
        defer r.deinit(gpa);
        if (!r.ok()) {
            std.debug.print("git failed: {s}\n", .{r.stderr});
            return error.GitCommandFailed;
        }
        return gpa.dupe(u8, std.mem.trim(u8, r.stdout, " \t\r\n"));
    }
};

fn elapsedMs(io: Io, since: Io.Timestamp) i64 {
    return since.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
}

/// What a hook script runs to print its own process id as the OS names it: `$$` on Linux, but Git for
/// Windows' `sh` is an MSYS program whose `$$` is an MSYS pid, so it reads the Windows pid from
/// `/proc/$$/winpid`.
const hook_pid_cmd = if (ts.is_windows) "cat /proc/$$/winpid" else "echo $$";

/// Whether the process `pid_text` names runs nothing any more: it does not exist, or (Linux) is a
/// zombie awaiting its reaper.
fn processGone(pid_text: []const u8) !bool {
    const pid = try std.fmt.parseInt(platform.Pid, std.mem.trim(u8, pid_text, " \t\r\n"), 10);
    // `statFields` streams procfs (never `readFileAlloc`: procfs's st_size 0 read "" there, so a
    // zombie read as alive); null is a pid that is gone, a 'Z' state a zombie.
    const stat = (try proc.statFields(testing.allocator, testing.io, pid)) orelse return true;
    return stat.state == 'Z';
}

test "inProgressIn: a marker that cannot be examined is an error, never a marker's presence" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    if (platform.selfUid() == 0) return error.SkipZigTest; // root searches a 000 directory
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "gd", .default_dir);
    const gd = try tmp.dir.realPathFileAlloc(io, "gd", gpa);
    defer gpa.free(gd);
    try testing.expectEqual(InProgress.none, try inProgressIn(gpa, io, gd));
    try tmp.dir.writeFile(io, .{ .sub_path = "gd/MERGE_HEAD", .data = "x\n" });
    try testing.expectEqual(InProgress.merge, try inProgressIn(gpa, io, gd));
    try tmp.dir.setFilePermissions(io, "gd", @fromBackingInt(@intCast(0)), .{});
    defer tmp.dir.setFilePermissions(io, "gd", @fromBackingInt(@intCast(0o755)), .{}) catch {};
    try testing.expectError(error.AccessDenied, inProgressIn(gpa, io, gd));
}

test "tool_table: one entry per docs/server.md git row" {
    const names = [_][]const u8{
        "git_status",        "git_log",           "git_blame",      "git_diff",        "git_show",         "git_rev_parse",
        "git_branch_list",   "git_worktree_list", "git_merge_base", "git_add",         "git_unstage",      "git_rm",
        "git_mv",            "git_commit",        "git_merge",      "git_merge_abort", "git_worktree_add", "git_worktree_remove",
        "git_branch_create", "git_branch_delete", "git_fetch",      "git_push",
    };
    try testing.expectEqual(names.len, tool_table.len);
    for (tool_table, names) |t, n| try testing.expectEqualStrings(n, t.name);
}

test "validateRoot: a main checkout is ok; a subdirectory is refused naming the top level; a bare repo is refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect((try validateRoot(gpa, io, arena, repo.root)) == null);

    try repo.tmp.dir.createDirPath(io, "sub");
    const sub = try Io.Dir.path.join(gpa, &.{ repo.root, "sub" });
    defer gpa.free(sub);
    const sub_refusal = (try validateRoot(gpa, io, arena, sub)) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, sub_refusal.detail, repo.root) != null);

    var bare = testing.tmpDir(.{});
    defer bare.cleanup();
    try ts.runGit(bare.dir, io, &.{ "git", "init", "-q", "--bare" });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try bare.dir.realPath(io, &buf);
    try testing.expect((try validateRoot(gpa, io, arena, buf[0..n])) != null);
}

test "validateRoot: a linked worktree validates; a plain non-git directory is refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "worktree", "add", "-q", "-b", "lane", "wt/lane" });
    const wt = try Io.Dir.path.join(gpa, &.{ repo.root, "wt", "lane" });
    defer gpa.free(wt);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect((try validateRoot(gpa, io, arena, wt)) == null);

    var plain = testing.tmpDir(.{});
    defer plain.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try plain.dir.realPath(io, &buf);
    try testing.expect((try validateRoot(gpa, io, arena, buf[0..n])) != null);
}

test "gitStatus: in-progress detection for merge, rebase, and cherry-pick" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    // MERGE: two branches editing the same line -> a real conflicted merge in progress.
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "checkout", "-q", "-b", "feature" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "README", .data = "feature\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-am", "feature change" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "checkout", "-q", "main" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "README", .data = "main change\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-am", "main change" });
    const merge_argv = [_][]const u8{ "git", "merge", "-q", "--no-edit", "feature" };
    const merge_r = try platform.run(gpa, io, .{ .argv = &merge_argv, .cwd = .{ .dir = repo.tmp.dir } });
    gpa.free(merge_r.stdout);
    gpa.free(merge_r.stderr);

    const status1 = try gitStatus(gpa, io, arena, .{ .root = repo.root }, null);
    try testing.expect(status1 == .ok);
    try testing.expectEqual(InProgress.merge, status1.ok.in_progress);
    try testing.expect(status1.ok.unmerged.len >= 1);

    try ts.runGit(repo.tmp.dir, io, &.{ "git", "merge", "--abort" });

    // CHERRY-PICK: pick a commit that conflicts with the current tree.
    // No `--no-commit`: that flag suppresses the sequencer's own CHERRY_PICK_HEAD bookkeeping even
    // on a conflict (measured against this host's git), so detecting the in-progress state needs a
    // plain cherry-pick that stops for `--continue`/`--abort`.
    const cp_argv = [_][]const u8{ "git", "cherry-pick", "feature" };
    const cp_r = try platform.run(gpa, io, .{ .argv = &cp_argv, .cwd = .{ .dir = repo.tmp.dir } });
    gpa.free(cp_r.stdout);
    gpa.free(cp_r.stderr);
    const status2 = try gitStatus(gpa, io, arena, .{ .root = repo.root }, null);
    try testing.expect(status2 == .ok);
    try testing.expectEqual(InProgress.cherry_pick, status2.ok.in_progress);
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "cherry-pick", "--abort" });

    // REBASE: rebase main onto feature, which conflicts.
    const rb_argv = [_][]const u8{ "git", "rebase", "feature" };
    const rb_r = try platform.run(gpa, io, .{ .argv = &rb_argv, .cwd = .{ .dir = repo.tmp.dir } });
    gpa.free(rb_r.stdout);
    gpa.free(rb_r.stderr);
    const status3 = try gitStatus(gpa, io, arena, .{ .root = repo.root }, null);
    try testing.expect(status3 == .ok);
    try testing.expectEqual(InProgress.rebase, status3.ok.in_progress);
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "rebase", "--abort" });

    const status4 = try gitStatus(gpa, io, arena, .{ .root = repo.root }, null);
    try testing.expect(status4 == .ok);
    try testing.expectEqual(InProgress.none, status4.ok.in_progress);
}

test "GIT_LITERAL_PATHSPECS: a file literally named '*' is staged alone" {
    // POSIX-only: needs a file named `*`, which NTFS cannot hold (BadPathName).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "*", .data = "literal star\n" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "other.txt", .data = "other\n" });

    const result = try gitAdd(gpa, io, arena, .{ .root = repo.root, .paths = &.{"*"} });
    try testing.expect(result == .ok);
    try testing.expectEqual(@as(usize, 1), result.ok.len);
    try testing.expectEqualStrings("*", result.ok[0].path);
}

test "git_add: refuses a directory, '.', a pathspec (leading ':'), and an unknown path; a real file succeeds" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.tmp.dir.createDirPath(io, "adir");
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "adir/f.txt", .data = "x\n" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "new.txt", .data = "new\n" });

    const dir_result = try gitAdd(gpa, io, arena, .{ .root = repo.root, .paths = &.{"adir"} });
    try testing.expect(dir_result == .refused);

    const dot_result = try gitAdd(gpa, io, arena, .{ .root = repo.root, .paths = &.{"."} });
    try testing.expect(dot_result == .refused);

    const pathspec_result = try gitAdd(gpa, io, arena, .{ .root = repo.root, .paths = &.{":!nope"} });
    try testing.expect(pathspec_result == .refused);

    const unknown_result = try gitAdd(gpa, io, arena, .{ .root = repo.root, .paths = &.{"does-not-exist.txt"} });
    try testing.expect(unknown_result == .refused);

    const good_result = try gitAdd(gpa, io, arena, .{ .root = repo.root, .paths = &.{"new.txt"} });
    try testing.expect(good_result == .ok);
    try testing.expectEqual(@as(usize, 1), good_result.ok.len);
}

test "git_rm: removes clean tracked files; refuses untracked, modified, staged, directory, '.', pathspec, escaping paths; git_commit names the deletions" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.tmp.dir.createDirPath(io, "d");
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "d/a.txt", .data = "a\n" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "b\n" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "c\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "add", "d/a.txt", "b.txt", "c.txt" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-m", "files" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "untracked.txt", .data = "u\n" });

    for ([_][]const u8{ "d", ".", ":!b.txt", "untracked.txt", "nope.txt", "../x" }) |bad| {
        const r = try gitRm(gpa, io, arena, .{ .root = repo.root, .paths = &.{bad} });
        try testing.expect(r == .refused);
    }
    try testing.expect((try gitRm(gpa, io, arena, .{ .root = repo.root, .paths = &.{} })) == .refused);
    try testing.expect(platform.fileExists(io, try Io.Dir.path.join(arena, &.{ repo.root, "untracked.txt" })));

    // A modified work tree file is git's own refusal, and nothing else in the call is removed.
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "changed\n" });
    const mod = try gitRm(gpa, io, arena, .{ .root = repo.root, .paths = &.{ "c.txt", "b.txt" } });
    try testing.expect(mod == .refused);
    try testing.expect(platform.fileExists(io, try Io.Dir.path.join(arena, &.{ repo.root, "c.txt" })));
    // A staged change (index differs from HEAD) is refused too.
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "add", "b.txt" });
    try testing.expect((try gitRm(gpa, io, arena, .{ .root = repo.root, .paths = &.{"b.txt"} })) == .refused);
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "restore", "--staged", "--worktree", "b.txt" });

    const ok = try gitRm(gpa, io, arena, .{ .root = repo.root, .paths = &.{ "d/a.txt", "c.txt" } });
    try testing.expect(ok == .ok);
    try testing.expectEqual(@as(usize, 2), ok.ok.len);
    for (ok.ok) |e| try testing.expectEqual(@as(u8, 'D'), e.index);
    try testing.expect(!platform.fileExists(io, try Io.Dir.path.join(arena, &.{ repo.root, "c.txt" })));

    const commit = try gitCommit(gpa, io, arena, .{ .root = repo.root, .message = "rm", .paths = &.{ "d/a.txt", "c.txt" } });
    try testing.expect(commit == .ok);
    try testing.expectEqual(@as(usize, 2), commit.ok.paths.len);
}

test "git_rm: a path through a symlinked directory that leaves the root is refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    var outside = testing.tmpDir(.{});
    defer outside.cleanup();
    try outside.dir.writeFile(io, .{ .sub_path = "victim.txt", .data = "v\n" });
    var obuf: [Io.Dir.max_path_bytes]u8 = undefined;
    const on = try outside.dir.realPath(io, &obuf);
    const link = try Io.Dir.path.join(arena, &.{ repo.root, "esc" });
    try ts.symLinkAbsolute(io, obuf[0..on], link, .{ .is_directory = true });

    const r = try gitRm(gpa, io, arena, .{ .root = repo.root, .paths = &.{"esc/victim.txt"} });
    try testing.expect(r == .refused);
    try testing.expect(std.mem.find(u8, r.refused.detail, "outside the root") != null);
    try testing.expect(platform.fileExists(io, try Io.Dir.path.join(arena, &.{ obuf[0..on], "victim.txt" })));
    const m = try gitMv(gpa, io, arena, .{ .root = repo.root, .from = "README", .to = "esc/victim2.txt" });
    try testing.expect(m == .refused);
    try testing.expect(std.mem.find(u8, m.refused.detail, "outside the root") != null);
    const m2 = try gitMv(gpa, io, arena, .{ .root = repo.root, .from = "esc/victim.txt", .to = "x.txt" });
    try testing.expect(m2 == .refused);
}

test "git_mv: renames a file and a directory; refuses untracked from, existing to, missing parent; git_commit names both sides" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.tmp.dir.createDirPath(io, "dir");
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "dir/one.txt", .data = "one one one one\n" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "dir/two.txt", .data = "two two two two\n" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "f.txt", .data = "file file file\n" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "other.txt", .data = "other\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "add", "dir/one.txt", "dir/two.txt", "f.txt", "other.txt" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-m", "files" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "untracked.txt", .data = "u\n" });

    try testing.expect((try gitMv(gpa, io, arena, .{ .root = repo.root, .from = "untracked.txt", .to = "n.txt" })) == .refused);
    try testing.expect((try gitMv(gpa, io, arena, .{ .root = repo.root, .from = "f.txt", .to = "other.txt" })) == .refused);
    try testing.expect((try gitMv(gpa, io, arena, .{ .root = repo.root, .from = "f.txt", .to = "dir" })) == .refused);
    try testing.expect((try gitMv(gpa, io, arena, .{ .root = repo.root, .from = "f.txt", .to = "f.txt" })) == .refused);
    const noparent = try gitMv(gpa, io, arena, .{ .root = repo.root, .from = "f.txt", .to = "nodir/f.txt" });
    try testing.expect(noparent == .refused);
    try testing.expect(std.mem.find(u8, noparent.refused.detail, "does not exist") != null);
    try testing.expect(!platform.fileExists(io, try Io.Dir.path.join(arena, &.{ repo.root, "nodir" })));
    for ([_][]const u8{ "/abs", ":!x", "a/../b", "." }) |bad| {
        try testing.expect((try gitMv(gpa, io, arena, .{ .root = repo.root, .from = "f.txt", .to = bad })) == .refused);
        try testing.expect((try gitMv(gpa, io, arena, .{ .root = repo.root, .from = bad, .to = "zz.txt" })) == .refused);
    }

    const file_mv = try gitMv(gpa, io, arena, .{ .root = repo.root, .from = "f.txt", .to = "g.txt" });
    try testing.expect(file_mv == .ok);
    try testing.expectEqual(@as(usize, 2), file_mv.ok.len); // rename detection is off: D old, A new
    try testing.expect(platform.fileExists(io, try Io.Dir.path.join(arena, &.{ repo.root, "g.txt" })));
    try testing.expect(!platform.fileExists(io, try Io.Dir.path.join(arena, &.{ repo.root, "f.txt" })));

    const dir_mv = try gitMv(gpa, io, arena, .{ .root = repo.root, .from = "dir", .to = "renamed" });
    try testing.expect(dir_mv == .ok);
    try testing.expectEqual(@as(usize, 6), dir_mv.ok.len);

    const commit = try gitCommit(gpa, io, arena, .{
        .root = repo.root,
        .message = "mv",
        .paths = &.{ "f.txt", "g.txt", "dir/one.txt", "dir/two.txt", "renamed/one.txt", "renamed/two.txt" },
    });
    try testing.expect(commit == .ok);
    // Naming only the new side leaves the old side's deletion staged: the assertion refuses.
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "mv", "other.txt", "moved.txt" });
    const half = try gitCommit(gpa, io, arena, .{ .root = repo.root, .message = "mv", .paths = &.{"moved.txt"} });
    try testing.expect(half == .refused);
    try testing.expect(std.mem.find(u8, half.refused.detail, "other.txt") != null);
}

test "git_commit: a stray staged file refuses and lists the difference" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a\n" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "stray.txt", .data = "stray\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "add", "stray.txt" }); // staged by "another agent"

    const result = try gitCommit(gpa, io, arena, .{ .root = repo.root, .message = "add a", .paths = &.{"a.txt"} });
    try testing.expect(result == .refused);
    try testing.expect(std.mem.find(u8, result.refused.detail, "stray.txt") != null);

    // Recovery: git_unstage removes the stray file, then the commit succeeds naming only a.txt.
    const unstage_result = try gitUnstage(gpa, io, arena, .{ .root = repo.root, .paths = &.{"stray.txt"} });
    try testing.expect(unstage_result == .ok);
    const commit_result = try gitCommit(gpa, io, arena, .{ .root = repo.root, .message = "add a", .paths = &.{"a.txt"} });
    try testing.expect(commit_result == .ok);
    try testing.expectEqual(@as(usize, 1), commit_result.ok.paths.len);
}

test "git_commit: a merge commit's staged set (the resolution) is exactly its own paths" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "checkout", "-q", "-b", "feature" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "README", .data = "feature\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-am", "feature change" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "checkout", "-q", "main" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "README", .data = "main change\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-am", "main change" });
    const merge_argv = [_][]const u8{ "git", "merge", "-q", "--no-edit", "feature" };
    const merge_r = try platform.run(gpa, io, .{ .argv = &merge_argv, .cwd = .{ .dir = repo.tmp.dir } });
    gpa.free(merge_r.stdout);
    gpa.free(merge_r.stderr);

    try repo.tmp.dir.writeFile(io, .{ .sub_path = "README", .data = "resolved\n" });
    const result = try gitCommit(gpa, io, arena, .{ .root = repo.root, .message = "resolve merge", .paths = &.{"README"} });
    try testing.expect(result == .ok);

    const parents_r = try runGit(gpa, io, repo.root, &.{ "rev-parse", "HEAD^1", "HEAD^2" }, .read, default_timeout_s, null);
    defer parents_r.deinit(gpa);
    try testing.expect(parents_r.ok()); // HEAD really is a two-parent merge commit
}

test "git_commit: a refused trailer is refused; an unlisted trailer is not" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.tmp.dir.writeFile(io, .{
        .sub_path = config.project_config_filename,
        .data = "{\"git\": {\"commit\": {\"refuse_trailers\": [\"Co-Authored-By\"]}}}",
    });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a\n" });

    const bad = try gitCommit(gpa, io, arena, .{
        .root = repo.root,
        .message = "add a\n\nCo-Authored-By: Someone <s@example.com>",
        .paths = &.{"a.txt"},
    });
    try testing.expect(bad == .refused);
    try testing.expect(std.mem.find(u8, bad.refused.detail, "Co-Authored-By") != null);

    const good = try gitCommit(gpa, io, arena, .{
        .root = repo.root,
        .message = "add a\n\nReviewed-By: Someone <s@example.com>",
        .paths = &.{ "a.txt", config.project_config_filename },
    });
    try testing.expect(good == .ok);
}

test "git_push: a rejected push is not retried" {
    const gpa = testing.allocator;
    const io = testing.io;

    const FakeRunner = struct {
        gpa: Allocator,
        calls: *u32,
        fn run(self: @This(), attempt_idx: u32) !PushAttempt {
            _ = attempt_idx;
            self.calls.* += 1;
            return .{ .exit_code = 1, .stderr = try self.gpa.dupe(u8, " ! [rejected]        main -> main (non-fast-forward)\nerror: failed to push some refs to 'x'\n") };
        }
    };
    var calls: u32 = 0;
    const runner: FakeRunner = .{ .gpa = gpa, .calls = &calls };
    var report_arena = std.heap.ArenaAllocator.init(gpa);
    defer report_arena.deinit();
    const report = try runPushWithRetry(gpa, report_arena.allocator(), io, "origin", "main", .{ .attempts = 5, .retry_on = &.{ .network, .auth } }, runner);
    try testing.expectEqual(@as(u32, 1), calls);
    try testing.expectEqual(PushClass.rejected, report.class);
    try testing.expect(!report.ok);
}

test "git_push: network failure retries up to attempts, then reports failure" {
    const gpa = testing.allocator;
    const io = testing.io;

    const FakeRunner = struct {
        gpa: Allocator,
        calls: *u32,
        fn run(self: @This(), attempt_idx: u32) !PushAttempt {
            _ = attempt_idx;
            self.calls.* += 1;
            return .{ .exit_code = 1, .stderr = try self.gpa.dupe(u8, "fatal: unable to access 'https://example/': Could not resolve host: example") };
        }
    };
    var calls: u32 = 0;
    const runner: FakeRunner = .{ .gpa = gpa, .calls = &calls };
    var report_arena = std.heap.ArenaAllocator.init(gpa);
    defer report_arena.deinit();
    const report = try runPushWithRetry(gpa, report_arena.allocator(), io, "origin", "main", .{ .attempts = 3, .retry_on = &.{.network}, .delay_s = 0 }, runner);
    try testing.expectEqual(@as(u32, 3), calls);
    try testing.expectEqual(PushClass.network, report.class);
    try testing.expect(!report.ok);
}

test "git_push: a network failure NOT listed in retry_on is not retried" {
    const gpa = testing.allocator;
    const io = testing.io;

    const FakeRunner = struct {
        gpa: Allocator,
        calls: *u32,
        fn run(self: @This(), attempt_idx: u32) !PushAttempt {
            _ = attempt_idx;
            self.calls.* += 1;
            return .{ .exit_code = 128, .stderr = try self.gpa.dupe(u8, "fatal: unable to access 'https://x/': Failed to connect to x port 443: Connection refused\n") };
        }
    };
    var calls: u32 = 0;
    const runner: FakeRunner = .{ .gpa = gpa, .calls = &calls };
    var report_arena = std.heap.ArenaAllocator.init(gpa);
    defer report_arena.deinit();
    _ = try runPushWithRetry(gpa, report_arena.allocator(), io, "origin", "main", .{ .attempts = 5, .retry_on = &.{.auth} }, runner);
    try testing.expectEqual(@as(u32, 1), calls);
}

test "git_push: succeeds on a later attempt stops the retry loop immediately" {
    const gpa = testing.allocator;
    const io = testing.io;

    const FakeRunner = struct {
        gpa: Allocator,
        calls: *u32,
        fn run(self: @This(), attempt_idx: u32) !PushAttempt {
            self.calls.* += 1;
            if (attempt_idx < 2) return .{ .exit_code = 128, .stderr = try self.gpa.dupe(u8, "fatal: unable to access 'https://x/': Could not resolve host: x\n") };
            return .{ .exit_code = 0, .stderr = try self.gpa.dupe(u8, "") };
        }
    };
    var calls: u32 = 0;
    const runner: FakeRunner = .{ .gpa = gpa, .calls = &calls };
    var report_arena = std.heap.ArenaAllocator.init(gpa);
    defer report_arena.deinit();
    const report = try runPushWithRetry(gpa, report_arena.allocator(), io, "origin", "main", .{ .attempts = 5, .retry_on = &.{.network}, .delay_s = 0 }, runner);
    try testing.expectEqual(@as(u32, 2), calls);
    try testing.expect(report.ok);
}

test "classifyPush: canned stderr text classifies rejected/network/auth/unknown; exit 0 is always ok" {
    const ssh_tail = "fatal: Could not read from remote repository.\n\nPlease make sure you have the correct access rights\nand the repository exists.\n";
    try testing.expectEqual(PushClass.ok, classifyPush(0, "warning: something"));
    try testing.expectEqual(PushClass.rejected, classifyPush(1, " ! [rejected]        main -> main (non-fast-forward)\nerror: failed to push some refs to 'x'\n"));
    try testing.expectEqual(PushClass.rejected, classifyPush(1, "remote: error: hook declined to update refs/heads/main\nTo x\n ! [remote rejected] main -> main (hook declined)\nerror: failed to push some refs to 'x'\n"));
    try testing.expectEqual(PushClass.network, classifyPush(128, "fatal: unable to access 'https://x/': Could not resolve host: x\n"));
    try testing.expectEqual(PushClass.network, classifyPush(128, "ssh: connect to host x port 22: Connection refused\n" ++ ssh_tail));
    try testing.expectEqual(PushClass.auth, classifyPush(128, "remote: Invalid username or password.\nfatal: Authentication failed for 'https://x/'\n"));
    try testing.expectEqual(PushClass.auth, classifyPush(128, "git@x: Permission denied (publickey).\n" ++ ssh_tail));
    try testing.expectEqual(PushClass.unknown, classifyPush(128, "ERROR: Repository not found.\n" ++ ssh_tail));
    try testing.expectEqual(PushClass.unknown, classifyPush(1, "fatal: something completely unrecognized"));
}

test "classifyPush: only git's own lines are evidence -- an HTTPS 403 is auth, a declining pre-push hook is rejected" {
    // A15: the 403 line ends at the code (a newline follows, never a space), and it contains
    // "unable to access", which alone would read as network.
    try testing.expectEqual(PushClass.auth, classifyPush(128, "fatal: unable to access 'https://x/': The requested URL returned error: 403\n"));
    try testing.expectEqual(PushClass.auth, classifyPush(128, "fatal: unable to access 'https://x/': The requested URL returned error: 401"));
    try testing.expectEqual(PushClass.network, classifyPush(128, "fatal: unable to access 'https://x/': The requested URL returned error: 4031\n"));
    // A pre-push hook's own words are not git's: the transport worked and a hook declined.
    try testing.expectEqual(PushClass.rejected, classifyPush(1, "Connection refused\nFailed to connect to lint server\nerror: failed to push some refs to '/x/remote.git'\n"));
    try testing.expectEqual(PushClass.rejected, classifyPush(1, "Authentication failed\nerror: failed to push some refs to '/x/remote.git'\n"));
}

test "git_push: a real declining pre-push hook that prints network words classifies rejected and is not retried" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const bare_path = try repo.addBareRemote(gpa, io, "origin");
    defer gpa.free(bare_path);
    try repo.writeHook(io, "pre-push", "#!/bin/sh\necho 'Connection refused' >&2\necho 'Could not resolve host: lint' >&2\nexit 1\n");

    const runner: GitPushRunner = .{ .gpa = gpa, .io = io, .root = repo.root, .remote = "origin", .branch = "main", .core_ssh_command = null };
    var report_arena = std.heap.ArenaAllocator.init(gpa);
    defer report_arena.deinit();
    const report = try runPushWithRetry(gpa, report_arena.allocator(), io, "origin", "main", .{ .attempts = 3, .retry_on = &.{ .network, .auth } }, runner);
    try testing.expectEqual(PushClass.rejected, report.class);
    try testing.expectEqual(@as(u32, 1), report.attempts);
    try testing.expect(!report.ok);
}

test "git_push: a remote absent from git config is refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const result = try gitPush(gpa, io, arena, .{ .root = repo.root, .remotes = &.{"nope"} });
    try testing.expect(result == .refused);
    try testing.expect(std.mem.find(u8, result.refused.detail, "nope") != null);
}

test "git_push: a detached HEAD is refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "checkout", "-q", "--detach", "HEAD" });
    const result = try gitPush(gpa, io, arena, .{ .root = repo.root, .remotes = &.{"origin"} });
    try testing.expect(result == .refused);
    try testing.expect(std.mem.find(u8, result.refused.detail, "detached") != null);
}

test "git_push: no remotes named or configured is refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const result = try gitPush(gpa, io, arena, .{ .root = repo.root });
    try testing.expect(result == .refused);
}

test "git_push: end-to-end against a real bare 'remote' repo pushed to by file path" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    var bare = testing.tmpDir(.{});
    defer bare.cleanup();
    try ts.runGit(bare.dir, io, &.{ "git", "init", "-q", "--bare" });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try bare.dir.realPath(io, &buf);
    const bare_path = try gpa.dupe(u8, buf[0..n]);
    defer gpa.free(bare_path);
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "remote", "add", "origin", bare_path });

    const result = try gitPush(gpa, io, arena, .{ .root = repo.root, .remotes = &.{"origin"} });
    try testing.expect(result == .ok);
    try testing.expectEqual(@as(usize, 1), result.ok.len);
    try testing.expect(result.ok[0].ok);
    try testing.expectEqualStrings("origin", result.ok[0].remote);

    // Verify by reading the bare repo's own HEAD-equivalent ref.
    const rp = try runGit(gpa, io, bare_path, &.{ "rev-parse", "main" }, .read, default_timeout_s, null);
    defer rp.deinit(gpa);
    try testing.expect(rp.ok());
}

test "git_fetch: a new remote commit moves the remote-tracking ref and git_status behind goes 0 to 1; local branch and work tree untouched" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    var bare = testing.tmpDir(.{});
    defer bare.cleanup();
    try ts.runGit(bare.dir, io, &.{ "git", "init", "-q", "--bare", "-b", "main" });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const bare_path = try gpa.dupe(u8, buf[0..try bare.dir.realPath(io, &buf)]);
    defer gpa.free(bare_path);
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "remote", "add", "origin", bare_path });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "push", "-q", "-u", "origin", "main" });

    const before_status = try gitStatus(gpa, io, arena, .{ .root = repo.root }, null);
    try testing.expectEqual(@as(u32, 0), before_status.ok.behind);
    const head_before = try repo.gitOut(gpa, io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head_before);

    // Another clone pushes a commit.
    var other = testing.tmpDir(.{});
    defer other.cleanup();
    try ts.runGit(other.dir, io, &.{ "git", "clone", "-q", bare_path, "c" });
    try ts.runGit(other.dir, io, &.{ "git", "-C", "c", "config", "user.email", "t@example.com" });
    try ts.runGit(other.dir, io, &.{ "git", "-C", "c", "config", "user.name", "t" });
    try other.dir.writeFile(io, .{ .sub_path = "c/new.txt", .data = "n\n" });
    try ts.runGit(other.dir, io, &.{ "git", "-C", "c", "add", "new.txt" });
    try ts.runGit(other.dir, io, &.{ "git", "-C", "c", "commit", "-q", "-m", "remote work" });
    try ts.runGit(other.dir, io, &.{ "git", "-C", "c", "push", "-q", "origin", "main" });

    // No `remotes`, no config: the branch's upstream remote.
    const result = try gitFetch(gpa, io, arena, .{ .root = repo.root });
    try testing.expect(result == .ok);
    try testing.expectEqual(@as(usize, 1), result.ok.len);
    const rep = result.ok[0];
    try testing.expect(rep.ok);
    try testing.expectEqual(PushClass.ok, rep.class);
    try testing.expectEqual(@as(u32, 1), rep.attempts);
    try testing.expectEqualStrings("origin", rep.remote);
    try testing.expectEqual(@as(usize, 1), rep.updated.len);
    try testing.expectEqualStrings("refs/remotes/origin/main", rep.updated[0].ref);
    try testing.expectEqualStrings(head_before, rep.updated[0].from.?);
    try testing.expect(rep.updated[0].to != null);

    const after_status = try gitStatus(gpa, io, arena, .{ .root = repo.root }, null);
    try testing.expectEqual(@as(u32, 1), after_status.ok.behind);
    const head_after = try repo.gitOut(gpa, io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head_after);
    try testing.expectEqualStrings(head_before, head_after);
    try testing.expect(!platform.fileExists(io, try Io.Dir.path.join(arena, &.{ repo.root, "new.txt" })));

    // Nothing new: an empty `updated`.
    const again = try gitFetch(gpa, io, arena, .{ .root = repo.root, .remotes = &.{"origin"} });
    try testing.expect(again == .ok);
    try testing.expectEqual(@as(usize, 0), again.ok[0].updated.len);

    // It never prunes: the remote's branch deleted, the tracking ref stays.
    try ts.runGit(other.dir, io, &.{ "git", "-C", "c", "push", "-q", "origin", "main:gone" });
    _ = try gitFetch(gpa, io, arena, .{ .root = repo.root });
    try ts.runGit(other.dir, io, &.{ "git", "-C", "c", "push", "-q", "origin", ":gone" });
    const kept = try gitFetch(gpa, io, arena, .{ .root = repo.root });
    try testing.expect(kept == .ok);
    const ref = try repo.gitOut(gpa, io, &.{ "rev-parse", "--verify", "-q", "refs/remotes/origin/gone" });
    defer gpa.free(ref);
}

test "git_fetch: refuses a missing remote, a remote spelled as an option, and no remote at all" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const missing = try gitFetch(gpa, io, arena, .{ .root = repo.root, .remotes = &.{"nope"} });
    try testing.expect(missing == .refused);
    try testing.expect(std.mem.find(u8, missing.refused.detail, "not configured") != null);
    const opt = try gitFetch(gpa, io, arena, .{ .root = repo.root, .remotes = &.{"--upload-pack=touch pwned"} });
    try testing.expect(opt == .refused);
    try testing.expect(std.mem.find(u8, opt.refused.detail, "must not start with '-'") != null);
    const none = try gitFetch(gpa, io, arena, .{ .root = repo.root });
    try testing.expect(none == .refused);
    try testing.expect(std.mem.find(u8, none.refused.detail, "no remotes") != null);
}

test "git_fetch: an unreachable remote is classified network and retried per git.push.retry; a remote that is not a repository is unknown and not retried" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    // Port 1 on loopback: refused at once, nothing leaves the machine.
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "remote", "add", "down", "http://127.0.0.1:1/r.git" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = ".workbench.json", .data = "{\"git\":{\"push\":{\"remotes\":[\"down\"],\"retry\":{\"down\":{\"attempts\":3,\"retry_on\":[\"network\"],\"delay_s\":0}}}}}" });

    const result = try gitFetch(gpa, io, arena, .{ .root = repo.root });
    try testing.expect(result == .refused);
    try testing.expect(std.mem.find(u8, result.refused.detail, "\"class\":\"network\"") != null);
    try testing.expect(std.mem.find(u8, result.refused.detail, "\"attempts\":3") != null);

    const bare_path = try Io.Dir.path.join(arena, &.{ repo.root, "not-a-repo" });
    try repo.tmp.dir.createDirPath(io, "not-a-repo");
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "remote", "add", "bad", bare_path });
    const bad = try gitFetch(gpa, io, arena, .{ .root = repo.root, .remotes = &.{"bad"} });
    try testing.expect(bad == .refused);
    try testing.expect(std.mem.find(u8, bad.refused.detail, "\"attempts\":1") != null);
}

test "git_blame: attributes each line of a two-commit file; refuses past EOF, a bad range, the line cap, an option rev and a directory" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "f.txt", .data = "one\ntwo\nthree\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "add", "f.txt" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-m", "first version" });
    const first = try repo.gitOut(gpa, io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(first);
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "f.txt", .data = "one\nTWO\nthree\nfour\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-a", "-m", "second version" });
    const second = try repo.gitOut(gpa, io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(second);

    const r = try gitBlame(gpa, io, arena, .{ .root = repo.root, .path = "f.txt", .lines = .{ .start = 1, .end = 4 } }, null);
    try testing.expect(r == .ok);
    const e = r.ok;
    try testing.expectEqual(@as(usize, 4), e.len);
    const want = [_]struct { sha: []const u8, text: []const u8, summary: []const u8, orig: u32 }{
        .{ .sha = first, .text = "one", .summary = "first version", .orig = 1 },
        .{ .sha = second, .text = "TWO", .summary = "second version", .orig = 2 },
        .{ .sha = first, .text = "three", .summary = "first version", .orig = 3 },
        .{ .sha = second, .text = "four", .summary = "second version", .orig = 4 },
    };
    for (e, want, 1..) |got, w, n| {
        try testing.expectEqual(@as(u32, @intCast(n)), got.line);
        try testing.expectEqualStrings(w.sha, got.sha);
        try testing.expectEqualStrings(w.text, got.content);
        try testing.expectEqualStrings(w.summary, got.summary);
        try testing.expectEqual(w.orig, got.orig_line);
        try testing.expectEqualStrings("f.txt", got.orig_path);
        try testing.expectEqualStrings("workbench test <workbench-test@example.com>", got.author);
        try testing.expect(got.author_date.len == 25 and got.author_date[10] == 'T');
    }

    // A narrower range, and the same file at the first commit.
    const mid = try gitBlame(gpa, io, arena, .{ .root = repo.root, .path = "f.txt", .rev = first, .lines = .{ .start = 2, .end = 2 } }, null);
    try testing.expectEqual(@as(usize, 1), mid.ok.len);
    try testing.expectEqualStrings("two", mid.ok[0].content);

    // An `end` past EOF is git's own clamp; a `start` past EOF is its refusal.
    const clamped = try gitBlame(gpa, io, arena, .{ .root = repo.root, .path = "f.txt", .lines = .{ .start = 3, .end = 9 } }, null);
    try testing.expectEqual(@as(usize, 2), clamped.ok.len);
    const past = try gitBlame(gpa, io, arena, .{ .root = repo.root, .path = "f.txt", .lines = .{ .start = 5, .end = 9 } }, null);
    try testing.expect(past == .refused);
    try testing.expect(std.mem.find(u8, past.refused.detail, "has only 4 lines") != null);
    try testing.expect((try gitBlame(gpa, io, arena, .{ .root = repo.root, .path = "f.txt", .lines = .{ .start = 0, .end = 1 } }, null)) == .refused);
    try testing.expect((try gitBlame(gpa, io, arena, .{ .root = repo.root, .path = "f.txt", .lines = .{ .start = 3, .end = 2 } }, null)) == .refused);
    try testing.expect((try gitBlame(gpa, io, arena, .{ .root = repo.root, .path = "nope.txt", .lines = .{ .start = 1, .end = 1 } }, null)) == .refused);
    try testing.expect((try gitBlame(gpa, io, arena, .{ .root = repo.root, .path = "f.txt", .rev = "--output=x", .lines = .{ .start = 1, .end = 1 } }, null)) == .refused);
    try testing.expect((try gitBlame(gpa, io, arena, .{ .root = repo.root, .path = "../f.txt", .lines = .{ .start = 1, .end = 1 } }, null)) == .refused);

    // The cap: exactly max_blame_lines is allowed (clamped to the file's end), one more is ours.
    const over = try gitBlame(gpa, io, arena, .{ .root = repo.root, .path = "f.txt", .lines = .{ .start = 1, .end = max_blame_lines + 1 } }, null);
    try testing.expect(over == .refused);
    try testing.expect(std.mem.find(u8, over.refused.detail, "the most one call blames") != null);
    const at_cap = try gitBlame(gpa, io, arena, .{ .root = repo.root, .path = "f.txt", .lines = .{ .start = 1, .end = max_blame_lines } }, null);
    try testing.expectEqual(@as(usize, 4), at_cap.ok.len);
}

test "git_log pickaxe: -S finds the commit that added a string and not one touching other lines; -G matches a regex; combines with paths; empty refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "p.txt", .data = "alpha\nbeta\n" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "q.txt", .data = "q\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "add", "p.txt", "q.txt" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-m", "add files" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "p.txt", .data = "alpha\nbeta\nneedle42\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-a", "-m", "add needle" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "p.txt", .data = "alpha\nBETA\nneedle42\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-a", "-m", "touch other line" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "q.txt", .data = "q\nneedle42\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-a", "-m", "needle in q" });

    const s = try gitLog(gpa, io, arena, .{ .root = repo.root, .max_count = 10, .pickaxe = .{ .string = "needle42" } }, null);
    try testing.expectEqual(@as(usize, 2), s.ok.len);
    try testing.expectEqualStrings("needle in q", s.ok[0].subject);
    try testing.expectEqualStrings("add needle", s.ok[1].subject);

    const scoped = try gitLog(gpa, io, arena, .{ .root = repo.root, .max_count = 10, .pickaxe = .{ .string = "needle42" }, .paths = &.{"p.txt"} }, null);
    try testing.expectEqual(@as(usize, 1), scoped.ok.len);
    try testing.expectEqualStrings("add needle", scoped.ok[0].subject);

    const limited = try gitLog(gpa, io, arena, .{ .root = repo.root, .max_count = 1, .pickaxe = .{ .string = "needle42" } }, null);
    try testing.expectEqual(@as(usize, 1), limited.ok.len);

    const rx = try gitLog(gpa, io, arena, .{ .root = repo.root, .max_count = 10, .pickaxe = .{ .regex = "^BETA$" } }, null);
    try testing.expectEqual(@as(usize, 1), rx.ok.len);
    try testing.expectEqualStrings("touch other line", rx.ok[0].subject);

    // A text that looks like an option is a search string, not an option.
    const opt = try gitLog(gpa, io, arena, .{ .root = repo.root, .max_count = 10, .pickaxe = .{ .string = "--output=x" } }, null);
    try testing.expectEqual(@as(usize, 0), opt.ok.len);
    try testing.expect((try gitLog(gpa, io, arena, .{ .root = repo.root, .max_count = 10, .pickaxe = .{ .string = "" } }, null)) == .refused);
}

/// A repo with `feat` (one commit adding feat.txt) branched off the base commit, and main one commit
/// ahead (main.txt); HEAD on main.
fn lanePair(repo: *TestRepo, io: Io) !void {
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "switch", "-q", "-c", "feat" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "feat.txt", .data = "feat\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "add", "feat.txt" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-m", "feat work" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "switch", "-q", "main" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "main.txt", .data = "main\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "add", "main.txt" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-m", "main work" });
}

test "git_merge: a clean merge lands a --no-ff merge commit with the message; refusals" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try lanePair(&repo, io);

    for ([_][]const u8{ "--abort", "-s", "nope-branch" }) |bad|
        try testing.expect((try gitMerge(gpa, io, arena, .{ .root = repo.root, .branch = bad, .message = "m" })) == .refused);
    try testing.expect((try gitMerge(gpa, io, arena, .{ .root = repo.root, .branch = "feat", .message = "" })) == .refused);

    // A dirty tracked file refuses; an untracked file does not.
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "main.txt", .data = "dirty\n" });
    const dirty = try gitMerge(gpa, io, arena, .{ .root = repo.root, .branch = "feat", .message = "m" });
    try testing.expect(dirty == .refused);
    try testing.expect(std.mem.find(u8, dirty.refused.detail, "main.txt") != null);
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "checkout", "-q", "--", "main.txt" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "untracked.txt", .data = "u\n" });

    const r = try gitMerge(gpa, io, arena, .{ .root = repo.root, .branch = "feat", .message = "merge feat into main\n\nbody" });
    try testing.expect(r == .ok);
    try testing.expect(r.ok.merged);
    try testing.expectEqual(@as(usize, 0), r.ok.conflicts.len);
    try testing.expect(r.ok.hook_refused == null);
    const parents = try repo.gitOut(gpa, io, &.{ "rev-list", "--parents", "-n1", "HEAD" });
    defer gpa.free(parents);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, parents, " ")); // the commit's two parents
    const subject = try repo.gitOut(gpa, io, &.{ "log", "-1", "--format=%s" });
    defer gpa.free(subject);
    try testing.expectEqualStrings("merge feat into main", subject);
    const head_now = try repo.gitOut(gpa, io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head_now);
    try testing.expectEqualStrings(r.ok.sha.?, head_now);

    // Merging again: already merged, nothing happens.
    const again = try gitMerge(gpa, io, arena, .{ .root = repo.root, .branch = "feat", .message = "again" });
    try testing.expect(again == .ok);
    try testing.expect(again.ok.up_to_date and !again.ok.merged and again.ok.sha == null);

    // A detached HEAD refuses.
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "checkout", "-q", "--detach" });
    try testing.expect((try gitMerge(gpa, io, arena, .{ .root = repo.root, .branch = "feat", .message = "m" })) == .refused);
}

test "git_merge: a conflict is a list, a second merge or a bad abort is refused, resolving and git_commit lands the merge; abort restores" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "base\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "add", "c.txt" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-m", "c base" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "switch", "-q", "-c", "feat" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "feat\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-a", "-m", "feat c" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "switch", "-q", "main" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "main\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-a", "-m", "main c" });
    const head = try repo.gitOut(gpa, io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head);

    // No merge yet: abort refuses.
    try testing.expect((try gitMergeAbort(gpa, io, arena, .{ .root = repo.root })) == .refused);

    const r = try gitMerge(gpa, io, arena, .{ .root = repo.root, .branch = "feat", .message = "merge feat" });
    try testing.expect(r == .ok);
    try testing.expect(!r.ok.merged and r.ok.sha == null and r.ok.hook_refused == null);
    try testing.expectEqual(@as(usize, 1), r.ok.conflicts.len);
    try testing.expectEqualStrings("c.txt", r.ok.conflicts[0]);
    // In progress: a second merge is refused.
    const second = try gitMerge(gpa, io, arena, .{ .root = repo.root, .branch = "feat", .message = "merge feat" });
    try testing.expect(second == .refused);
    try testing.expect(std.mem.find(u8, second.refused.detail, "merge is in progress") != null);

    // Abort restores the tree.
    const ab = try gitMergeAbort(gpa, io, arena, .{ .root = repo.root });
    try testing.expect(ab == .ok);
    try testing.expectEqualStrings(head, ab.ok.head.?);
    const clean = try repo.gitOut(gpa, io, &.{ "status", "--porcelain", "--untracked-files=no" });
    defer gpa.free(clean);
    try testing.expectEqual(@as(usize, 0), clean.len);

    // Again, resolved by hand and committed with git_commit naming the staged set.
    const again = try gitMerge(gpa, io, arena, .{ .root = repo.root, .branch = "feat", .message = "merge feat" });
    try testing.expectEqual(@as(usize, 1), again.ok.conflicts.len);
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "resolved\n" });
    const commit = try gitCommit(gpa, io, arena, .{ .root = repo.root, .message = "merge feat", .paths = &.{"c.txt"} });
    try testing.expect(commit == .ok);
    const parents = try repo.gitOut(gpa, io, &.{ "rev-list", "--parents", "-n1", "HEAD" });
    defer gpa.free(parents);
    var it = std.mem.tokenizeScalar(u8, parents, ' ');
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    try testing.expectEqual(@as(usize, 3), n); // the commit and its two parents
    try testing.expect((try gitMergeAbort(gpa, io, arena, .{ .root = repo.root })) == .refused);
}

test "git_merge: a declining pre-merge-commit hook is hook_refused with its stderr, the merge stays in progress and aborts" {
    if (ts.is_windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try lanePair(&repo, io);
    try repo.writeHook(io, "pre-merge-commit", "#!/bin/sh\necho hook says no >&2\nexit 1\n");

    const r = try gitMerge(gpa, io, arena, .{ .root = repo.root, .branch = "feat", .message = "merge feat" });
    try testing.expect(r == .ok);
    try testing.expect(!r.ok.merged and r.ok.conflicts.len == 0);
    try testing.expect(r.ok.hook_refused != null);
    try testing.expect(std.mem.find(u8, r.ok.hook_refused.?.stderr_tail, "hook says no") != null);
    const ab = try gitMergeAbort(gpa, io, arena, .{ .root = repo.root });
    try testing.expect(ab == .ok);
}

test "git_branch_create and git_branch_delete: round trip; refuses existing, option-shaped, current, checked-out and unmerged" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const head = try repo.gitOut(gpa, io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head);

    const c = try gitBranchCreate(gpa, io, arena, .{ .root = repo.root, .name = "lane-a" });
    try testing.expect(c == .ok);
    try testing.expectEqualStrings(head, c.ok.sha);
    try testing.expect((try gitBranchCreate(gpa, io, arena, .{ .root = repo.root, .name = "lane-a" })) == .refused);
    try testing.expect((try gitBranchCreate(gpa, io, arena, .{ .root = repo.root, .name = "--force" })) == .refused);
    try testing.expect((try gitBranchCreate(gpa, io, arena, .{ .root = repo.root, .name = "bad..name" })) == .refused);
    try testing.expect((try gitBranchCreate(gpa, io, arena, .{ .root = repo.root, .name = "x", .base = "--all" })) == .refused);
    try testing.expect((try gitBranchCreate(gpa, io, arena, .{ .root = repo.root, .name = "y", .base = "nope" })) == .refused);

    const d = try gitBranchDelete(gpa, io, arena, .{ .root = repo.root, .name = "lane-a" });
    try testing.expect(d == .ok);
    try testing.expectEqualStrings(head, d.ok.was);
    try testing.expect((try gitBranchDelete(gpa, io, arena, .{ .root = repo.root, .name = "lane-a" })) == .refused); // gone
    try testing.expect((try gitBranchDelete(gpa, io, arena, .{ .root = repo.root, .name = "main" })) == .refused); // current
    try testing.expect((try gitBranchDelete(gpa, io, arena, .{ .root = repo.root, .name = "-D" })) == .refused);

    // Unmerged: git -d refuses, and the branch survives.
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "switch", "-q", "-c", "work" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "w.txt", .data = "w\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "add", "w.txt" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-m", "w" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "switch", "-q", "main" });
    const um = try gitBranchDelete(gpa, io, arena, .{ .root = repo.root, .name = "work" });
    try testing.expect(um == .refused);
    try testing.expect(std.mem.find(u8, um.refused.detail, "not fully merged") != null);
    const still = try repo.gitOut(gpa, io, &.{ "rev-parse", "--verify", "-q", "refs/heads/work" });
    defer gpa.free(still);

    // Checked out in another worktree: refused even though merged.
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "branch", "merged-wt" });
    const wt = try Io.Dir.path.join(arena, &.{ repo.root, ".git", "wt-merged" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "worktree", "add", "-q", wt, "merged-wt" });
    const co = try gitBranchDelete(gpa, io, arena, .{ .root = repo.root, .name = "merged-wt" });
    try testing.expect(co == .refused);
    try testing.expect(std.mem.find(u8, co.refused.detail, "checked out") != null);
}

test "git_worktree_add and git_worktree_remove: round trip; refuses existing and nested paths, main, dirty, locked and unmerged" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    var side = testing.tmpDir(.{});
    defer side.cleanup();
    var sbuf: [Io.Dir.max_path_bytes]u8 = undefined;
    const side_root = try arena.dupe(u8, sbuf[0..try side.dir.realPath(io, &sbuf)]);

    const wt = try Io.Dir.path.join(arena, &.{ side_root, "lane" });
    // Refusals before anything is made.
    try testing.expect((try gitWorktreeAdd(gpa, io, arena, .{ .root = repo.root, .path = "rel/lane", .branch = "lane", .new_branch = true })) == .refused);
    try testing.expect((try gitWorktreeAdd(gpa, io, arena, .{ .root = repo.root, .path = wt, .branch = "--detach", .new_branch = true })) == .refused);
    try testing.expect((try gitWorktreeAdd(gpa, io, arena, .{ .root = repo.root, .path = wt, .branch = "nope" })) == .refused); // no such branch
    try testing.expect((try gitWorktreeAdd(gpa, io, arena, .{ .root = repo.root, .path = wt, .branch = "main", .base = "main" })) == .refused); // base needs new_branch
    const inside = try Io.Dir.path.join(arena, &.{ repo.root, "sub-wt" });
    const nested = try gitWorktreeAdd(gpa, io, arena, .{ .root = repo.root, .path = inside, .branch = "nested", .new_branch = true });
    try testing.expect(nested == .refused);
    try testing.expect(std.mem.find(u8, nested.refused.detail, "inside the worktree") != null);
    const noparent = try Io.Dir.path.join(arena, &.{ side_root, "missing", "lane" });
    try testing.expect((try gitWorktreeAdd(gpa, io, arena, .{ .root = repo.root, .path = noparent, .branch = "np", .new_branch = true })) == .refused);

    const added = try gitWorktreeAdd(gpa, io, arena, .{ .root = repo.root, .path = wt, .branch = "lane", .new_branch = true, .base = "main" });
    try testing.expect(added == .ok);
    try testing.expectEqualStrings("lane", added.ok.branch);
    try testing.expect(platform.fileExists(io, try Io.Dir.path.join(arena, &.{ wt, "README" })));
    const head = try repo.gitOut(gpa, io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head);
    try testing.expectEqualStrings(head, added.ok.head.?);
    var lane_dir = try side.dir.openDir(io, "lane", .{});
    defer lane_dir.close(io);
    // The path now exists; a worktree inside the new worktree is refused too.
    try testing.expect((try gitWorktreeAdd(gpa, io, arena, .{ .root = repo.root, .path = wt, .branch = "lane2", .new_branch = true })) == .refused);
    const in_wt = try Io.Dir.path.join(arena, &.{ wt, "deeper" });
    try testing.expect((try gitWorktreeAdd(gpa, io, arena, .{ .root = repo.root, .path = in_wt, .branch = "lane3", .new_branch = true })) == .refused);

    // Remove refusals: main worktree, the call's own root, a non-worktree, dirty, unmerged, locked.
    try testing.expect((try gitWorktreeRemove(gpa, io, arena, .{ .root = wt, .path = repo.root })) == .refused); // main
    try testing.expect((try gitWorktreeRemove(gpa, io, arena, .{ .root = repo.root, .path = repo.root })) == .refused);
    try testing.expect((try gitWorktreeRemove(gpa, io, arena, .{ .root = repo.root, .path = side_root })) == .refused);
    try testing.expect((try gitWorktreeRemove(gpa, io, arena, .{ .root = repo.root, .path = "relative" })) == .refused);

    try side.dir.writeFile(io, .{ .sub_path = "lane/new.txt", .data = "untracked\n" });
    const dirty = try gitWorktreeRemove(gpa, io, arena, .{ .root = repo.root, .path = wt });
    try testing.expect(dirty == .refused);
    try testing.expect(std.mem.find(u8, dirty.refused.detail, "new.txt") != null);
    try side.dir.deleteFile(io, "lane/new.txt");

    // An ignored file does not count as dirt.
    try repo.tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "*.o\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "add", ".gitignore" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-m", "ignore" });
    try ts.runGit(lane_dir, io, &.{ "git", "merge", "-q", "main" });
    try side.dir.writeFile(io, .{ .sub_path = "lane/x.o", .data = "obj\n" });

    // A commit in the worktree that the root's HEAD lacks is unmerged work.
    try side.dir.writeFile(io, .{ .sub_path = "lane/work.txt", .data = "w\n" });
    try ts.runGit(lane_dir, io, &.{ "git", "add", "work.txt" });
    try ts.runGit(lane_dir, io, &.{ "git", "-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "-m", "lane work" });
    const unmerged = try gitWorktreeRemove(gpa, io, arena, .{ .root = repo.root, .path = wt });
    try testing.expect(unmerged == .refused);
    try testing.expect(std.mem.find(u8, unmerged.refused.detail, "not reachable") != null);
    try testing.expect(platform.fileExists(io, try Io.Dir.path.join(arena, &.{ wt, "work.txt" })));

    // Merge it into main; then a locked worktree is refused, and an unlocked clean one is removed.
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "merge", "-q", "--no-edit", "lane" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "worktree", "lock", wt });
    try testing.expect((try gitWorktreeRemove(gpa, io, arena, .{ .root = repo.root, .path = wt })) == .refused);
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "worktree", "unlock", wt });
    const removed = try gitWorktreeRemove(gpa, io, arena, .{ .root = repo.root, .path = wt });
    try testing.expect(removed == .ok);
    try testing.expect(removed.ok.removed);
    try testing.expect(!(try platform.pathExists(io, wt)));
}

test "git_worktree_add: without new_branch only an existing local branch is accepted (no remote guess, no tag or sha); new_branch never tracks" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    var side = testing.tmpDir(.{});
    defer side.cleanup();
    var sbuf: [Io.Dir.max_path_bytes]u8 = undefined;
    const side_root = try arena.dupe(u8, sbuf[0..try side.dir.realPath(io, &sbuf)]);

    try ts.runGit(repo.tmp.dir, io, &.{ "git", "update-ref", "refs/remotes/origin/feat", "HEAD" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "tag", "v1" });
    for ([_][]const u8{ "feat", "v1" }) |name| {
        const wt = try Io.Dir.path.join(arena, &.{ side_root, name });
        const r = try gitWorktreeAdd(gpa, io, arena, .{ .root = repo.root, .path = wt, .branch = name });
        try testing.expect(r == .refused);
        try testing.expect(std.mem.find(u8, r.refused.detail, "does not exist") != null);
        try testing.expect(!(try platform.pathExists(io, wt)));
    }
    const out = try repo.gitOut(gpa, io, &.{ "branch", "--list", "feat" });
    defer gpa.free(out);
    try testing.expectEqual(@as(usize, 0), out.len); // no local `feat` was guessed into being

    const wt = try Io.Dir.path.join(arena, &.{ side_root, "lane" });
    const ok = try gitWorktreeAdd(gpa, io, arena, .{ .root = repo.root, .path = wt, .branch = "lane", .new_branch = true, .base = "origin/feat" });
    try testing.expect(ok == .ok);
    const cfg = try runGit(gpa, io, repo.root, &.{ "config", "--get", "branch.lane.remote" }, .read, default_timeout_s, null);
    defer cfg.deinit(gpa);
    try testing.expect(!cfg.ok()); // no upstream was set from the remote-tracking base

    const dd = try gitWorktreeAdd(gpa, io, arena, .{ .root = repo.root, .path = "/x/../y", .branch = "q", .new_branch = true });
    try testing.expect(dd == .refused);
    try testing.expect(std.mem.find(u8, dd.refused.detail, "'..'") != null);
}

test "git_log: pickaxe with grep is refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const r = try gitLog(gpa, io, arena, .{ .root = repo.root, .max_count = 5, .grep = "base", .pickaxe = .{ .string = "hello" } }, null);
    try testing.expect(r == .refused);
    try testing.expect(std.mem.find(u8, r.refused.detail, "grep") != null);
    // -G is an extended regex.
    const rx = try gitLog(gpa, io, arena, .{ .root = repo.root, .max_count = 5, .pickaxe = .{ .regex = "(hel|zzz)lo+" } }, null);
    try testing.expectEqual(@as(usize, 1), rx.ok.len);
}

test "cUnquote: git's C-quoting undone; a plain value is verbatim" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("caf\xc3\xa9.txt", try cUnquote(a, "\"caf\\303\\251.txt\""));
    try testing.expectEqualStrings("q\"x\\y\t.txt", try cUnquote(a, "\"q\\\"x\\\\y\\t.txt\""));
    try testing.expectEqualStrings("plain.txt", try cUnquote(a, "plain.txt"));
    try testing.expectEqualStrings("\"bad\\q\"", try cUnquote(a, "\"bad\\q\""));
}

test "git_blame: orig_path is verbatim for a non-ASCII and a quote-bearing file name" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const names = [_][]const u8{ "caf\xc3\xa9.txt", "q\"uote.txt" };
    for (names) |n| {
        if (ts.is_windows and std.mem.findScalar(u8, n, '"') != null) continue; // not a legal Windows name
        try repo.tmp.dir.writeFile(io, .{ .sub_path = n, .data = "line\n" });
        try ts.runGit(repo.tmp.dir, io, &.{ "git", "add", n });
        try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-m", "add" });
        const r = try gitBlame(gpa, io, arena, .{ .root = repo.root, .path = n, .lines = .{ .start = 1, .end = 1 } }, null);
        try testing.expect(r == .ok);
        try testing.expectEqualStrings(n, r.ok[0].orig_path);
    }
}

test "git_fetch: a remote whose refspec writes a local branch, or that is a mirror, is refused before anything is fetched" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    var bare = testing.tmpDir(.{});
    defer bare.cleanup();
    try ts.runGit(bare.dir, io, &.{ "git", "init", "-q", "--bare", "-b", "main" });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const bare_path = try arena.dupe(u8, buf[0..try bare.dir.realPath(io, &buf)]);
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "remote", "add", "origin", bare_path });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "push", "-q", "origin", "main:feat" });

    // The default refspec is fine.
    try testing.expect((try gitFetch(gpa, io, arena, .{ .root = repo.root, .remotes = &.{"origin"} })) == .ok);

    for ([_][]const u8{ "+refs/heads/feat:refs/heads/other", "+refs/tags/*:refs/tags/*" }) |spec| {
        try ts.runGit(repo.tmp.dir, io, &.{ "git", "config", "--add", "remote.origin.fetch", spec });
        const r = try gitFetch(gpa, io, arena, .{ .root = repo.root, .remotes = &.{"origin"} });
        try testing.expect(r == .refused);
        try testing.expect(std.mem.find(u8, r.refused.detail, "outside refs/remotes/origin/") != null);
        const other = try runGit(gpa, io, repo.root, &.{ "rev-parse", "-q", "--verify", "refs/heads/other" }, .read, default_timeout_s, null);
        defer other.deinit(gpa);
        try testing.expect(!other.ok());
        try ts.runGit(repo.tmp.dir, io, &.{ "git", "config", "--replace-all", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*" });
    }
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "config", "remote.origin.mirror", "true" });
    const m = try gitFetch(gpa, io, arena, .{ .root = repo.root, .remotes = &.{"origin"} });
    try testing.expect(m == .refused);
    try testing.expect(std.mem.find(u8, m.refused.detail, "mirror") != null);
}

test "isCaseOnlyRename: only the same file under a name differing in case alone" {
    try testing.expect(isCaseOnlyRename("Readme.md", "README.md", true));
    try testing.expect(!isCaseOnlyRename("Readme.md", "README.md", false));
    try testing.expect(!isCaseOnlyRename("a.md", "a.md", true));
    try testing.expect(!isCaseOnlyRename("a.md", "b.md", true));
}

test "git_worktree_add: a control character in path is refused; the -z worktree list parses a newline path" {
    if (ts.is_windows) return error.SkipZigTest; // a newline is not a legal Windows file name
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    var side = testing.tmpDir(.{});
    defer side.cleanup();
    var sbuf: [Io.Dir.max_path_bytes]u8 = undefined;
    const side_root = try arena.dupe(u8, sbuf[0..try side.dir.realPath(io, &sbuf)]);

    const bad = try Io.Dir.path.join(arena, &.{ side_root, "a\nb" });
    const r = try gitWorktreeAdd(gpa, io, arena, .{ .root = repo.root, .path = bad, .branch = "nl", .new_branch = true });
    try testing.expect(r == .refused);
    try testing.expect(std.mem.find(u8, r.refused.detail, "control character") != null);

    // A worktree made behind the tool's back at such a path still lists, and can be removed.
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "worktree", "add", "-q", "-b", "nl2", bad });
    const list = try gitWorktreeList(gpa, io, arena, .{ .root = repo.root }, null);
    try testing.expectEqual(@as(usize, 2), list.ok.len);
    try testing.expectEqualStrings(bad, list.ok[1].path);
    try testing.expectEqualStrings("refs/heads/nl2", list.ok[1].branch.?);
    const del = try gitBranchDelete(gpa, io, arena, .{ .root = repo.root, .name = "nl2" });
    try testing.expect(del == .refused);
    try testing.expect(std.mem.find(u8, del.refused.detail, "checked out") != null);
    const rm = try gitWorktreeRemove(gpa, io, arena, .{ .root = repo.root, .path = bad });
    try testing.expect(rm == .ok);
}

test "git_fetch: a remote defined only by a legacy remotes/ file is refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.tmp.dir.createDirPath(io, ".git/remotes");
    try repo.tmp.dir.writeFile(io, .{ .sub_path = ".git/remotes/legacy", .data = "URL: /nonexistent/x.git\nPull: refs/heads/*:refs/heads/*\n" });
    const r = try gitFetch(gpa, io, arena, .{ .root = repo.root, .remotes = &.{"legacy"} });
    try testing.expect(r == .refused);
    // Whether or not this git lists the legacy file as a remote, the config check refuses it on its own.
    const direct = (try fetchConfigRefusal(gpa, io, arena, repo.root, "legacy")).?;
    try testing.expect(std.mem.find(u8, direct.detail, "no remote.legacy.url") != null);
}

test "git_status: paths filter and gitAdd/gitCommit round-trip smoke test" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "x.txt", .data = "x\n" });

    const status = try gitStatus(gpa, io, arena, .{ .root = repo.root }, null);
    try testing.expect(status == .ok);
    try testing.expectEqualStrings("main", status.ok.branch.?);
    try testing.expectEqual(InProgress.none, status.ok.in_progress);
    var found = false;
    for (status.ok.entries) |e| if (std.mem.eql(u8, e.path, "x.txt")) {
        found = true;
    };
    try testing.expect(found);
}

test "gitLog/gitDiff/gitShow/gitRevParse/gitBranchList/gitWorktreeList/gitMergeBase smoke test" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "checkout", "-q", "-b", "feature" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "README", .data = "feature\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-am", "feature change" });

    const log = try gitLog(gpa, io, arena, .{ .root = repo.root, .max_count = 10 }, null);
    try testing.expect(log == .ok);
    try testing.expect(log.ok.len >= 2);

    const diff = try gitDiff(gpa, io, arena, .{ .root = repo.root, .from = "main", .to = "feature" }, null);
    try testing.expect(diff == .ok);
    try testing.expectEqual(@as(usize, 1), diff.ok.files.len);

    const rev = try gitRevParse(gpa, io, arena, .{ .root = repo.root, .revs = &.{ "main", "does-not-exist-rev" } }, null);
    try testing.expect(rev == .ok);
    try testing.expect(rev.ok[0].sha != null);
    try testing.expect(rev.ok[1].sha == null);

    const branches = try gitBranchList(gpa, io, arena, .{ .root = repo.root }, null);
    try testing.expect(branches == .ok);
    try testing.expect(branches.ok.len >= 2);

    try ts.runGit(repo.tmp.dir, io, &.{ "git", "worktree", "add", "-q", "-b", "lane2", "wt/lane2" });
    const worktrees = try gitWorktreeList(gpa, io, arena, .{ .root = repo.root }, null);
    try testing.expect(worktrees == .ok);
    try testing.expectEqual(@as(usize, 2), worktrees.ok.len);

    const mb = try gitMergeBase(gpa, io, arena, .{ .root = repo.root, .a = "main", .b = "feature" }, null);
    try testing.expect(mb == .ok);
    try testing.expect(mb.ok.merge_base != null);
    try testing.expect(mb.ok.a_is_ancestor_of_b);
    try testing.expect(!mb.ok.b_is_ancestor_of_a);

    const show = try gitShow(gpa, io, arena, .{ .root = repo.root, .rev = "feature", .mode = .file, .path = "README" }, null);
    try testing.expect(show == .ok);
    try testing.expectEqualStrings("feature\n", show.ok.file.?);
}

test "A1: a rev is never an option -- '--output=<file>' through every rev-taking read is refused and writes nothing" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "checkout", "-q", "-b", "feature" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "README", .data = "feature\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-am", "feature change" });

    var victim_dir = testing.tmpDir(.{});
    defer victim_dir.cleanup();
    try victim_dir.dir.writeFile(io, .{ .sub_path = "victim.txt", .data = "precious\n" });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const vn = try victim_dir.dir.realPath(io, &buf);
    const opt = try arena.print("--output={s}/victim.txt", .{buf[0..vn]});

    try testing.expect((try gitLog(gpa, io, arena, .{ .root = repo.root, .max_count = 5, .rev = opt }, null)) == .refused);
    try testing.expect((try gitLog(gpa, io, arena, .{ .root = repo.root, .max_count = 5, .range = opt }, null)) == .refused);
    try testing.expect((try gitDiff(gpa, io, arena, .{ .root = repo.root, .from = opt }, null)) == .refused);
    try testing.expect((try gitDiff(gpa, io, arena, .{ .root = repo.root, .from = "main", .to = opt }, null)) == .refused);
    try testing.expect((try gitDiff(gpa, io, arena, .{ .root = repo.root, .from = opt, .mode = .patch }, null)) == .refused);
    for ([_]@TypeOf(@as(ShowArgs, undefined).mode){ .stat, .patch, .file }) |mode|
        try testing.expect((try gitShow(gpa, io, arena, .{ .root = repo.root, .rev = opt, .mode = mode, .path = "README" }, null)) == .refused);
    try testing.expect((try gitRevParse(gpa, io, arena, .{ .root = repo.root, .revs = &.{ "main", opt } }, null)) == .refused);
    try testing.expect((try gitMergeBase(gpa, io, arena, .{ .root = repo.root, .a = opt, .b = "main" }, null)) == .refused);
    try testing.expect((try gitMergeBase(gpa, io, arena, .{ .root = repo.root, .a = "main", .b = opt }, null)) == .refused);

    const after = try victim_dir.dir.readFileAlloc(io, "victim.txt", gpa, .limited(1024));
    defer gpa.free(after);
    try testing.expectEqualStrings("precious\n", after);

    // Paired positive: ordinary revs and ranges through the same argv shapes still resolve.
    const log = try gitLog(gpa, io, arena, .{ .root = repo.root, .max_count = 5, .range = "main..feature" }, null);
    try testing.expect(log == .ok);
    try testing.expectEqual(@as(usize, 1), log.ok.len);
    const one = try gitLog(gpa, io, arena, .{ .root = repo.root, .max_count = 5, .rev = "main", .paths = &.{"README"} }, null);
    try testing.expect(one == .ok);
    try testing.expectEqual(@as(usize, 1), one.ok.len);
    const patch = try gitDiff(gpa, io, arena, .{ .root = repo.root, .from = "main", .to = "feature", .mode = .patch }, null);
    try testing.expect(patch == .ok);
    try testing.expect(std.mem.find(u8, patch.ok.patch.?, "+feature") != null);
    const stat = try gitShow(gpa, io, arena, .{ .root = repo.root, .rev = "feature", .mode = .stat }, null);
    try testing.expect(stat == .ok);
    try testing.expectEqual(@as(usize, 1), stat.ok.stat.?.len);
    try testing.expectEqualStrings("README", stat.ok.stat.?[0].path);
}

test "A1: git_push refuses a remote spelled as an option even when it is configured" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    // `git remote add` refuses the name, but a config section is not validated the same way.
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "config", "remote.--receive-pack=touch pwned.url", "/nonexistent" });
    const result = try gitPush(gpa, io, arena, .{ .root = repo.root, .remotes = &.{"--receive-pack=touch pwned"} });
    try testing.expect(result == .refused);
    try testing.expect(std.mem.find(u8, result.refused.detail, "never an option") != null);
    try testing.expectError(error.FileNotFound, repo.tmp.dir.statFile(io, "pwned", .{}));
}

test "A6: a staged rename cannot fold a stray deletion into git_commit's asserted paths" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const body = "line one of a file long enough for rename detection\nline two\nline three\nline four\n";
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "old.txt", .data = body });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "add", "old.txt" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-m", "old" });

    try ts.runGit(repo.tmp.dir, io, &.{ "git", "rm", "-q", "old.txt" }); // "another agent"'s staged deletion
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "new.txt", .data = body });

    const result = try gitCommit(gpa, io, arena, .{ .root = repo.root, .message = "add new", .paths = &.{"new.txt"} });
    try testing.expect(result == .refused);
    try testing.expect(std.mem.find(u8, result.refused.detail, "old.txt") != null);

    // Paired positive: naming both halves of the rename commits it -- including the half that was
    // already staged by `git rm` (absent from the index and the work tree alike).
    const both = try gitCommit(gpa, io, arena, .{ .root = repo.root, .message = "rename", .paths = &.{ "new.txt", "old.txt" } });
    if (both == .refused) std.debug.print("refused: {s}\n", .{both.refused.detail});
    try testing.expect(both == .ok);
    const changed = try repo.gitOut(gpa, io, &.{ "diff-tree", "-r", "--no-renames", "--no-commit-id", "--name-status", "HEAD" });
    defer gpa.free(changed);
    try testing.expectEqualStrings("A\tnew.txt\nD\told.txt", changed);
    // A named path that is no change at all is still refused as missing.
    const none = try gitCommit(gpa, io, arena, .{ .root = repo.root, .message = "nothing", .paths = &.{"never-existed.txt"} });
    try testing.expect(none == .refused);
    try testing.expect(std.mem.find(u8, none.refused.detail, "missing: [never-existed.txt]") != null);
}

test "A12: the git environment drops every inherited repository-relocating variable and keeps the rest" {
    const gpa = testing.allocator;
    const inherited = "PATH=/usr/bin\x00GIT_DIR=/elsewhere/.git\x00GIT_INDEX_FILE=/elsewhere/index\x00GIT_WORK_TREE=/elsewhere\x00" ++
        "GIT_COMMON_DIR=/c\x00GIT_OBJECT_DIRECTORY=/o\x00GIT_ALTERNATE_OBJECT_DIRECTORIES=/a\x00GIT_CEILING_DIRECTORIES=/\x00" ++
        "GIT_NAMESPACE=ns\x00GIT_QUARANTINE_PATH=/q\x00GIT_IMPLICIT_WORK_TREE=0\x00GIT_CONFIG_PARAMETERS='core.hookspath'='/dev/null'\x00" ++
        "GIT_SSH_COMMAND=ssh -i key\x00HOME=/home/u\x00";
    var map = try buildEnvFrom(gpa, inherited, .write);
    defer map.deinit();
    for (git_env.scrubbed_git_env) |key| {
        if (map.get(key) != null) {
            std.debug.print("{s} survived the scrub\n", .{key});
            return error.TestUnexpectedResult;
        }
    }
    try testing.expectEqualStrings("/usr/bin", map.get("PATH").?);
    try testing.expectEqualStrings("/home/u", map.get("HOME").?);
    try testing.expectEqualStrings("ssh -i key", map.get("GIT_SSH_COMMAND").?); // never overridden
    try testing.expectEqualStrings("1", map.get("GIT_LITERAL_PATHSPECS").?);
    try testing.expect(map.get("GIT_OPTIONAL_LOCKS") == null); // reads only
    var read_map = try buildEnvFrom(gpa, inherited, .read);
    defer read_map.deinit();
    try testing.expectEqualStrings("0", read_map.get("GIT_OPTIONAL_LOCKS").?);
}

/// The value of `key` in a NUL-separated `KEY=VALUE` block, or null.
fn envBlockGet(block: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, block, 0);
    while (it.next()) |entry| {
        if (entry.len > key.len and entry[key.len] == '=' and std.mem.startsWith(u8, entry, key)) return entry[key.len + 1 ..];
    }
    return null;
}

test "A12b: a real git child inherits the server's environment -- the /proc/self/environ read is not stat-sized -- minus the scrub" {
    // POSIX-only: reads /proc/self/environ and asserts on the POSIX environment a git child
    // inherits.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    // Preconditions: build.zig sets both variables on this test run. Read streamed, so a missing
    // wiring fails here instead of letting the child assertions below pass vacuously.
    const own = (try proc.readWholeFile(gpa, io, "/proc/self/environ", 1 << 20)) orelse return error.TestUnexpectedResult;
    defer gpa.free(own);
    try testing.expectEqualStrings("inherited-by-git", envBlockGet(own, "WORKBENCH_GIT_ENV_PROBE") orelse return error.ProbeNotSetByBuildZig);
    try testing.expect(envBlockGet(own, "GIT_CEILING_DIRECTORIES") != null);
    const own_path = envBlockGet(own, "PATH") orelse return error.TestUnexpectedResult;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    // A `!` alias runs through /bin/sh with exactly the environment runGitOpts built for git.
    const r = try runGit(gpa, io, repo.root, &.{ "-c", "alias.envdump=!env -0", "envdump" }, .read, default_timeout_s, null);
    defer r.deinit(gpa);
    try testing.expect(r.ok());

    try testing.expectEqualStrings("inherited-by-git", envBlockGet(r.stdout, "WORKBENCH_GIT_ENV_PROBE") orelse {
        std.debug.print("git child environment lacks the inherited probe:\n{s}\n", .{r.stdout});
        return error.TestUnexpectedResult;
    });
    // git prepends its exec path to the PATH it was given, so the server's whole PATH ends the child's.
    try testing.expect(std.mem.endsWith(u8, envBlockGet(r.stdout, "PATH").?, own_path));
    if (envBlockGet(own, "HOME")) |home| try testing.expectEqualStrings(home, envBlockGet(r.stdout, "HOME").?);
    // The scrub still applies to what was inherited, and the fixed keys still override.
    try testing.expect(envBlockGet(r.stdout, "GIT_CEILING_DIRECTORIES") == null);
    try testing.expectEqualStrings("0", envBlockGet(r.stdout, "GIT_OPTIONAL_LOCKS").?);
    try testing.expectEqualStrings("C", envBlockGet(r.stdout, "LC_ALL").?);
}

test "wholeEntries: a truncated environment block drops its cut entry; a whole one is kept as read" {
    var cut = "A=1\x00B=2\x00C=trunc".*;
    try testing.expectEqualStrings("A=1\x00B=2", wholeEntries(.{ .bytes = &cut, .truncated = true }));
    var none = "C=trunc".*;
    try testing.expectEqualStrings("", wholeEntries(.{ .bytes = &none, .truncated = true }));
    // Paired positive: the same bytes, not truncated, are all inherited.
    try testing.expectEqualStrings("A=1\x00B=2\x00C=trunc", wholeEntries(.{ .bytes = &cut, .truncated = false }));
}

test "processGone: a live process is not gone; its unreaped zombie is" {
    // POSIX-only: reads /proc/<pid>/stat for a zombie, which Windows has none of.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var child = try platform.spawn(io, .{ .argv = ts.sleepArgv(30), .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(io);
    const pid = platform.childPid(child.id.?);
    var buf: [16]u8 = undefined;
    const pid_text = try std.mem.print(&buf, "{d}", .{pid});
    try testing.expect(!(try processGone(pid_text)));

    const h = try platform.openHandle(pid, .signal);
    defer platform.closeHandle(h);
    try testing.expectEqual(@as(?platform.SignalError, null), platform.signal(h, .kill));
    // Not reaped: /proc/<pid> stays, in state Z, until `child.kill` waits it.
    var tries: usize = 0;
    while (tries < 100) : (tries += 1) {
        const s = (try proc.statFields(testing.allocator, io, pid)) orelse return error.TestUnexpectedResult;
        if (s.state == 'Z') break;
        try Io.sleep(io, .fromMilliseconds(20), .awake);
    }
    try testing.expectEqual(@as(u8, 'Z'), (try proc.statFields(testing.allocator, io, pid)).?.state);
    try testing.expect(try processGone(pid_text));
}

test "A13: a push attempt that times out is a network attempt -- retried, reported, not an error" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const bare_path = try repo.addBareRemote(gpa, io, "origin");
    defer gpa.free(bare_path);
    try repo.tmp.dir.writeFile(io, .{ .sub_path = ".git/hook-pids", .data = "" });
    try repo.writeHook(io, "pre-push", "#!/bin/sh\n" ++ hook_pid_cmd ++ " >> .git/hook-pids\nexec sleep 30\n");

    const start = Io.Timestamp.now(io, .awake);
    const runner: GitPushRunner = .{ .gpa = gpa, .io = io, .root = repo.root, .remote = "origin", .branch = "main", .core_ssh_command = null, .timeout_s = 0.5 };
    var report_arena = std.heap.ArenaAllocator.init(gpa);
    defer report_arena.deinit();
    const report = try runPushWithRetry(gpa, report_arena.allocator(), io, "origin", "main", .{ .attempts = 2, .retry_on = &.{.network} }, runner);
    try testing.expect(elapsedMs(io, start) < 15_000);
    try testing.expectEqual(PushClass.network, report.class);
    try testing.expectEqual(@as(u32, 2), report.attempts);
    try testing.expect(!report.ok);
    try testing.expect(std.mem.find(u8, report.stderr_tail, "did not finish") != null);

    // Both attempts' hooks were in the killed process group.
    const pids = try repo.tmp.dir.readFileAlloc(io, ".git/hook-pids", gpa, .limited(1024));
    defer gpa.free(pids);
    var lines = std.mem.tokenizeScalar(u8, pids, '\n');
    var n: usize = 0;
    while (lines.next()) |pid| : (n += 1) {
        var tries: usize = 0;
        while (!(try processGone(pid)) and tries < 40) : (tries += 1) try Io.sleep(io, .fromMilliseconds(50), .awake);
        try testing.expect(try processGone(pid));
    }
    try testing.expectEqual(@as(usize, 2), n);

    // Paired positive: without the hook the same runner pushes.
    try repo.removeHook(io, "pre-push");
    const ok_runner: GitPushRunner = .{ .gpa = gpa, .io = io, .root = repo.root, .remote = "origin", .branch = "main", .core_ssh_command = null };
    var ok_report_arena = std.heap.ArenaAllocator.init(gpa);
    defer ok_report_arena.deinit();
    const ok_report = try runPushWithRetry(gpa, ok_report_arena.allocator(), io, "origin", "main", .{}, ok_runner);
    try testing.expect(ok_report.ok);
}

test "A14: a git_commit whose hook outlives the bound is killed with its hook, and the root stays usable" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.writeHook(io, "pre-commit", "#!/bin/sh\n" ++ hook_pid_cmd ++ " > .git/hook-pid\nexec sleep 30\n");
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a\n" });
    const head_before = try repo.gitOut(gpa, io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head_before);

    const start = Io.Timestamp.now(io, .awake);
    const result = try gitCommitBounded(gpa, io, arena, .{ .root = repo.root, .message = "add a", .paths = &.{"a.txt"} }, .{ .timeout_s = 1 });
    try testing.expect(elapsedMs(io, start) < 15_000);
    try testing.expect(result == .refused);
    try testing.expect(std.mem.find(u8, result.refused.detail, "did not finish") != null);
    try testing.expect(std.mem.find(u8, result.refused.detail, "no commit landed") != null);
    try testing.expect(std.mem.find(u8, result.refused.detail, head_before) != null);

    const pid = try repo.tmp.dir.readFileAlloc(io, ".git/hook-pid", gpa, .limited(64));
    defer gpa.free(pid);
    var tries: usize = 0;
    while (!(try processGone(pid)) and tries < 40) : (tries += 1) try Io.sleep(io, .fromMilliseconds(50), .awake);
    try testing.expect(try processGone(pid));
    try testing.expectError(error.FileNotFound, repo.tmp.dir.statFile(io, ".git/index.lock", .{}));

    // Paired positive: with the hook gone the same commit lands.
    try repo.removeHook(io, "pre-commit");
    const ok = try gitCommitBounded(gpa, io, arena, .{ .root = repo.root, .message = "add a", .paths = &.{"a.txt"} }, .{ .timeout_s = 30 });
    try testing.expect(ok == .ok);
}

test "A16: a refused trailer is matched case-insensitively and with whitespace before the colon" {
    try testing.expect(messageHasTrailer("subject\n\nCo-Authored-By: x <x@y>", "Co-Authored-By"));
    try testing.expect(messageHasTrailer("subject\n\nCo-authored-by: x <x@y>", "Co-Authored-By"));
    try testing.expect(messageHasTrailer("subject\n\nCO-AUTHORED-BY : x <x@y>", "Co-Authored-By"));
    try testing.expect(messageHasTrailer("subject\n\nCo-Authored-By\t: x", "co-authored-by"));
    // Paired negatives: a different key, a longer key, and an indented continuation line.
    try testing.expect(!messageHasTrailer("subject\n\nReviewed-By: x", "Co-Authored-By"));
    try testing.expect(!messageHasTrailer("subject\n\nCo-Authored-Byline: x", "Co-Authored-By"));
    try testing.expect(!messageHasTrailer("subject\n\n  Co-Authored-By: x", "Co-Authored-By"));
}

test "A17: SSH batch mode is appended to the command git would run, never substituted for it" {
    const gpa = testing.allocator;
    const Case = struct { env_cmd: ?[]const u8, core: ?[]const u8, git_ssh: ?[]const u8, want: ?[]const u8 };
    const cases = [_]Case{
        .{ .env_cmd = null, .core = null, .git_ssh = null, .want = "ssh -oBatchMode=yes" },
        .{ .env_cmd = "ssh -i ~/.ssh/deploy", .core = "ssh -F other", .git_ssh = null, .want = "ssh -i ~/.ssh/deploy -oBatchMode=yes" },
        .{ .env_cmd = "", .core = "/usr/bin/ssh -F cfg ", .git_ssh = null, .want = "/usr/bin/ssh -F cfg -oBatchMode=yes" },
        .{ .env_cmd = null, .core = null, .git_ssh = "/opt/it's/ssh", .want = "'/opt/it'\\''s/ssh' -oBatchMode=yes" },
        .{ .env_cmd = null, .core = "plink -batch", .git_ssh = null, .want = null },
        .{ .env_cmd = null, .core = null, .git_ssh = "/usr/bin/plink", .want = null },
    };
    for (cases) |c| {
        const got = try batchSshCommand(gpa, c.env_cmd, c.core, c.git_ssh);
        defer if (got) |g| gpa.free(g);
        if (c.want) |w| try testing.expectEqualStrings(w, got orelse return error.TestUnexpectedResult) else try testing.expect(got == null);
    }
}

test "A17: git_push runs the repository's core.sshCommand with batch mode appended, and a failed push carries its reports" {
    // POSIX-only: the fake `ssh` is a `#!/bin/sh` script run through core.sshCommand.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    // A fake `ssh` that records its argv and fails the connection.
    try repo.tmp.dir.createDirPath(io, ".git/fakebin");
    try repo.tmp.dir.writeFile(io, .{ .sub_path = ".git/fakebin/ssh", .data = "#!/bin/sh\necho \"$@\" > \"$(dirname \"$0\")/argv\"\nexit 255\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "chmod", "+x", ".git/fakebin/ssh" });
    const fake = try arena.print("{s}/.git/fakebin/ssh -F marker-config", .{repo.root});
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "config", "core.sshCommand", fake });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "remote", "add", "origin", "ssh://example.invalid/repo.git" });

    const result = try gitPush(gpa, io, arena, .{ .root = repo.root, .remotes = &.{"origin"} });
    try testing.expect(result == .refused);
    try testing.expect(std.mem.find(u8, result.refused.detail, "\"remote\":\"origin\"") != null);
    try testing.expect(std.mem.find(u8, result.refused.detail, "\"attempts\":1") != null);

    const argv = try repo.tmp.dir.readFileAlloc(io, ".git/fakebin/argv", gpa, .limited(4096));
    defer gpa.free(argv);
    try testing.expect(std.mem.find(u8, argv, "-F marker-config") != null);
    try testing.expect(std.mem.find(u8, argv, "-oBatchMode=yes") != null);
    try testing.expect(std.mem.find(u8, argv, "example.invalid") != null);
}

test "A18: a stager in another process cannot ride along -- the commit runs on a private index under index.lock" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a\n" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "stray.txt", .data = "stray\n" });
    // The pre-commit hook plays the other process: it stages through the REAL index (not the one
    // git handed it) in the window between the assertion and the commit.
    try repo.writeHook(io, "pre-commit", "#!/bin/sh\nenv -u GIT_INDEX_FILE git add stray.txt 2>/dev/null\nexit 0\n");

    const result = try gitCommit(gpa, io, arena, .{ .root = repo.root, .message = "add a", .paths = &.{"a.txt"} });
    try testing.expect(result == .ok);
    const changed = try repo.gitOut(gpa, io, &.{ "diff-tree", "-r", "--no-commit-id", "--name-only", "HEAD" });
    defer gpa.free(changed);
    try testing.expectEqualStrings("a.txt", changed);

    // The real index now agrees with HEAD (nothing staged), and the lock is released.
    const staged = try repo.gitOut(gpa, io, &.{ "diff", "--cached", "--name-only" });
    defer gpa.free(staged);
    try testing.expectEqualStrings("", staged);
    try testing.expectError(error.FileNotFound, repo.tmp.dir.statFile(io, ".git/index.lock", .{}));
}

test "A18: a hook that stages into the commit is reported after the commit lands" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a\n" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "other.txt", .data = "other\n" });
    try repo.writeHook(io, "pre-commit", "#!/bin/sh\ngit add other.txt\n");

    const result = try gitCommit(gpa, io, arena, .{ .root = repo.root, .message = "add a", .paths = &.{"a.txt"} });
    try testing.expect(result == .refused);
    const head = try repo.gitOut(gpa, io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head);
    try testing.expect(std.mem.find(u8, result.refused.detail, head) != null);
    try testing.expect(std.mem.find(u8, result.refused.detail, "landed") != null);
    try testing.expect(std.mem.find(u8, result.refused.detail, "extra: [other.txt]") != null);
    const staged = try repo.gitOut(gpa, io, &.{ "diff", "--cached", "--name-only" });
    defer gpa.free(staged);
    try testing.expectEqualStrings("", staged);
}

test "git_commit: an index.lock that cannot be removed afterwards is reported -- on a landed commit and on an error -- never swallowed" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a\n" });
    const landed = try gitCommitBounded(gpa, io, arena, .{ .root = repo.root, .message = "add a", .paths = &.{"a.txt"} }, .{ .inject = .{ .lock_delete_fault = error.AccessDenied } });
    try testing.expect(landed == .ok);
    try testing.expect(landed.ok.leftover_lock != null);
    try testing.expect(std.mem.endsWith(u8, landed.ok.leftover_lock.?, ".git/index.lock"));
    try testing.expectEqualStrings("AccessDenied", landed.ok.leftover_lock_error.?);

    // The same fault after a call that ends in an error: the lock is named in the refusal.
    try repo.tmp.dir.deleteFile(io, ".git/index.lock");
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "b\n" });
    const failed = try gitCommitBounded(gpa, io, arena, .{ .root = repo.root, .message = "add b", .paths = &.{"b.txt"} }, .{ .inject = .{ .post_commit_fault = error.InjectedFault, .lock_delete_fault = error.AccessDenied } });
    try testing.expect(failed == .refused);
    try testing.expect(std.mem.find(u8, failed.refused.detail, "index lock") != null);
    try testing.expect(std.mem.find(u8, failed.refused.detail, "InjectedFault") != null);
}

test "A18: an existing index.lock refuses the commit and is left in place" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a\n" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = ".git/index.lock", .data = "" });
    const result = try gitCommit(gpa, io, arena, .{ .root = repo.root, .message = "add a", .paths = &.{"a.txt"} });
    try testing.expect(result == .refused);
    try testing.expect(std.mem.find(u8, result.refused.detail, "index.lock") != null);
    _ = try repo.tmp.dir.statFile(io, ".git/index.lock", .{});
}

test "git_diff/git_show truncation: never splits a UTF-8 character, and output far past 16 MiB truncates instead of failing" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // `mcp.utf8Prefix`'s own cases are its test in mcp.zig.
    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "u.txt", .data = "a\xc3\xa9\xc3\xa9\n" });
    const big = try gpa.alloc(u8, 17 << 20);
    defer gpa.free(big);
    @memset(big, 'x');
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "big.txt", .data = big });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "add", "u.txt", "big.txt" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-m", "files" });

    const u = try gitShow(gpa, io, arena, .{ .root = repo.root, .rev = "HEAD", .mode = .file, .path = "u.txt", .max_bytes = 2 }, null);
    try testing.expect(u == .ok);
    try testing.expectEqualStrings("a", u.ok.file.?);
    try testing.expect(u.ok.truncated);

    const b = try gitShow(gpa, io, arena, .{ .root = repo.root, .rev = "HEAD", .mode = .file, .path = "big.txt", .max_bytes = 1024 }, null);
    try testing.expect(b == .ok);
    try testing.expectEqual(@as(usize, 1024), b.ok.file.?.len);
    try testing.expect(b.ok.truncated);

    const d = try gitDiff(gpa, io, arena, .{ .root = repo.root, .from = "HEAD~1", .to = "HEAD", .mode = .patch, .max_bytes = 4096 }, null);
    try testing.expect(d == .ok);
    try testing.expect(d.ok.truncated);
    try testing.expect(d.ok.patch.?.len <= 4096);

    // Paired positive: output within the bound is whole and not truncated.
    const whole = try gitShow(gpa, io, arena, .{ .root = repo.root, .rev = "HEAD", .mode = .file, .path = "u.txt" }, null);
    try testing.expect(whole == .ok);
    try testing.expectEqualStrings("a\xc3\xa9\xc3\xa9\n", whole.ok.file.?);
    try testing.expect(!whole.ok.truncated);
}

/// A handler's result text parsed as JSON (arena-owned), failing the test if it is not JSON at all.
fn resultJson(arena: Allocator, outcome: mcp.Outcome) !std.json.Value {
    try testing.expect(std.unicode.utf8ValidateSlice(outcome.text));
    return std.json.parseFromSliceLeaky(std.json.Value, arena, outcome.text, .{});
}

fn jsonGet(v: std.json.Value, key: []const u8) std.json.Value {
    return v.object.get(key) orelse .null;
}

fn decodeBase64(arena: Allocator, text: []const u8) ![]u8 {
    const out = try arena.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(text));
    try std.base64.standard.Decoder.decode(out, text);
    return out;
}

const png_header = "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x10\x00\x00\x00\x10\x08\x06\x00\x00\x00\x1f\xf3\xffa";
const latin1_text = "caf\xe9 cr\xe8me br\xfbl\xe9e\n";
const utf8_text = "caf\xc3\xa9 \xe2\x82\xac\n";

test "01M2JST7B: git_show mode:file carries exact bytes (utf8 or base64); a non-UTF-8 patch is a lossy string, never an integer array" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel: mcp.Cancel = .{};

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "pic.png", .data = png_header });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "latin1.txt", .data = latin1_text });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "caf\xc3\xa9.txt", .data = utf8_text });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "add", "pic.png", "latin1.txt", "caf\xc3\xa9.txt" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-m", "fixtures" });

    // A PNG header: base64, decoding to the exact committed bytes.
    const png = try resultJson(arena, handler("git_show", read_ann, gitShow).call(.{}, gpa, io, arena, .{ .root = repo.root, .rev = "HEAD", .mode = .file, .path = "pic.png" }, &cancel));
    try testing.expectEqualStrings("base64", jsonGet(png, "encoding").string);
    try testing.expectEqualSlices(u8, png_header, try decodeBase64(arena, jsonGet(png, "file").string));
    try testing.expect(!jsonGet(png, "truncated").bool);

    // A Latin-1 file's content is retrieval too: exact, as base64.
    const lat_file = try resultJson(arena, handler("git_show", read_ann, gitShow).call(.{}, gpa, io, arena, .{ .root = repo.root, .rev = "HEAD", .mode = .file, .path = "latin1.txt" }, &cancel));
    try testing.expectEqualStrings("base64", jsonGet(lat_file, "encoding").string);
    try testing.expectEqualSlices(u8, latin1_text, try decodeBase64(arena, jsonGet(lat_file, "file").string));

    // The paired positive: a UTF-8 file is `utf8`, the bytes themselves, and nothing is lossy.
    const u8file = try resultJson(arena, handler("git_show", read_ann, gitShow).call(.{}, gpa, io, arena, .{ .root = repo.root, .rev = "HEAD", .mode = .file, .path = "caf\xc3\xa9.txt" }, &cancel));
    try testing.expectEqualStrings("utf8", jsonGet(u8file, "encoding").string);
    try testing.expectEqualStrings(utf8_text, jsonGet(u8file, "file").string);
    try testing.expect(!jsonGet(u8file, "lossy").bool);

    // max_bytes measures RAW bytes, cut before encoding: base64 on a 3-byte boundary.
    const cut = try resultJson(arena, handler("git_show", read_ann, gitShow).call(.{}, gpa, io, arena, .{ .root = repo.root, .rev = "HEAD", .mode = .file, .path = "pic.png", .max_bytes = 10 }, &cancel));
    try testing.expectEqualStrings("base64", jsonGet(cut, "encoding").string);
    try testing.expectEqualSlices(u8, png_header[0..9], try decodeBase64(arena, jsonGet(cut, "file").string));
    try testing.expect(jsonGet(cut, "truncated").bool);

    // A Latin-1 patch: a JSON string with U+FFFD in place of each invalid byte, and `lossy: true`.
    const lat_diff = try resultJson(arena, handler("git_diff", read_ann, gitDiff).call(.{}, gpa, io, arena, .{ .root = repo.root, .from = "HEAD~1", .to = "HEAD", .paths = &.{"latin1.txt"}, .mode = .patch }, &cancel));
    const lat_patch = jsonGet(lat_diff, "patch");
    try testing.expect(lat_patch == .string);
    try testing.expect(std.mem.find(u8, lat_patch.string, "+caf\u{FFFD} cr\u{FFFD}me br\u{FFFD}l\u{FFFD}e") != null);
    try testing.expect(jsonGet(lat_diff, "lossy").bool);

    const show_patch = try resultJson(arena, handler("git_show", read_ann, gitShow).call(.{}, gpa, io, arena, .{ .root = repo.root, .rev = "HEAD", .mode = .patch }, &cancel));
    try testing.expect(jsonGet(show_patch, "patch") == .string);
    try testing.expect(jsonGet(show_patch, "lossy").bool);

    // The paired positive: a UTF-8 patch is the bytes themselves, `lossy: false`, and its path is the
    // name verbatim (`--numstat -z`), not git's C-quoted `"caf\303\251.txt"`.
    const u8diff = try resultJson(arena, handler("git_diff", read_ann, gitDiff).call(.{}, gpa, io, arena, .{ .root = repo.root, .from = "HEAD~1", .to = "HEAD", .paths = &.{"caf\xc3\xa9.txt"}, .mode = .patch }, &cancel));
    try testing.expect(std.mem.find(u8, jsonGet(u8diff, "patch").string, "+" ++ utf8_text) != null);
    try testing.expect(!jsonGet(u8diff, "lossy").bool);
    try testing.expectEqualStrings("caf\xc3\xa9.txt", jsonGet(jsonGet(u8diff, "files").array.items[0], "path").string);
}

test "01M2JST7B: a non-UTF-8 path, subject and ref name come back lossy with the record flagged; UTF-8 records are not; a rename carries orig_path" {
    // POSIX-only: needs file and ref names that are not valid Unicode, which NTFS refuses.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel: mcp.Cancel = .{};

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    // git_log: git re-encodes a message to `i18n.logOutputEncoding` (a non-UTF-8 message with no
    // encoding header is itself read as Latin-1 into UTF-8 -- measured), so a repository configured
    // for a Latin-1 log prints a UTF-8 subject as Latin-1 bytes.
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "n.txt", .data = "n\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "add", "n.txt" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-m", "subj caf\xc3\xa9" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "config", "i18n.logOutputEncoding", "ISO-8859-1" });
    const log = try resultJson(arena, handler("git_log", read_ann, gitLog).call(.{}, gpa, io, arena, .{ .root = repo.root, .max_count = 2 }, &cancel));
    const newest = log.array.items[0];
    try testing.expectEqualStrings("subj caf\u{FFFD}", jsonGet(newest, "subject").string);
    try testing.expect(jsonGet(newest, "lossy").bool);
    try testing.expect(!jsonGet(log.array.items[1], "lossy").bool); // "base": the paired positive

    // git_status: an untracked Latin-1 file name (porcelain -z prints it raw).
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "lat\xe9.txt", .data = "x\n" });
    const status = try resultJson(arena, handler("git_status", read_ann, gitStatus).call(.{}, gpa, io, arena, .{ .root = repo.root }, &cancel));
    try testing.expectEqualStrings("lat\u{FFFD}.txt", jsonGet(jsonGet(status, "entries").array.items[0], "path").string);
    try testing.expect(jsonGet(status, "lossy").bool);
    try repo.tmp.dir.deleteFile(io, "lat\xe9.txt");
    const clean_status = try resultJson(arena, handler("git_status", read_ann, gitStatus).call(.{}, gpa, io, arena, .{ .root = repo.root }, &cancel));
    try testing.expect(!jsonGet(clean_status, "lossy").bool);

    // git_branch_list: git's ref-name rules allow a non-UTF-8 byte.
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "branch", "caf\xe9" });
    const branches = try resultJson(arena, handler("git_branch_list", read_ann, gitBranchList).call(.{}, gpa, io, arena, .{ .root = repo.root }, &cancel));
    var saw_lossy = false;
    var saw_clean = false;
    for (branches.array.items) |b| {
        if (std.mem.eql(u8, jsonGet(b, "name").string, "caf\u{FFFD}")) saw_lossy = jsonGet(b, "lossy").bool;
        if (std.mem.eql(u8, jsonGet(b, "name").string, "main")) saw_clean = !jsonGet(b, "lossy").bool;
    }
    try testing.expect(saw_lossy and saw_clean);

    // git_worktree_list: a linked worktree at a Latin-1 path; the main checkout is the paired positive.
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "worktree", "add", "-q", "wt-caf\xe9" });
    const worktrees = try resultJson(arena, handler("git_worktree_list", read_ann, gitWorktreeList).call(.{}, gpa, io, arena, .{ .root = repo.root }, &cancel));
    try testing.expect(!jsonGet(worktrees.array.items[0], "lossy").bool);
    try testing.expect(std.mem.endsWith(u8, jsonGet(worktrees.array.items[1], "path").string, "/wt-caf\u{FFFD}"));
    try testing.expect(jsonGet(worktrees.array.items[1], "lossy").bool);
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "worktree", "remove", "wt-caf\xe9" });

    // git_add: every staged entry is listed, including a Latin-1 path beside a UTF-8 one.
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "st-caf\xe9.txt", .data = "a\n" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "st-caf\xc3\xa9.txt", .data = "b\n" });
    const staged = try resultJson(arena, handler("git_add", write_ann, gitAdd).call(.{}, gpa, io, arena, .{ .root = repo.root, .paths = &.{ "st-caf\xe9.txt", "st-caf\xc3\xa9.txt" } }, &cancel));
    var staged_lossy: usize = 0;
    for (staged.array.items) |e| {
        if (jsonGet(e, "lossy").bool) {
            try testing.expectEqualStrings("st-caf\u{FFFD}.txt", jsonGet(e, "path").string);
            staged_lossy += 1;
        } else try testing.expectEqualStrings("st-caf\xc3\xa9.txt", jsonGet(e, "path").string);
    }
    try testing.expectEqual(@as(usize, 2), staged.array.items.len);
    try testing.expectEqual(@as(usize, 1), staged_lossy);
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-m", "staged" });

    // git_diff files: a rename is its two paths (`--numstat -z`), not one "old => new" string.
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "mv", "README", "README.md" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-m", "rename" });
    const renamed = try gitDiff(gpa, io, arena, .{ .root = repo.root, .from = "HEAD~1", .to = "HEAD" }, null);
    try testing.expect(renamed == .ok);
    try testing.expectEqual(@as(usize, 1), renamed.ok.files.len);
    try testing.expectEqualStrings("README.md", renamed.ok.files[0].path);
    try testing.expectEqualStrings("README", renamed.ok.files[0].orig_path.?);
}

test "01M2JST7B: a failed push's per-remote reports, embedded in the refusal text, carry non-UTF-8 stderr as a lossy string, never an integer array" {
    // POSIX-only: needs a hook that writes non-UTF-8 bytes to stderr from a `sh` script.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel: mcp.Cancel = .{};
    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const bare_path = try repo.addBareRemote(gpa, io, "origin");
    defer gpa.free(bare_path);

    try repo.writeHook(io, "pre-push", "#!/bin/sh\nprintf 'refus\\351 par la politique\\n' >&2\nexit 1\n");
    const latin = handler("git_push", push_ann, gitPush).call(.{}, gpa, io, arena, .{ .root = repo.root, .remotes = &.{"origin"} }, &cancel);
    try testing.expect(latin.is_error);
    const detail = jsonGet(try resultJson(arena, latin), "detail").string;
    try testing.expect(std.mem.find(u8, detail, "refus\u{FFFD} par la politique") != null);
    try testing.expect(std.mem.find(u8, detail, "\"lossy\":true") != null);

    // The paired positive: the same refusal in UTF-8 is carried as itself and not flagged.
    try repo.writeHook(io, "pre-push", "#!/bin/sh\nprintf 'refus\\303\\251 par la politique\\n' >&2\nexit 1\n");
    const utf8 = handler("git_push", push_ann, gitPush).call(.{}, gpa, io, arena, .{ .root = repo.root, .remotes = &.{"origin"} }, &cancel);
    const utf8_detail = jsonGet(try resultJson(arena, utf8), "detail").string;
    try testing.expect(std.mem.find(u8, utf8_detail, "refus\xc3\xa9 par la politique") != null);
    try testing.expect(std.mem.find(u8, utf8_detail, "\"lossy\":false") != null);
}

test "01M2JST7B: a push stderr tail cut mid-character drops the orphaned bytes rather than reading as lossy" {
    const gpa = testing.allocator;
    const Fake = struct {
        fn run(_: @This(), _: u32) !PushAttempt {
            // 2001 bytes: the 2000-byte tail starts on the euro sign's second byte.
            const s = try testing.allocator.alloc(u8, 2001);
            @memcpy(s[0..3], "\xe2\x82\xac");
            @memset(s[3..], 'e');
            return .{ .exit_code = 1, .stderr = s };
        }
    };
    var report_arena = std.heap.ArenaAllocator.init(gpa);
    defer report_arena.deinit();
    const report = try runPushWithRetry(gpa, report_arena.allocator(), testing.io, "origin", "main", .{ .attempts = 1 }, Fake{});
    try testing.expectEqual(@as(usize, 1998), report.stderr_tail.len);
    try testing.expect(std.unicode.utf8ValidateSlice(report.stderr_tail));
}

test "validateRoot: a symlink to a main checkout is that checkout, not a separate repository" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    var links = testing.tmpDir(.{});
    defer links.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try links.dir.realPath(io, &buf);
    const link = try Io.Dir.path.join(gpa, &.{ buf[0..n], "main-link" });
    defer gpa.free(link);
    try ts.symLinkAbsolute(io, repo.root, link, .{ .is_directory = true });
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    if (try validateRoot(gpa, io, arena_state.allocator(), link)) |r| {
        std.debug.print("refused: {s}\n", .{r.detail});
        return error.TestUnexpectedResult;
    }
}

test "validateRoot: a main checkout whose .git is a symlink to a directory validates (Android repo checkouts)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "android");
    try tmp.dir.createDirPath(io, "store/gitdir");
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const android = try Io.Dir.path.join(gpa, &.{ buf[0..n], "android" });
    defer gpa.free(android);
    const link = try Io.Dir.path.join(gpa, &.{ android, ".git" });
    defer gpa.free(link);
    try ts.dirLink(io, "../store/gitdir", link);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    if (try validateRoot(gpa, io, arena_state.allocator(), android)) |r| {
        std.debug.print("refused: {s}\n", .{r.detail});
        return error.TestUnexpectedResult;
    }
}

test "containsDotGitSegment and checkPathEntry split on every separator the platform has" {
    const gpa = testing.allocator;
    const io = testing.io;
    const sep = Io.Dir.path.sep_str;
    try testing.expect(containsDotGitSegment("/a/.git/b"));
    try testing.expect(containsDotGitSegment("a" ++ sep ++ ".git" ++ sep ++ "b"));
    try testing.expect(!containsDotGitSegment("a" ++ sep ++ ".github" ++ sep ++ "b"));
    for ([_][]const u8{ "a/../b", "a" ++ sep ++ ".." ++ sep ++ "b", ".." ++ sep ++ "x" }) |entry| {
        const reason = (try checkPathEntry(gpa, io, "/root", entry, false)) orelse return error.TestUnexpectedResult;
        try testing.expect(std.mem.find(u8, reason, "'..'") != null);
    }
    try testing.expect((try checkPathEntry(gpa, io, "/root", "a" ++ sep ++ "b", false)) == null);
}

test "a refused root does not leak its refusal text" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var plain = testing.tmpDir(.{});
    defer plain.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try plain.dir.realPath(io, &buf);
    // testing.allocator fails the test on a leak.
    try testing.expect((try gitStatus(gpa, io, arena, .{ .root = buf[0..n] }, null)) == .refused);
    try testing.expect((try gitCommit(gpa, io, arena, .{ .root = buf[0..n], .message = "m", .paths = &.{"x"} })) == .refused);
}

test "git_commit: a 128 KiB message with a hook printing 128 KiB to stderr lands (the message is a file, not stdin)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    // git runs pre-commit before it reads `-F -`: with the message on stdin, the unread message, the
    // hook blocked on a full stderr pipe and git waiting for the hook all stopped on each other.
    // Both sides are 128 KiB, past the 64 KiB Linux pipe buffer. The old stdin write preceded the
    // deadline, so a regression would hang the suite rather than fail it.
    try repo.writeHook(io, "pre-commit", "#!/bin/sh\nhead -c 131072 /dev/zero | tr '\\000' x >&2\nexit 0\n");
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a\n" });
    const message = try gpa.alloc(u8, 131072);
    defer gpa.free(message);
    @memset(message, 'm');
    message[message.len - 1] = '\n';

    const result = try gitCommitBounded(gpa, io, arena, .{ .root = repo.root, .message = message, .paths = &.{"a.txt"} }, .{ .timeout_s = 30 });
    switch (result) {
        .ok => {},
        .refused => |r| {
            std.debug.print("refused: {s}\n", .{r.detail});
            return error.TestUnexpectedResult;
        },
    }
    const body = try repo.gitOut(gpa, io, &.{ "log", "-1", "--format=%B" });
    defer gpa.free(body);
    try testing.expectEqual(@as(usize, 131071), body.len); // the message, trimmed of its final newline by gitOut
    try testing.expectError(error.FileNotFound, repo.tmp.dir.statFile(io, ".git/index.workbench-commit-msg", .{}));
}

test "git_commit: a failure after the commit landed is a refusal carrying the sha, and the real index matches HEAD" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a\n" });

    const result = try gitCommitBounded(gpa, io, arena, .{ .root = repo.root, .message = "add a", .paths = &.{"a.txt"} }, .{ .inject = .{ .post_commit_fault = error.InjectedFault } });
    try testing.expect(result == .refused);
    const head = try repo.gitOut(gpa, io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head);
    try testing.expect(std.mem.find(u8, result.refused.detail, head) != null);
    try testing.expect(std.mem.find(u8, result.refused.detail, "LANDED") != null);
    try testing.expect(std.mem.find(u8, result.refused.detail, "InjectedFault") != null);
    // Not the stale pre-commit index: nothing differs between the index and the new HEAD.
    const staged = try repo.gitOut(gpa, io, &.{ "diff", "--cached", "--name-only" });
    defer gpa.free(staged);
    try testing.expectEqualStrings("", staged);
    try testing.expectError(error.FileNotFound, repo.tmp.dir.statFile(io, ".git/index.lock", .{}));
    try testing.expectError(error.FileNotFound, repo.tmp.dir.statFile(io, ".git/index.workbench-commit-msg", .{}));
}

test "git_commit: a failed index publish after the commit is reported, and the real index is said to be stale" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a\n" });
    const result = try gitCommitBounded(gpa, io, arena, .{ .root = repo.root, .message = "add a", .paths = &.{"a.txt"} }, .{ .inject = .{
        .post_commit_fault = error.InjectedFault,
        .publish_fault = error.InjectedPublishFault,
    } });
    try testing.expect(result == .refused);
    try testing.expect(std.mem.find(u8, result.refused.detail, "LANDED") != null);
    try testing.expect(std.mem.find(u8, result.refused.detail, "publishing the index failed, the real index is stale: InjectedPublishFault") != null);
}

const FlakyPushRunner = struct {
    gpa: Allocator,

    fn run(self: FlakyPushRunner, attempt_idx: u32) !PushAttempt {
        if (attempt_idx < 2) return .{ .exit_code = 128, .stderr = try self.gpa.dupe(u8, "fatal: unable to access 'https://x/': Could not resolve host: x\n") };
        return .{ .exit_code = 1, .stderr = try self.gpa.dupe(u8, " ! [rejected]        main -> main (non-fast-forward)\n") };
    }
};

fn pushReportUnderFailure(gpa: Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    _ = try runPushWithRetry(gpa, arena_state.allocator(), testing.io, "origin", "main", .{ .attempts = 3, .retry_on = &.{.network}, .delay_s = 0 }, FlakyPushRunner{ .gpa = gpa });
}

test "runPushWithRetry frees every allocation on every allocation failure (no double free, no leak)" {
    try testing.checkAllAllocationFailures(testing.allocator, pushReportUnderFailure, .{});
}

test "git_merge_base: a rev that does not resolve is refused; unrelated roots are null and false" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const typo = try gitMergeBase(gpa, io, arena, .{ .root = repo.root, .a = "main", .b = "no-such-branch" }, null);
    try testing.expect(typo == .refused);
    try testing.expect(std.mem.find(u8, typo.refused.detail, "no-such-branch") != null);

    try ts.runGit(repo.tmp.dir, io, &.{ "git", "checkout", "-q", "--orphan", "other" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "--allow-empty", "-m", "unrelated root" });
    const unrelated = try gitMergeBase(gpa, io, arena, .{ .root = repo.root, .a = "main", .b = "other" }, null);
    try testing.expect(unrelated == .ok);
    try testing.expect(unrelated.ok.merge_base == null);
    try testing.expect(!unrelated.ok.a_is_ancestor_of_b);
    try testing.expect(!unrelated.ok.b_is_ancestor_of_a);
}

test "git_add: a failed status is a refusal, not an empty staged list" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.tmp.dir.writeFile(io, .{ .sub_path = ".git/index", .data = "not an index" });
    const result = try stagedEntries(gpa, arena, io, repo.root);
    try testing.expect(result == .refused);
    try testing.expect(std.mem.find(u8, result.refused.detail, "git status failed") != null);
}

test "git_log: a commit body holding the old separators is one entry, and rev with range is refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const body = "subject line\n\nfake\x1e0000000000000000000000000000000000000000\x1fforged\x1e";
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "msg.txt", .data = body });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "--allow-empty", "-F", "msg.txt" });

    const log = try gitLog(gpa, io, arena, .{ .root = repo.root, .max_count = 10, .bodies = true }, null);
    try testing.expect(log == .ok);
    try testing.expectEqual(@as(usize, 2), log.ok.len);
    try testing.expectEqualStrings("subject line", log.ok[0].subject);
    try testing.expectEqualStrings("fake\x1e0000000000000000000000000000000000000000\x1fforged\x1e", log.ok[0].body.?);
    try testing.expectEqualStrings("base", log.ok[1].subject);
    try testing.expectEqual(@as(usize, 40), log.ok[0].sha.len);
    try testing.expectEqual(@as(usize, 1), log.ok[0].parents.len);

    const both = try gitLog(gpa, io, arena, .{ .root = repo.root, .max_count = 10, .rev = "main", .range = "main~1..main" }, null);
    try testing.expect(both == .refused);
}

test "git_show: mode stat is numstat records with verbatim paths, never git's quoted --stat" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "caf\xc3\xa9.txt", .data = "one\ntwo\n" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "add", "--", "caf\xc3\xa9.txt" });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-m", "add cafe" });
    const shown = try gitShow(gpa, io, arena, .{ .root = repo.root, .rev = "HEAD", .mode = .stat }, null);
    try testing.expect(shown == .ok);
    try testing.expectEqual(@as(usize, 1), shown.ok.stat.?.len);
    try testing.expectEqualStrings("caf\xc3\xa9.txt", shown.ok.stat.?[0].path);
    try testing.expectEqual(@as(?u32, 2), shown.ok.stat.?[0].added);
    try testing.expectEqualStrings("add cafe", shown.ok.subject);
}

fn failingGitTool(_: Allocator, _: Io, _: Allocator, _: StatusArgs, _: ?proc.CancelCheck) !Outcome(u8) {
    return error.Boom;
}

test "a handler's failure names the tool and the error" {
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var cancel: mcp.Cancel = .{};
    const out = handler("git_status", read_ann, failingGitTool).call(.{}, gpa, testing.io, arena_state.allocator(), .{ .root = "/x" }, &cancel);
    try testing.expect(out.is_error);
    try testing.expectEqualStrings("git_status failed: Boom", out.text);
}

test "a cancelled git read ends its blocked git child and group within the cancel tick, not at the read's 60 s bound" {
    // POSIX-only: the blocker is a `#!/bin/sh` fsmonitor hook that sleeps, which `git status` waits on.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    // The hook records its process group (field 5 of /proc/self/stat; its comm has no space), through a
    // rename so the file is whole or absent, then blocks.
    const hook = try Io.Dir.path.join(arena, &.{ repo.root, ".git", "block-fsmonitor.sh" });
    try repo.tmp.dir.writeFile(io, .{
        .sub_path = ".git/block-fsmonitor.sh",
        .data = "#!/bin/sh\ncut -d' ' -f5 /proc/$$/stat > pgid.tmp && mv pgid.tmp pgid\nsleep 30\n",
        .flags = .{ .permissions = .executable_file },
    });
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "config", "core.fsmonitor", hook });

    // Cancels once the hook is running, so git is provably blocked when the cancel lands.
    const Probe = struct {
        io: Io,
        dir: Io.Dir,
        pub fn isRequested(self: *const @This()) bool {
            self.dir.access(self.io, "pgid", .{}) catch return false;
            return true;
        }
    };
    const probe: Probe = .{ .io = io, .dir = repo.tmp.dir };
    // The hook writes into git's cwd, the repository root.
    const start = Io.Timestamp.now(io, .awake);
    try testing.expectError(error.Cancelled, gitStatus(gpa, io, arena, .{ .root = repo.root }, proc.CancelCheck.of(&probe)));
    try testing.expect(elapsedMs(io, start) < 5_000);

    const text = try repo.tmp.dir.readFileAlloc(io, "pgid", gpa, .limited(64));
    defer gpa.free(text);
    const leader = platform.GroupLeader.fromPid(try std.fmt.parseInt(platform.Pid, std.mem.trim(u8, text, " \n"), 10)).?;
    try testing.expect(try ts.groupGoneWithin(io, leader, 30_000));

    // Paired positive: the same repo with the hook removed answers a status, so the bound above was the cancel.
    try ts.runGit(repo.tmp.dir, io, &.{ "git", "config", "--unset", "core.fsmonitor" });
    var live: mcp.Cancel = .{};
    const ok = handler("git_status", read_ann, gitStatus).call(.{}, gpa, io, arena, .{ .root = repo.root }, &live);
    try testing.expect(!ok.is_error);
}
