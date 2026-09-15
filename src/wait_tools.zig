// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The `wait` tool family (`docs/server.md`): one tool, `wait(condition, timeout_s)`, blocking
//! until a typed condition holds or the bound passes. Conditions: `process_exits` (via `proc`'s
//! pidfd primitives -- pid reuse cannot fake it), `file_exists`, `file_line` (using `edt`'s own
//! regex subset, never a second matcher), and `any_of` (any of the first three).
//!
//! **A condition that can never become false, or is false-but-satisfied at call time, cannot be
//! expressed** (docs/server.md): `process_exits` on a pid that does not exist when the call starts
//! is a REFUSAL, not an instant success -- `proc.openPidfd` failing up front is what makes this
//! true rather than asserted. `file_line`'s `from` is required (no default-to-start-of-file), so
//! whether a stale line already in the file counts is the caller's explicit choice, and `from:end`
//! captures the file's size once, at wait-start, so anything already there never satisfies it.
//!
//! **Polling cadence.** No inotify integration in this pass (docs/server.md's fast path for a
//! filesystem that delivers events); every condition -- including a bare `process_exits`, which
//! could otherwise block efficiently on its own pidfd -- is checked on ONE shared fixed-interval
//! poll loop (`poll_interval_ms`), which is what makes racing `any_of`'s members against each other
//! simple: same cadence, same loop, no separate wake mechanism to fan back in. This is a scope note
//! for this task's report, not a silent resolution of an open question: server.md describes the
//! inotify path as this family's fast path, not a requirement of this specific tool table.
//!
//! Not wired into an MCP server yet (01M2G69M9 tracks registering it). `tool_table` is the
//! schema-derivation input a future server reads. `void` context: no per-server state needed.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mcp = @import("mcp");
const proc = @import("proc");
const edt = @import("edt");
const rx = edt.rx;

// ---- shared result shape (independent copy of host_tools.zig's Outcome/Refused shape -- same
// small pattern scratch.zig already uses on its own, never a shared cross-family module) ----------

pub fn Outcome(comptime Ok: type) type {
    return union(enum) { ok: Ok, refused: Refused };
}

pub const Refused = struct { detail: []const u8 };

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

/// docs/server.md: "every `timeout_s` is required, and is capped at 900 s, the measured survivable
/// stdio call (01M2GTT47), raised only by measuring a longer one."
pub const max_timeout_s: f64 = 900;

/// Fixed short poll interval for the no-inotify fallback path (this module's whole path, this
/// pass). Kept short so a short-bound test (docs/server.md's own "keep tests fast" -- this task's
/// brief: "<2s so tests stay fast") resolves promptly.
const poll_interval_ms: i64 = 20;

// ---- args shapes (JSON-schema-compatible: no tagged unions -- `mcp.schemaFor` cannot derive a
// schema for one, so `from` and each condition are plain structs with an explicit `kind` field) ---

pub const FileLineFrom = struct {
    kind: enum { start, end, offset },
    /// Meaningful only when `kind == .offset`.
    offset: u64 = 0,
};

const BaseKind = enum { process_exits, file_exists, file_line };

/// `any_of`'s members: "a list of the above" (docs/server.md) -- the three conditions listed BEFORE
/// `any_of` in that table, not `any_of` itself, so this type is deliberately non-recursive: a
/// self-referential `members: []const WaitCondition` would make `mcp.schemaFor`'s comptime schema
/// derivation recurse forever trying to describe its own member type.
pub const AnyOfMember = struct {
    kind: BaseKind,
    pid: ?i32 = null,
    start_time: ?u64 = null,
    path: ?[]const u8 = null,
    contains: ?[]const u8 = null,
    regex: ?[]const u8 = null,
    from: ?FileLineFrom = null,
};

pub const WaitCondition = struct {
    kind: enum { process_exits, file_exists, file_line, any_of },
    pid: ?i32 = null,
    start_time: ?u64 = null,
    path: ?[]const u8 = null,
    contains: ?[]const u8 = null,
    regex: ?[]const u8 = null,
    from: ?FileLineFrom = null,
    members: []const AnyOfMember = &.{},
};

pub const WaitArgs = struct {
    condition: WaitCondition,
    timeout_s: f64,
};

pub const ObservedFileLine = struct { line: []const u8, offset: u64 };

pub const Observed = struct {
    process_exited: ?bool = null,
    file_exists: ?bool = null,
    file_line: ?ObservedFileLine = null,
};

pub const WaitResult = struct {
    satisfied: bool,
    which: ?[]const u8 = null,
    timed_out: bool,
    elapsed_s: f64,
    observed: Observed,
};

// ---- internal, normalized condition (built once per `wait` call, evaluated many times) -----------

const Cond = struct {
    kind: BaseKind,
    pid: proc.Pid = 0,
    pidfd: std.posix.fd_t = -1,
    path: []const u8 = "",
    contains: ?[]const u8 = null,
    regex: ?rx.Regex = null,
    start_offset: u64 = 0,

    fn deinit(self: *Cond, gpa: Allocator) void {
        if (self.kind == .process_exits and self.pidfd >= 0) _ = std.os.linux.close(self.pidfd);
        if (self.regex) |*r| r.deinit(gpa);
    }
};

fn kindName(kind: BaseKind) []const u8 {
    return switch (kind) {
        .process_exits => "process_exits",
        .file_exists => "file_exists",
        .file_line => "file_line",
    };
}

const BuildResult = union(enum) { ok: Cond, refused: []const u8 };

fn buildCond(
    gpa: Allocator,
    io: Io,
    kind: BaseKind,
    pid: ?i32,
    start_time: ?u64,
    path: ?[]const u8,
    contains: ?[]const u8,
    regex_pat: ?[]const u8,
    from: ?FileLineFrom,
) !BuildResult {
    switch (kind) {
        .process_exits => {
            const p = pid orelse return .{ .refused = "process_exits requires `pid`" };
            const fd = proc.openPidfd(p) catch |e| switch (e) {
                error.NoSuchProcess => return .{ .refused = "refused: no such process; it may already have exited" },
                else => return e,
            };
            if (start_time) |want| {
                const actual = proc.startTime(gpa, io, p) orelse {
                    _ = std.os.linux.close(fd);
                    return .{ .refused = "refused: no such process" };
                };
                if (actual != want) {
                    _ = std.os.linux.close(fd);
                    return .{ .refused = "refused: start_time does not match -- the pid was likely reused" };
                }
            }
            return .{ .ok = .{ .kind = .process_exits, .pid = p, .pidfd = fd } };
        },
        .file_exists => {
            const p = path orelse return .{ .refused = "file_exists requires `path`" };
            if (!std.fs.path.isAbsolute(p)) return .{ .refused = "refused: path must be absolute" };
            return .{ .ok = .{ .kind = .file_exists, .path = p } };
        },
        .file_line => {
            const p = path orelse return .{ .refused = "file_line requires `path`" };
            if (!std.fs.path.isAbsolute(p)) return .{ .refused = "refused: path must be absolute" };
            const has_contains = contains != null;
            const has_regex = regex_pat != null;
            if (has_contains == has_regex) return .{ .refused = "file_line requires exactly one of `contains` or `regex`" };
            const from_spec = from orelse return .{ .refused = "file_line requires `from`" };

            var compiled: ?rx.Regex = null;
            if (regex_pat) |pat| {
                compiled = rx.compile(gpa, pat) catch |e| switch (e) {
                    error.OutOfMemory => return e,
                    else => return .{ .refused = "refused: invalid regex -- edt's regex subset refuses groups, alternation and {m,n} rather than mis-parse them" },
                };
            }
            const start_offset: u64 = switch (from_spec.kind) {
                .start => 0,
                .offset => from_spec.offset,
                .end => blk: {
                    const st = Io.Dir.cwd().statFile(io, p, .{ .follow_symlinks = true }) catch break :blk 0;
                    break :blk st.size;
                },
            };
            return .{ .ok = .{ .kind = .file_line, .path = p, .contains = contains, .regex = compiled, .start_offset = start_offset } };
        },
    }
}

const Hit = union(enum) {
    process_exited,
    file_exists,
    file_line: ObservedFileLine,
};

/// One non-blocking evaluation attempt. `null` means "not yet satisfied" -- the caller's poll loop
/// tries again after `poll_interval_ms`.
fn evalOnce(gpa: Allocator, io: Io, cond: *Cond) !?Hit {
    switch (cond.kind) {
        .process_exits => {
            if (try proc.pollPidfdOnce(cond.pidfd, 0)) return .process_exited;
            return null;
        },
        .file_exists => {
            _ = Io.Dir.cwd().statFile(io, cond.path, .{ .follow_symlinks = true }) catch return null;
            return .file_exists;
        },
        .file_line => {
            const text = proc.readWholeFile(gpa, io, cond.path, 64 << 20) orelse return null;
            defer gpa.free(text);
            if (cond.start_offset > text.len) return null; // truncated since we captured start_offset
            var pos: usize = cond.start_offset;
            while (std.mem.indexOfScalarPos(u8, text, pos, '\n')) |nl| {
                const line = text[pos..nl];
                const hit = if (cond.contains) |c|
                    std.mem.indexOf(u8, line, c) != null
                else if (cond.regex) |r|
                    rx.find(r, line, 0) != null
                else
                    false;
                if (hit) return .{ .file_line = .{ .line = try gpa.dupe(u8, line), .offset = nl + 1 } };
                pos = nl + 1;
            }
            return null;
        },
    }
}

fn observedFromHit(hit: Hit) Observed {
    return switch (hit) {
        .process_exited => .{ .process_exited = true },
        .file_exists => .{ .file_exists = true },
        .file_line => |fl| .{ .file_line = fl },
    };
}

const Entry = struct { name: []const u8, cond: Cond };

fn freeEntries(gpa: Allocator, entries: []Entry) void {
    for (entries) |*e| e.cond.deinit(gpa);
    gpa.free(entries);
}

pub fn wait(gpa: Allocator, io: Io, arena: Allocator, args: WaitArgs) !Outcome(WaitResult) {
    if (args.timeout_s < 0) return .{ .refused = refused("timeout_s must not be negative") };
    if (args.timeout_s > max_timeout_s) return .{ .refused = refused("timeout_s exceeds the 900s cap") };

    var entries: std.ArrayList(Entry) = .empty;
    errdefer {
        for (entries.items) |*e| e.cond.deinit(gpa);
        entries.deinit(gpa);
    }

    switch (args.condition.kind) {
        .any_of => {
            if (args.condition.members.len == 0) return .{ .refused = refused("any_of requires at least one member") };
            for (args.condition.members) |m| {
                const built = try buildCond(gpa, io, m.kind, m.pid, m.start_time, m.path, m.contains, m.regex, m.from);
                switch (built) {
                    .refused => |txt| {
                        for (entries.items) |*e| e.cond.deinit(gpa);
                        entries.deinit(gpa);
                        return .{ .refused = refused(txt) };
                    },
                    .ok => |c| try entries.append(gpa, .{ .name = kindName(m.kind), .cond = c }),
                }
            }
        },
        .process_exits, .file_exists, .file_line => {
            const base: BaseKind = switch (args.condition.kind) {
                .process_exits => .process_exits,
                .file_exists => .file_exists,
                .file_line => .file_line,
                .any_of => unreachable,
            };
            const built = try buildCond(gpa, io, base, args.condition.pid, args.condition.start_time, args.condition.path, args.condition.contains, args.condition.regex, args.condition.from);
            switch (built) {
                .refused => |txt| {
                    entries.deinit(gpa);
                    return .{ .refused = refused(txt) };
                },
                .ok => |c| try entries.append(gpa, .{ .name = kindName(base), .cond = c }),
            }
        },
    }
    const owned = try entries.toOwnedSlice(gpa);
    defer freeEntries(gpa, owned);

    const start_ts = Io.Timestamp.now(io, .awake);
    const deadline_ts = start_ts.addDuration(.fromMilliseconds(@intFromFloat(args.timeout_s * 1000.0)));

    while (true) {
        for (owned) |*e| {
            if (try evalOnce(gpa, io, &e.cond)) |hit| {
                const now_ts = Io.Timestamp.now(io, .awake);
                const elapsed_s = @as(f64, @floatFromInt(start_ts.durationTo(now_ts).toMilliseconds())) / 1000.0;
                return .{ .ok = .{
                    .satisfied = true,
                    .which = e.name,
                    .timed_out = false,
                    .elapsed_s = elapsed_s,
                    .observed = try observedHitCopy(gpa, arena, observedFromHit(hit)),
                } };
            }
        }

        const now_ts = Io.Timestamp.now(io, .awake);
        const remaining_ms = now_ts.durationTo(deadline_ts).toMilliseconds();
        if (remaining_ms <= 0) break;
        const tick: i64 = @min(poll_interval_ms, remaining_ms);
        Io.sleep(io, .fromMilliseconds(tick), .awake) catch {};
    }

    const now_ts = Io.Timestamp.now(io, .awake);
    const elapsed_s = @as(f64, @floatFromInt(start_ts.durationTo(now_ts).toMilliseconds())) / 1000.0;
    return .{ .ok = .{
        .satisfied = false,
        .which = null,
        .timed_out = true,
        .elapsed_s = elapsed_s,
        .observed = .{},
    } };
}

/// Copies whatever heap-owned bytes an `Observed` carries (`file_line.line`, `gpa`-owned from
/// `evalOnce`'s `gpa.dupe`) onto `arena` so the mcp response can free just the arena, then frees
/// the `gpa` original -- it must not outlive this call.
fn observedHitCopy(gpa: Allocator, arena: Allocator, obs: Observed) !Observed {
    if (obs.file_line) |fl| {
        defer gpa.free(fl.line);
        return .{ .file_line = .{ .line = try arena.dupe(u8, fl.line), .offset = fl.offset } };
    }
    return obs;
}

fn waitHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: WaitArgs) mcp.Outcome {
    const result = wait(gpa, io, arena, args) catch return mcp.Outcome.err("wait failed");
    return switch (result) {
        .ok => |v| jsonOk(arena, v),
        .refused => |r| jsonErr(arena, r),
    };
}

pub const tool_table = [_]mcp.Tool(void){
    mcp.def(void, WaitArgs, "wait", "Blocks until a typed condition (process_exits, file_exists, file_line, or any_of them) holds or timeout_s passes. A timeout is a result (timed_out: true), never an error.", .{ .read_only = true }, waitHandler),
};

// ---- tests -------------------------------------------------------------------------------------

const testing = std.testing;

test "tool_table: one entry, matching docs/server.md's wait row" {
    try testing.expectEqual(@as(usize, 1), tool_table.len);
    try testing.expectEqualStrings("wait", tool_table[0].name);
}

test "wait: process_exits on a pid that never existed is a REFUSAL, not an instant success" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .process_exits, .pid = 2_000_000_000 },
        .timeout_s = 0.2,
    });
    try testing.expect(result == .refused);
}

test "wait: process_exits returns satisfied when the process exits before the bound" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var child = try proc.spawn(io, gpa, .{ .argv = &.{ "sleep", "0.1" } });
    const pid = child.id.?;

    const result = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .process_exits, .pid = pid },
        .timeout_s = 1.5,
    });
    try testing.expect(result == .ok);
    try testing.expect(result.ok.satisfied);
    try testing.expect(!result.ok.timed_out);
    try testing.expectEqualStrings("process_exits", result.ok.which.?);
    _ = try proc.waitDeadline(&child, io, .none); // reap
}

test "wait: process_exits times out (data, not an error) when the process outlives the bound" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var child = try proc.spawn(io, gpa, .{ .argv = &.{ "sleep", "5" } });
    defer _ = child.kill(io);
    const pid = child.id.?;

    const result = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .process_exits, .pid = pid },
        .timeout_s = 0.2,
    });
    try testing.expect(result == .ok);
    try testing.expect(!result.ok.satisfied);
    try testing.expect(result.ok.timed_out);
}

test "wait: file_exists is satisfied once the file appears" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const file_path = try std.fs.path.join(gpa, &.{ dir_path, "marker" });
    defer gpa.free(file_path);

    // Not there yet: a short wait times out.
    const not_yet = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .file_exists, .path = file_path },
        .timeout_s = 0.15,
    });
    try testing.expect(not_yet == .ok);
    try testing.expect(not_yet.ok.timed_out);

    try tmp.dir.writeFile(io, .{ .sub_path = "marker", .data = "x" });
    const now_there = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .file_exists, .path = file_path },
        .timeout_s = 1.0,
    });
    try testing.expect(now_there == .ok);
    try testing.expect(now_there.ok.satisfied);
}

test "wait: file_line honours from:end -- a line already in the file does not satisfy it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "log.txt", .data = "stale PASS line\n" });
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const file_path = try std.fs.path.join(gpa, &.{ dir_path, "log.txt" });
    defer gpa.free(file_path);

    const from_end = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .file_line, .path = file_path, .contains = "PASS", .from = .{ .kind = .end } },
        .timeout_s = 0.2,
    });
    try testing.expect(from_end == .ok);
    try testing.expect(from_end.ok.timed_out); // the stale line must NOT satisfy it

    const from_start = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .file_line, .path = file_path, .contains = "PASS", .from = .{ .kind = .start } },
        .timeout_s = 1.0,
    });
    try testing.expect(from_start == .ok);
    try testing.expect(from_start.ok.satisfied); // from:start DOES see it
}

test "wait: file_line's observed.offset handoff means a second wait never re-reads the same line" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "log.txt", .data = "hello world\n" });
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const file_path = try std.fs.path.join(gpa, &.{ dir_path, "log.txt" });
    defer gpa.free(file_path);

    const first = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .file_line, .path = file_path, .contains = "hello", .from = .{ .kind = .start } },
        .timeout_s = 1.0,
    });
    try testing.expect(first == .ok);
    try testing.expect(first.ok.satisfied);
    const off = first.ok.observed.file_line.?.offset;
    try testing.expectEqual(@as(u64, "hello world\n".len), off);

    // Second wait, passed that exact offset, on the SAME unchanged file: must NOT re-match.
    const second = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .file_line, .path = file_path, .contains = "hello", .from = .{ .kind = .offset, .offset = off } },
        .timeout_s = 0.2,
    });
    try testing.expect(second == .ok);
    try testing.expect(second.ok.timed_out);
}

test "wait: any_of(file_line, process_exits) returns when the writer dies without ever writing the line" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "log.txt", .data = "" });
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const file_path = try std.fs.path.join(gpa, &.{ dir_path, "log.txt" });
    defer gpa.free(file_path);

    var child = try proc.spawn(io, gpa, .{ .argv = &.{ "sleep", "0.1" } }); // exits quickly, never writes PASS
    const pid = child.id.?;

    const result = try wait(gpa, io, arena, .{
        .condition = .{
            .kind = .any_of,
            .members = &.{
                .{ .kind = .file_line, .path = file_path, .contains = "PASS", .from = .{ .kind = .start } },
                .{ .kind = .process_exits, .pid = pid },
            },
        },
        .timeout_s = 1.5,
    });
    try testing.expect(result == .ok);
    try testing.expect(result.ok.satisfied);
    try testing.expectEqualStrings("process_exits", result.ok.which.?);
    _ = try proc.waitDeadline(&child, io, .none); // reap
}

test "wait: any_of returns via file_line when the write wins the race" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "log.txt", .data = "PASS already there\n" });
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const file_path = try std.fs.path.join(gpa, &.{ dir_path, "log.txt" });
    defer gpa.free(file_path);

    var child = try proc.spawn(io, gpa, .{ .argv = &.{ "sleep", "5" } }); // outlives the bound
    defer _ = child.kill(io);
    const pid = child.id.?;

    const result = try wait(gpa, io, arena, .{
        .condition = .{
            .kind = .any_of,
            .members = &.{
                .{ .kind = .file_line, .path = file_path, .contains = "PASS", .from = .{ .kind = .start } },
                .{ .kind = .process_exits, .pid = pid },
            },
        },
        .timeout_s = 1.0,
    });
    try testing.expect(result == .ok);
    try testing.expect(result.ok.satisfied);
    try testing.expectEqualStrings("file_line", result.ok.which.?);
}

test "wait: refuses timeout_s beyond the 900s cap, and a negative timeout_s" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const too_long = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .file_exists, .path = "/nonexistent-xyz" },
        .timeout_s = 901,
    });
    try testing.expect(too_long == .refused);

    const negative = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .file_exists, .path = "/nonexistent-xyz" },
        .timeout_s = -1,
    });
    try testing.expect(negative == .refused);
}

test "wait: file_line refuses a relative path, and requiring exactly one of contains/regex" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const rel = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .file_line, .path = "relative.txt", .contains = "x", .from = .{ .kind = .start } },
        .timeout_s = 0.1,
    });
    try testing.expect(rel == .refused);

    const neither = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .file_line, .path = "/tmp/x", .from = .{ .kind = .start } },
        .timeout_s = 0.1,
    });
    try testing.expect(neither == .refused);

    const both = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .file_line, .path = "/tmp/x", .contains = "a", .regex = "b", .from = .{ .kind = .start } },
        .timeout_s = 0.1,
    });
    try testing.expect(both == .refused);
}

test "wait: file_line with edt's regex subset matches, and an unsupported pattern is refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "log.txt", .data = "count=42 done\n" });
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const file_path = try std.fs.path.join(gpa, &.{ dir_path, "log.txt" });
    defer gpa.free(file_path);

    const matched = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .file_line, .path = file_path, .regex = "count=[0-9]+", .from = .{ .kind = .start } },
        .timeout_s = 1.0,
    });
    try testing.expect(matched == .ok);
    try testing.expect(matched.ok.satisfied);

    const bad_pattern = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .file_line, .path = file_path, .regex = "(grouped)+", .from = .{ .kind = .start } },
        .timeout_s = 0.1,
    });
    try testing.expect(bad_pattern == .refused);
}

test "wait: any_of requires at least one member" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const r = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .any_of, .members = &.{} },
        .timeout_s = 0.1,
    });
    try testing.expect(r == .refused);
}
