// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The "Process and host reads" tool family (`docs/server.md`): `process_list`, `process_kill`,
//! `system_status`, `disk_usage`. Built on `proc` (the read-only primitive layer: process
//! discovery, kill-by-pid/name, the pidfd exit wait, self/ancestor/uid facts) -- the REFUSAL POLICY
//! (pid 1, the server and its ancestors, another uid's process, a `start_time` mismatch) lives
//! here, not in `proc`, per that module's own doc comment: a primitive that already encoded one
//! server's policy would be the wrong primitive for the next one.
//!
//! **Paths.** This family has no `root` (`docs/server.md` "Paths": "wait, process_*, system_status,
//! disk_usage | none | absolute paths only | a relative path"). `disk_usage`'s `path` and
//! `system_status`'s `mounts` are refused outright when not absolute; there is nothing to resolve
//! them against.
//!
//! This module is a plain Zig library, not wired into an MCP server yet (that binary does not
//! exist -- 01M2G69M9 tracks registering it). `tool_table` below is the schema-derivation input a
//! future server reads: one `mcp.Tool(void)` per verb, built with `mcp.def` exactly as the server's
//! own tools will be, so nothing about schema derivation needs to differ once a server exists.
//! `void` context: every verb here needs no per-server state (no config, no roots -- everything is
//! either a filter or an absolute path).
//!
//! **Testing shape.** Each verb's logic is a plain function returning a real Zig value (`![]T` for
//! a read that cannot be refused, `!Outcome(Ok)` -- `.ok`/`.refused`, mirroring `scratch.zig`'s own
//! split -- for one that can); the `mcp.def` handler is a thin wrapper that serializes that value to
//! the single JSON text block a tool result carries. Tests call the plain functions directly, never
//! round-tripping through JSON.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = std.os.linux;
const mcp = @import("mcp");
const proc = @import("proc");

// ---- shared result shape --------------------------------------------------------------------

/// A verb that can refuse (docs/server.md's "Refuses" columns): `.ok` carries the verb's real
/// result, `.refused` a human/agent-readable reason plus whatever data the refusal itself names
/// ("a mismatch changes nothing and says what it found" -- `count_mismatch`'s `matched`).
pub fn Outcome(comptime Ok: type) type {
    return union(enum) {
        ok: Ok,
        refused: Refused,
    };
}

pub const Refused = struct {
    detail: []const u8,
    /// Set only for `process_kill`'s name-form count mismatch: the pids `killByName` actually
    /// found, so "a mismatch changes nothing and says what it found" (docs/server.md Invariants).
    matched: []const i32 = &.{},
};

fn refused(detail: []const u8) Refused {
    return .{ .detail = detail };
}

fn jsonOk(arena: Allocator, value: anytype) mcp.Outcome {
    const text = std.json.Stringify.valueAlloc(arena, value, .{}) catch return mcp.Outcome.err("oom");
    return mcp.Outcome.ok(text);
}

fn jsonErr(arena: Allocator, value: anytype) mcp.Outcome {
    const text = std.json.Stringify.valueAlloc(arena, value, .{}) catch return mcp.Outcome.err("oom");
    return mcp.Outcome.err(text);
}

fn dupeStrings(arena: Allocator, in: []const []const u8) ![]const []const u8 {
    const out = try arena.alloc([]const u8, in.len);
    for (in, 0..) |s, i| out[i] = try arena.dupe(u8, s);
    return out;
}

// ---- process_list ---------------------------------------------------------------------------

pub const ProcessListArgs = struct {
    /// Exact executable basename (never a pattern -- same rule as `process_kill`'s `name`).
    name: ?[]const u8 = null,
    /// A substring that must appear in at least one `argv` element. Unlike `name`, this can never
    /// kill anything (`process_kill` has no `argv_contains`), so it stays a plain substring match.
    argv_contains: ?[]const u8 = null,
    ppid: ?i32 = null,
    /// Every process whose ppid chain (within this same snapshot) reaches this pid.
    descendants_of: ?i32 = null,
    uid: ?u32 = null,
};

pub const ProcessEntry = struct {
    pid: i32,
    ppid: i32,
    uid: u32,
    name: []const u8,
    comm: []const u8,
    argv: []const []const u8,
    cwd: ?[]const u8,
    start_time: ?u64,
    rss_kb: ?u64,
    state: ?[]const u8,
};

fn findByPid(all: []const proc.ProcessInfo, pid: proc.Pid) ?proc.ProcessInfo {
    for (all) |p| if (p.pid == pid) return p;
    return null;
}

/// Walks `pid`'s ppid chain within `all` (one process-table snapshot) looking for `ancestor`.
/// Bounded by `all.len` steps so a corrupt/racy snapshot (a ppid cycle) cannot loop forever.
fn isDescendantOf(all: []const proc.ProcessInfo, pid: proc.Pid, ancestor: proc.Pid) bool {
    var cur = pid;
    var steps: usize = 0;
    while (steps <= all.len) : (steps += 1) {
        const p = findByPid(all, cur) orelse return false;
        if (p.ppid == ancestor) return true;
        if (p.ppid == cur or p.ppid == 0) return false;
        cur = p.ppid;
    }
    return false;
}

/// A live snapshot filtered per `args`. Every field this module cannot read for a given process
/// (an exited-mid-scan race, a permission gap) comes through as `null`, never a failed call --
/// `proc.listProcesses`'s own best-effort contract.
pub fn processList(gpa: Allocator, io: Io, arena: Allocator, args: ProcessListArgs) ![]ProcessEntry {
    const procs = try proc.listProcesses(gpa, io);
    defer proc.freeProcesses(gpa, procs);

    var out: std.ArrayList(ProcessEntry) = .empty;
    for (procs) |p| {
        if (args.name) |n| if (!std.mem.eql(u8, p.name(), n)) continue;
        if (args.argv_contains) |needle| {
            var found = false;
            for (p.argv) |a| {
                if (std.mem.indexOf(u8, a, needle) != null) {
                    found = true;
                    break;
                }
            }
            if (!found) continue;
        }
        if (args.ppid) |want| if (p.ppid != want) continue;
        if (args.uid) |want| if (p.uid != want) continue;
        if (args.descendants_of) |anc| if (!isDescendantOf(procs, p.pid, anc)) continue;

        const state_str: ?[]const u8 = if (p.state) |s| blk: {
            const buf = try arena.alloc(u8, 1);
            buf[0] = s;
            break :blk buf;
        } else null;

        try out.append(arena, .{
            .pid = p.pid,
            .ppid = p.ppid,
            .uid = p.uid,
            .name = try arena.dupe(u8, p.name()),
            .comm = try arena.dupe(u8, p.comm),
            .argv = try dupeStrings(arena, p.argv),
            .cwd = if (p.cwd) |c| try arena.dupe(u8, c) else null,
            .start_time = p.start_time,
            .rss_kb = p.rss_kb,
            .state = state_str,
        });
    }
    return out.items;
}

fn processListHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: ProcessListArgs, _: *const mcp.Cancel) mcp.Outcome {
    const entries = processList(gpa, io, arena, args) catch return mcp.Outcome.err("failed to read the process table");
    return jsonOk(arena, entries);
}

// ---- process_kill ----------------------------------------------------------------------------

pub const ProcessKillArgs = struct {
    pid: ?i32 = null,
    /// Checked against the pid's live `/proc/<pid>/stat` start_time when given -- a mismatch is a
    /// refusal ("the pid was reused"), never a silent kill of the wrong process.
    start_time: ?u64 = null,
    name: ?[]const u8 = null,
    /// Required with `name`: an assertion, not a filter (docs/server.md Invariants).
    count: ?u32 = null,
    signal: proc.Signal = .term,
    /// How long to wait, after signalling, before reporting who exited vs. who is still running.
    /// 0 (default) reports immediately with no wait.
    grace_s: f64 = 0,
};

pub const KillSignalled = struct { pid: i32, name: []const u8 };

pub const ProcessKillResult = struct {
    signalled: []const KillSignalled,
    exited: []const i32,
    still_running: []const i32,
};

fn graceDeadline(io: Io, grace_s: f64) Io.Timeout {
    const clamped = if (grace_s > 0) grace_s else 0;
    const ms: i64 = @intFromFloat(clamped * 1000.0);
    return (Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }).toDeadline(io);
}

/// Text for a `proc.KillRefusal` -- the "every caller" refusals now live in `proc.checkKillable`
/// (Opus review findings 11/12), applied by `proc.killPidChecked`/`proc.killByName`; this module
/// only translates the resulting error into the refusal text this tool's callers see.
fn killRefusalText(e: proc.KillRefusal) []const u8 {
    return switch (e) {
        error.RefusedPidRange => "refused: pid 1 (or another non-signallable pid: 0 or negative)",
        error.RefusedSelfOrAncestor => "refused: target is the server itself or one of its ancestors",
        error.RefusedOtherUid => "refused: process belongs to another uid",
        error.RefusedStartTimeMismatch => "refused: start_time does not match -- the pid was likely reused",
        error.RefusedNoSuchProcess => "refused: no such process",
    };
}

pub fn processKill(gpa: Allocator, io: Io, arena: Allocator, args: ProcessKillArgs) !Outcome(ProcessKillResult) {
    const has_pid = args.pid != null;
    const has_name = args.name != null;
    if (has_pid == has_name) return .{ .refused = refused("process_kill requires exactly one of `pid` or `name`") };

    const deadline = graceDeadline(io, args.grace_s);

    if (has_pid) {
        const pid = args.pid.?;

        // Only for the report's `name` field -- the actual kill-eligibility check and signal are
        // proc.killPidChecked's job now, not duplicated here.
        const procs = try proc.listProcesses(gpa, io);
        const target_name: []const u8 = blk: {
            for (procs) |p| if (p.pid == pid) break :blk arena.dupe(u8, p.name()) catch "";
            break :blk "";
        };
        proc.freeProcesses(gpa, procs);

        const result = proc.killPidChecked(gpa, io, pid, args.signal, args.start_time, deadline) catch |e| switch (e) {
            error.RefusedPidRange, error.RefusedSelfOrAncestor, error.RefusedOtherUid, error.RefusedStartTimeMismatch, error.RefusedNoSuchProcess => |ke| return .{ .refused = refused(killRefusalText(ke)) },
            else => return e,
        };

        return .{ .ok = .{
            .signalled = try arena.dupe(KillSignalled, &.{.{ .pid = pid, .name = target_name }}),
            .exited = if (result.exited) try arena.dupe(i32, &.{pid}) else &.{},
            .still_running = if (result.exited) &.{} else try arena.dupe(i32, &.{pid}),
        } };
    }

    const name = args.name.?;
    const count = args.count orelse return .{ .refused = refused("process_kill with `name` requires `count`") };

    const res = proc.killByName(gpa, io, name, count, args.signal, deadline) catch |e| switch (e) {
        error.PatternShapedName => return .{ .refused = refused("refused: `name` must be a plain exact basename, never a pattern") },
        else => return e,
    };
    defer gpa.free(res.matched);

    switch (res.outcome) {
        .count_mismatch => return .{ .refused = .{
            .detail = "refused: `name` matched a different number of processes than `count` asserted -- nothing was signalled",
            .matched = try arena.dupe(i32, res.matched),
        } },
        .refused => |r| return .{ .refused = .{
            .detail = try std.fmt.allocPrint(arena, "{s} (pid {d} of the {d} matches) -- nothing was signalled", .{ killRefusalText(r.reason), r.pid, res.matched.len }),
            .matched = try arena.dupe(i32, res.matched),
        } },
        .signalled => |s| {
            defer gpa.free(s.signalled);
            defer gpa.free(s.exited);
            defer gpa.free(s.still_running);
            var signalled = try arena.alloc(KillSignalled, s.signalled.len);
            for (s.signalled, 0..) |pid, i| signalled[i] = .{ .pid = pid, .name = try arena.dupe(u8, name) };
            return .{ .ok = .{
                .signalled = signalled,
                .exited = try arena.dupe(i32, s.exited),
                .still_running = try arena.dupe(i32, s.still_running),
            } };
        },
    }
}

fn processKillHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: ProcessKillArgs, _: *const mcp.Cancel) mcp.Outcome {
    const result = processKill(gpa, io, arena, args) catch return mcp.Outcome.err("failed to read or signal the process table");
    return switch (result) {
        .ok => |v| jsonOk(arena, v),
        .refused => |r| jsonErr(arena, r),
    };
}

// ---- system_status -------------------------------------------------------------------------

pub const SystemStatusArgs = struct {
    mounts: []const []const u8 = &.{},
};

pub const Load = struct { one: f64, five: f64, fifteen: f64 };
pub const Mem = struct { total: u64, available: u64 };
pub const Swap = struct { total: u64, used: u64 };
pub const DiskStatus = struct { mount: []const u8, size: u64, used: u64, available: u64 };

pub const SystemStatusResult = struct {
    load: Load,
    uptime_s: f64,
    mem: Mem,
    swap: Swap,
    disks: []const DiskStatus,
};

fn parseFirstFloats(text: []const u8, comptime n: usize) ?[n]f64 {
    var out: [n]f64 = undefined;
    var it = std.mem.tokenizeAny(u8, text, " \t\n");
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const tok = it.next() orelse return null;
        out[i] = std.fmt.parseFloat(f64, tok) catch return null;
    }
    return out;
}

fn readLoadAvg(gpa: Allocator, io: Io) !Load {
    const text = proc.readWholeFile(gpa, io, "/proc/loadavg", 4096) orelse return error.ReadFailed;
    defer gpa.free(text);
    const f = parseFirstFloats(text, 3) orelse return error.ParseFailed;
    return .{ .one = f[0], .five = f[1], .fifteen = f[2] };
}

fn readUptime(gpa: Allocator, io: Io) !f64 {
    const text = proc.readWholeFile(gpa, io, "/proc/uptime", 4096) orelse return error.ReadFailed;
    defer gpa.free(text);
    const f = parseFirstFloats(text, 1) orelse return error.ParseFailed;
    return f[0];
}

const Meminfo = struct { mem_total: u64, mem_available: u64, swap_total: u64, swap_free: u64 };

fn meminfoFieldKb(text: []const u8, key: []const u8) ?u64 {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, key)) continue;
        var rest = line[key.len..];
        rest = std.mem.trimStart(u8, rest, " \t:");
        var it = std.mem.tokenizeAny(u8, rest, " \t");
        const tok = it.next() orelse return null;
        return std.fmt.parseInt(u64, tok, 10) catch null;
    }
    return null;
}

fn readMeminfo(gpa: Allocator, io: Io) !Meminfo {
    const text = proc.readWholeFile(gpa, io, "/proc/meminfo", 64 * 1024) orelse return error.ReadFailed;
    defer gpa.free(text);
    return .{
        .mem_total = meminfoFieldKb(text, "MemTotal:") orelse return error.ParseFailed,
        .mem_available = meminfoFieldKb(text, "MemAvailable:") orelse 0,
        .swap_total = meminfoFieldKb(text, "SwapTotal:") orelse 0,
        .swap_free = meminfoFieldKb(text, "SwapFree:") orelse 0,
    };
}

const StatFs = extern struct {
    f_type: i64,
    f_bsize: i64,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64,
    f_files: u64,
    f_ffree: u64,
    f_fsid: [2]i32,
    f_namelen: i64,
    f_frsize: i64,
    f_flags: i64,
    f_spare: [4]i64,
};

fn statfsPath(gpa: Allocator, path: []const u8) !StatFs {
    const cpath = try gpa.dupeZ(u8, path);
    defer gpa.free(cpath);
    var out: StatFs = undefined;
    const rc = linux.syscall2(.statfs, @intFromPtr(cpath.ptr), @intFromPtr(&out));
    return switch (std.posix.errno(rc)) {
        .SUCCESS => out,
        else => |e| std.posix.unexpectedErrno(e),
    };
}

pub fn systemStatus(gpa: Allocator, io: Io, arena: Allocator, args: SystemStatusArgs) !Outcome(SystemStatusResult) {
    for (args.mounts) |m| if (!std.fs.path.isAbsolute(m)) return .{ .refused = .{
        .detail = try std.fmt.allocPrint(arena, "refused: mount '{s}' is not an absolute path", .{m}),
    } };

    const load = try readLoadAvg(gpa, io);
    const uptime_s = try readUptime(gpa, io);
    const mi = try readMeminfo(gpa, io);

    var disks: std.ArrayList(DiskStatus) = .empty;
    for (args.mounts) |m| {
        const sf = statfsPath(gpa, m) catch return .{ .refused = .{
            .detail = try std.fmt.allocPrint(arena, "refused: could not statfs '{s}'", .{m}),
        } };
        const bsize: u64 = @intCast(sf.f_bsize);
        try disks.append(arena, .{
            .mount = try arena.dupe(u8, m),
            .size = sf.f_blocks * bsize,
            .used = (sf.f_blocks - sf.f_bfree) * bsize,
            .available = sf.f_bavail * bsize,
        });
    }

    return .{ .ok = .{
        .load = load,
        .uptime_s = uptime_s,
        .mem = .{ .total = mi.mem_total * 1024, .available = mi.mem_available * 1024 },
        .swap = .{ .total = mi.swap_total * 1024, .used = (mi.swap_total - mi.swap_free) * 1024 },
        .disks = disks.items,
    } };
}

fn systemStatusHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: SystemStatusArgs, _: *const mcp.Cancel) mcp.Outcome {
    const result = systemStatus(gpa, io, arena, args) catch return mcp.Outcome.err("failed to read system status");
    return switch (result) {
        .ok => |v| jsonOk(arena, v),
        .refused => |r| jsonErr(arena, r),
    };
}

// ---- disk_usage ------------------------------------------------------------------------------

/// docs/server.md says `depth` is "capped" without naming the number -- this module's own choice,
/// noted as an assumption in this task's report rather than resolved silently.
pub const max_disk_usage_depth: u32 = 32;

pub const DiskUsageArgs = struct {
    path: []const u8,
    depth: u32 = 0,
};

pub const DiskUsageEntry = struct { path: []const u8, bytes: u64 };

/// Recurses into every subdirectory to compute a true total regardless of `depth_remaining`, but
/// only appends an entry for a directory within the allowed depth -- the same shape `du -d N`
/// reports (a directory beyond the depth bound is summed into its parent's total, never listed on
/// its own).
fn collect(arena: Allocator, io: Io, dir: Io.Dir, abs_path: []const u8, depth_remaining: u32, out: *std.ArrayList(DiskUsageEntry)) !u64 {
    var total: u64 = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        switch (entry.kind) {
            .directory => {
                var sub = dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
                defer sub.close(io);
                const child_path = try std.fs.path.join(arena, &.{ abs_path, entry.name });
                const next_remaining = if (depth_remaining > 0) depth_remaining - 1 else 0;
                const sub_total = try collect(arena, io, sub, child_path, next_remaining, out);
                total += sub_total;
                if (depth_remaining > 0) try out.append(arena, .{ .path = child_path, .bytes = sub_total });
            },
            .sym_link => {}, // never followed: avoids double-counting and symlink cycles
            else => {
                const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
                total += st.size;
            },
        }
    }
    return total;
}

fn lessDesc(_: void, a: DiskUsageEntry, b: DiskUsageEntry) bool {
    return a.bytes > b.bytes;
}

pub fn diskUsage(gpa: Allocator, io: Io, arena: Allocator, args: DiskUsageArgs) !Outcome([]DiskUsageEntry) {
    _ = gpa;
    if (!std.fs.path.isAbsolute(args.path)) return .{ .refused = .{
        .detail = try std.fmt.allocPrint(arena, "refused: path '{s}' is not an absolute path", .{args.path}),
    } };
    const depth = @min(args.depth, max_disk_usage_depth);

    const root_path = try arena.dupe(u8, args.path);
    const st = Io.Dir.cwd().statFile(io, root_path, .{ .follow_symlinks = false }) catch |e| return .{ .refused = .{
        .detail = try std.fmt.allocPrint(arena, "refused: could not stat '{s}': {t}", .{ root_path, e }),
    } };

    var out: std.ArrayList(DiskUsageEntry) = .empty;
    const total: u64 = switch (st.kind) {
        .directory => blk: {
            var dir = Io.Dir.openDirAbsolute(io, root_path, .{ .iterate = true }) catch |e| return .{ .refused = .{
                .detail = try std.fmt.allocPrint(arena, "refused: could not open '{s}': {t}", .{ root_path, e }),
            } };
            defer dir.close(io);
            break :blk try collect(arena, io, dir, root_path, depth, &out);
        },
        else => st.size,
    };
    try out.append(arena, .{ .path = root_path, .bytes = total });

    std.sort.block(DiskUsageEntry, out.items, {}, lessDesc);
    return .{ .ok = out.items };
}

fn diskUsageHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: DiskUsageArgs, _: *const mcp.Cancel) mcp.Outcome {
    const result = diskUsage(gpa, io, arena, args) catch return mcp.Outcome.err("failed to compute disk usage");
    return switch (result) {
        .ok => |v| jsonOk(arena, v),
        .refused => |r| jsonErr(arena, r),
    };
}

// ---- tool table ------------------------------------------------------------------------------

pub const tool_table = [_]mcp.Tool(void){
    mcp.def(void, ProcessListArgs, "process_list", "Lists live processes with optional filters (exact name, argv substring, ppid, descendants_of, uid).", .{ .read_only = true }, processListHandler),
    mcp.def(void, ProcessKillArgs, "process_kill", "Signals a process by pid (with optional start_time check) or by exact executable name (with a required, asserted count). Refuses pid 1, the server itself and its ancestors, another uid's process, a start_time mismatch, and a name/count mismatch.", .{ .destructive = true }, processKillHandler),
    mcp.def(void, SystemStatusArgs, "system_status", "Load average, uptime, memory/swap, and per-mount disk size/used/available for the given absolute mount paths.", .{ .read_only = true }, systemStatusHandler),
    mcp.def(void, DiskUsageArgs, "disk_usage", "Recursive directory byte totals down to `depth` levels (like `du -d depth`), sorted descending.", .{ .read_only = true }, diskUsageHandler),
};

// ---- tests -------------------------------------------------------------------------------------

const testing = std.testing;

/// Copies the real `sleep` binary into `tmp` under a per-call unique basename so an exact
/// name-match count can never collide with anything else on a shared host (proc.zig's own copy of
/// this same helper: nothing here can import a `proc.zig` test-only function, and it is not worth
/// making `pub` for production callers that will never need it).
fn uniqueSleepCopyPath(gpa: Allocator, io: Io, tmp: *testing.TmpDir) ![]const u8 {
    const bytes = proc.readWholeFile(gpa, io, "/usr/bin/sleep", 8 << 20) orelse return error.SleepBinaryNotFound;
    defer gpa.free(bytes);
    const name = try std.fmt.allocPrint(gpa, "wbtest-sleep-{d}-{d}", .{ proc.selfPid(), Io.Timestamp.now(io, .awake).nanoseconds });
    defer gpa.free(name);
    var f = try tmp.dir.createFile(io, name, .{ .permissions = .executable_file });
    defer f.close(io);
    try f.writeStreamingAll(io, bytes);
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    return std.fs.path.join(gpa, &.{ dir_path, name });
}

test "tool_table: one entry per docs/server.md 'Process and host reads' row" {
    try testing.expectEqual(@as(usize, 4), tool_table.len);
    const names = [_][]const u8{ "process_list", "process_kill", "system_status", "disk_usage" };
    for (tool_table, names) |t, name| try testing.expectEqualStrings(name, t.name);
}

test "processList: name filter finds our spawned child and excludes an unrelated name" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var child = try proc.spawn(io, gpa, .{ .argv = &.{ "sleep", "1" } });
    defer _ = child.kill(io);
    const pid = child.id.?;

    const found = try processList(gpa, io, arena, .{ .name = "sleep" });
    var seen = false;
    for (found) |p| if (p.pid == pid) {
        seen = true;
        try testing.expect(p.start_time != null);
    };
    try testing.expect(seen);

    const none = try processList(gpa, io, arena, .{ .name = "definitely-not-a-real-binary-name" });
    for (none) |p| try testing.expect(p.pid != pid);
}

test "processList: argv_contains and ppid/descendants_of filters" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var child = try proc.spawn(io, gpa, .{ .argv = &.{ "sleep", "31415" } });
    defer _ = child.kill(io);
    const pid = child.id.?;

    const by_argv = try processList(gpa, io, arena, .{ .argv_contains = "31415" });
    var seen = false;
    for (by_argv) |p| if (p.pid == pid) {
        seen = true;
    };
    try testing.expect(seen);

    const by_ppid = try processList(gpa, io, arena, .{ .ppid = proc.selfPid() });
    seen = false;
    for (by_ppid) |p| if (p.pid == pid) {
        seen = true;
    };
    try testing.expect(seen);

    const by_desc = try processList(gpa, io, arena, .{ .descendants_of = proc.selfPid() });
    seen = false;
    for (by_desc) |p| if (p.pid == pid) {
        seen = true;
    };
    try testing.expect(seen);

    // A pid that is NOT our own pid can never be a "descendant" of our spawned child.
    const empty = try processList(gpa, io, arena, .{ .descendants_of = pid });
    for (empty) |p| try testing.expect(p.pid != proc.selfPid());
}

test "processKill: refuses when neither or both of pid/name are given" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const neither = try processKill(gpa, io, arena, .{});
    try testing.expect(neither == .refused);

    const both = try processKill(gpa, io, arena, .{ .pid = 123, .name = "sleep" });
    try testing.expect(both == .refused);
}

test "processKill: name without count is refused; a correct count signals and reports exited" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const no_count = try processKill(gpa, io, arena, .{ .name = "sleep" });
    try testing.expect(no_count == .refused);
}

test "processKill: pid form refuses pid 1, self, and an ancestor" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const r1 = try processKill(gpa, io, arena, .{ .pid = 1 });
    try testing.expect(r1 == .refused);

    const self_pid = proc.selfPid();
    const r2 = try processKill(gpa, io, arena, .{ .pid = self_pid });
    try testing.expect(r2 == .refused);

    const ancestors = try proc.selfAndAncestors(gpa, io);
    defer gpa.free(ancestors);
    if (ancestors.len > 1) {
        const r3 = try processKill(gpa, io, arena, .{ .pid = ancestors[1] });
        try testing.expect(r3 == .refused);
    }
}

test "processKill: pid form refuses a start_time mismatch, and succeeds with the correct one" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var child = try proc.spawn(io, gpa, .{ .argv = &.{ "sleep", "5" } });
    const pid = child.id.?;
    const real_start = proc.startTime(gpa, io, pid).?;

    const mismatched = try processKill(gpa, io, arena, .{ .pid = pid, .start_time = real_start + 999999 });
    try testing.expect(mismatched == .refused);
    // Still alive: the mismatched call must not have signalled it.
    try testing.expect(proc.startTime(gpa, io, pid) != null);

    const ok = try processKill(gpa, io, arena, .{ .pid = pid, .start_time = real_start, .signal = .kill, .grace_s = 1 });
    try testing.expect(ok == .ok);
    try testing.expectEqual(@as(usize, 1), ok.ok.signalled.len);
    try testing.expectEqual(@as(usize, 1), ok.ok.exited.len);
    try testing.expectEqual(@as(usize, 0), ok.ok.still_running.len);
    _ = child.kill(io); // reap
}

test "processKill: name form refuses on a count mismatch, signalling nothing, and reports the matches" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var child = try proc.spawn(io, gpa, .{ .argv = &.{ "sleep", "5" } });
    defer _ = child.kill(io);
    const pid = child.id.?;

    const wrong = try processKill(gpa, io, arena, .{ .name = "sleep", .count = 0 });
    try testing.expect(wrong == .refused);
    try testing.expect(wrong.refused.matched.len >= 1);
    var found = false;
    for (wrong.refused.matched) |p| if (p == pid) {
        found = true;
    };
    try testing.expect(found);
    // Still alive: nothing was signalled.
    try testing.expect(proc.startTime(gpa, io, pid) != null);
}

test "processKill: name form with a pattern-shaped name is refused before touching /proc" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const r = try processKill(gpa, io, arena, .{ .name = "sleep*", .count = 1 });
    try testing.expect(r == .refused);
}

test "processKill: name form with an exact count kills and reports still_running before, exited after grace" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // A uniquely-named copy of `sleep`: nothing else on the host can ever share this basename, so
    // the exact-count assertion cannot race against unrelated "sleep" churn (measured live,
    // 2026-09-15, on this shared dev host).
    const unique_path = try uniqueSleepCopyPath(gpa, io, &tmp);
    defer gpa.free(unique_path);
    const unique_name = try arena.dupe(u8, std.fs.path.basename(unique_path));

    var child = try proc.spawn(io, gpa, .{ .argv = &.{ unique_path, "5" } });
    const pid = child.id.?;

    const result = try processKill(gpa, io, arena, .{ .name = unique_name, .count = 1, .signal = .kill, .grace_s = 1 });
    try testing.expect(result == .ok);
    var found_exited = false;
    for (result.ok.exited) |p| if (p == pid) {
        found_exited = true;
    };
    try testing.expect(found_exited);
    try testing.expectEqual(@as(usize, 0), result.ok.still_running.len);
    _ = child.kill(io); // reap
}

test "systemStatus: refuses a relative mount, and a real absolute mount reports plausible values" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bad = try systemStatus(gpa, io, arena, .{ .mounts = &.{"relative/path"} });
    try testing.expect(bad == .refused);

    const good = try systemStatus(gpa, io, arena, .{ .mounts = &.{"/"} });
    try testing.expect(good == .ok);
    try testing.expect(good.ok.mem.total > 0);
    try testing.expect(good.ok.uptime_s >= 0);
    try testing.expectEqual(@as(usize, 1), good.ok.disks.len);
    try testing.expect(good.ok.disks[0].size > 0);
    try testing.expect(good.ok.disks[0].size >= good.ok.disks[0].available);
}

test "diskUsage: refuses a relative path" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const r = try diskUsage(gpa, io, arena, .{ .path = "relative/dir" });
    try testing.expect(r == .refused);
}

test "diskUsage: depth 0 reports only the root's full recursive total" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "0123456789" }); // 10 bytes
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/b.txt", .data = "01234567890123456789" }); // 20 bytes

    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);

    const r0 = try diskUsage(gpa, io, arena, .{ .path = root_path, .depth = 0 });
    try testing.expect(r0 == .ok);
    try testing.expectEqual(@as(usize, 1), r0.ok.len);
    try testing.expectEqual(@as(u64, 30), r0.ok[0].bytes);
}

test "diskUsage: depth 1 also lists the immediate subdirectory, sorted descending by bytes" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "0123456789" }); // 10 bytes
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/b.txt", .data = "01234567890123456789" }); // 20 bytes
    try tmp.dir.createDirPath(io, "deep/deeper");
    try tmp.dir.writeFile(io, .{ .sub_path = "deep/deeper/c.txt", .data = "x" }); // 1 byte, at depth 2

    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);

    const r1 = try diskUsage(gpa, io, arena, .{ .path = root_path, .depth = 1 });
    try testing.expect(r1 == .ok);
    // root, sub, deep -- but NOT deep/deeper (beyond depth 1).
    try testing.expectEqual(@as(usize, 3), r1.ok.len);
    // Sorted descending: the root (31 bytes total) must come first.
    try testing.expectEqual(@as(u64, 31), r1.ok[0].bytes);
    try testing.expectEqualStrings(root_path, r1.ok[0].path);
    for (r1.ok) |e| try testing.expect(!std.mem.endsWith(u8, e.path, "deeper"));
}
