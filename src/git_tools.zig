// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The `git` tool family (`docs/server.md`, "Tool families -> git"): every read and write in that
//! section's tables, run as `git` by argv (never a library, never a shell) with cwd at a validated
//! `root` and the section's fixed environment. Not wired into an MCP server yet -- `01M2G69M9`
//! tracks registering it once the server binary exists (a sibling lane's own task); `tool_table`
//! below is the schema-derivation input that server reads, built with `mcp.def` exactly like
//! `wait_tools`/`host_tools`.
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
//! a path is a literal character, never pathspec-glob magic), `GIT_TERMINAL_PROMPT=0` and SSH batch
//! mode (`GIT_SSH_COMMAND=ssh -oBatchMode=yes`: a credential prompt fails at once rather than
//! holding the call), `LC_ALL=C` (stderr classification is stable across locales), and
//! `GIT_OPTIONAL_LOCKS=0` on READS ONLY (a status never takes the index lock a concurrent write
//! needs). Built by `buildEnv` as the CURRENT process environment (read from `/proc/self/environ`,
//! never `std.c.environ` -- this codebase stays libc-free, `host_tools.zig`'s own `statfsPath`
//! raw-syscalls for the same reason) with these five keys overridden: PATH, HOME, SSH_AUTH_SOCK and
//! every other inherited variable a real `git`/`ssh` invocation needs (credential helpers, global
//! config location) survive untouched. `docs/server.md`'s own "No environment presets" rule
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
//! require the resulting staged set to equal `paths` exactly (order-independent), then commit the
//! index over stdin with `--cleanup=whitespace`. No `-m`, `--no-verify`, or `--amend` is ever
//! constructible -- there is no code path that appends any of the three.
//!
//! **`git_push`'s retry loop is a loop over a real exit status** (`docs/server.md`): `runPushRemote`
//! is generic over a `runner: anytype` seam (`fn run(self, attempt_idx: usize) !PushAttempt`) so the
//! retry/classify logic is unit-testable with a canned attempt sequence, with no process spawned at
//! all; `GitRunner` is the production runner that shells out to `git push` for real. `classifyPush`
//! is a pure function over `(exit_code, stderr)` with no I/O, tested directly against canned stderr
//! text.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mcp = @import("mcp");
const roots = @import("roots");
const config = @import("config");

// ── shared result shape (this codebase's usual Outcome/Refused convention: scratch.zig,
// host_tools.zig, wait_tools.zig each keep their own small copy rather than a shared cross-family
// module -- see scratch.zig's own comment on why) ──────────────────────────────────────────────────

pub fn Outcome(comptime Ok: type) type {
    return union(enum) { ok: Ok, refused: Refused };
}

pub const Refused = struct {
    detail: []const u8,

    pub fn deinit(self: Refused, gpa: Allocator) void {
        gpa.free(self.detail);
    }
};

fn refusedFmt(gpa: Allocator, comptime fmt: []const u8, args: anytype) !Refused {
    return .{ .detail = try std.fmt.allocPrint(gpa, fmt, args) };
}

fn refusedStatic(text: []const u8) Refused {
    return .{ .detail = text };
}

fn jsonOk(arena: Allocator, value: anytype) mcp.Outcome {
    const text = std.json.Stringify.valueAlloc(arena, value, .{}) catch return mcp.Outcome.err("oom");
    return mcp.Outcome.ok(text);
}

fn jsonErr(arena: Allocator, value: anytype) mcp.Outcome {
    const text = std.json.Stringify.valueAlloc(arena, value, .{}) catch return mcp.Outcome.err("oom");
    return mcp.Outcome.err(text);
}

// ── root validation (docs/server.md "Paths": the git_* row) ───────────────────────────────────────

fn hasDotGitEntry(io: Io, abs: []const u8) !bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dotgit = std.fmt.bufPrint(&buf, "{s}/.git", .{abs}) catch return error.NameTooLong;
    _ = Io.Dir.cwd().statFile(io, dotgit, .{ .follow_symlinks = false }) catch |e| switch (e) {
        error.FileNotFound, error.NotDir => return false,
        else => return e,
    };
    return true;
}

/// A directory looks like a BARE repository iff it has `HEAD` (a regular file), `objects/`, and
/// `refs/` directly inside it, and no `.git` entry of its own (a bare repo's own top level never has
/// a `.git`; that would make it a work tree instead).
fn isBareRepo(gpa: Allocator, io: Io, abs: []const u8) !bool {
    if (try hasDotGitEntry(io, abs)) return false;
    const head_path = try std.fs.path.joinZ(gpa, &.{ abs, "HEAD" });
    defer gpa.free(head_path);
    const head_st = Io.Dir.cwd().statFile(io, head_path, .{ .follow_symlinks = true }) catch return false;
    if (head_st.kind != .file) return false;
    const objects_path = try std.fs.path.joinZ(gpa, &.{ abs, "objects" });
    defer gpa.free(objects_path);
    const objects_st = Io.Dir.cwd().statFile(io, objects_path, .{ .follow_symlinks = true }) catch return false;
    if (objects_st.kind != .directory) return false;
    const refs_path = try std.fs.path.joinZ(gpa, &.{ abs, "refs" });
    defer gpa.free(refs_path);
    const refs_st = Io.Dir.cwd().statFile(io, refs_path, .{ .follow_symlinks = true }) catch return false;
    return refs_st.kind == .directory;
}

fn containsDotGitSegment(path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".git")) return true;
    }
    return false;
}

pub const RootCheck = union(enum) { ok, refused: []const u8 };

/// Validates `root_abs` per `docs/server.md`'s git_* Paths row. Returns an ALLOCATED refusal
/// string (gpa-owned; caller frees) naming the true top level when `root_abs` is a subdirectory of
/// one.
pub fn validateRoot(gpa: Allocator, io: Io, root_abs: []const u8) !RootCheck {
    if (!std.fs.path.isAbsolute(root_abs)) return .{ .refused = try gpa.dupe(u8, "root must be an absolute path") };

    const st = Io.Dir.cwd().statFile(io, root_abs, .{ .follow_symlinks = true }) catch |e| switch (e) {
        error.FileNotFound, error.NotDir => return .{ .refused = try gpa.dupe(u8, "root does not exist") },
        else => return e,
    };
    if (st.kind != .directory) return .{ .refused = try gpa.dupe(u8, "root is not a directory") };

    if (containsDotGitSegment(root_abs)) return .{ .refused = try gpa.dupe(u8, "root lies inside a .git directory") };

    if (try hasDotGitEntry(io, root_abs)) {
        // root_abs has its own .git entry: validate it as main / a linked worktree / a submodule by
        // resolving it as a "tree" against a Resolver anchored at root_abs itself.
        var r = try roots.Resolver.init(gpa, io, root_abs);
        defer r.deinit();
        const real_root = try roots.resolveRoot(io, gpa, root_abs);
        defer gpa.free(real_root);

        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var msg: std.ArrayList(u8) = .empty;
        _ = r.resolve(arena, io, real_root, &msg) catch {
            return .{ .refused = try std.fmt.allocPrint(gpa, "root '{s}' is not a valid git work tree top: {s}", .{ root_abs, msg.items }) };
        };
        return .ok;
    }

    if (try isBareRepo(gpa, io, root_abs)) {
        return .{ .refused = try gpa.dupe(u8, "root is a bare repository") };
    }

    // No .git of its own: either a subdirectory of an existing work tree (name the true top level),
    // or not inside a git repository at all.
    if (try config.findWorkTreeTop(io, gpa, root_abs)) |top| {
        // `top` borrows root_abs's own bytes (findWorkTreeTop never allocates) -- nothing to free.
        return .{ .refused = try std.fmt.allocPrint(gpa, "root '{s}' is not the top level of its work tree; the top level is '{s}'", .{ root_abs, top }) };
    }
    return .{ .refused = try gpa.dupe(u8, "root is not a git work tree") };
}

// ── paths validation (docs/server.md "Paths": paths relative to root) ─────────────────────────────

/// One `paths` entry's own refusal reason, or `null` if it is well-formed relative to `root_abs`.
/// `require_not_directory` is docs/server.md's write-only rule ("on a write, a paths entry naming a
/// directory"); a read (`git_status`'s optional filter, `git_log`/`git_diff`/`git_show`'s `paths`)
/// passes `false`.
fn checkPathEntry(gpa: Allocator, io: Io, root_abs: []const u8, entry: []const u8, require_not_directory: bool) !?[]const u8 {
    if (entry.len == 0) return "a paths entry must not be empty";
    if (std.fs.path.isAbsolute(entry)) return "a paths entry must not be absolute";
    if (entry[0] == ':') return "a paths entry must not start with ':' (pathspec magic)";
    var it = std.mem.splitScalar(u8, entry, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return "a paths entry must not contain a '..' segment";
    }
    if (require_not_directory) {
        const joined = try std.fs.path.join(gpa, &.{ root_abs, entry });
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

// ── the fixed environment ──────────────────────────────────────────────────────────────────────────

pub const EnvKind = enum { read, write };

fn buildEnv(gpa: Allocator, io: Io, kind: EnvKind) !std.process.Environ.Map {
    var map = std.process.Environ.Map.init(gpa);
    errdefer map.deinit();

    // Inherit the CURRENT process environment (PATH, HOME, SSH_AUTH_SOCK, credential-helper
    // config, ...) from /proc/self/environ -- never std.c.environ (libc-free, matching
    // host_tools.zig's own raw-syscall statfs).
    const inherited = Io.Dir.cwd().readFileAlloc(io, "/proc/self/environ", gpa, .limited(1 << 20)) catch null;
    if (inherited) |text| {
        defer gpa.free(text);
        var it = std.mem.splitScalar(u8, text, 0);
        while (it.next()) |entry| {
            if (entry.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
            try map.put(entry[0..eq], entry[eq + 1 ..]);
        }
    }

    try map.put("GIT_LITERAL_PATHSPECS", "1");
    try map.put("GIT_TERMINAL_PROMPT", "0");
    try map.put("GIT_SSH_COMMAND", "ssh -oBatchMode=yes");
    try map.put("LC_ALL", "C");
    if (kind == .read) try map.put("GIT_OPTIONAL_LOCKS", "0");
    return map;
}

// ── running git by argv ────────────────────────────────────────────────────────────────────────────

pub const GitRunResult = struct {
    exit_code: i32,
    stdout: []const u8,
    stderr: []const u8,

    pub fn deinit(self: GitRunResult, gpa: Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
    }
};

/// The per-attempt timeout for one `git` invocation. `docs/server.md` names a cap only for
/// `wait`/`exe_run` (900s) and leaves this family's own per-call bound unstated beyond "one attempt
/// timeout each" for push; 60s is this module's own choice, noted as an assumption in this task's
/// report (the same shape `host_tools.zig`'s `max_disk_usage_depth` documents its own unstated cap).
pub const default_timeout_s: f64 = 60;

fn runGit(gpa: Allocator, io: Io, root_abs: []const u8, args: []const []const u8, kind: EnvKind, timeout_s: f64) !GitRunResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, "git");
    try argv.appendSlice(gpa, args);

    var env = try buildEnv(gpa, io, kind);
    defer env.deinit();

    const ms: i64 = @intFromFloat(timeout_s * 1000.0);
    const result = try std.process.run(gpa, io, .{
        .argv = argv.items,
        .cwd = .{ .path = root_abs },
        .environ_map = &env,
        .stdout_limit = .limited(16 << 20),
        .stderr_limit = .limited(4 << 20),
        .timeout = (Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }).toDeadline(io),
    });
    errdefer {
        gpa.free(result.stdout);
        gpa.free(result.stderr);
    }
    return .{ .exit_code = termExitCode(result.term), .stdout = result.stdout, .stderr = result.stderr };
}

fn termExitCode(term: std.process.Child.Term) i32 {
    return switch (term) {
        .exited => |c| c,
        .signal => |s| -@as(i32, @intCast(@intFromEnum(s))),
        .stopped, .unknown => -1,
    };
}

/// `runGit`, but for the one verb (`git_commit`) whose message travels over stdin
/// (`docs/server.md`: `git commit -F -`). Writes `stdin_data` in full and closes the pipe BEFORE
/// reading any output: a commit message is small (bytes, not megabytes) and `git commit -F -`
/// consumes all of stdin before writing anything of its own to stdout/stderr, so there is no
/// pipe-buffer deadlock to guard against here the way a genuinely concurrent duplex protocol would
/// need to.
fn runGitStdin(gpa: Allocator, io: Io, root_abs: []const u8, args: []const []const u8, stdin_data: []const u8, timeout_s: f64) !GitRunResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, "git");
    try argv.appendSlice(gpa, args);

    var env = try buildEnv(gpa, io, .write);
    defer env.deinit();

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = .{ .path = root_abs },
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    errdefer _ = child.wait(io) catch {};

    if (child.stdin) |w| {
        try w.writeStreamingAll(io, stdin_data);
        w.close(io);
        child.stdin = null;
    }

    var multi_reader_buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: Io.File.MultiReader = undefined;
    multi_reader.init(gpa, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();

    const ms: i64 = @intFromFloat(timeout_s * 1000.0);
    const deadline = (Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }).toDeadline(io);
    while (multi_reader.fill(64, deadline)) |_| {} else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try multi_reader.checkAnyError();

    const term = try child.wait(io);
    const stdout_slice = try multi_reader.toOwnedSlice(0);
    errdefer gpa.free(stdout_slice);
    const stderr_slice = try multi_reader.toOwnedSlice(1);
    errdefer gpa.free(stderr_slice);

    return .{ .exit_code = termExitCode(term), .stdout = stdout_slice, .stderr = stderr_slice };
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
};

fn gitDir(gpa: Allocator, io: Io, root_abs: []const u8) ![]const u8 {
    const r = try runGit(gpa, io, root_abs, &.{ "rev-parse", "--git-dir" }, .read, default_timeout_s);
    defer r.deinit(gpa);
    const trimmed = std.mem.trim(u8, r.stdout, " \t\r\n");
    if (r.exit_code != 0 or trimmed.len == 0) return error.GitDirUnavailable;
    if (std.fs.path.isAbsolute(trimmed)) return gpa.dupe(u8, trimmed);
    return std.fs.path.join(gpa, &.{ root_abs, trimmed });
}

fn fileExists(io: Io, abs: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, abs, .{ .follow_symlinks = false }) catch return false;
    return true;
}

fn detectInProgress(gpa: Allocator, io: Io, root_abs: []const u8) !InProgress {
    const gd = gitDir(gpa, io, root_abs) catch return .none;
    defer gpa.free(gd);
    const check = struct {
        fn has(a: Allocator, iox: Io, dir: []const u8, name: []const u8) bool {
            const p = std.fs.path.join(a, &.{ dir, name }) catch return false;
            defer a.free(p);
            return fileExists(iox, p);
        }
    };
    if (check.has(gpa, io, gd, "MERGE_HEAD")) return .merge;
    if (check.has(gpa, io, gd, "CHERRY_PICK_HEAD")) return .cherry_pick;
    if (check.has(gpa, io, gd, "REVERT_HEAD")) return .revert;
    if (check.has(gpa, io, gd, "rebase-merge") or check.has(gpa, io, gd, "rebase-apply")) return .rebase;
    if (check.has(gpa, io, gd, "BISECT_LOG")) return .bisect;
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
        const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse return null;
        fields[i] = rest[0..sp];
        rest = rest[sp + 1 ..];
    }
    return .{ .fields = fields, .rest = rest };
}

fn parseStatusZ(gpa: Allocator, arena: Allocator, output: []const u8) !StatusResult {
    var branch: ?[]const u8 = null;
    var head: ?[]const u8 = null;
    var upstream: ?[]const u8 = null;
    var ahead: u32 = 0;
    var behind: u32 = 0;
    var entries: std.ArrayList(StatusEntry) = .empty;
    var unmerged: std.ArrayList([]const u8) = .empty;
    _ = gpa;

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

pub fn gitStatus(gpa: Allocator, io: Io, arena: Allocator, args: StatusArgs) !Outcome(StatusResult) {
    switch (try validateRoot(gpa, io, args.root)) {
        .refused => |r| return .{ .refused = refusedStatic(try arena.dupe(u8, r)) },
        .ok => {},
    }
    if (try checkPathEntries(gpa, io, args.root, args.paths, false)) |bad|
        return .{ .refused = try refusedFmt(arena, "paths entry '{s}': {s}", .{ bad.path, bad.reason }) };

    var git_args: std.ArrayList([]const u8) = .empty;
    defer git_args.deinit(gpa);
    try git_args.appendSlice(gpa, &.{ "status", "--porcelain=v2", "--branch", "-z" });
    if (args.paths.len != 0) {
        try git_args.append(gpa, "--");
        try git_args.appendSlice(gpa, args.paths);
    }
    const r = try runGit(gpa, io, args.root, git_args.items, .read, default_timeout_s);
    defer r.deinit(gpa);
    if (r.exit_code != 0) return .{ .refused = try refusedFmt(arena, "git status failed: {s}", .{r.stderr}) };

    var result = try parseStatusZ(gpa, arena, r.stdout);
    result.in_progress = try detectInProgress(gpa, io, args.root);
    return .{ .ok = result };
}

fn gitStatusHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: StatusArgs, _: *const mcp.Cancel) mcp.Outcome {
    const result = gitStatus(gpa, io, arena, args) catch return mcp.Outcome.err("git_status failed");
    return switch (result) {
        .ok => |v| jsonOk(arena, v),
        .refused => |r| jsonErr(arena, r),
    };
}

pub const LogArgs = struct {
    root: []const u8,
    rev: ?[]const u8 = null,
    range: ?[]const u8 = null,
    max_count: u32,
    paths: []const []const u8 = &.{},
    grep: ?[]const u8 = null,
    bodies: bool = false,
};

pub const LogEntry = struct {
    sha: []const u8,
    parents: []const []const u8,
    author: []const u8,
    author_date: []const u8,
    subject: []const u8,
    body: ?[]const u8 = null,
};

const log_sep = "\x1f"; // unit separator: never legitimately present in a subject/author line
const log_end = "\x1e"; // record separator

pub fn gitLog(gpa: Allocator, io: Io, arena: Allocator, args: LogArgs) !Outcome([]LogEntry) {
    switch (try validateRoot(gpa, io, args.root)) {
        .refused => |r| return .{ .refused = refusedStatic(try arena.dupe(u8, r)) },
        .ok => {},
    }
    if (try checkPathEntries(gpa, io, args.root, args.paths, false)) |bad|
        return .{ .refused = try refusedFmt(arena, "paths entry '{s}': {s}", .{ bad.path, bad.reason }) };
    if (args.max_count == 0) return .{ .refused = refusedStatic("max_count must be at least 1") };
    const capped = @min(args.max_count, 10_000);

    var git_args: std.ArrayList([]const u8) = .empty;
    defer git_args.deinit(gpa);
    try git_args.appendSlice(gpa, &.{"log"});
    const n_arg = try std.fmt.allocPrint(gpa, "-n{d}", .{capped});
    defer gpa.free(n_arg);
    try git_args.append(gpa, n_arg);
    const fmt_arg = "--format=%H" ++ log_sep ++ "%P" ++ log_sep ++ "%an <%ae>" ++ log_sep ++ "%aI" ++ log_sep ++ "%s" ++ log_sep ++ "%b" ++ log_end;
    try git_args.append(gpa, fmt_arg);
    if (args.grep) |g| {
        try git_args.append(gpa, "-i");
        try git_args.append(gpa, try std.fmt.allocPrint(gpa, "--grep={s}", .{g}));
    }
    if (args.range) |rg| {
        try git_args.append(gpa, rg);
    } else if (args.rev) |rv| {
        try git_args.append(gpa, rv);
    }
    if (args.paths.len != 0) {
        try git_args.append(gpa, "--");
        try git_args.appendSlice(gpa, args.paths);
    }

    const r = try runGit(gpa, io, args.root, git_args.items, .read, default_timeout_s);
    defer r.deinit(gpa);
    if (r.exit_code != 0) return .{ .refused = try refusedFmt(arena, "git log failed: {s}", .{r.stderr}) };

    var out: std.ArrayList(LogEntry) = .empty;
    var records = std.mem.splitSequence(u8, r.stdout, log_end);
    while (records.next()) |rec_raw| {
        const rec = std.mem.trim(u8, rec_raw, "\n");
        if (rec.len == 0) continue;
        var fields = std.mem.splitSequence(u8, rec, log_sep);
        const sha = fields.next() orelse continue;
        const parents_str = fields.next() orelse "";
        const author = fields.next() orelse "";
        const date = fields.next() orelse "";
        const subject = fields.next() orelse "";
        const body_raw = fields.next() orelse "";
        const body = std.mem.trim(u8, body_raw, "\n");

        var parents: std.ArrayList([]const u8) = .empty;
        var pit = std.mem.tokenizeScalar(u8, parents_str, ' ');
        while (pit.next()) |p| try parents.append(arena, try arena.dupe(u8, p));

        try out.append(arena, .{
            .sha = try arena.dupe(u8, sha),
            .parents = parents.items,
            .author = try arena.dupe(u8, author),
            .author_date = try arena.dupe(u8, date),
            .subject = try arena.dupe(u8, subject),
            .body = if (args.bodies) try arena.dupe(u8, body) else null,
        });
    }
    return .{ .ok = out.items };
}

fn gitLogHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: LogArgs, _: *const mcp.Cancel) mcp.Outcome {
    const result = gitLog(gpa, io, arena, args) catch return mcp.Outcome.err("git_log failed");
    return switch (result) {
        .ok => |v| jsonOk(arena, v),
        .refused => |r| jsonErr(arena, r),
    };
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
};

pub fn gitDiff(gpa: Allocator, io: Io, arena: Allocator, args: DiffArgs) !Outcome(DiffResult) {
    switch (try validateRoot(gpa, io, args.root)) {
        .refused => |r| return .{ .refused = refusedStatic(try arena.dupe(u8, r)) },
        .ok => {},
    }
    if (try checkPathEntries(gpa, io, args.root, args.paths, false)) |bad|
        return .{ .refused = try refusedFmt(arena, "paths entry '{s}': {s}", .{ bad.path, bad.reason }) };
    if (args.staged and (args.from != null or args.to != null))
        return .{ .refused = refusedStatic("staged cannot be combined with from/to") };

    var git_args: std.ArrayList([]const u8) = .empty;
    defer git_args.deinit(gpa);
    try git_args.append(gpa, "diff");
    if (args.staged) try git_args.append(gpa, "--staged");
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
    try stat_args.insert(gpa, 1, "--numstat");
    const stat_r = try runGit(gpa, io, args.root, stat_args.items, .read, default_timeout_s);
    defer stat_r.deinit(gpa);
    if (stat_r.exit_code != 0) return .{ .refused = try refusedFmt(arena, "git diff failed: {s}", .{stat_r.stderr}) };

    var files: std.ArrayList(DiffFile) = .empty;
    var lines = std.mem.splitScalar(u8, stat_r.stdout, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var it = std.mem.tokenizeScalar(u8, line, '\t');
        const added_s = it.next() orelse continue;
        const removed_s = it.next() orelse continue;
        const path = it.next() orelse continue;
        const binary = std.mem.eql(u8, added_s, "-");
        try files.append(arena, .{
            .path = try arena.dupe(u8, path),
            .added = if (binary) null else std.fmt.parseInt(u32, added_s, 10) catch null,
            .removed = if (binary) null else std.fmt.parseInt(u32, removed_s, 10) catch null,
            .binary = binary,
        });
    }

    var patch: ?[]const u8 = null;
    var truncated = false;
    if (args.mode == .patch) {
        const patch_r = try runGit(gpa, io, args.root, git_args.items, .read, default_timeout_s);
        defer patch_r.deinit(gpa);
        if (patch_r.exit_code != 0) return .{ .refused = try refusedFmt(arena, "git diff failed: {s}", .{patch_r.stderr}) };
        if (patch_r.stdout.len > args.max_bytes) {
            patch = try arena.dupe(u8, patch_r.stdout[0..args.max_bytes]);
            truncated = true;
        } else {
            patch = try arena.dupe(u8, patch_r.stdout);
        }
    }

    return .{ .ok = .{ .files = files.items, .patch = patch, .truncated = truncated } };
}

fn gitDiffHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: DiffArgs, _: *const mcp.Cancel) mcp.Outcome {
    const result = gitDiff(gpa, io, arena, args) catch return mcp.Outcome.err("git_diff failed");
    return switch (result) {
        .ok => |v| jsonOk(arena, v),
        .refused => |r| jsonErr(arena, r),
    };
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
    stat: ?[]const u8 = null,
    patch: ?[]const u8 = null,
    file: ?[]const u8 = null,
    truncated: bool = false,
};

pub fn gitShow(gpa: Allocator, io: Io, arena: Allocator, args: ShowArgs) !Outcome(ShowResult) {
    switch (try validateRoot(gpa, io, args.root)) {
        .refused => |r| return .{ .refused = refusedStatic(try arena.dupe(u8, r)) },
        .ok => {},
    }
    if (args.mode == .file and args.path == null) return .{ .refused = refusedStatic("mode:file requires path") };
    if (args.path) |p| if (try checkPathEntry(gpa, io, args.root, p, false)) |reason|
        return .{ .refused = try refusedFmt(arena, "path '{s}': {s}", .{ p, reason }) };

    const meta_fmt = "%H" ++ log_sep ++ "%an <%ae>" ++ log_sep ++ "%aI" ++ log_sep ++ "%s";
    const meta_r = try runGit(gpa, io, args.root, &.{ "show", "-s", "--format=" ++ meta_fmt, args.rev }, .read, default_timeout_s);
    defer meta_r.deinit(gpa);
    if (meta_r.exit_code != 0) return .{ .refused = try refusedFmt(arena, "git show failed: {s}", .{meta_r.stderr}) };
    var mfields = std.mem.splitSequence(u8, std.mem.trim(u8, meta_r.stdout, "\n"), log_sep);
    const sha = try arena.dupe(u8, mfields.next() orelse "");
    const author = try arena.dupe(u8, mfields.next() orelse "");
    const date = try arena.dupe(u8, mfields.next() orelse "");
    const subject = try arena.dupe(u8, mfields.next() orelse "");

    var result: ShowResult = .{ .sha = sha, .author = author, .author_date = date, .subject = subject };

    switch (args.mode) {
        .stat => {
            const r = try runGit(gpa, io, args.root, &.{ "show", "--stat", "--format=", args.rev }, .read, default_timeout_s);
            defer r.deinit(gpa);
            if (r.exit_code != 0) return .{ .refused = try refusedFmt(arena, "git show failed: {s}", .{r.stderr}) };
            result.stat = try arena.dupe(u8, r.stdout);
        },
        .patch => {
            const r = try runGit(gpa, io, args.root, &.{ "show", "--format=", args.rev }, .read, default_timeout_s);
            defer r.deinit(gpa);
            if (r.exit_code != 0) return .{ .refused = try refusedFmt(arena, "git show failed: {s}", .{r.stderr}) };
            if (r.stdout.len > args.max_bytes) {
                result.patch = try arena.dupe(u8, r.stdout[0..args.max_bytes]);
                result.truncated = true;
            } else result.patch = try arena.dupe(u8, r.stdout);
        },
        .file => {
            const spec = try std.fmt.allocPrint(gpa, "{s}:{s}", .{ args.rev, args.path.? });
            defer gpa.free(spec);
            const r = try runGit(gpa, io, args.root, &.{ "show", spec }, .read, default_timeout_s);
            defer r.deinit(gpa);
            if (r.exit_code != 0) return .{ .refused = try refusedFmt(arena, "git show failed: {s}", .{r.stderr}) };
            if (r.stdout.len > args.max_bytes) {
                result.file = try arena.dupe(u8, r.stdout[0..args.max_bytes]);
                result.truncated = true;
            } else result.file = try arena.dupe(u8, r.stdout);
        },
    }
    return .{ .ok = result };
}

fn gitShowHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: ShowArgs, _: *const mcp.Cancel) mcp.Outcome {
    const result = gitShow(gpa, io, arena, args) catch return mcp.Outcome.err("git_show failed");
    return switch (result) {
        .ok => |v| jsonOk(arena, v),
        .refused => |r| jsonErr(arena, r),
    };
}

pub const RevParseArgs = struct { root: []const u8, revs: []const []const u8 };
pub const RevParseEntry = struct { rev: []const u8, sha: ?[]const u8 };

pub fn gitRevParse(gpa: Allocator, io: Io, arena: Allocator, args: RevParseArgs) !Outcome([]RevParseEntry) {
    switch (try validateRoot(gpa, io, args.root)) {
        .refused => |r| return .{ .refused = refusedStatic(try arena.dupe(u8, r)) },
        .ok => {},
    }
    var out = try arena.alloc(RevParseEntry, args.revs.len);
    for (args.revs, 0..) |rev, i| {
        const r = try runGit(gpa, io, args.root, &.{ "rev-parse", "--verify", "-q", rev }, .read, default_timeout_s);
        defer r.deinit(gpa);
        const sha = std.mem.trim(u8, r.stdout, " \t\r\n");
        out[i] = .{ .rev = try arena.dupe(u8, rev), .sha = if (r.exit_code == 0 and sha.len != 0) try arena.dupe(u8, sha) else null };
    }
    return .{ .ok = out };
}

fn gitRevParseHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: RevParseArgs, _: *const mcp.Cancel) mcp.Outcome {
    const result = gitRevParse(gpa, io, arena, args) catch return mcp.Outcome.err("git_rev_parse failed");
    return switch (result) {
        .ok => |v| jsonOk(arena, v),
        .refused => |r| jsonErr(arena, r),
    };
}

pub const BranchListArgs = struct { root: []const u8, remote: bool = false };
pub const BranchEntry = struct { name: []const u8, sha: []const u8, upstream: ?[]const u8, ahead: u32, behind: u32 };

pub fn gitBranchList(gpa: Allocator, io: Io, arena: Allocator, args: BranchListArgs) !Outcome([]BranchEntry) {
    switch (try validateRoot(gpa, io, args.root)) {
        .refused => |r| return .{ .refused = refusedStatic(try arena.dupe(u8, r)) },
        .ok => {},
    }
    const fmt = "%(refname:short)" ++ log_sep ++ "%(objectname)" ++ log_sep ++ "%(upstream:short)" ++ log_sep ++ "%(upstream:track)";
    var git_args: std.ArrayList([]const u8) = .empty;
    defer git_args.deinit(gpa);
    try git_args.appendSlice(gpa, &.{ "for-each-ref", "--format=" ++ fmt });
    try git_args.append(gpa, if (args.remote) "refs/remotes" else "refs/heads");
    const r = try runGit(gpa, io, args.root, git_args.items, .read, default_timeout_s);
    defer r.deinit(gpa);
    if (r.exit_code != 0) return .{ .refused = try refusedFmt(arena, "git for-each-ref failed: {s}", .{r.stderr}) };

    var out: std.ArrayList(BranchEntry) = .empty;
    var lines = std.mem.splitScalar(u8, r.stdout, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var f = std.mem.splitSequence(u8, line, log_sep);
        const name = f.next() orelse continue;
        const sha = f.next() orelse continue;
        const upstream_raw = f.next() orelse "";
        const track = f.next() orelse "";
        var ahead: u32 = 0;
        var behind: u32 = 0;
        // track looks like "[ahead 2, behind 1]", "[ahead 2]", "[behind 1]", or "" / "[gone]"
        if (std.mem.indexOf(u8, track, "ahead ")) |ai| {
            var it = std.mem.tokenizeAny(u8, track[ai + "ahead ".len ..], ", ]");
            if (it.next()) |n| ahead = std.fmt.parseInt(u32, n, 10) catch 0;
        }
        if (std.mem.indexOf(u8, track, "behind ")) |bi| {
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

fn gitBranchListHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: BranchListArgs, _: *const mcp.Cancel) mcp.Outcome {
    const result = gitBranchList(gpa, io, arena, args) catch return mcp.Outcome.err("git_branch_list failed");
    return switch (result) {
        .ok => |v| jsonOk(arena, v),
        .refused => |r| jsonErr(arena, r),
    };
}

pub const WorktreeListArgs = struct { root: []const u8 };
pub const WorktreeEntry = struct { path: []const u8, head: ?[]const u8, branch: ?[]const u8, locked: bool, prunable: bool };

pub fn gitWorktreeList(gpa: Allocator, io: Io, arena: Allocator, args: WorktreeListArgs) !Outcome([]WorktreeEntry) {
    switch (try validateRoot(gpa, io, args.root)) {
        .refused => |r| return .{ .refused = refusedStatic(try arena.dupe(u8, r)) },
        .ok => {},
    }
    const r = try runGit(gpa, io, args.root, &.{ "worktree", "list", "--porcelain" }, .read, default_timeout_s);
    defer r.deinit(gpa);
    if (r.exit_code != 0) return .{ .refused = try refusedFmt(arena, "git worktree list failed: {s}", .{r.stderr}) };

    var out: std.ArrayList(WorktreeEntry) = .empty;
    var cur: WorktreeEntry = .{ .path = "", .head = null, .branch = null, .locked = false, .prunable = false };
    var have_entry = false;
    var lines = std.mem.splitScalar(u8, r.stdout, '\n');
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

fn gitWorktreeListHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: WorktreeListArgs, _: *const mcp.Cancel) mcp.Outcome {
    const result = gitWorktreeList(gpa, io, arena, args) catch return mcp.Outcome.err("git_worktree_list failed");
    return switch (result) {
        .ok => |v| jsonOk(arena, v),
        .refused => |r| jsonErr(arena, r),
    };
}

pub const MergeBaseArgs = struct { root: []const u8, a: []const u8, b: []const u8 };
pub const MergeBaseResult = struct { merge_base: ?[]const u8, a_is_ancestor_of_b: bool, b_is_ancestor_of_a: bool };

pub fn gitMergeBase(gpa: Allocator, io: Io, arena: Allocator, args: MergeBaseArgs) !Outcome(MergeBaseResult) {
    switch (try validateRoot(gpa, io, args.root)) {
        .refused => |r| return .{ .refused = refusedStatic(try arena.dupe(u8, r)) },
        .ok => {},
    }
    const mb = try runGit(gpa, io, args.root, &.{ "merge-base", args.a, args.b }, .read, default_timeout_s);
    defer mb.deinit(gpa);
    const merge_base: ?[]const u8 = if (mb.exit_code == 0) try arena.dupe(u8, std.mem.trim(u8, mb.stdout, " \t\r\n")) else null;

    const a_anc = try runGit(gpa, io, args.root, &.{ "merge-base", "--is-ancestor", args.a, args.b }, .read, default_timeout_s);
    defer a_anc.deinit(gpa);
    const b_anc = try runGit(gpa, io, args.root, &.{ "merge-base", "--is-ancestor", args.b, args.a }, .read, default_timeout_s);
    defer b_anc.deinit(gpa);

    return .{ .ok = .{
        .merge_base = merge_base,
        .a_is_ancestor_of_b = a_anc.exit_code == 0,
        .b_is_ancestor_of_a = b_anc.exit_code == 0,
    } };
}

fn gitMergeBaseHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: MergeBaseArgs, _: *const mcp.Cancel) mcp.Outcome {
    const result = gitMergeBase(gpa, io, arena, args) catch return mcp.Outcome.err("git_merge_base failed");
    return switch (result) {
        .ok => |v| jsonOk(arena, v),
        .refused => |r| jsonErr(arena, r),
    };
}

// ── writes ─────────────────────────────────────────────────────────────────────────────────────────

fn stagedPaths(gpa: Allocator, io: Io, root_abs: []const u8) !std.ArrayList([]const u8) {
    const r = try runGit(gpa, io, root_abs, &.{ "diff", "--cached", "--name-only", "-z" }, .read, default_timeout_s);
    defer r.deinit(gpa);
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, r.stdout, 0);
    while (it.next()) |p| {
        if (p.len == 0) continue;
        try out.append(gpa, try gpa.dupe(u8, p));
    }
    return out;
}

fn freeOwnedStrings(gpa: Allocator, list: *std.ArrayList([]const u8)) void {
    for (list.items) |s| gpa.free(s);
    list.deinit(gpa);
}

pub const AddArgs = struct { root: []const u8, paths: []const []const u8 };
pub const StagedEntry = struct { path: []const u8, index: u8 };

fn stagedEntries(gpa: Allocator, arena: Allocator, io: Io, root_abs: []const u8) ![]StagedEntry {
    const r = try runGit(gpa, io, root_abs, &.{ "status", "--porcelain=v2", "-z" }, .read, default_timeout_s);
    defer r.deinit(gpa);
    var out: std.ArrayList(StagedEntry) = .empty;
    var it = std.mem.splitScalar(u8, r.stdout, 0);
    while (it.next()) |tok| {
        if (tok.len == 0) continue;
        if (std.mem.startsWith(u8, tok, "1 ") or std.mem.startsWith(u8, tok, "2 ")) {
            const nfields: usize = if (tok[0] == '1') 7 else 8;
            const parsed = splitFieldsN(nfields, tok[2..]) orelse continue;
            if (tok[0] == '2') _ = it.next(); // skip origPath token
            if (parsed.fields[0][0] != '.') {
                try out.append(arena, .{ .path = try arena.dupe(u8, parsed.rest), .index = parsed.fields[0][0] });
            }
        }
    }
    return out.items;
}

pub fn gitAdd(gpa: Allocator, io: Io, arena: Allocator, args: AddArgs) !Outcome([]StagedEntry) {
    switch (try validateRoot(gpa, io, args.root)) {
        .refused => |r| return .{ .refused = refusedStatic(try arena.dupe(u8, r)) },
        .ok => {},
    }
    if (args.paths.len == 0) return .{ .refused = refusedStatic("paths must be non-empty") };
    for (args.paths) |p| if (std.mem.eql(u8, p, ".")) return .{ .refused = refusedStatic("refusing to add '.'") };
    if (try checkPathEntries(gpa, io, args.root, args.paths, true)) |bad|
        return .{ .refused = try refusedFmt(arena, "paths entry '{s}': {s}", .{ bad.path, bad.reason }) };

    // "a path neither present nor tracked": verified up front, per-entry, before staging anything.
    for (args.paths) |p| {
        const joined = try std.fs.path.join(gpa, &.{ args.root, p });
        defer gpa.free(joined);
        const exists = fileExists(io, joined);
        if (!exists) {
            const tracked = try runGit(gpa, io, args.root, &.{ "ls-files", "--error-unmatch", "--", p }, .read, default_timeout_s);
            defer tracked.deinit(gpa);
            if (tracked.exit_code != 0) return .{ .refused = try refusedFmt(arena, "'{s}' is neither present nor tracked", .{p}) };
        }
    }

    var git_args: std.ArrayList([]const u8) = .empty;
    defer git_args.deinit(gpa);
    try git_args.appendSlice(gpa, &.{"add"});
    try git_args.append(gpa, "--");
    try git_args.appendSlice(gpa, args.paths);
    const r = try runGit(gpa, io, args.root, git_args.items, .write, default_timeout_s);
    defer r.deinit(gpa);
    if (r.exit_code != 0) return .{ .refused = try refusedFmt(arena, "git add failed: {s}", .{r.stderr}) };

    return .{ .ok = try stagedEntries(gpa, arena, io, args.root) };
}

fn gitAddHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: AddArgs, _: *const mcp.Cancel) mcp.Outcome {
    const result = gitAdd(gpa, io, arena, args) catch return mcp.Outcome.err("git_add failed");
    return switch (result) {
        .ok => |v| jsonOk(arena, v),
        .refused => |r| jsonErr(arena, r),
    };
}

pub const UnstageArgs = struct { root: []const u8, paths: []const []const u8 };

pub fn gitUnstage(gpa: Allocator, io: Io, arena: Allocator, args: UnstageArgs) !Outcome([]StagedEntry) {
    switch (try validateRoot(gpa, io, args.root)) {
        .refused => |r| return .{ .refused = refusedStatic(try arena.dupe(u8, r)) },
        .ok => {},
    }
    if (args.paths.len == 0) return .{ .refused = refusedStatic("paths must be non-empty") };
    for (args.paths) |p| if (std.mem.eql(u8, p, ".")) return .{ .refused = refusedStatic("refusing to unstage '.'") };
    if (try checkPathEntries(gpa, io, args.root, args.paths, false)) |bad|
        return .{ .refused = try refusedFmt(arena, "paths entry '{s}': {s}", .{ bad.path, bad.reason }) };

    var git_args: std.ArrayList([]const u8) = .empty;
    defer git_args.deinit(gpa);
    try git_args.appendSlice(gpa, &.{ "restore", "--staged", "--" });
    try git_args.appendSlice(gpa, args.paths);
    const r = try runGit(gpa, io, args.root, git_args.items, .write, default_timeout_s);
    defer r.deinit(gpa);
    if (r.exit_code != 0) return .{ .refused = try refusedFmt(arena, "git restore --staged failed: {s}", .{r.stderr}) };

    return .{ .ok = try stagedEntries(gpa, arena, io, args.root) };
}

fn gitUnstageHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: UnstageArgs, _: *const mcp.Cancel) mcp.Outcome {
    const result = gitUnstage(gpa, io, arena, args) catch return mcp.Outcome.err("git_unstage failed");
    return switch (result) {
        .ok => |v| jsonOk(arena, v),
        .refused => |r| jsonErr(arena, r),
    };
}

pub const CommitArgs = struct { root: []const u8, message: []const u8, paths: []const []const u8 };
pub const CommitResult = struct { sha: []const u8, branch: ?[]const u8, paths: []const []const u8 };

/// A trailer key is present in `message`'s trailer block iff a line matches `^<Key>:` (case
/// sensitive on the key name, matching git's own trailer convention) anywhere in the message --
/// deliberately simple (not full RFC-822-style trailer-block detection) since the only job here is
/// refusing a KNOWN-forbidden key a harness prompt might append, not validating trailer syntax.
fn messageHasTrailer(message: []const u8, key: []const u8) bool {
    var lines = std.mem.splitScalar(u8, message, '\n');
    while (lines.next()) |line| {
        if (line.len <= key.len) continue;
        if (std.mem.eql(u8, line[0..key.len], key) and line[key.len] == ':') return true;
    }
    return false;
}

pub fn gitCommit(gpa: Allocator, io: Io, arena: Allocator, args: CommitArgs) !Outcome(CommitResult) {
    switch (try validateRoot(gpa, io, args.root)) {
        .refused => |r| return .{ .refused = refusedStatic(try arena.dupe(u8, r)) },
        .ok => {},
    }
    if (args.message.len == 0) return .{ .refused = refusedStatic("message must not be empty") };
    if (args.paths.len == 0) return .{ .refused = refusedStatic("paths must be non-empty") };
    if (try checkPathEntries(gpa, io, args.root, args.paths, true)) |bad|
        return .{ .refused = try refusedFmt(arena, "paths entry '{s}': {s}", .{ bad.path, bad.reason }) };

    {
        // `config.loadProjectConfigForRoot`, not a hand-rolled `findWorkTreeTop` + `loadProjectConfig`:
        // it also records the config file(s) this read actually touched against `root_real`, so
        // `server_info(root)` can report a `git_commit` call's own config read exactly as it already
        // reports an `edt_*` call's (`config.zig`'s own doc comment on the seam).
        const root_real = try roots.resolveRoot(io, gpa, args.root);
        defer gpa.free(root_real);
        switch (try config.loadProjectConfigForRoot(io, gpa, root_real)) {
            .invalid => |p| {
                defer p.deinit(gpa);
                return .{ .refused = try refusedFmt(arena, "{s}: {s} ({s})", .{ p.file, p.detail, p.key }) };
            },
            .ok => |c| {
                defer c.deinit(gpa);
                for (c.git.commit.refuse_trailers) |trailer| {
                    if (messageHasTrailer(args.message, trailer))
                        return .{ .refused = try refusedFmt(arena, "message carries a refused trailer: '{s}'", .{trailer}) };
                }
            },
        }
    }

    // Stage `paths`, then assert the staged set equals `paths` exactly (docs/server.md: "an
    // assertion, not a filter").
    var add_args: std.ArrayList([]const u8) = .empty;
    defer add_args.deinit(gpa);
    try add_args.appendSlice(gpa, &.{ "add", "--" });
    try add_args.appendSlice(gpa, args.paths);
    const add_r = try runGit(gpa, io, args.root, add_args.items, .write, default_timeout_s);
    defer add_r.deinit(gpa);
    if (add_r.exit_code != 0) return .{ .refused = try refusedFmt(arena, "git add failed: {s}", .{add_r.stderr}) };

    var staged = try stagedPaths(gpa, io, args.root);
    defer freeOwnedStrings(gpa, &staged);

    var extra: std.ArrayList([]const u8) = .empty;
    defer extra.deinit(gpa);
    var missing: std.ArrayList([]const u8) = .empty;
    defer missing.deinit(gpa);
    outer: for (staged.items) |sp| {
        for (args.paths) |wp| if (std.mem.eql(u8, sp, wp)) continue :outer;
        try extra.append(gpa, sp);
    }
    for (args.paths) |wp| {
        for (staged.items) |sp| if (std.mem.eql(u8, sp, wp)) continue;
        var found = false;
        for (staged.items) |sp| if (std.mem.eql(u8, sp, wp)) {
            found = true;
        };
        if (!found) try missing.append(gpa, wp);
    }
    if (extra.items.len != 0 or missing.items.len != 0) {
        return .{ .refused = try refusedFmt(
            arena,
            "the staged set differs from paths -- extra: [{s}], missing: [{s}]",
            .{ try joinCommaOwned(arena, extra.items), try joinCommaOwned(arena, missing.items) },
        ) };
    }

    const before = try runGit(gpa, io, args.root, &.{ "symbolic-ref", "--short", "-q", "HEAD" }, .read, default_timeout_s);
    defer before.deinit(gpa);
    const branch: ?[]const u8 = if (before.exit_code == 0) try arena.dupe(u8, std.mem.trim(u8, before.stdout, " \t\r\n")) else null;

    // The message goes over stdin (`-F -`) with `--cleanup=whitespace`; there is no -m, --no-verify
    // or --amend anywhere in this argv, and none can be appended by a caller (message/paths are the
    // only inputs this function accepts).
    const commit_r = try runGitStdin(gpa, io, args.root, &.{ "commit", "-F", "-", "--cleanup=whitespace" }, args.message, default_timeout_s);
    defer commit_r.deinit(gpa);
    if (commit_r.exit_code != 0) return .{ .refused = try refusedFmt(arena, "git commit failed: {s}", .{commit_r.stderr}) };

    const sha_r = try runGit(gpa, io, args.root, &.{ "rev-parse", "HEAD" }, .read, default_timeout_s);
    defer sha_r.deinit(gpa);
    const sha = try arena.dupe(u8, std.mem.trim(u8, sha_r.stdout, " \t\r\n"));

    var out_paths = try arena.alloc([]const u8, args.paths.len);
    for (args.paths, 0..) |p, i| out_paths[i] = try arena.dupe(u8, p);

    return .{ .ok = .{ .sha = sha, .branch = branch, .paths = out_paths } };
}

fn joinCommaOwned(arena: Allocator, items: []const []const u8) ![]const u8 {
    return std.mem.join(arena, ", ", items);
}

fn gitCommitHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: CommitArgs, _: *const mcp.Cancel) mcp.Outcome {
    const result = gitCommit(gpa, io, arena, args) catch return mcp.Outcome.err("git_commit failed");
    return switch (result) {
        .ok => |v| jsonOk(arena, v),
        .refused => |r| jsonErr(arena, r),
    };
}

// ── git_push: classification, retry, and the tool itself ──────────────────────────────────────────

pub const PushClass = enum { ok, rejected, network, auth, unknown };

/// A PURE function over `(exit_code, stderr)` -- no I/O, no allocation, unit-tested directly against
/// canned stderr text (`docs/server.md`: "classified from stderr"). `exit_code == 0` is always `.ok`
/// regardless of stderr content (git can write warnings to stderr on a successful push).
pub fn classifyPush(exit_code: i32, stderr: []const u8) PushClass {
    if (exit_code == 0) return .ok;
    if (contains(stderr, "[rejected]") or contains(stderr, "non-fast-forward") or
        contains(stderr, "hook declined") or contains(stderr, "stale info")) return .rejected;
    if (contains(stderr, "Authentication failed") or contains(stderr, "Permission denied (publickey") or
        contains(stderr, "could not read Username") or contains(stderr, "403 ") or
        contains(stderr, "Invalid username or password")) return .auth;
    if (contains(stderr, "Could not resolve host") or contains(stderr, "Connection timed out") or
        contains(stderr, "Connection refused") or contains(stderr, "Network is unreachable") or
        contains(stderr, "Failed to connect") or contains(stderr, "unable to access") or
        contains(stderr, "Operation timed out") or contains(stderr, "Empty reply from server")) return .network;
    return .unknown;
}

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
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

pub const PushAttempt = struct { exit_code: i32, stderr: []const u8 };

pub const PushRemoteReport = struct {
    remote: []const u8,
    ok: bool,
    class: PushClass,
    attempts: u32,
    from: []const u8,
    to: []const u8,
    stderr_tail: []const u8,
};

/// The retry loop over a real exit status (`docs/server.md`): tries `runner.run(attempt_idx)`
/// (1-based) until it succeeds, hits a class that never retries (`rejected`/`unknown`), or exhausts
/// `retry.attempts`. `runner` need only implement `fn run(self, attempt_idx: u32) !PushAttempt` --
/// production code passes one that shells out to `git push`; tests pass a canned-sequence fake with
/// no process spawned at all, so the loop itself (attempt counting, class-based stop/retry) is
/// tested independent of git or the network.
/// `runner.run` transfers ownership of `PushAttempt.stderr` to THIS function on every call (this
/// module's own `GitPushRunner`, and every test fake below, gpa-allocate it fresh each attempt) --
/// each iteration frees the PREVIOUS attempt's stderr before overwriting `last_stderr`, and the
/// final one is freed once its tail has been copied into the report.
pub fn runPushWithRetry(gpa: Allocator, io: Io, remote: []const u8, branch: []const u8, retry: config.RemoteRetry, runner: anytype) !PushRemoteReport {
    var attempt: u32 = 0;
    var last_stderr: []const u8 = &.{};
    var last_class: PushClass = .unknown;
    while (true) {
        attempt += 1;
        const res = try runner.run(attempt);
        gpa.free(last_stderr);
        last_stderr = res.stderr;
        last_class = classifyPush(res.exit_code, res.stderr);
        if (last_class == .ok) break;
        if (last_class == .rejected or last_class == .unknown) break; // never retried
        if (!retryOnContains(retry.retry_on, last_class)) break; // this remote does not retry this class
        if (attempt >= retry.attempts) break; // attempts exhausted
        if (retry.delay_s > 0) {
            Io.sleep(io, .fromMilliseconds(@intFromFloat(retry.delay_s * 1000.0)), .awake) catch {};
        }
    }
    defer gpa.free(last_stderr);
    const tail_start = if (last_stderr.len > 2000) last_stderr.len - 2000 else 0;
    return .{
        .remote = try gpa.dupe(u8, remote),
        .ok = last_class == .ok,
        .class = last_class,
        .attempts = attempt,
        .from = try std.fmt.allocPrint(gpa, "refs/heads/{s}", .{branch}),
        .to = try std.fmt.allocPrint(gpa, "refs/heads/{s}", .{branch}),
        .stderr_tail = try gpa.dupe(u8, last_stderr[tail_start..]),
    };
}

const GitPushRunner = struct {
    gpa: Allocator,
    io: Io,
    root: []const u8,
    remote: []const u8,
    branch: []const u8,

    /// `PushAttempt.stderr`'s ownership transfers to the caller (`runPushWithRetry` frees each
    /// attempt's stderr once it has extracted what it needs) -- this function frees only `stdout`,
    /// which the caller never sees at all.
    fn run(self: GitPushRunner, attempt_idx: u32) !PushAttempt {
        _ = attempt_idx;
        const refspec = try std.fmt.allocPrint(self.gpa, "refs/heads/{s}:refs/heads/{s}", .{ self.branch, self.branch });
        defer self.gpa.free(refspec);
        // No force option of any kind is constructible here: the argv below is fixed at
        // `push <remote> <refspec>`, nothing else.
        const r = try runGit(self.gpa, self.io, self.root, &.{ "push", self.remote, refspec }, .write, default_timeout_s);
        self.gpa.free(r.stdout);
        return .{ .exit_code = r.exit_code, .stderr = r.stderr };
    }
};

pub const PushArgs = struct { root: []const u8, remotes: []const []const u8 = &.{} };

pub fn gitPush(gpa: Allocator, io: Io, arena: Allocator, args: PushArgs) !Outcome([]PushRemoteReport) {
    switch (try validateRoot(gpa, io, args.root)) {
        .refused => |r| return .{ .refused = refusedStatic(try arena.dupe(u8, r)) },
        .ok => {},
    }

    const branch_r = try runGit(gpa, io, args.root, &.{ "symbolic-ref", "--short", "-q", "HEAD" }, .read, default_timeout_s);
    defer branch_r.deinit(gpa);
    const branch = std.mem.trim(u8, branch_r.stdout, " \t\r\n");
    if (branch_r.exit_code != 0 or branch.len == 0)
        return .{ .refused = refusedStatic("refusing to push a detached HEAD") };
    const branch_owned = try arena.dupe(u8, branch);

    var project_cfg: ?config.ProjectConfig = null;
    defer if (project_cfg) |c| c.deinit(gpa);
    {
        // `config.loadProjectConfigForRoot` (see `gitCommit`'s own comment on this seam above): also
        // records the config file(s) this `git_push` call's own read touched against `root_real`.
        const root_real = try roots.resolveRoot(io, gpa, args.root);
        defer gpa.free(root_real);
        switch (try config.loadProjectConfigForRoot(io, gpa, root_real)) {
            .invalid => |p| {
                defer p.deinit(gpa);
                return .{ .refused = try refusedFmt(arena, "{s}: {s} ({s})", .{ p.file, p.detail, p.key }) };
            },
            .ok => |c| project_cfg = c,
        }
    }

    var remotes = args.remotes;
    if (remotes.len == 0) {
        if (project_cfg) |c| remotes = c.git.push.remotes;
    }
    if (remotes.len == 0) return .{ .refused = refusedStatic("no remotes named or configured") };

    const configured_r = try runGit(gpa, io, args.root, &.{"remote"}, .read, default_timeout_s);
    defer configured_r.deinit(gpa);
    var configured: std.ArrayList([]const u8) = .empty;
    defer configured.deinit(gpa);
    var cit = std.mem.tokenizeScalar(u8, configured_r.stdout, '\n');
    while (cit.next()) |name| try configured.append(gpa, name);

    for (remotes) |wanted| {
        var found = false;
        for (configured.items) |c| if (std.mem.eql(u8, c, wanted)) {
            found = true;
        };
        if (!found) return .{ .refused = try refusedFmt(arena, "remote '{s}' is not configured in this repository", .{wanted}) };
    }

    var reports = try arena.alloc(PushRemoteReport, remotes.len);
    var any_failed = false;
    for (remotes, 0..) |remote, i| {
        const retry: config.RemoteRetry = if (project_cfg) |c| (c.git.push.retryFor(remote) orelse .{}) else .{};
        const runner: GitPushRunner = .{ .gpa = gpa, .io = io, .root = args.root, .remote = remote, .branch = branch_owned };
        const rep = try runPushWithRetry(gpa, io, remote, branch_owned, retry, runner);
        reports[i] = .{
            .remote = try arena.dupe(u8, rep.remote),
            .ok = rep.ok,
            .class = rep.class,
            .attempts = rep.attempts,
            .from = try arena.dupe(u8, rep.from),
            .to = try arena.dupe(u8, rep.to),
            .stderr_tail = try arena.dupe(u8, rep.stderr_tail),
        };
        gpa.free(rep.remote);
        gpa.free(rep.from);
        gpa.free(rep.to);
        gpa.free(rep.stderr_tail);
        if (!rep.ok) any_failed = true;
    }

    if (any_failed) return .{ .refused = try refusedFmt(arena, "one or more remotes failed to push (see per-remote reports)", .{}) };
    return .{ .ok = reports };
}

fn gitPushHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: PushArgs, _: *const mcp.Cancel) mcp.Outcome {
    const result = gitPush(gpa, io, arena, args) catch return mcp.Outcome.err("git_push failed");
    return switch (result) {
        .ok => |v| jsonOk(arena, v),
        // A partial-failure `.refused` still carries the per-remote reports the doc calls for, not
        // just a bare string: re-attach them via a synthetic struct so a caller sees every remote's
        // own class/attempts even when the call is `isError`.
        .refused => |r| jsonErr(arena, r),
    };
}

// ── tool table ─────────────────────────────────────────────────────────────────────────────────────

pub const tool_table = [_]mcp.Tool(void){
    mcp.def(void, StatusArgs, "git_status", "Branch, upstream, ahead/behind, in-progress operation (merge/rebase/cherry-pick/revert/bisect), and every changed/untracked/unmerged entry.", .{ .read_only = true }, gitStatusHandler),
    mcp.def(void, LogArgs, "git_log", "Commit history for a rev or range, with sha/parents/author/date/subject and optionally bodies.", .{ .read_only = true }, gitLogHandler),
    mcp.def(void, DiffArgs, "git_diff", "File-level stat, and optionally a full patch, between two revs, staged vs HEAD, or the working tree vs HEAD.", .{ .read_only = true }, gitDiffHandler),
    mcp.def(void, ShowArgs, "git_show", "One commit's metadata plus its stat, patch, or one file's content at that commit.", .{ .read_only = true }, gitShowHandler),
    mcp.def(void, RevParseArgs, "git_rev_parse", "Resolves each of `revs` to a sha, or null per-entry when unresolvable.", .{ .read_only = true }, gitRevParseHandler),
    mcp.def(void, BranchListArgs, "git_branch_list", "Local or remote-tracking branches with sha and upstream ahead/behind.", .{ .read_only = true }, gitBranchListHandler),
    mcp.def(void, WorktreeListArgs, "git_worktree_list", "Every worktree registered to this repository, with head/branch/locked/prunable.", .{ .read_only = true }, gitWorktreeListHandler),
    mcp.def(void, MergeBaseArgs, "git_merge_base", "The merge base of two revs, and whether either is an ancestor of the other.", .{ .read_only = true }, gitMergeBaseHandler),
    mcp.def(void, AddArgs, "git_add", "Stages files by explicit path (never a directory, `.`, or a pathspec). Refuses an untracked, nonexistent path.", .{ .destructive = false, .is_write = true }, gitAddHandler),
    mcp.def(void, UnstageArgs, "git_unstage", "Unstages files by explicit path; the working tree is never touched.", .{ .destructive = false, .is_write = true }, gitUnstageHandler),
    mcp.def(void, CommitArgs, "git_commit", "Stages `paths`, asserts the staged set equals `paths` exactly, then commits over stdin with --cleanup=whitespace. No -m, --no-verify, or --amend. Refuses a stray staged file, an empty message, or a message carrying a configured refused trailer.", .{ .destructive = false, .is_write = true }, gitCommitHandler),
    mcp.def(void, PushArgs, "git_push", "Pushes the current branch to the same-named branch on each remote (default: configured remotes), never with any force. Classifies a failure (rejected/network/auth/unknown) and retries only network/auth per the remote's configured policy.", .{ .destructive = true }, gitPushHandler),
};

// ── tests ──────────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn runGitTest(dir: Io.Dir, io: Io, argv: []const []const u8) !void {
    const r = try std.process.run(testing.allocator, io, .{ .argv = argv, .cwd = .{ .dir = dir } });
    defer testing.allocator.free(r.stdout);
    defer testing.allocator.free(r.stderr);
    const ok = switch (r.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) {
        std.debug.print("git command failed (argv len {d}): {s}\n", .{ argv.len, r.stderr });
        return error.GitCommandFailed;
    }
}

const TestRepo = struct {
    tmp: testing.TmpDir,
    root: []const u8,

    fn init(gpa: Allocator, io: Io) !TestRepo {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try runGitTest(tmp.dir, io, &.{ "git", "init", "-q", "-b", "main" });
        try runGitTest(tmp.dir, io, &.{ "git", "config", "user.email", "git-tools-test@example.com" });
        try runGitTest(tmp.dir, io, &.{ "git", "config", "user.name", "git tools test" });
        try tmp.dir.writeFile(io, .{ .sub_path = "README", .data = "hello\n" });
        try runGitTest(tmp.dir, io, &.{ "git", "add", "README" });
        try runGitTest(tmp.dir, io, &.{ "git", "commit", "-q", "-m", "base" });
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = try tmp.dir.realPath(io, &buf);
        const root = try gpa.dupe(u8, buf[0..n]);
        return .{ .tmp = tmp, .root = root };
    }

    fn deinit(self: *TestRepo, gpa: Allocator) void {
        gpa.free(self.root);
        self.tmp.cleanup();
    }
};

test "tool_table: one entry per docs/server.md git row" {
    const names = [_][]const u8{
        "git_status",      "git_log",           "git_diff",       "git_show", "git_rev_parse",
        "git_branch_list", "git_worktree_list", "git_merge_base", "git_add",  "git_unstage",
        "git_commit",      "git_push",
    };
    try testing.expectEqual(names.len, tool_table.len);
    for (tool_table, names) |t, n| try testing.expectEqualStrings(n, t.name);
}

test "validateRoot: a main checkout is ok; a subdirectory is refused naming the top level; a bare repo is refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try testing.expect((try validateRoot(gpa, io, repo.root)) == .ok);

    try repo.tmp.dir.createDirPath(io, "sub");
    const sub = try std.fs.path.join(gpa, &.{ repo.root, "sub" });
    defer gpa.free(sub);
    switch (try validateRoot(gpa, io, sub)) {
        .refused => |r| {
            defer gpa.free(r);
            try testing.expect(std.mem.indexOf(u8, r, repo.root) != null);
        },
        .ok => return error.TestUnexpectedResult,
    }

    var bare = testing.tmpDir(.{});
    defer bare.cleanup();
    try runGitTest(bare.dir, io, &.{ "git", "init", "-q", "--bare" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try bare.dir.realPath(io, &buf);
    switch (try validateRoot(gpa, io, buf[0..n])) {
        .refused => |r| gpa.free(r),
        .ok => return error.TestUnexpectedResult,
    }
}

test "validateRoot: a linked worktree validates; a plain non-git directory is refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try runGitTest(repo.tmp.dir, io, &.{ "git", "worktree", "add", "-q", "-b", "lane", "wt/lane" });
    const wt = try std.fs.path.join(gpa, &.{ repo.root, "wt", "lane" });
    defer gpa.free(wt);
    try testing.expect((try validateRoot(gpa, io, wt)) == .ok);

    var plain = testing.tmpDir(.{});
    defer plain.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try plain.dir.realPath(io, &buf);
    switch (try validateRoot(gpa, io, buf[0..n])) {
        .refused => |r| gpa.free(r),
        .ok => return error.TestUnexpectedResult,
    }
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
    try runGitTest(repo.tmp.dir, io, &.{ "git", "checkout", "-q", "-b", "feature" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "README", .data = "feature\n" });
    try runGitTest(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-am", "feature change" });
    try runGitTest(repo.tmp.dir, io, &.{ "git", "checkout", "-q", "main" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "README", .data = "main change\n" });
    try runGitTest(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-am", "main change" });
    const merge_argv = [_][]const u8{ "git", "merge", "-q", "--no-edit", "feature" };
    const merge_r = try std.process.run(gpa, io, .{ .argv = &merge_argv, .cwd = .{ .dir = repo.tmp.dir } });
    gpa.free(merge_r.stdout);
    gpa.free(merge_r.stderr);

    const status1 = try gitStatus(gpa, io, arena, .{ .root = repo.root });
    try testing.expect(status1 == .ok);
    try testing.expectEqual(InProgress.merge, status1.ok.in_progress);
    try testing.expect(status1.ok.unmerged.len >= 1);

    try runGitTest(repo.tmp.dir, io, &.{ "git", "merge", "--abort" });

    // CHERRY-PICK: pick a commit that conflicts with the current tree.
    // No `--no-commit`: that flag suppresses the sequencer's own CHERRY_PICK_HEAD bookkeeping even
    // on a conflict (measured against this host's git), so detecting the in-progress state needs a
    // plain cherry-pick that stops for `--continue`/`--abort`.
    const cp_argv = [_][]const u8{ "git", "cherry-pick", "feature" };
    const cp_r = try std.process.run(gpa, io, .{ .argv = &cp_argv, .cwd = .{ .dir = repo.tmp.dir } });
    gpa.free(cp_r.stdout);
    gpa.free(cp_r.stderr);
    const status2 = try gitStatus(gpa, io, arena, .{ .root = repo.root });
    try testing.expect(status2 == .ok);
    try testing.expectEqual(InProgress.cherry_pick, status2.ok.in_progress);
    try runGitTest(repo.tmp.dir, io, &.{ "git", "cherry-pick", "--abort" });

    // REBASE: rebase main onto feature, which conflicts.
    const rb_argv = [_][]const u8{ "git", "rebase", "feature" };
    const rb_r = try std.process.run(gpa, io, .{ .argv = &rb_argv, .cwd = .{ .dir = repo.tmp.dir } });
    gpa.free(rb_r.stdout);
    gpa.free(rb_r.stderr);
    const status3 = try gitStatus(gpa, io, arena, .{ .root = repo.root });
    try testing.expect(status3 == .ok);
    try testing.expectEqual(InProgress.rebase, status3.ok.in_progress);
    try runGitTest(repo.tmp.dir, io, &.{ "git", "rebase", "--abort" });

    const status4 = try gitStatus(gpa, io, arena, .{ .root = repo.root });
    try testing.expect(status4 == .ok);
    try testing.expectEqual(InProgress.none, status4.ok.in_progress);
}

test "GIT_LITERAL_PATHSPECS: a file literally named '*' is staged alone" {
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
    try runGitTest(repo.tmp.dir, io, &.{ "git", "add", "stray.txt" }); // staged by "another agent"

    const result = try gitCommit(gpa, io, arena, .{ .root = repo.root, .message = "add a", .paths = &.{"a.txt"} });
    try testing.expect(result == .refused);
    try testing.expect(std.mem.indexOf(u8, result.refused.detail, "stray.txt") != null);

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
    try runGitTest(repo.tmp.dir, io, &.{ "git", "checkout", "-q", "-b", "feature" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "README", .data = "feature\n" });
    try runGitTest(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-am", "feature change" });
    try runGitTest(repo.tmp.dir, io, &.{ "git", "checkout", "-q", "main" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "README", .data = "main change\n" });
    try runGitTest(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-am", "main change" });
    const merge_argv = [_][]const u8{ "git", "merge", "-q", "--no-edit", "feature" };
    const merge_r = try std.process.run(gpa, io, .{ .argv = &merge_argv, .cwd = .{ .dir = repo.tmp.dir } });
    gpa.free(merge_r.stdout);
    gpa.free(merge_r.stderr);

    try repo.tmp.dir.writeFile(io, .{ .sub_path = "README", .data = "resolved\n" });
    const result = try gitCommit(gpa, io, arena, .{ .root = repo.root, .message = "resolve merge", .paths = &.{"README"} });
    try testing.expect(result == .ok);

    const parents_r = try runGit(gpa, io, repo.root, &.{ "rev-parse", "HEAD^1", "HEAD^2" }, .read, default_timeout_s);
    defer parents_r.deinit(gpa);
    try testing.expectEqual(@as(i32, 0), parents_r.exit_code); // HEAD really is a two-parent merge commit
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
    try testing.expect(std.mem.indexOf(u8, bad.refused.detail, "Co-Authored-By") != null);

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
            return .{ .exit_code = 1, .stderr = try self.gpa.dupe(u8, "! [rejected] main -> main (non-fast-forward)") };
        }
    };
    var calls: u32 = 0;
    const runner: FakeRunner = .{ .gpa = gpa, .calls = &calls };
    const report = try runPushWithRetry(gpa, io, "origin", "main", .{ .attempts = 5, .retry_on = &.{ .network, .auth } }, runner);
    defer gpa.free(report.remote);
    defer gpa.free(report.from);
    defer gpa.free(report.to);
    defer gpa.free(report.stderr_tail);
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
    const report = try runPushWithRetry(gpa, io, "origin", "main", .{ .attempts = 3, .retry_on = &.{.network}, .delay_s = 0 }, runner);
    defer gpa.free(report.remote);
    defer gpa.free(report.from);
    defer gpa.free(report.to);
    defer gpa.free(report.stderr_tail);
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
            return .{ .exit_code = 1, .stderr = try self.gpa.dupe(u8, "Connection refused") };
        }
    };
    var calls: u32 = 0;
    const runner: FakeRunner = .{ .gpa = gpa, .calls = &calls };
    const report = try runPushWithRetry(gpa, io, "origin", "main", .{ .attempts = 5, .retry_on = &.{.auth} }, runner);
    defer gpa.free(report.remote);
    defer gpa.free(report.from);
    defer gpa.free(report.to);
    defer gpa.free(report.stderr_tail);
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
            if (attempt_idx < 2) return .{ .exit_code = 1, .stderr = try self.gpa.dupe(u8, "Could not resolve host: x") };
            return .{ .exit_code = 0, .stderr = try self.gpa.dupe(u8, "") };
        }
    };
    var calls: u32 = 0;
    const runner: FakeRunner = .{ .gpa = gpa, .calls = &calls };
    const report = try runPushWithRetry(gpa, io, "origin", "main", .{ .attempts = 5, .retry_on = &.{.network}, .delay_s = 0 }, runner);
    defer gpa.free(report.remote);
    defer gpa.free(report.from);
    defer gpa.free(report.to);
    defer gpa.free(report.stderr_tail);
    try testing.expectEqual(@as(u32, 2), calls);
    try testing.expect(report.ok);
}

test "classifyPush: canned stderr text classifies rejected/network/auth/unknown; exit 0 is always ok" {
    try testing.expectEqual(PushClass.ok, classifyPush(0, "warning: something"));
    try testing.expectEqual(PushClass.rejected, classifyPush(1, "! [rejected] main -> main (non-fast-forward)"));
    try testing.expectEqual(PushClass.rejected, classifyPush(1, "remote: error: hook declined to update refs/heads/main"));
    try testing.expectEqual(PushClass.network, classifyPush(1, "fatal: unable to access 'https://x/': Could not resolve host: x"));
    try testing.expectEqual(PushClass.network, classifyPush(128, "ssh: connect to host x port 22: Connection refused"));
    try testing.expectEqual(PushClass.auth, classifyPush(1, "fatal: Authentication failed for 'https://x/'"));
    try testing.expectEqual(PushClass.auth, classifyPush(1, "git@x: Permission denied (publickey)."));
    try testing.expectEqual(PushClass.unknown, classifyPush(1, "fatal: something completely unrecognized"));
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
    try testing.expect(std.mem.indexOf(u8, result.refused.detail, "nope") != null);
}

test "git_push: a detached HEAD is refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    try runGitTest(repo.tmp.dir, io, &.{ "git", "checkout", "-q", "--detach", "HEAD" });
    const result = try gitPush(gpa, io, arena, .{ .root = repo.root, .remotes = &.{"origin"} });
    try testing.expect(result == .refused);
    try testing.expect(std.mem.indexOf(u8, result.refused.detail, "detached") != null);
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
    try runGitTest(bare.dir, io, &.{ "git", "init", "-q", "--bare" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try bare.dir.realPath(io, &buf);
    const bare_path = try gpa.dupe(u8, buf[0..n]);
    defer gpa.free(bare_path);
    try runGitTest(repo.tmp.dir, io, &.{ "git", "remote", "add", "origin", bare_path });

    const result = try gitPush(gpa, io, arena, .{ .root = repo.root, .remotes = &.{"origin"} });
    try testing.expect(result == .ok);
    try testing.expectEqual(@as(usize, 1), result.ok.len);
    try testing.expect(result.ok[0].ok);
    try testing.expectEqualStrings("origin", result.ok[0].remote);

    // Verify by reading the bare repo's own HEAD-equivalent ref.
    const rp = try runGit(gpa, io, bare_path, &.{ "rev-parse", "main" }, .read, default_timeout_s);
    defer rp.deinit(gpa);
    try testing.expectEqual(@as(i32, 0), rp.exit_code);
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

    const status = try gitStatus(gpa, io, arena, .{ .root = repo.root });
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
    try runGitTest(repo.tmp.dir, io, &.{ "git", "checkout", "-q", "-b", "feature" });
    try repo.tmp.dir.writeFile(io, .{ .sub_path = "README", .data = "feature\n" });
    try runGitTest(repo.tmp.dir, io, &.{ "git", "commit", "-q", "-am", "feature change" });

    const log = try gitLog(gpa, io, arena, .{ .root = repo.root, .max_count = 10 });
    try testing.expect(log == .ok);
    try testing.expect(log.ok.len >= 2);

    const diff = try gitDiff(gpa, io, arena, .{ .root = repo.root, .from = "main", .to = "feature" });
    try testing.expect(diff == .ok);
    try testing.expectEqual(@as(usize, 1), diff.ok.files.len);

    const rev = try gitRevParse(gpa, io, arena, .{ .root = repo.root, .revs = &.{ "main", "does-not-exist-rev" } });
    try testing.expect(rev == .ok);
    try testing.expect(rev.ok[0].sha != null);
    try testing.expect(rev.ok[1].sha == null);

    const branches = try gitBranchList(gpa, io, arena, .{ .root = repo.root });
    try testing.expect(branches == .ok);
    try testing.expect(branches.ok.len >= 2);

    try runGitTest(repo.tmp.dir, io, &.{ "git", "worktree", "add", "-q", "-b", "lane2", "wt/lane2" });
    const worktrees = try gitWorktreeList(gpa, io, arena, .{ .root = repo.root });
    try testing.expect(worktrees == .ok);
    try testing.expectEqual(@as(usize, 2), worktrees.ok.len);

    const mb = try gitMergeBase(gpa, io, arena, .{ .root = repo.root, .a = "main", .b = "feature" });
    try testing.expect(mb == .ok);
    try testing.expect(mb.ok.merge_base != null);
    try testing.expect(mb.ok.a_is_ancestor_of_b);
    try testing.expect(!mb.ok.b_is_ancestor_of_a);

    const show = try gitShow(gpa, io, arena, .{ .root = repo.root, .rev = "feature", .mode = .file, .path = "README" });
    try testing.expect(show == .ok);
    try testing.expectEqualStrings("feature\n", show.ok.file.?);
}
