// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The read shapes over a run record: `list`, `status`, `log`, `wait`. None of these take or hold
//! the run's lock -- they only ever probe it non-blockingly (`tryLock`) to answer "is the shim still
//! alive", exactly as `runs_shim.zig` documents.
//!
//! State derivation, the whole of it:
//!   exit.json present, kind `cancelled` -> `.cancelled` (`runs_cancel.zig`)
//!   exit.json present, any other kind   -> `.exited` (its `ExitInfo.kind` says how)
//!   exit.json absent, lock held         -> `.running`
//!   exit.json absent, lock free         -> `.crashed` (the shim died before it could write exit.json)

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const record = @import("runs_record.zig");

pub const RunState = enum { running, exited, cancelled, crashed };

pub const RunStatus = struct {
    run_id: []const u8,
    state: RunState,
    record: std.json.Parsed(record.RunRecord),
    exit: ?std.json.Parsed(record.ExitInfo),
    last_seq: u64,
    /// `cancel.json` exists: true for a run still inside its cancel grace, and for every cancelled
    /// run after it.
    cancel_requested: bool,

    pub fn deinit(self: *RunStatus, allocator: Allocator) void {
        self.record.deinit();
        if (self.exit) |*e| e.deinit();
        allocator.free(self.run_id);
    }
};

fn runDir(allocator: Allocator, root: []const u8, repo_key: []const u8, run_id: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ root, repo_key, run_id });
}

fn probeState(io: Io, dir: Io.Dir, exit_kind: ?record.Kind) RunState {
    if (exit_kind) |k| return if (k == .cancelled) .cancelled else .exited;
    var lock_file = dir.openFile(io, "lock", .{ .mode = .write_only }) catch return .crashed;
    defer lock_file.close(io);
    const got = lock_file.tryLock(io, .exclusive) catch return .running; // ambiguous -> assume alive
    if (!got) return .running;
    lock_file.unlock(io);
    return .crashed;
}

/// Reads every event in `events.jsonl`, caller-owned. Events are returned in file order, which is
/// seq order since this module is the sole writer.
pub fn readAllEvents(allocator: Allocator, io: Io, dir: Io.Dir) ![]record.Event {
    const text = dir.readFileAlloc(io, "events.jsonl", allocator, .limited(64 << 20)) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer allocator.free(text);

    var out: std.ArrayList(record.Event) = .empty;
    errdefer out.deinit(allocator);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(record.Event, allocator, line, .{});
        defer parsed.deinit();
        try out.append(allocator, parsed.value);
    }
    return out.toOwnedSlice(allocator);
}

pub fn status(allocator: Allocator, io: Io, root: []const u8, repo_key: []const u8, run_id: []const u8) !RunStatus {
    const dir_path = try runDir(allocator, root, repo_key, run_id);
    defer allocator.free(dir_path);
    var dir = try Io.Dir.openDirAbsolute(io, dir_path, .{});
    defer dir.close(io);

    const rec = try record.readRunRecord(allocator, io, dir);
    const exit = try record.readExitInfo(allocator, io, dir);
    const state = probeState(io, dir, if (exit) |e| e.value.kind else null);

    const events = try readAllEvents(allocator, io, dir);
    defer allocator.free(events);
    const last_seq: u64 = if (events.len == 0) 0 else events[events.len - 1].seq;

    const cancel_requested = if (dir.access(io, "cancel.json", .{})) |_| true else |_| false;

    return .{
        .run_id = try allocator.dupe(u8, run_id),
        .state = state,
        .record = rec,
        .exit = exit,
        .last_seq = last_seq,
        .cancel_requested = cancel_requested,
    };
}

pub const RunSummary = struct {
    run_id: []const u8,
    state: RunState,
    created_ms: i64,
};

/// Lists every run recorded under `<root>/<repo_key>/`, unordered (run ids already sort by creation
/// time -- a caller that wants that order sorts the result).
pub fn list(allocator: Allocator, io: Io, root: []const u8, repo_key: []const u8) ![]RunSummary {
    const repo_dir_path = try std.fs.path.join(allocator, &.{ root, repo_key });
    defer allocator.free(repo_dir_path);
    var repo_dir = Io.Dir.openDirAbsolute(io, repo_dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer repo_dir.close(io);

    var out: std.ArrayList(RunSummary) = .empty;
    errdefer out.deinit(allocator);

    var it = repo_dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        var run_dir = repo_dir.openDir(io, entry.name, .{}) catch continue;
        defer run_dir.close(io);
        const rec = record.readRunRecord(allocator, io, run_dir) catch continue;
        defer rec.deinit();
        const exit = record.readExitInfo(allocator, io, run_dir) catch null;
        defer if (exit) |e| e.deinit();
        const state = probeState(io, run_dir, if (exit) |e| e.value.kind else null);
        try out.append(allocator, .{
            .run_id = try allocator.dupe(u8, entry.name),
            .state = state,
            .created_ms = rec.value.created_ms,
        });
    }
    return out.toOwnedSlice(allocator);
}

pub const LogChunk = struct {
    data: []u8,
    next_offset: u64,
    eof: bool,
};

pub const LogStream = enum { stdout, stderr };

/// Reads up to `max_bytes` of a run's log starting at byte `from`. `eof` means the file had no more
/// bytes past what was returned AT READ TIME -- a still-running command may write more later, so a
/// caller tailing a live run's log re-calls with `next_offset` regardless of `eof`.
pub fn log(
    allocator: Allocator,
    io: Io,
    root: []const u8,
    repo_key: []const u8,
    run_id: []const u8,
    stream: LogStream,
    from: u64,
    max_bytes: usize,
) !LogChunk {
    const dir_path = try runDir(allocator, root, repo_key, run_id);
    defer allocator.free(dir_path);
    var dir = try Io.Dir.openDirAbsolute(io, dir_path, .{});
    defer dir.close(io);

    const sub_path = switch (stream) {
        .stdout => "logs/stdout.log",
        .stderr => "logs/stderr.log",
    };
    var f = dir.openFile(io, sub_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .{ .data = &.{}, .next_offset = from, .eof = true },
        else => return err,
    };
    defer f.close(io);

    const st = try f.stat(io);
    if (from >= st.size) return .{ .data = &.{}, .next_offset = from, .eof = true };

    const remaining = st.size - from;
    const want: usize = @intCast(@min(remaining, max_bytes));
    const buf = try allocator.alloc(u8, want);
    errdefer allocator.free(buf);
    const n = try f.readPositionalAll(io, buf, from);
    return .{ .data = buf[0..n], .next_offset = from + n, .eof = from + n >= st.size };
}

pub const WaitResult = struct {
    events: []record.Event,
    timed_out: bool,
    last_seq: u64,
};

/// Blocks until at least one event with `seq > after_seq` exists, or `wait_s` elapses. Polls
/// `events.jsonl` on a short fixed interval -- this module has no cross-process wake primitive of
/// its own (that is `wait`'s job in workbench's own `proc`/`wait` tool family, not this one's); the
/// interval is short enough that a caller cannot observe it as anything but "returned promptly when
/// an event landed".
pub fn wait(
    allocator: Allocator,
    io: Io,
    root: []const u8,
    repo_key: []const u8,
    run_id: []const u8,
    after_seq: u64,
    wait_s: u32,
) !WaitResult {
    const dir_path = try runDir(allocator, root, repo_key, run_id);
    defer allocator.free(dir_path);

    const start_ns = Io.Timestamp.now(io, .awake).nanoseconds;
    const deadline_ns = start_ns + @as(i96, wait_s) * std.time.ns_per_s;

    while (true) {
        var dir = try Io.Dir.openDirAbsolute(io, dir_path, .{});
        const events = try readAllEvents(allocator, io, dir);
        dir.close(io);

        var first_new: usize = events.len;
        for (events, 0..) |ev, i| {
            if (ev.seq > after_seq) {
                first_new = i;
                break;
            }
        }
        if (first_new < events.len) {
            const fresh = try allocator.dupe(record.Event, events[first_new..]);
            allocator.free(events);
            const last_seq = fresh[fresh.len - 1].seq;
            return .{ .events = fresh, .timed_out = false, .last_seq = last_seq };
        }
        allocator.free(events);

        if (Io.Timestamp.now(io, .awake).nanoseconds >= deadline_ns) {
            return .{ .events = &.{}, .timed_out = true, .last_seq = after_seq };
        }
        try Io.sleep(io, .fromMilliseconds(50), .awake);
    }
}
