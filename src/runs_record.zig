// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The on-disk run record: layout, id generation, and `start` -- the call that creates a new run
//! directory and hands it to the shim (`runs_shim.zig`) as a detached, own-process-group child.
//!
//! A run lives at `<root>/<repo_key>/<run_id>/`. `root` and `repo_key` are caller parameters --
//! nothing here knows about any particular project's cache layout. `repo_key` is one path segment
//! (a caller-derived, filesystem-safe string; how it is derived -- e.g. from a repository's real
//! git-common-dir -- is the caller's concern, not this module's).
//!
//! Layout, every file written atomically or append-only:
//!   run.json      -- immutable once written: argv, cwd, an env-name summary (not values -- see
//!                     `StartOptions.env`), created_ms, repo_key, format_version.
//!   lock          -- the flock target. Held exclusively by the shim for the run's whole life;
//!                     see `runs_shim.zig` for why this -- not a pid -- is the liveness signal.
//!   events.jsonl  -- append-only, one JSON object per line, monotonic `seq` (`runs_record.Event`).
//!   exit.json     -- written once, atomically (temp + rename), by the shim itself when its child
//!                     exits normally. Absent + lock free = crashed (`runs_read.zig`).
//!   process.json  -- written once, atomically, by the shim right after it spawns the command:
//!                     `ProcessIdentity`, the pids and `/proc` start times `runs_cancel.zig` checks
//!                     before it signals anything. Never a liveness signal (that stays the lock).
//!   cancel.json   -- written once, atomically and exclusively, by `runs_cancel.cancel`:
//!                     `CancelRequest`. Its presence is what makes the shim record `cancelled`
//!                     and escalate to SIGKILL after the request's grace.
//!   result.json   -- reserved slot for a consumer's own structured result; this module never
//!                     writes it.
//!   logs/stdout.log, logs/stderr.log -- the run's command's output, redirected by the OS at
//!                     spawn time (no manual pump loop).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const format_version: u32 = 1;

/// One run's immutable facts, as written to `run.json` before the shim ever sees the directory.
pub const RunRecord = struct {
    format_version: u32 = format_version,
    repo_key: []const u8,
    argv: []const []const u8,
    /// Absolute path, or null to inherit the shim's own cwd.
    cwd: ?[]const u8 = null,
    /// The NAMES of environment variables this run's command needs set, not their values: a run
    /// record is read back by callers with no particular trust relationship to whatever secrets
    /// might be in the environment, so `run.json` never carries a value, only which keys were
    /// part of the caller's explicit environment (`StartOptions.env` full entries, "KEY=VALUE",
    /// are used to build the child's actual environment at spawn time and are never persisted).
    env_names: []const []const u8 = &.{},
    created_ms: i64,
};

/// One line of `events.jsonl`. A fixed shape covers every event this module itself emits
/// (`started`, and exactly one of `exited` / `signalled` / `cancelled` as the terminal event);
/// optional fields are unset where a `kind` does not use them. `terminal: true` marks the one
/// frame the feed and `run_wait` callers may treat as "this run is over" -- see `runs_feed.zig`'s
/// doc comment for why a socket close is never that signal.
/// Every kind this module itself ever writes. A fixed enum, not a string: an `Event`/`ExitInfo` is
/// read back from a freshly-`readFileAlloc`'d buffer that this module frees as soon as it is done
/// with it, and JSON's default string parsing only copies a string when it MUST (escapes present) --
/// otherwise it slices directly into that buffer (`std.json.ParseOptions.allocate`'s documented
/// default, `.alloc_if_needed`). A `[]const u8` field would dangle the moment the read buffer is
/// freed unless every caller remembered to request `.alloc_always` AND separately own the result
/// past the parsed value's arena; a plain value-type enum has no such lifetime at all.
pub const Kind = enum {
    started,
    exited,
    signalled,
    unknown,
    spawn_failed,
    /// The command ended after a `cancel.json` request, however it ended; `exit_code`/`signal`
    /// still say how (a command that ignored SIGTERM shows the shim's SIGKILL).
    cancelled,
};

pub const Event = struct {
    seq: u64,
    ts_ms: i64,
    kind: Kind,
    terminal: bool = false,
    exit_code: ?u8 = null,
    signal: ?u32 = null,
};

pub const ExitInfo = struct {
    kind: Kind,
    exit_code: ?u8 = null,
    signal: ?u32 = null,
    finished_ms: i64,
};

/// The processes a run consists of, as `process.json` records them. Not part of `RunRecord`:
/// `run.json` is written before the shim exists, and neither pid is known until the shim runs.
///
/// A pid alone is not an identity -- pids are reused. Each pid is paired with its `/proc/<pid>/stat`
/// start time (`proc.startTime`, clock ticks since boot), which a reused pid cannot match; that pair
/// is what `proc.openCheckedPidfd` verifies. A start time is null only if `/proc` could not be read
/// at record time, and a null start time is never treated as a match.
pub const ProcessIdentity = struct {
    shim_pid: i32,
    shim_start_time: ?u64,
    /// The run's command. The shim spawns it with `.pgid = 0`, so its pid is also the id of the
    /// process group everything it starts inherits -- the group a cancel signals.
    pgid: i32,
    leader_start_time: ?u64,
};

/// `cancel.json`: a request to cancel, written by `runs_cancel.cancel` after it has verified the
/// run's identity and before it signals. `grace_ms` is how long the shim waits, after first
/// observing the request, before it sends SIGKILL to the whole process group.
pub const CancelRequest = struct {
    requested_ms: i64,
    grace_ms: u32,
};

pub fn readProcessIdentity(allocator: Allocator, io: Io, dir: Io.Dir) !?ProcessIdentity {
    return readSmallJson(ProcessIdentity, allocator, io, dir, "process.json");
}

pub fn readCancelRequest(allocator: Allocator, io: Io, dir: Io.Dir) !?CancelRequest {
    return readSmallJson(CancelRequest, allocator, io, dir, "cancel.json");
}

/// `T` holds no strings, so the parsed value is copied out and the parse freed here.
fn readSmallJson(comptime T: type, allocator: Allocator, io: Io, dir: Io.Dir, sub_path: []const u8) !?T {
    const text = dir.readFileAlloc(io, sub_path, allocator, .limited(1 << 16)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(text);
    const parsed = try std.json.parseFromSlice(T, allocator, text, .{});
    defer parsed.deinit();
    return parsed.value;
}

pub const StartOptions = struct {
    /// Absolute path to the record root (a cache directory the caller owns).
    root: []const u8,
    /// One path segment identifying the repository/host this run belongs to.
    repo_key: []const u8,
    /// The command this run executes.
    argv: []const []const u8,
    /// Absolute path, or null to inherit.
    cwd: ?[]const u8 = null,
    /// Full "KEY=VALUE" entries for the child's environment. Empty means inherit the shim's own
    /// environment unchanged; a non-empty list REPLACES it (this module does not support adding a
    /// handful of vars on top of an inherited environment -- a caller that wants that composes the
    /// full list itself).
    env: []const []const u8 = &.{},
    /// The host binary to re-invoke in "run" mode -- an absolute path to the same binary whose
    /// `main` dispatches to `runs_shim.runMain` when given `shim_run_arg` followed by the run
    /// directory.
    shim_exe: []const u8,
    /// Argv entries inserted between `shim_exe` and the run directory path, e.g. `&.{"run"}` for a
    /// host binary whose CLI grammar is `<exe> run <dir>`. May be empty for a dedicated shim binary.
    shim_prefix_args: []const []const u8 = &.{},
};

pub const StartResult = struct {
    run_id: []const u8,
    dir: []const u8,
    /// The SHIM process's own pid -- informational only. Liveness is never derived from this (see
    /// `runs_shim.zig`), and a caller that wants to stop the run uses `runs_cancel.cancel`, which
    /// checks the identity `process.json` records rather than trusting a bare pid.
    pid: std.process.Child.Id,
};

fn runDirPath(allocator: Allocator, root: []const u8, repo_key: []const u8, run_id: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ root, repo_key, run_id });
}

/// A lexically-sortable, filesystem-safe run id: creation time in milliseconds, then eight hex
/// digits of randomness so two runs started in the same millisecond never collide.
fn generateRunId(allocator: Allocator, io: Io, created_ms: i64) ![]u8 {
    var rand_bytes: [4]u8 = undefined;
    io.random(&rand_bytes);
    const rand = std.mem.readInt(u32, &rand_bytes, .big);
    return std.fmt.allocPrint(allocator, "{d}-{x:0>8}", .{ created_ms, rand });
}

fn nowMs(io: Io) i64 {
    return Io.Timestamp.now(io, .real).toMilliseconds();
}

fn writeJsonFileAlloc(allocator: Allocator, io: Io, dir: Io.Dir, sub_path: []const u8, value: anytype) !void {
    const bytes = try std.json.Stringify.valueAlloc(allocator, value, .{});
    defer allocator.free(bytes);
    var f = try dir.createFile(io, sub_path, .{});
    defer f.close(io);
    try f.writeStreamingAll(io, bytes);
}

/// Atomically materializes `value` as JSON at `sub_path` (temp file + rename): the shape
/// `exit.json` needs, since a reader must never observe a half-written file.
pub fn writeJsonFileAtomic(allocator: Allocator, io: Io, dir: Io.Dir, sub_path: []const u8, value: anytype) !void {
    const bytes = try std.json.Stringify.valueAlloc(allocator, value, .{});
    defer allocator.free(bytes);
    var af = try dir.createFileAtomic(io, sub_path, .{ .replace = false });
    defer af.deinit(io);
    try af.file.writeStreamingAll(io, bytes);
    try af.link(io);
}

pub fn readRunRecord(allocator: Allocator, io: Io, dir: Io.Dir) !std.json.Parsed(RunRecord) {
    const text = try dir.readFileAlloc(io, "run.json", allocator, .limited(1 << 20));
    defer allocator.free(text);
    // `.alloc_always`: RunRecord's string fields (argv, cwd, repo_key, env_names) must outlive
    // `text`, which is freed on return -- see `Kind`'s doc comment for why this matters.
    return std.json.parseFromSlice(RunRecord, allocator, text, .{ .allocate = .alloc_always });
}

pub fn readExitInfo(allocator: Allocator, io: Io, dir: Io.Dir) !?std.json.Parsed(ExitInfo) {
    const text = dir.readFileAlloc(io, "exit.json", allocator, .limited(1 << 16)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(text);
    return try std.json.parseFromSlice(ExitInfo, allocator, text, .{});
}

/// Creates `<root>/<repo_key>/<run_id>/` (with `logs/`), writes `run.json`, then spawns the shim
/// (`shim_exe shim_prefix_args... <dir>`) DETACHED, in its own new process group (`.pgid = 0`) so a
/// signal to the caller's process group -- a shell's Ctrl-C, a build tool's job control -- cannot
/// reach it. Returns as soon as the shim process exists; it does not wait for the shim to acquire
/// its lock (a tiny, inherent window -- see `runs_shim.zig`'s doc comment) or for the run's command
/// to finish.
///
/// The spawned shim process is reaped by a detached raw thread so it never becomes a zombie; that
/// thread's only job is `Child.wait`, and it discards the result -- the run's true outcome is
/// `exit.json` and the lock, written and released by the shim itself, never this parent's wait.
pub fn start(allocator: Allocator, io: Io, opts: StartOptions) !StartResult {
    const created_ms = nowMs(io);
    const run_id = try generateRunId(allocator, io, created_ms);
    errdefer allocator.free(run_id);
    const dir_path = try runDirPath(allocator, opts.root, opts.repo_key, run_id);
    errdefer allocator.free(dir_path);

    try Io.Dir.createDirPath(.cwd(), io, opts.root);
    const repo_dir_path = try std.fs.path.join(allocator, &.{ opts.root, opts.repo_key });
    defer allocator.free(repo_dir_path);
    try Io.Dir.createDirPath(.cwd(), io, repo_dir_path);
    try Io.Dir.createDirPath(.cwd(), io, dir_path);

    var dir = try Io.Dir.openDirAbsolute(io, dir_path, .{});
    defer dir.close(io);
    try dir.createDirPath(io, "logs");

    var env_names = try allocator.alloc([]const u8, opts.env.len);
    defer allocator.free(env_names);
    for (opts.env, 0..) |kv, i| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse kv.len;
        env_names[i] = kv[0..eq];
    }

    const record: RunRecord = .{
        .repo_key = opts.repo_key,
        .argv = opts.argv,
        .cwd = opts.cwd,
        .env_names = env_names,
        .created_ms = created_ms,
    };
    try writeJsonFileAlloc(allocator, io, dir, "run.json", record);

    var shim_argv: std.ArrayList([]const u8) = .empty;
    defer shim_argv.deinit(allocator);
    try shim_argv.append(allocator, opts.shim_exe);
    try shim_argv.appendSlice(allocator, opts.shim_prefix_args);
    try shim_argv.append(allocator, dir_path);

    var env_map: ?std.process.Environ.Map = null;
    defer if (env_map) |*m| m.deinit();
    if (opts.env.len != 0) {
        env_map = std.process.Environ.Map.init(allocator);
        for (opts.env) |kv| {
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
            try env_map.?.put(kv[0..eq], kv[eq + 1 ..]);
        }
    }

    var child = try std.process.spawn(io, .{
        .argv = shim_argv.items,
        .cwd = .inherit,
        .environ_map = if (env_map) |*m| m else null,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });

    const pid = child.id.?;

    const reaper = struct {
        fn run(c: std.process.Child, i: Io) void {
            var child_copy = c;
            _ = child_copy.wait(i) catch {};
        }
    };
    if (std.Thread.spawn(.{}, reaper.run, .{ child, io })) |thread| {
        thread.detach();
    } else |_| {
        // Reaping thread failed to start: fall back to a blocking wait so we never leak a zombie,
        // at the cost of this call taking as long as the run does.
        _ = child.wait(io) catch {};
    }

    return .{ .run_id = run_id, .dir = dir_path, .pid = pid };
}
