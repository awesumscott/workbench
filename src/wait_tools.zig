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
//! **Event-driven, per docs/server.md: "Files are watched with inotify where the filesystem
//! delivers events, and polled at a fixed short interval where it does not (DrvFs under /mnt)."**
//! `process_exits` blocks on its own pidfd (readable once, and only once, the process exits --
//! `proc.pollPidfdOnce`). `file_exists`/`file_line` watch the target's PARENT DIRECTORY with
//! `inotify_add_watch` (`IN.CREATE | IN.MOVED_TO` for `file_exists`; those plus `IN.MODIFY |
//! IN.CLOSE_WRITE` for `file_line`) rather than the file itself, so a `file_line` wait on a file
//! that does not exist YET still wakes the instant it is created. `any_of` composes every
//! condition's fd -- pidfds and inotify fds alike -- into ONE `poll(2)` call bounded by the
//! deadline, so whichever fires first wakes the whole wait immediately; no fd is ever drained by a
//! previous condition's own loop, because they all share this one call. The fixed-interval fallback
//! (`poll_interval_ms`) applies ONLY to a condition where inotify could not be established: a path
//! under `/mnt/` (DrvFs, server.md's own named case) is never even attempted, and a failed
//! `inotify_add_watch` (e.g. the per-process watch-count limit) falls back silently for that ONE
//! condition -- an `any_of` mixing an event-driven and a fallback condition still composes
//! correctly, since the fallback just caps the shared `poll()` timeout to the tick interval instead
//! of the full remaining deadline. `WaitResult.mode` names which path actually woke the call
//! ("pidfd" / "inotify" / "poll" / "immediate" -- already true before the first check), so a
//! caller (and this module's own tests) can tell the fast path was genuinely taken rather than
//! silently falling back every time.
//!
//! Not wired into an MCP server yet (01M2G69M9 tracks registering it). `tool_table` is the
//! schema-derivation input a future server reads. `void` context: no per-server state needed.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = std.os.linux;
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

/// Fixed short poll interval for the ONLY case docs/server.md names for it: a condition where
/// inotify could not be established (a `/mnt/` DrvFs path, or a failed `inotify_add_watch`). Every
/// other condition blocks in the shared `poll(2)` call up to the full remaining deadline -- this
/// constant only caps that call's timeout down to a short tick WHEN at least one condition needs
/// re-checking on a schedule rather than a wakeup. Kept short so a short-bound fallback test
/// resolves promptly.
const poll_interval_ms: i64 = 20;
/// The longest a `wait` holding a cancellation token blocks between checks of it.
const cancel_check_ms: i64 = 100;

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
    /// How the satisfying condition was actually observed: `"immediate"` (already true before the
    /// first check -- never touched a wait mechanism at all), `"pidfd"` / `"inotify"` (this
    /// condition's own fd woke the shared `poll(2)` call), or `"poll"` (found on a fixed-interval
    /// fallback tick -- inotify could not be established, or the deadline forced one final check).
    /// Proves docs/server.md's inotify path was actually taken rather than silently always falling
    /// back to the fixed interval.
    mode: ?[]const u8 = null,
    timed_out: bool,
    /// True when the call's `mcp.Cancel` was requested (an explicit `notifications/cancelled`, or
    /// end of input) before any condition held or the bound passed: server.md's "ends waiting".
    cancelled: bool = false,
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
    /// `file_exists`/`file_line` only: an inotify fd watching the target's PARENT DIRECTORY, or -1
    /// when inotify could not be established for this condition (a `/mnt/` path, or a failed
    /// `inotify_add_watch`) -- that case falls back to the fixed-interval poll for THIS condition
    /// only, never for the whole `wait` call.
    watch_fd: std.posix.fd_t = -1,

    fn deinit(self: *Cond, gpa: Allocator) void {
        if (self.kind == .process_exits and self.pidfd >= 0) _ = linux.close(self.pidfd);
        if (self.watch_fd >= 0) _ = linux.close(self.watch_fd);
        if (self.regex) |*r| r.deinit(gpa);
    }

    /// The fd this condition can be `poll()`-ed on, or `null` when it has none (fallback-only).
    fn watchFd(self: *const Cond) ?std.posix.fd_t {
        const fd = switch (self.kind) {
            .process_exits => self.pidfd,
            .file_exists, .file_line => self.watch_fd,
        };
        return if (fd >= 0) fd else null;
    }
};

/// Establishes an inotify watch on `path`'s PARENT DIRECTORY (never the file itself: watching the
/// parent is what lets `file_line` wake on a file that does not exist yet, and directory watches
/// already deliver CREATE/MODIFY/CLOSE_WRITE events for entries inside them, `name` filled in).
/// Returns `null` -- meaning "the caller falls back to fixed-interval polling for this condition
/// alone" -- for a path under `/mnt/` (DrvFs, server.md's own named non-inotify case, never even
/// attempted) or when `inotify_init1`/`inotify_add_watch` itself fails (e.g. the per-process
/// watch-count limit).
fn setupInotifyWatch(gpa: Allocator, path: []const u8, mask: u32) ?std.posix.fd_t {
    if (std.mem.startsWith(u8, path, "/mnt/")) return null;
    const dir = std.fs.path.dirname(path) orelse return null;

    const rc_init = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
    if (std.posix.errno(rc_init) != .SUCCESS) return null;
    const ifd: std.posix.fd_t = @intCast(rc_init);

    const dir_z = gpa.dupeZ(u8, dir) catch {
        _ = linux.close(ifd);
        return null;
    };
    defer gpa.free(dir_z);

    const rc_watch = linux.inotify_add_watch(ifd, dir_z.ptr, mask);
    if (std.posix.errno(rc_watch) != .SUCCESS) {
        _ = linux.close(ifd);
        return null;
    }
    return ifd;
}

/// Reads and discards every pending event on an inotify fd (non-blocking) so its readiness level
/// clears -- `poll()` is level-triggered, so an undrained fd would report ready forever. The event
/// CONTENT is never inspected: `evalOnce` always re-verifies the real filesystem state directly
/// (`statFile`/`readWholeFile`), so an event for an unrelated file in the same directory is at
/// worst one harmless extra recheck, never a missed or a false match.
fn drainFd(fd: std.posix.fd_t) void {
    var buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
    while (true) {
        const n = std.posix.read(fd, &buf) catch return;
        if (n == 0) return;
    }
}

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
            const wfd = setupInotifyWatch(gpa, p, linux.IN.CREATE | linux.IN.MOVED_TO) orelse -1;
            return .{ .ok = .{ .kind = .file_exists, .path = p, .watch_fd = wfd } };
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
            const wfd = setupInotifyWatch(gpa, p, linux.IN.CREATE | linux.IN.MOVED_TO | linux.IN.MODIFY | linux.IN.CLOSE_WRITE) orelse -1;
            return .{ .ok = .{ .kind = .file_line, .path = p, .contains = contains, .regex = compiled, .start_offset = start_offset, .watch_fd = wfd } };
        },
    }
}

const Hit = union(enum) {
    process_exited,
    file_exists,
    file_line: ObservedFileLine,
};

/// One non-blocking evaluation attempt. `null` means "not yet satisfied" -- the caller's `poll()`
/// loop tries again once something wakes it (an fd of ITS OWN or another condition's, or the
/// fixed-interval tick). Always drains this condition's inotify fd first (if it has one): `poll()`
/// is level-triggered, so undrained pending events would report ready forever and spin the loop.
fn evalOnce(gpa: Allocator, io: Io, cond: *Cond) !?Hit {
    switch (cond.kind) {
        .process_exits => {
            if (try proc.pollPidfdOnce(cond.pidfd, 0)) return .process_exited;
            return null;
        },
        .file_exists => {
            if (cond.watch_fd >= 0) drainFd(cond.watch_fd);
            _ = Io.Dir.cwd().statFile(io, cond.path, .{ .follow_symlinks = true }) catch return null;
            return .file_exists;
        },
        .file_line => {
            if (cond.watch_fd >= 0) drainFd(cond.watch_fd);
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

fn elapsedSecs(from: Io.Timestamp, io: Io) f64 {
    const now_ts = Io.Timestamp.now(io, .awake);
    return @as(f64, @floatFromInt(from.durationTo(now_ts).toMilliseconds())) / 1000.0;
}

/// `cancel` is the calling tool call's cancellation token (null outside the server, e.g. tests that
/// exercise the loop alone). While one is present the shared `poll(2)` never blocks longer than
/// `cancel_check_ms`, so a cancellation is observed within that bound.
pub fn wait(gpa: Allocator, io: Io, arena: Allocator, args: WaitArgs, cancel: ?*const mcp.Cancel) !Outcome(WaitResult) {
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

    // Checked once before ever blocking: a condition already true costs nothing and needs no
    // wait mechanism at all ("immediate" -- distinct from "poll", which means a fixed-interval
    // tick actually had to fire).
    for (owned) |*e| {
        if (try evalOnce(gpa, io, &e.cond)) |hit| {
            return .{ .ok = .{
                .satisfied = true,
                .which = e.name,
                .mode = "immediate",
                .timed_out = false,
                .elapsed_s = elapsedSecs(start_ts, io),
                .observed = try observedHitCopy(gpa, arena, observedFromHit(hit)),
            } };
        }
    }

    // Up to `max_poll_conditions` fds are polled together in one syscall; a condition beyond that
    // bound (or with no fd of its own -- inotify unavailable for it) is re-checked on every tick
    // instead, exactly like the pre-inotify fallback loop, without blocking the OTHERS from
    // waking early on their own fds.
    const max_poll_conditions = 8;
    var pollfds: [max_poll_conditions]std.posix.pollfd = undefined;
    var poll_entry: [max_poll_conditions]usize = undefined;
    var poll_len: usize = 0;
    var any_fallback = false;
    for (owned, 0..) |*e, i| {
        if (e.cond.watchFd()) |fd| {
            if (poll_len < max_poll_conditions) {
                pollfds[poll_len] = .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 };
                poll_entry[poll_len] = i;
                poll_len += 1;
                continue;
            }
        }
        any_fallback = true;
    }

    while (true) {
        const now_ts = Io.Timestamp.now(io, .awake);
        const remaining_ms = now_ts.durationTo(deadline_ts).toMilliseconds();
        if (remaining_ms <= 0) break;
        if (cancel) |c| if (c.isRequested()) return .{ .ok = .{
            .satisfied = false,
            .which = null,
            .mode = null,
            .timed_out = false,
            .cancelled = true,
            .elapsed_s = elapsedSecs(start_ts, io),
            .observed = .{},
        } };
        var bound_ms: i64 = remaining_ms;
        if (any_fallback) bound_ms = @min(bound_ms, poll_interval_ms);
        if (cancel != null) bound_ms = @min(bound_ms, cancel_check_ms);
        const timeout_ms: i32 = std.math.cast(i32, bound_ms) orelse std.math.maxInt(i32);

        var woke_by_own_fd = [_]bool{false} ** max_poll_conditions;
        if (poll_len > 0) {
            for (pollfds[0..poll_len]) |*pfd| pfd.revents = 0;
            const ready = std.posix.poll(pollfds[0..poll_len], timeout_ms) catch 0;
            if (ready > 0) {
                for (pollfds[0..poll_len], 0..) |pfd, slot| {
                    if (pfd.revents != 0) woke_by_own_fd[slot] = true;
                }
            }
        } else {
            Io.sleep(io, .fromMilliseconds(timeout_ms), .awake) catch {};
        }

        for (owned, 0..) |*e, i| {
            if (try evalOnce(gpa, io, &e.cond)) |hit| {
                var mode: []const u8 = "poll";
                for (poll_entry[0..poll_len], 0..) |entry_idx, slot| {
                    if (entry_idx == i and woke_by_own_fd[slot]) {
                        mode = if (e.cond.kind == .process_exits) "pidfd" else "inotify";
                    }
                }
                return .{ .ok = .{
                    .satisfied = true,
                    .which = e.name,
                    .mode = mode,
                    .timed_out = false,
                    .elapsed_s = elapsedSecs(start_ts, io),
                    .observed = try observedHitCopy(gpa, arena, observedFromHit(hit)),
                } };
            }
        }
    }

    return .{ .ok = .{
        .satisfied = false,
        .which = null,
        .mode = "poll",
        .timed_out = true,
        .elapsed_s = elapsedSecs(start_ts, io),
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

fn waitHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: WaitArgs, cancel: *const mcp.Cancel) mcp.Outcome {
    const result = wait(gpa, io, arena, args, cancel) catch return mcp.Outcome.err("wait failed");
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
    }, null);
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
    }, null);
    try testing.expect(result == .ok);
    try testing.expect(result.ok.satisfied);
    try testing.expect(!result.ok.timed_out);
    try testing.expectEqualStrings("process_exits", result.ok.which.?);
    try testing.expectEqualStrings("pidfd", result.ok.mode.?); // blocked on the pidfd, not polled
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
    }, null);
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
    }, null);
    try testing.expect(not_yet == .ok);
    try testing.expect(not_yet.ok.timed_out);

    try tmp.dir.writeFile(io, .{ .sub_path = "marker", .data = "x" });
    const now_there = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .file_exists, .path = file_path },
        .timeout_s = 1.0,
    }, null);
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
    }, null);
    try testing.expect(from_end == .ok);
    try testing.expect(from_end.ok.timed_out); // the stale line must NOT satisfy it

    const from_start = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .file_line, .path = file_path, .contains = "PASS", .from = .{ .kind = .start } },
        .timeout_s = 1.0,
    }, null);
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
    }, null);
    try testing.expect(first == .ok);
    try testing.expect(first.ok.satisfied);
    const off = first.ok.observed.file_line.?.offset;
    try testing.expectEqual(@as(u64, "hello world\n".len), off);

    // Second wait, passed that exact offset, on the SAME unchanged file: must NOT re-match.
    const second = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .file_line, .path = file_path, .contains = "hello", .from = .{ .kind = .offset, .offset = off } },
        .timeout_s = 0.2,
    }, null);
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
    }, null);
    try testing.expect(result == .ok);
    try testing.expect(result.ok.satisfied);
    try testing.expectEqualStrings("process_exits", result.ok.which.?);
    try testing.expectEqualStrings("pidfd", result.ok.mode.?);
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
    }, null);
    try testing.expect(result == .ok);
    try testing.expect(result.ok.satisfied);
    try testing.expectEqualStrings("file_line", result.ok.which.?);
    try testing.expectEqualStrings("immediate", result.ok.mode.?); // already true before the first check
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
    }, null);
    try testing.expect(too_long == .refused);

    const negative = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .file_exists, .path = "/nonexistent-xyz" },
        .timeout_s = -1,
    }, null);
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
    }, null);
    try testing.expect(rel == .refused);

    const neither = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .file_line, .path = "/tmp/x", .from = .{ .kind = .start } },
        .timeout_s = 0.1,
    }, null);
    try testing.expect(neither == .refused);

    const both = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .file_line, .path = "/tmp/x", .contains = "a", .regex = "b", .from = .{ .kind = .start } },
        .timeout_s = 0.1,
    }, null);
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
    }, null);
    try testing.expect(matched == .ok);
    try testing.expect(matched.ok.satisfied);

    const bad_pattern = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .file_line, .path = file_path, .regex = "(grouped)+", .from = .{ .kind = .start } },
        .timeout_s = 0.1,
    }, null);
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
    }, null);
    try testing.expect(r == .refused);
}

test "wait: file_line wakes via inotify when a writer appends after the wait starts" {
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

    // A background writer appends the matching line 0.3s after this wait has already started
    // blocking (the file starts empty, so the pre-loop immediate check cannot satisfy this). If
    // the poll fallback (20ms ticks) were doing the work instead of inotify, `mode` would read
    // "poll", not "inotify" -- the direct proof the coordinator asked for, stronger than timing
    // alone (elapsed_s is also asserted, as a generous secondary check).
    const cmd = try std.fmt.allocPrint(gpa, "sleep 0.3; echo PASS >> {s}", .{file_path});
    defer gpa.free(cmd);
    var writer = try proc.spawn(io, gpa, .{ .argv = &.{ "sh", "-c", cmd } });
    defer _ = writer.kill(io);

    const result = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .file_line, .path = file_path, .contains = "PASS", .from = .{ .kind = .start } },
        .timeout_s = 5.0,
    }, null);
    try testing.expect(result == .ok);
    try testing.expect(result.ok.satisfied);
    try testing.expectEqualStrings("inotify", result.ok.mode.?);
    try testing.expect(result.ok.elapsed_s < 2.0); // generous bound; the writer only sleeps 0.3s
    _ = try proc.waitDeadline(&writer, io, .none); // reap
}

test "wait: file_exists wakes via inotify when the file is created after the wait starts" {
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

    const cmd = try std.fmt.allocPrint(gpa, "sleep 0.3; touch {s}", .{file_path});
    defer gpa.free(cmd);
    var writer = try proc.spawn(io, gpa, .{ .argv = &.{ "sh", "-c", cmd } });
    defer _ = writer.kill(io);

    const result = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .file_exists, .path = file_path },
        .timeout_s = 5.0,
    }, null);
    try testing.expect(result == .ok);
    try testing.expect(result.ok.satisfied);
    try testing.expectEqualStrings("inotify", result.ok.mode.?);
    try testing.expect(result.ok.elapsed_s < 2.0);
    _ = try proc.waitDeadline(&writer, io, .none); // reap
}

test "wait: any_of races inotify against a pidfd, and whichever fires first wins (mode proves it)" {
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

    var long_lived = try proc.spawn(io, gpa, .{ .argv = &.{ "sleep", "5" } }); // outlives the bound
    defer _ = long_lived.kill(io);
    const pid = long_lived.id.?;

    const cmd = try std.fmt.allocPrint(gpa, "sleep 0.2; echo PASS >> {s}", .{file_path});
    defer gpa.free(cmd);
    var writer = try proc.spawn(io, gpa, .{ .argv = &.{ "sh", "-c", cmd } });
    defer _ = writer.kill(io);

    const result = try wait(gpa, io, arena, .{
        .condition = .{
            .kind = .any_of,
            .members = &.{
                .{ .kind = .file_line, .path = file_path, .contains = "PASS", .from = .{ .kind = .start } },
                .{ .kind = .process_exits, .pid = pid },
            },
        },
        .timeout_s = 3.0,
    }, null);
    try testing.expect(result == .ok);
    try testing.expect(result.ok.satisfied);
    try testing.expectEqualStrings("file_line", result.ok.which.?);
    try testing.expectEqualStrings("inotify", result.ok.mode.?);
    try testing.expect(result.ok.elapsed_s < 2.0);
    _ = try proc.waitDeadline(&writer, io, .none); // reap
}

test "wait: a /mnt/ path forces the fixed-interval poll fallback, and it still works" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // /mnt/ is docs/server.md's own named non-inotify case (DrvFs). Only a WSL host has one;
    // skip (a capability gap, not a host-LOAD flake) if this host does not.
    _ = Io.Dir.cwd().statFile(io, "/mnt/c", .{}) catch return error.SkipZigTest;

    const unique_dir = try std.fmt.allocPrint(gpa, "/mnt/c/wbtest-wait-{d}-{d}", .{ proc.selfPid(), Io.Timestamp.now(io, .awake).nanoseconds });
    defer gpa.free(unique_dir);
    try Io.Dir.cwd().createDirPath(io, unique_dir);
    defer Io.Dir.cwd().deleteTree(io, unique_dir) catch {};

    const file_path = try std.fs.path.join(gpa, &.{ unique_dir, "log.txt" });
    defer gpa.free(file_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = file_path, .data = "" });

    const cmd = try std.fmt.allocPrint(gpa, "sleep 0.1; echo PASS >> {s}", .{file_path});
    defer gpa.free(cmd);
    var writer = try proc.spawn(io, gpa, .{ .argv = &.{ "sh", "-c", cmd } });
    defer _ = writer.kill(io);

    const result = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .file_line, .path = file_path, .contains = "PASS", .from = .{ .kind = .start } },
        .timeout_s = 5.0,
    }, null);
    try testing.expect(result == .ok);
    try testing.expect(result.ok.satisfied);
    try testing.expectEqualStrings("poll", result.ok.mode.?); // /mnt/ never even attempts inotify
    _ = try proc.waitDeadline(&writer, io, .none); // reap
}

test "setupInotifyWatch: refuses a /mnt/ path outright, without ever attempting inotify_add_watch" {
    const gpa = testing.allocator;
    try testing.expect(setupInotifyWatch(gpa, "/mnt/c/whatever/path", linux.IN.CREATE) == null);
}

test "wait: a requested cancellation ends the wait promptly with cancelled=true, and an unrequested token lets the bound decide" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const never = try std.fs.path.join(gpa, &.{ dir, "never-created" });
    defer gpa.free(never);

    // Requested before the call: returns at the first check, far inside a 30 s bound.
    var requested: mcp.Cancel = .{};
    requested.state.store(.stop, .release);
    const cut = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .file_exists, .path = never },
        .timeout_s = 30,
    }, &requested);
    try testing.expect(cut == .ok);
    try testing.expect(cut.ok.cancelled);
    try testing.expect(!cut.ok.satisfied);
    try testing.expect(!cut.ok.timed_out);
    try testing.expect(cut.ok.elapsed_s < 2.0);

    // Not requested: the same condition runs to its (short) bound and reports a timeout instead.
    var idle: mcp.Cancel = .{};
    const bounded = try wait(gpa, io, arena, .{
        .condition = .{ .kind = .file_exists, .path = never },
        .timeout_s = 0.3,
    }, &idle);
    try testing.expect(bounded == .ok);
    try testing.expect(!bounded.ok.cancelled);
    try testing.expect(bounded.ok.timed_out);
}
