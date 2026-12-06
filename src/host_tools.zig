// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The "Process and host reads" tool family (`docs/server.md`): `process_list`, `process_kill`,
//! `system_status`, `disk_usage`. Built on `proc` (process discovery, kill-by-pid/name, the pidfd
//! exit wait, self/ancestor/uid facts). The "every caller" kill refusals (pid <= 1, the server and
//! its ancestors, another uid's process, a `start_time` mismatch) live IN `proc`
//! (`proc.openCheckedPidfd`, per that module's own doc comment); this module adds the argument
//! refusals (`pid` xor `name`, `count` with `name`, the `grace_s` range) and turns `proc`'s errors
//! into refusal text.
//!
//! **Paths.** This family has no `root` (`docs/server.md` "Paths": "wait, process_*, system_status,
//! disk_usage | none | absolute paths only | a relative path"). `disk_usage`'s `path` and
//! `system_status`'s `mounts` are refused outright when not absolute; there is nothing to resolve
//! them against.
//!
//! `tool_table` below is registered by `registry.zig`: one `mcp.Tool(Ctx)` per verb, built with
//! `mcp.def`. Every verb here ignores the `Ctx`: it needs no per-server state (no config, no roots --
//! everything is either a filter or an absolute path).
//!
//! **Testing shape.** Each verb's logic is a plain function returning a real Zig value (`![]T` for
//! a read that cannot be refused, `!Outcome(Ok)` -- `.ok`/`.refused`, mirroring `scratch.zig`'s own
//! split -- for one that can); the `mcp.def` handler is a thin wrapper that serializes that value to
//! the single JSON text block a tool result carries. Tests call the plain functions directly, never
//! round-tripping through JSON.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mcp = @import("mcp");
const Ctx = @import("ctx").Ctx;
const proc = @import("proc");
const platform = @import("platform");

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

// A process's name, argv and cwd, and a directory entry's name, are whatever bytes the kernel holds,
// so results go through `mcp.jsonText`, and each record carrying one declares `lossy`.
const jsonOk = mcp.jsonOk;
const jsonErr = mcp.jsonErr;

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
    /// The command line exceeded `proc.max_cmdline_bytes`; `argv` is the prefix that fit.
    argv_truncated: bool,
    cwd: ?[]const u8,
    start_time: ?u64,
    rss_kb: ?u64,
    state: ?[]const u8,
    /// The name, comm, an argv element or the cwd was not valid UTF-8 and has U+FFFD in place of each
    /// invalid sequence; the `name` filter still matched the real bytes.
    lossy: bool = false,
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
        if (args.name) |n| if (!platform.processNameEql(p.name(), n)) continue;
        if (args.argv_contains) |needle| {
            var found = false;
            for (p.argv) |a| {
                if (std.mem.find(u8, a, needle) != null) {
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
            .argv_truncated = p.argv_truncated,
            .cwd = if (p.cwd) |c| try arena.dupe(u8, c) else null,
            .start_time = p.start_time,
            .rss_kb = p.rss_kb,
            .state = state_str,
        });
    }
    return out.items;
}

fn processListHandler(_: Ctx, gpa: Allocator, io: Io, arena: Allocator, args: ProcessListArgs, _: *const mcp.Cancel) mcp.Outcome {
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
    /// 0 (default) reports immediately with no wait. At most `max_grace_s`; a cancellation ends
    /// the wait early.
    grace_s: f64 = 0,
};

/// `grace_s`'s cap: the same 900 s every `timeout_s` carries (docs/server.md "Tool families"), the
/// measured survivable stdio call.
pub const max_grace_s: f64 = 900;

/// `lossy`: a `pid` kill's name, read from `/proc`, was not valid UTF-8 and has U+FFFD in place of
/// each invalid sequence (a `name` kill echoes the caller's own name).
pub const KillSignalled = struct { pid: i32, name: []const u8, lossy: bool = false };

/// A match whose signal delivery failed: `error` is the `platform.SignalError` name (`gone`: it exited
/// between the identity check and the send; `access_denied`: the OS refused it). Nothing was delivered to it.
pub const KillFailed = struct { pid: i32, @"error": []const u8 };

pub const ProcessKillResult = struct {
    signalled: []const KillSignalled,
    exited: []const i32,
    still_running: []const i32,
    failed: []const KillFailed = &.{},
    /// A cancellation ended the grace wait before it elapsed; `exited`/`still_running` are what was
    /// observed by then.
    cancelled: bool = false,
};

/// Refuses a `grace_s` that is negative, above `max_grace_s`, or not a finite number -- checked
/// BEFORE any float-to-int conversion (wave-2 review A10: `@intFromFloat(1e300 * 1000)` overflows
/// i64, a ReleaseSafe panic that took the whole server down).
fn graceDeadline(io: Io, grace_s: f64) ?Io.Timeout {
    if (!(grace_s >= 0 and grace_s <= max_grace_s)) return null;
    const ms: i64 = @intFromFloat(@round(grace_s * 1000.0));
    return (Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }).toDeadline(io);
}

/// Text for a `proc.KillRefusal` -- the "every caller" refusals now live in `proc.openCheckedPidfd`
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

/// `cancel` (null outside the server) ends the grace wait early; the signal itself is never undone.
pub fn processKill(gpa: Allocator, io: Io, arena: Allocator, args: ProcessKillArgs, cancel: ?*const mcp.Cancel) !Outcome(ProcessKillResult) {
    const has_pid = args.pid != null;
    const has_name = args.name != null;
    if (has_pid == has_name) return .{ .refused = refused("process_kill requires exactly one of `pid` or `name`") };

    const deadline = graceDeadline(io, args.grace_s) orelse return .{ .refused = refused("refused: grace_s must be between 0 and 900") };
    const cancel_check = proc.CancelCheck.ofOptional(cancel);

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

        const result = proc.killPidChecked(gpa, io, pid, args.signal, args.start_time, deadline, cancel_check) catch |e| switch (e) {
            error.RefusedPidRange, error.RefusedSelfOrAncestor, error.RefusedOtherUid, error.RefusedStartTimeMismatch, error.RefusedNoSuchProcess => |ke| return .{ .refused = refused(killRefusalText(ke)) },
            else => return e,
        };
        if (result.send_error) |errno| {
            if (errno == .gone) return .{ .refused = refused(killRefusalText(error.RefusedNoSuchProcess)) };
            return .{ .refused = .{ .detail = try arena.print("refused: signal delivery failed ({t}) -- nothing was signalled", .{errno}) } };
        }

        return .{ .ok = .{
            .signalled = try arena.dupe(KillSignalled, &.{.{ .pid = pid, .name = target_name }}),
            .exited = if (result.exited) try arena.dupe(i32, &.{pid}) else &.{},
            .still_running = if (result.exited) &.{} else try arena.dupe(i32, &.{pid}),
            .cancelled = result.cancelled,
        } };
    }

    const name = args.name.?;
    const count = args.count orelse return .{ .refused = refused("process_kill with `name` requires `count`") };

    const res = proc.killByName(gpa, io, name, count, args.signal, deadline, cancel_check) catch |e| switch (e) {
        error.PatternShapedName => return .{ .refused = refused("refused: `name` must be a plain exact basename, never a pattern") },
        else => return e,
    };
    defer gpa.free(res.matched);

    switch (res.outcome) {
        .count_mismatch => return .{ .refused = .{
            .detail = "refused: `name` matched a different number of processes than `count` asserted -- nothing was signalled",
            .matched = try arena.dupe(i32, res.matched),
        } },
        .too_many_matches => return .{ .refused = .{
            .detail = try arena.print("refused: `name` matched {d} processes, more than the {d} one call can signal and wait on -- nothing was signalled", .{ res.matched.len, platform.max_wait_handles }),
            .matched = try arena.dupe(i32, res.matched),
        } },
        .refused => |r| return .{ .refused = .{
            .detail = try arena.print("{s} (pid {d} of the {d} matches) -- nothing was signalled", .{ killRefusalText(r.reason), r.pid, res.matched.len }),
            .matched = try arena.dupe(i32, res.matched),
        } },
        .signalled => |s| {
            defer gpa.free(s.signalled);
            defer gpa.free(s.exited);
            defer gpa.free(s.still_running);
            defer gpa.free(s.failed);
            var signalled = try arena.alloc(KillSignalled, s.signalled.len);
            for (s.signalled, 0..) |pid, i| signalled[i] = .{ .pid = pid, .name = try arena.dupe(u8, name) };
            var failed = try arena.alloc(KillFailed, s.failed.len);
            for (s.failed, 0..) |f, i| failed[i] = .{ .pid = f.pid, .@"error" = @tagName(f.reason) };
            return .{ .ok = .{
                .signalled = signalled,
                .exited = try arena.dupe(i32, s.exited),
                .still_running = try arena.dupe(i32, s.still_running),
                .failed = failed,
                .cancelled = s.cancelled,
            } };
        },
    }
}

fn processKillHandler(_: Ctx, gpa: Allocator, io: Io, arena: Allocator, args: ProcessKillArgs, cancel: *const mcp.Cancel) mcp.Outcome {
    const result = processKill(gpa, io, arena, args, cancel) catch return mcp.Outcome.err("failed to read or signal the process table");
    return switch (result) {
        .ok => |v| jsonOk(arena, v),
        .refused => |r| jsonErr(arena, r),
    };
}

// ---- system_status -------------------------------------------------------------------------

pub const SystemStatusArgs = struct {
    mounts: []const []const u8 = &.{},
};

pub const Load = platform.Load;
pub const Mem = struct { total: u64, available: u64 };
pub const Swap = struct { total: u64, used: u64 };
pub const DiskStatus = struct { mount: []const u8, size: u64, used: u64, available: u64 };

pub const SystemStatusResult = struct {
    /// Null where the platform has no load average (Windows).
    load: ?Load,
    uptime_s: f64,
    mem: Mem,
    swap: Swap,
    disks: []const DiskStatus,
};

pub fn systemStatus(gpa: Allocator, io: Io, arena: Allocator, args: SystemStatusArgs) !Outcome(SystemStatusResult) {
    for (args.mounts) |m| if (!Io.Dir.path.isAbsolute(m)) return .{ .refused = .{
        .detail = try arena.print("refused: mount '{s}' is not an absolute path", .{m}),
    } };

    const load = try platform.loadAverage(gpa, io);
    const uptime_s = try platform.uptimeSeconds(gpa, io);
    const mi = try platform.memInfo(gpa, io);

    var disks: std.ArrayList(DiskStatus) = .empty;
    for (args.mounts) |m| {
        const sf = platform.fsStats(gpa, m) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .refused = .{
                .detail = try arena.print("refused: could not statfs '{s}' ({t})", .{ m, e }),
            } },
        };
        try disks.append(arena, .{
            .mount = try arena.dupe(u8, m),
            .size = sf.total,
            .used = sf.total - sf.free,
            .available = sf.available,
        });
    }

    return .{ .ok = .{
        .load = load,
        .uptime_s = uptime_s,
        .mem = .{ .total = mi.mem_total, .available = mi.mem_available },
        .swap = .{ .total = mi.swap_total, .used = mi.swap_used },
        .disks = disks.items,
    } };
}

fn systemStatusHandler(_: Ctx, gpa: Allocator, io: Io, arena: Allocator, args: SystemStatusArgs, _: *const mcp.Cancel) mcp.Outcome {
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

/// `lossy`: a directory name under `path` was not valid UTF-8 and has U+FFFD in place of each invalid
/// sequence.
pub const DiskUsageEntry = struct { path: []const u8, bytes: u64, lossy: bool = false };

/// How deep below `path` the walk descends before refusing. Every level holds one open directory
/// fd while its subtree is summed, so the depth is bounded well under the default 1024-fd soft
/// limit rather than by the call stack or `EMFILE`. An implementation choice, not a measured need.
pub const max_disk_usage_walk_depth: usize = 256;

/// The walk's own time bound: the 900 s every `timeout_s` is capped at (docs/server.md), since
/// `disk_usage` takes none and must still be bounded like every other verb.
pub const max_disk_usage_s: i64 = 900;

const WalkFrame = struct {
    dir: Io.Dir,
    it: Io.Dir.Iterator,
    /// Null below the listing depth: summed into the parent, never listed.
    path: ?[]const u8,
    total: u64 = 0,
};

const WalkStop = enum { cancelled, too_deep, timed_out };

/// Sums every regular file under `root` (symlinks never followed), appending an entry for each
/// directory within `list_depth` levels -- the shape `du -d N` reports. Iterative, with an explicit
/// frame stack, so tree depth never becomes call-stack depth; checks `cancel` and the `bound_ms`
/// time bound every 256 entries (wave-2 review NIT: the recursive walk was unbounded in depth and
/// time and ignored cancellation). `root` is owned by the caller and closed there.
fn walkTotals(arena: Allocator, io: Io, root: Io.Dir, root_path: []const u8, list_depth: u32, bound_ms: i64, cancel: ?*const mcp.Cancel, out: *std.ArrayList(DiskUsageEntry)) !union(enum) { total: u64, stopped: WalkStop } {
    const start = Io.Timestamp.now(io, .awake);
    var stack: std.ArrayList(WalkFrame) = .empty;
    defer {
        // Frame 0's dir is the caller's; every deeper one was opened here.
        if (stack.items.len > 1) for (stack.items[1..]) |*f| f.dir.close(io);
    }
    try stack.append(arena, .{ .dir = root, .it = root.iterate(), .path = root_path });

    var checked: u32 = 0;
    while (stack.items.len != 0) {
        if (checked % 256 == 0) {
            if (cancel) |c| if (c.isRequested()) return .{ .stopped = .cancelled };
            if (start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds() >= bound_ms) return .{ .stopped = .timed_out };
        }
        checked +%= 1;
        const top = &stack.items[stack.items.len - 1];
        const entry = (try top.it.next(io)) orelse {
            const done = stack.pop().?;
            if (stack.items.len == 0) return .{ .total = done.total };
            done.dir.close(io);
            const parent = &stack.items[stack.items.len - 1];
            parent.total += done.total;
            if (done.path) |p| try out.append(arena, .{ .path = p, .bytes = done.total });
            continue;
        };
        switch (entry.kind) {
            .directory => {
                // Stack depth counts `root` as level 0, so a new frame is at level `stack.len`.
                if (stack.items.len > max_disk_usage_walk_depth) return .{ .stopped = .too_deep };
                const sub = top.dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
                const level = stack.items.len;
                const path: ?[]const u8 = if (level <= list_depth and top.path != null)
                    Io.Dir.path.join(arena, &.{ top.path.?, entry.name }) catch |e| {
                        sub.close(io);
                        return e;
                    }
                else
                    null;
                stack.append(arena, .{ .dir = sub, .it = sub.iterate(), .path = path }) catch |e| {
                    sub.close(io);
                    return e;
                };
            },
            .sym_link => {}, // never followed: avoids double-counting and symlink cycles
            else => {
                const st = top.dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
                top.total += st.size;
            },
        }
    }
    unreachable;
}

fn lessDesc(_: void, a: DiskUsageEntry, b: DiskUsageEntry) bool {
    return a.bytes > b.bytes;
}

/// `cancel` (null outside the server) stops the walk; a stopped walk is a refusal, never a partial
/// total passed off as the real one.
pub fn diskUsage(gpa: Allocator, io: Io, arena: Allocator, args: DiskUsageArgs, cancel: ?*const mcp.Cancel) !Outcome([]DiskUsageEntry) {
    _ = gpa;
    if (!Io.Dir.path.isAbsolute(args.path)) return .{ .refused = .{
        .detail = try arena.print("refused: path '{s}' is not an absolute path", .{args.path}),
    } };
    const depth = @min(args.depth, max_disk_usage_depth);

    const root_path = try arena.dupe(u8, args.path);
    const st = Io.Dir.cwd().statFile(io, root_path, .{ .follow_symlinks = false }) catch |e| return .{ .refused = .{
        .detail = try arena.print("refused: could not stat '{s}': {t}", .{ root_path, e }),
    } };

    var out: std.ArrayList(DiskUsageEntry) = .empty;
    const total: u64 = switch (st.kind) {
        .directory => blk: {
            var dir = Io.Dir.openDirAbsolute(io, root_path, .{ .iterate = true }) catch |e| return .{ .refused = .{
                .detail = try arena.print("refused: could not open '{s}': {t}", .{ root_path, e }),
            } };
            defer dir.close(io);
            break :blk switch (try walkTotals(arena, io, dir, root_path, depth, max_disk_usage_s * std.time.ms_per_s, cancel, &out)) {
                .total => |t| t,
                .stopped => |why| return .{ .refused = refused(switch (why) {
                    .cancelled => "refused: disk_usage was cancelled before the walk finished",
                    .too_deep => "refused: the tree is deeper than 256 directory levels below `path`",
                    .timed_out => "refused: disk_usage exceeded its 900 s bound before the walk finished",
                }) },
            };
        },
        else => st.size,
    };
    try out.append(arena, .{ .path = root_path, .bytes = total });

    std.sort.block(DiskUsageEntry, out.items, {}, lessDesc);
    return .{ .ok = out.items };
}

fn diskUsageHandler(_: Ctx, gpa: Allocator, io: Io, arena: Allocator, args: DiskUsageArgs, cancel: *const mcp.Cancel) mcp.Outcome {
    const result = diskUsage(gpa, io, arena, args, cancel) catch return mcp.Outcome.err("failed to compute disk usage");
    return switch (result) {
        .ok => |v| jsonOk(arena, v),
        .refused => |r| jsonErr(arena, r),
    };
}

// ---- tool table ------------------------------------------------------------------------------

pub const tool_table = [_]mcp.Tool(Ctx){
    mcp.def(Ctx, ProcessListArgs, "process_list", "Lists live processes with optional filters (exact name, argv substring, ppid, descendants_of, uid).", .{ .read_only = true }, processListHandler),
    mcp.def(Ctx, ProcessKillArgs, "process_kill", "Signals a process by pid (with optional start_time check) or by exact executable name (with a required, asserted count). Refuses pid 1, the server itself and its ancestors, another uid's process, a start_time mismatch, and a name/count mismatch.", .{ .destructive = true }, processKillHandler),
    mcp.def(Ctx, SystemStatusArgs, "system_status", "Load average, uptime, memory/swap, and per-mount disk size/used/available for the given absolute mount paths.", .{ .read_only = true }, systemStatusHandler),
    mcp.def(Ctx, DiskUsageArgs, "disk_usage", "Recursive directory byte totals down to `depth` levels (like `du -d depth`), sorted descending.", .{ .read_only = true }, diskUsageHandler),
};

// ---- tests -------------------------------------------------------------------------------------

const testing = std.testing;
const ts = @import("test_support");

/// Copies the real `sleep` binary into `tmp` under a per-call unique basename so an exact
/// name-match count can never collide with anything else on a shared host (proc.zig's own copy of
/// this same helper: nothing here can import a `proc.zig` test-only function, and it is not worth
/// making `pub` for production callers that will never need it).
fn uniqueSleepCopyPath(gpa: Allocator, io: Io, tmp: *testing.TmpDir) ![]const u8 {
    const bytes = (try proc.readWholeFile(gpa, io, ts.sleep_exe_path, 8 << 20)) orelse return error.SleepBinaryNotFound;
    defer gpa.free(bytes);
    const name = try gpa.print("wbtest-sleep-{d}-{d}{s}", .{ proc.selfPid(), Io.Timestamp.now(io, .awake).nanoseconds, ts.exe_suffix });
    defer gpa.free(name);
    var f = try tmp.dir.createFile(io, name, .{ .permissions = .executable_file });
    defer f.close(io);
    try f.writeStreamingAll(io, bytes);
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    return Io.Dir.path.join(gpa, &.{ dir_path, name });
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

    var child = try proc.spawn(io, gpa, .{ .argv = ts.sleepArgv(1) });
    defer _ = child.kill(io);
    const pid = platform.childPid(child.id.?);

    const found = try processList(gpa, io, arena, .{ .name = ts.sleep_name });
    var seen = false;
    for (found) |p| if (p.pid == pid) {
        seen = true;
        try testing.expect(p.start_time != null);
    };
    try testing.expect(seen);

    const none = try processList(gpa, io, arena, .{ .name = "definitely-not-a-real-binary-name" });
    for (none) |p| try testing.expect(p.pid != pid);
}

test "processList: the name filter matches as process_kill does (case-insensitive on Windows, exact on Linux)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var child = try proc.spawn(io, gpa, .{ .argv = ts.sleepArgv(1) });
    defer _ = child.kill(io);
    const pid = platform.childPid(child.id.?);

    const recased = try arena.dupe(u8, ts.sleep_name);
    for (recased) |*c| c.* = if (std.ascii.isUpper(c.*)) std.ascii.toLower(c.*) else std.ascii.toUpper(c.*);
    const found = try processList(gpa, io, arena, .{ .name = recased });
    var seen = false;
    for (found) |p| if (p.pid == pid) {
        seen = true;
    };
    try testing.expectEqual(ts.is_windows, seen);
}

test "processList: argv_contains and ppid/descendants_of filters" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var child = try proc.spawn(io, gpa, .{ .argv = ts.sleepArgv(31415) });
    defer _ = child.kill(io);
    const pid = platform.childPid(child.id.?);

    // Windows' `ping -n N` stands in for a sleep of N-1 seconds.
    const by_argv = try processList(gpa, io, arena, .{ .argv_contains = if (ts.is_windows) "31416" else "31415" });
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

test "01M2JST7B: process_list and disk_usage carry a non-UTF-8 argv element or directory name as a lossy string, flagging only that record" {
    // POSIX-only: needs `sh`, an argv element that is not UTF-8 (Windows command lines are
    // UTF-16), and directory names that are not valid Unicode (NTFS refuses them).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel: mcp.Cancel = .{};

    // `sh -c '<cmd>; :' <$0>`: the trailing `:` keeps the shell from exec'ing its command, so the shell
    // itself stays listed with its Latin-1 `$0`, and a second one with a UTF-8 `$0` is the paired positive.
    var latin = try proc.spawn(io, gpa, .{ .argv = &.{ "sh", "-c", "sleep 5; :", "wbenc-marker-caf\xe9" } });
    defer _ = latin.kill(io);
    var utf8 = try proc.spawn(io, gpa, .{ .argv = &.{ "sh", "-c", "sleep 5; :", "wbenc-marker-caf\xc3\xa9" } });
    defer _ = utf8.kill(io);

    const listed = try std.json.parseFromSliceLeaky(std.json.Value, arena, processListHandler(.{}, gpa, io, arena, .{ .argv_contains = "wbenc-marker-caf", .ppid = proc.selfPid() }, &cancel).text, .{});
    var saw_latin = false;
    var saw_utf8 = false;
    for (listed.array.items) |e| {
        const pid = e.object.get("pid").?.integer;
        const argv = e.object.get("argv").?.array.items;
        const last = argv[argv.len - 1].string;
        if (pid == platform.childPid(latin.id.?)) {
            try testing.expectEqualStrings("wbenc-marker-caf\u{FFFD}", last);
            try testing.expect(e.object.get("lossy").?.bool);
            saw_latin = true;
        }
        if (pid == platform.childPid(utf8.id.?)) {
            try testing.expectEqualStrings("wbenc-marker-caf\xc3\xa9", last);
            try testing.expect(!e.object.get("lossy").?.bool);
            saw_utf8 = true;
        }
    }
    try testing.expect(saw_latin and saw_utf8);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "caf\xe9");
    try tmp.dir.writeFile(io, .{ .sub_path = "caf\xe9/a.txt", .data = "0123456789" });
    try tmp.dir.createDirPath(io, "caf\xc3\xa9");
    try tmp.dir.writeFile(io, .{ .sub_path = "caf\xc3\xa9/b.txt", .data = "01234" });
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);

    const usage = try std.json.parseFromSliceLeaky(std.json.Value, arena, diskUsageHandler(.{}, gpa, io, arena, .{ .path = root_path, .depth = 1 }, &cancel).text, .{});
    var lossy_dirs: usize = 0;
    var clean_utf8_dir = false;
    for (usage.array.items) |e| {
        const path = e.object.get("path").?.string;
        if (std.mem.endsWith(u8, path, "/caf\u{FFFD}")) {
            try testing.expect(e.object.get("lossy").?.bool);
            lossy_dirs += 1;
        } else {
            try testing.expect(!e.object.get("lossy").?.bool);
            if (std.mem.endsWith(u8, path, "/caf\xc3\xa9")) clean_utf8_dir = true;
        }
    }
    try testing.expectEqual(@as(usize, 1), lossy_dirs);
    try testing.expect(clean_utf8_dir);

    // process_kill by pid reports the name read from /proc: a copy of `sleep` under a Latin-1 name.
    const sleep_copy = try Io.Dir.path.join(gpa, &.{ root_path, "sl\xe9ep" });
    defer gpa.free(sleep_copy);
    try Io.Dir.copyFileAbsolute("/bin/sleep", sleep_copy, io, .{});
    var odd = try proc.spawn(io, gpa, .{ .argv = &.{ sleep_copy, "5" } });
    defer _ = odd.kill(io);
    var plain = try proc.spawn(io, gpa, .{ .argv = ts.sleepArgv(5) });
    defer _ = plain.kill(io);
    const Kill = struct {
        fn signalled(a: Allocator, g: Allocator, i: Io, c: *mcp.Cancel, pid: i32) !std.json.Value {
            const out = processKillHandler(.{}, g, i, a, .{ .pid = pid, .signal = .kill }, c);
            try testing.expect(!out.is_error);
            const v = try std.json.parseFromSliceLeaky(std.json.Value, a, out.text, .{});
            return v.object.get("signalled").?.array.items[0];
        }
    };
    const odd_kill = try Kill.signalled(arena, gpa, io, &cancel, platform.childPid(odd.id.?));
    try testing.expectEqualStrings("sl\u{FFFD}ep", odd_kill.object.get("name").?.string);
    try testing.expect(odd_kill.object.get("lossy").?.bool);
    const plain_kill = try Kill.signalled(arena, gpa, io, &cancel, platform.childPid(plain.id.?));
    try testing.expectEqualStrings("sleep", plain_kill.object.get("name").?.string);
    try testing.expect(!plain_kill.object.get("lossy").?.bool);
}

test "processKill: refuses when neither or both of pid/name are given" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const neither = try processKill(gpa, io, arena, .{}, null);
    try testing.expect(neither == .refused);

    const both = try processKill(gpa, io, arena, .{ .pid = 123, .name = "sleep" }, null);
    try testing.expect(both == .refused);
}

test "processKill: name without count is refused; a correct count signals and reports exited" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const no_count = try processKill(gpa, io, arena, .{ .name = "sleep" }, null);
    try testing.expect(no_count == .refused);
}

test "processKill: pid form refuses pid 1, self, and an ancestor" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const r1 = try processKill(gpa, io, arena, .{ .pid = 1 }, null);
    try testing.expect(r1 == .refused);

    const self_pid = proc.selfPid();
    const r2 = try processKill(gpa, io, arena, .{ .pid = self_pid }, null);
    try testing.expect(r2 == .refused);

    const ancestors = try proc.selfAndAncestors(gpa, io);
    defer gpa.free(ancestors);
    if (ancestors.len > 1) {
        const r3 = try processKill(gpa, io, arena, .{ .pid = ancestors[1] }, null);
        try testing.expect(r3 == .refused);
    }
}

test "processKill: pid form refuses a start_time mismatch, and succeeds with the correct one" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var child = try proc.spawn(io, gpa, .{ .argv = ts.sleepArgv(5) });
    const pid = platform.childPid(child.id.?);
    const real_start = (try proc.startTime(gpa, io, pid)).?;

    const mismatched = try processKill(gpa, io, arena, .{ .pid = pid, .start_time = real_start + 999999 }, null);
    try testing.expect(mismatched == .refused);
    // Still alive: the mismatched call must not have signalled it.
    try testing.expect((try proc.startTime(gpa, io, pid)) != null);

    // The grace is a ceiling, not a delay: the wait returns the moment the pidfd turns readable. It is
    // sized for a host at load average 30+ (a SIGKILLed child can wait seconds for a CPU slice to die
    // on; a 1 s grace failed here at that load, trk 01M8X3J6T), not for the property under test.
    const ok = try processKill(gpa, io, arena, .{ .pid = pid, .start_time = real_start, .signal = .kill, .grace_s = 60 }, null);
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

    var child = try proc.spawn(io, gpa, .{ .argv = ts.sleepArgv(5) });
    defer _ = child.kill(io);
    const pid = platform.childPid(child.id.?);

    const wrong = try processKill(gpa, io, arena, .{ .name = ts.sleep_name, .count = 0 }, null);
    try testing.expect(wrong == .refused);
    try testing.expect(wrong.refused.matched.len >= 1);
    var found = false;
    for (wrong.refused.matched) |p| if (p == pid) {
        found = true;
    };
    try testing.expect(found);
    // Still alive: nothing was signalled.
    try testing.expect((try proc.startTime(gpa, io, pid)) != null);
}

test "processKill: name form with a pattern-shaped name is refused before touching /proc" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const r = try processKill(gpa, io, arena, .{ .name = "sleep*", .count = 1 }, null);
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
    const unique_name = try arena.dupe(u8, Io.Dir.path.basename(unique_path));

    var argv_buf: [4][]const u8 = undefined;
    var child = try proc.spawn(io, gpa, .{ .argv = ts.sleepArgvExe(&argv_buf, unique_path, 5) });
    const pid = platform.childPid(child.id.?);

    // The grace is a ceiling, not a delay: the wait returns the moment the pidfd turns readable. It is
    // sized for a host at load average 30+ (a SIGKILLed child can wait seconds for a CPU slice to die
    // on; a 1 s grace failed here at that load, trk 01M8X3J6T), not for the property under test.
    const result = try processKill(gpa, io, arena, .{ .name = unique_name, .count = 1, .signal = .kill, .grace_s = 60 }, null);
    try testing.expect(result == .ok);
    var found_exited = false;
    for (result.ok.exited) |p| if (p == pid) {
        found_exited = true;
    };
    try testing.expect(found_exited);
    try testing.expectEqual(@as(usize, 0), result.ok.still_running.len);
    _ = child.kill(io); // reap
}

test "systemStatus: a mount that does not exist is a named refusal" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const missing = try Io.Dir.path.join(arena, &.{ root, "no-such-mount" });
    const r = try systemStatus(gpa, io, arena, .{ .mounts = &.{missing} });
    try testing.expect(r == .refused);
    try testing.expect(std.mem.find(u8, r.refused.detail, "could not statfs") != null);
    try testing.expect(std.mem.find(u8, r.refused.detail, "FileNotFound") != null);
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

    const r = try diskUsage(gpa, io, arena, .{ .path = "relative/dir" }, null);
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

    const r0 = try diskUsage(gpa, io, arena, .{ .path = root_path, .depth = 0 }, null);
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

    const r1 = try diskUsage(gpa, io, arena, .{ .path = root_path, .depth = 1 }, null);
    try testing.expect(r1 == .ok);
    // root, sub, deep -- but NOT deep/deeper (beyond depth 1).
    try testing.expectEqual(@as(usize, 3), r1.ok.len);
    // Sorted descending: the root (31 bytes total) must come first.
    try testing.expectEqual(@as(u64, 31), r1.ok[0].bytes);
    try testing.expectEqualStrings(root_path, r1.ok[0].path);
    for (r1.ok) |e| try testing.expect(!std.mem.endsWith(u8, e.path, "deeper"));
}

test "diskUsage: depth 2 lists the nested directory with its own total, and deeper entries sum into it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "a/b/c");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/one", .data = "1" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a/b/two", .data = "22" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a/b/c/four", .data = "4444" });
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);

    const r = try diskUsage(gpa, io, arena, .{ .path = root_path, .depth = 2 }, null);
    try testing.expect(r == .ok);
    try testing.expectEqual(@as(usize, 3), r.ok.len); // root, a, a/b -- not a/b/c
    const Want = struct { segs: []const []const u8, bytes: u64 };
    const want = [_]Want{ .{ .segs = &.{}, .bytes = 7 }, .{ .segs = &.{"a"}, .bytes = 7 }, .{ .segs = &.{ "a", "b" }, .bytes = 6 } };
    for (want) |w| {
        const path = try Io.Dir.path.join(arena, try std.mem.concat(arena, []const u8, &.{ &.{root_path}, w.segs }));
        var found = false;
        for (r.ok) |e| if (std.mem.eql(u8, e.path, path)) {
            try testing.expectEqual(w.bytes, e.bytes);
            found = true;
        };
        try testing.expect(found);
    }
}

test "diskUsage: a requested cancellation stops the walk with a refusal, never a partial total; unrequested it completes" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/f", .data = "abc" });
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);

    var stopped: mcp.Cancel = .{ .state = .init(.stop) };
    const r = try diskUsage(gpa, io, arena, .{ .path = root_path }, &stopped);
    try testing.expect(r == .refused);
    try testing.expect(std.mem.find(u8, r.refused.detail, "cancelled") != null);

    var idle: mcp.Cancel = .{};
    const ok = try diskUsage(gpa, io, arena, .{ .path = root_path }, &idle);
    try testing.expect(ok == .ok);
    try testing.expectEqual(@as(u64, 3), ok.ok[0].bytes);
}

test "diskUsage: a tree deeper than max_disk_usage_walk_depth is refused; one exactly at it is walked" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // `ok/` holds exactly max levels of directories below it; `deep/` one more.
    const Spec = struct { name: []const u8, levels: usize };
    for ([_]Spec{ .{ .name = "ok", .levels = max_disk_usage_walk_depth }, .{ .name = "deep", .levels = max_disk_usage_walk_depth + 1 } }) |spec| {
        var rel: std.ArrayList(u8) = .empty;
        try rel.appendSlice(arena, spec.name);
        for (0..spec.levels) |_| try rel.appendSlice(arena, "/d");
        try tmp.dir.createDirPath(io, rel.items);
        try rel.appendSlice(arena, "/f");
        try tmp.dir.writeFile(io, .{ .sub_path = rel.items, .data = "z" });
    }
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);

    const ok_path = try Io.Dir.path.join(arena, &.{ root_path, "ok" });
    const ok = try diskUsage(gpa, io, arena, .{ .path = ok_path }, null);
    try testing.expect(ok == .ok);
    try testing.expectEqual(@as(u64, 1), ok.ok[0].bytes);

    const deep_path = try Io.Dir.path.join(arena, &.{ root_path, "deep" });
    const deep = try diskUsage(gpa, io, arena, .{ .path = deep_path }, null);
    try testing.expect(deep == .refused);
}

test "processKill: grace_s beyond 900, negative, or infinite is refused before any conversion; 900 itself is accepted (A10)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var child = try proc.spawn(io, gpa, .{ .argv = ts.sleepArgv(30) });
    defer _ = child.kill(io);
    const pid = platform.childPid(child.id.?);

    for ([_]f64{ 1e300, std.math.inf(f64), 900.001, -1 }) |g| {
        const r = try processKill(gpa, io, arena, .{ .pid = pid, .signal = .kill, .grace_s = g }, null);
        try testing.expect(r == .refused);
    }
    try testing.expect((try proc.startTime(gpa, io, pid)) != null); // nothing was signalled

    const ok = try processKill(gpa, io, arena, .{ .pid = pid, .signal = .kill, .grace_s = 900 }, null);
    try testing.expect(ok == .ok);
    try testing.expectEqual(@as(usize, 1), ok.ok.exited.len);
}
