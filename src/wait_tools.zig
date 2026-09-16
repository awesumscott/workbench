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
//! `proc.pollPidfd`). `file_exists`/`file_line` watch the target's PARENT DIRECTORY with
//! `inotify_add_watch` (`IN.CREATE | IN.MOVED_TO` for `file_exists`; those plus `IN.MODIFY |
//! IN.CLOSE_WRITE` for `file_line`) rather than the file itself, so a `file_line` wait on a file
//! that does not exist YET still wakes the instant it is created. **One inotify instance per `wait`
//! call** (`Watcher`), holding one watch per file condition, never one instance per condition
//! (wave-2 review A26: instances count against the per-uid `fs.inotify.max_user_instances`, default
//! 128, so a wide `any_of` or many concurrent waits starved every other program on the host); an
//! event's watch descriptor says which condition it woke. `any_of` composes every pidfd plus that
//! one inotify fd into ONE `poll(2)` call bounded by the deadline, so whichever fires first wakes
//! the whole wait immediately, and takes at most `max_any_of_members` members. The fixed-interval
//! fallback (`poll_interval_ms`) applies ONLY to a condition where inotify could not be
//! established: a path under `/mnt/` (DrvFs, server.md's own named case) is never even attempted,
//! and a failed `inotify_init1`/`inotify_add_watch` (e.g. the per-uid watch limit) falls back for
//! that condition -- an `any_of` mixing an event-driven and a fallback condition still composes
//! correctly, since the fallback just caps the shared `poll()` timeout to the tick interval instead
//! of the full remaining deadline. `WaitResult.mode` names which path actually woke the call
//! ("pidfd" / "inotify" / "poll" / "immediate" -- already true before the first check), so a
//! caller (and this module's own tests) can tell the fast path was genuinely taken rather than
//! silently falling back every time.
//!
//! **`file_line` reads only new bytes** (wave-2 review A25). Each condition keeps the byte offset it
//! has scanned to and the file's inode, and each evaluation reads from that offset onward, carrying
//! an unterminated last line into the next read. A file that shrank below that offset, or whose
//! inode changed (truncated and rewritten, or replaced by rename), is rescanned from byte 0 -- so a
//! `from: end` wait on the previous run's log still sees the new run's line. Nothing is capped at a
//! file size: the earlier whole-file re-read stopped at 64 MiB, so a larger log, or an offset past
//! 64 MiB, could never match. One evaluation scans at most `max_scan_bytes_per_eval` before yielding
//! to the loop (which re-evaluates at once), so a huge backlog never outlasts the deadline or a
//! cancellation. A line longer than `max_line_bytes` is matched against its first `max_line_bytes`.
//!
//! `tool_table` is registered by `registry.zig`. `void` context: no per-server state needed.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = std.os.linux;
const native_endian = @import("builtin").cpu.arch.endian();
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

// A matched line is whatever bytes the file holds, so results go through `mcp.jsonText`
// (`ObservedFileLine.lossy`).
const jsonOk = mcp.jsonOk;
const jsonErr = mcp.jsonErr;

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

/// `any_of`'s member cap: every member may hold a pidfd, and each is one more fd in the shared
/// `poll(2)` and one more watch. An implementation choice, not a measured need; raise it by
/// measuring one.
pub const max_any_of_members: usize = 16;

/// The most one `file_line` evaluation reads before returning to the wait loop, which then
/// re-evaluates immediately -- so the deadline and cancellation are rechecked between chunks.
const max_scan_bytes_per_eval: u64 = 16 << 20;

/// A `file_line` line is matched against at most its first `max_line_bytes` bytes, so a file with
/// no newlines cannot grow the carried partial line without bound.
pub const max_line_bytes: usize = 1 << 20;

// ---- args shapes: tagged unions, so each condition's own required fields are required in its schema
// docs/server.md's notation is the wire form `mcp` gives a union: `{"file_line": {...}}`, `from:
// "start" | "end" | {"offset": N}`, `{"any_of": [{"process_exits": {...}}, ...]}`.

pub const FileLineFrom = union(enum) { start, end, offset: u64 };

pub const ProcessExits = struct { pid: i32, start_time: ?u64 = null };

pub const FileExists = struct { path: []const u8 };

pub const FileLine = struct {
    path: []const u8,
    /// Exactly one of `contains` and `regex` (refused in `buildCond` otherwise).
    contains: ?[]const u8 = null,
    regex: ?[]const u8 = null,
    from: FileLineFrom,
};

/// `any_of`'s members: "a list of the above" (docs/server.md) -- the three conditions listed BEFORE
/// `any_of` in that table, not `any_of` itself, so this type is deliberately non-recursive: a
/// self-referential `any_of: []const WaitCondition` would make `mcp.schemaFor`'s comptime schema
/// derivation recurse forever trying to describe its own member type.
pub const AnyOfMember = union(enum) {
    process_exits: ProcessExits,
    file_exists: FileExists,
    file_line: FileLine,
};

const BaseKind = std.meta.Tag(AnyOfMember);

pub const WaitCondition = union(enum) {
    process_exits: ProcessExits,
    file_exists: FileExists,
    file_line: FileLine,
    any_of: []const AnyOfMember,
};

pub const WaitArgs = struct {
    condition: WaitCondition,
    timeout_s: f64,
};

pub const ObservedFileLine = struct {
    line: []const u8,
    offset: u64,
    /// `line` was not valid UTF-8 and has U+FFFD in place of each invalid sequence (`mcp.jsonText`).
    /// A character cut in half by the 1 MiB line bound is dropped, not replaced.
    lossy: bool = false,
};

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
    /// `file_exists`/`file_line` only: this condition's watch descriptor on the call's one
    /// `Watcher`, or -1 when inotify could not be established for it (a `/mnt/` path, or a failed
    /// `inotify_init1`/`inotify_add_watch`) -- that case falls back to the fixed-interval poll for
    /// THIS condition only, never for the whole `wait` call.
    wd: i32 = -1,

    /// `file_line` only: the next unread byte offset (starts at `from`).
    scan_pos: u64 = 0,
    /// `file_line` only: the inode last read, to notice a file replaced under the same name.
    inode: ?std.posix.ino_t = null,
    /// `file_line` only: the unterminated line read so far (at most `max_line_bytes`).
    partial: std.ArrayList(u8) = .empty,
    /// `file_line` only: the last evaluation stopped at `max_scan_bytes_per_eval` with bytes left.
    backlog: bool = false,

    fn deinit(self: *Cond, gpa: Allocator) void {
        if (self.kind == .process_exits and self.pidfd >= 0) _ = linux.close(self.pidfd);
        if (self.regex) |*r| r.deinit(gpa);
        self.partial.deinit(gpa);
    }
};

/// The ONE inotify instance a `wait` call uses for all of its file conditions (A26).
const Watcher = struct {
    fd: std.posix.fd_t = -1,
    init_failed: bool = false,

    fn deinit(self: *Watcher) void {
        if (self.fd >= 0) _ = linux.close(self.fd);
    }

    /// Adds a watch on `path`'s PARENT DIRECTORY (never the file itself: watching the parent is what
    /// lets `file_line` wake on a file that does not exist yet, and a directory watch delivers
    /// CREATE/MODIFY/CLOSE_WRITE for the entries inside it). `IN.MASK_ADD` merges `mask` into an
    /// existing watch on the same directory (two conditions in one directory share one watch
    /// descriptor) rather than replacing the first condition's mask. Returns -1 -- "this condition
    /// falls back to fixed-interval polling" -- for a `/mnt/` path (DrvFs, never even attempted) or
    /// when the instance or the watch cannot be created. The instance is created lazily, on the
    /// first watch, so a wait with no file condition opens none.
    fn add(self: *Watcher, gpa: Allocator, path: []const u8, mask: u32) i32 {
        if (std.mem.startsWith(u8, path, "/mnt/")) return -1;
        const dir = std.fs.path.dirname(path) orelse return -1;
        if (self.fd < 0) {
            if (self.init_failed) return -1;
            const rc_init = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
            if (std.posix.errno(rc_init) != .SUCCESS) {
                self.init_failed = true;
                return -1;
            }
            self.fd = @intCast(rc_init);
        }
        const dir_z = gpa.dupeZ(u8, dir) catch return -1;
        defer gpa.free(dir_z);
        const rc_watch = linux.inotify_add_watch(self.fd, dir_z.ptr, mask | linux.IN.MASK_ADD);
        if (std.posix.errno(rc_watch) != .SUCCESS) return -1;
        return @intCast(rc_watch);
    }

    /// Reads every pending event (non-blocking) so the fd's readiness clears -- `poll()` is
    /// level-triggered -- recording each event's watch descriptor in `fired`. The event names are
    /// not inspected: `evalOnce` re-verifies real filesystem state, so an event for an unrelated
    /// entry in a watched directory costs one extra recheck, never a missed or false match.
    fn drain(self: *Watcher, fired: *std.ArrayList(i32), gpa: Allocator) void {
        if (self.fd < 0) return;
        var buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
        while (true) {
            const n = std.posix.read(self.fd, &buf) catch return;
            if (n == 0) return;
            var off: usize = 0;
            while (off + @sizeOf(linux.inotify_event) <= n) {
                // Fields read by offset, not through a cast pointer: no alignment is assumed of
                // where one variable-length event ends and the next begins.
                const wd = std.mem.readInt(i32, buf[off..][0..4], native_endian);
                const name_len = std.mem.readInt(u32, buf[off + 12 ..][0..4], native_endian);
                fired.append(gpa, wd) catch {};
                off += @sizeOf(linux.inotify_event) + name_len;
            }
        }
    }
};

const BuildResult = union(enum) { ok: Cond, refused: []const u8 };

fn buildCond(gpa: Allocator, io: Io, watcher: *Watcher, member: AnyOfMember) !BuildResult {
    switch (member) {
        .process_exits => |pe| {
            const p = pe.pid;
            const fd = proc.openPidfd(p) catch |e| switch (e) {
                error.NoSuchProcess => return .{ .refused = "refused: no such process; it may already have exited" },
                else => return e,
            };
            if (pe.start_time) |want| {
                const actual = (try proc.startTime(gpa, io, p)) orelse {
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
        .file_exists => |fe| {
            const p = fe.path;
            if (!std.fs.path.isAbsolute(p)) return .{ .refused = "refused: path must be absolute" };
            const wd = watcher.add(gpa, p, linux.IN.CREATE | linux.IN.MOVED_TO);
            return .{ .ok = .{ .kind = .file_exists, .path = p, .wd = wd } };
        },
        .file_line => |fl| {
            const p = fl.path;
            if (!std.fs.path.isAbsolute(p)) return .{ .refused = "refused: path must be absolute" };
            if ((fl.contains != null) == (fl.regex != null)) return .{ .refused = "file_line requires exactly one of `contains` or `regex`" };

            var compiled: ?rx.Regex = null;
            if (fl.regex) |pat| {
                compiled = rx.compile(gpa, pat) catch |e| switch (e) {
                    error.OutOfMemory => return e,
                    else => return .{ .refused = "refused: invalid regex -- edt's regex subset refuses groups, alternation and {m,n} rather than mis-parse them" },
                };
            }
            // The inode is recorded now, with `from: end`'s size, so a replacement of the file
            // before the first evaluation is still noticed.
            const st: ?Io.File.Stat = Io.Dir.cwd().statFile(io, p, .{ .follow_symlinks = true }) catch null;
            const start_offset: u64 = switch (fl.from) {
                .start => 0,
                .offset => |off| off,
                .end => if (st) |s| s.size else 0,
            };
            const wd = watcher.add(gpa, p, linux.IN.CREATE | linux.IN.MOVED_TO | linux.IN.MODIFY | linux.IN.CLOSE_WRITE);
            return .{ .ok = .{ .kind = .file_line, .path = p, .contains = fl.contains, .regex = compiled, .scan_pos = start_offset, .inode = if (st) |s| s.inode else null, .wd = wd } };
        },
    }
}

const Hit = union(enum) {
    process_exited,
    file_exists,
    file_line: ObservedFileLine,
};

const zero_timeout: Io.Timeout = .{ .duration = .{ .raw = .zero, .clock = .awake } };

fn lineMatches(cond: *const Cond, line: []const u8) bool {
    if (cond.contains) |c| return std.mem.indexOf(u8, line, c) != null;
    if (cond.regex) |r| return rx.find(r, line, 0) != null;
    return false;
}

/// Appends to the carried partial line, keeping at most `max_line_bytes` of it.
fn appendPartial(gpa: Allocator, cond: *Cond, bytes: []const u8) !void {
    const room = max_line_bytes -| cond.partial.items.len;
    try cond.partial.appendSlice(gpa, bytes[0..@min(room, bytes.len)]);
}

/// One non-blocking evaluation attempt. `null` means "not yet satisfied" -- the caller's `poll()`
/// loop tries again once something wakes it (an fd of ITS OWN or another condition's, or the
/// fixed-interval tick). The call's shared inotify fd is drained by the loop, not here.
fn evalOnce(gpa: Allocator, io: Io, cond: *Cond) !?Hit {
    switch (cond.kind) {
        .process_exits => {
            if (try proc.pollPidfd(io, cond.pidfd, zero_timeout)) return .process_exited;
            return null;
        },
        .file_exists => {
            _ = Io.Dir.cwd().statFile(io, cond.path, .{ .follow_symlinks = true }) catch return null;
            return .file_exists;
        },
        .file_line => {
            cond.backlog = false;
            var f = Io.Dir.cwd().openFile(io, cond.path, .{}) catch return null;
            defer f.close(io);
            const st = f.stat(io) catch return null;
            // Truncated below what was scanned, or a different file under the same name: the
            // content that offset described is gone, so the whole new file is unseen (A25).
            if (st.size < cond.scan_pos or (cond.inode != null and cond.inode.? != st.inode)) {
                cond.scan_pos = 0;
                cond.partial.clearRetainingCapacity();
            }
            cond.inode = st.inode;

            var buf: [16 * 1024]u8 = undefined;
            var scanned: u64 = 0;
            while (scanned < max_scan_bytes_per_eval) {
                const n = f.readPositional(io, &.{&buf}, cond.scan_pos) catch return null;
                if (n == 0) return null;
                const chunk = buf[0..n];
                var line_start: usize = 0;
                while (std.mem.indexOfScalarPos(u8, chunk, line_start, '\n')) |nl| {
                    const seg = chunk[line_start..nl];
                    const line: []const u8 = if (cond.partial.items.len == 0) seg[0..@min(seg.len, max_line_bytes)] else blk: {
                        try appendPartial(gpa, cond, seg);
                        break :blk cond.partial.items;
                    };
                    if (lineMatches(cond, line)) {
                        const whole = if (line.len >= max_line_bytes) mcp.utf8CutTail(line) else line;
                        return .{ .file_line = .{ .line = try gpa.dupe(u8, whole), .offset = cond.scan_pos + nl + 1 } };
                    }
                    cond.partial.clearRetainingCapacity();
                    line_start = nl + 1;
                }
                try appendPartial(gpa, cond, chunk[line_start..]);
                cond.scan_pos += n;
                scanned += n;
            }
            cond.backlog = true;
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

    var watcher: Watcher = .{};
    defer watcher.deinit();

    var entries: std.ArrayList(Entry) = .empty;
    errdefer {
        for (entries.items) |*e| e.cond.deinit(gpa);
        entries.deinit(gpa);
    }

    // A lone condition is a one-member list, so every condition is built the same way.
    var single: [1]AnyOfMember = undefined;
    const members: []const AnyOfMember = switch (args.condition) {
        .any_of => |list| blk: {
            if (list.len == 0) return .{ .refused = refused("any_of requires at least one member") };
            if (list.len > max_any_of_members) return .{ .refused = refused("any_of accepts at most 16 members") };
            break :blk list;
        },
        .process_exits => |pe| blk: {
            single[0] = .{ .process_exits = pe };
            break :blk &single;
        },
        .file_exists => |fe| blk: {
            single[0] = .{ .file_exists = fe };
            break :blk &single;
        },
        .file_line => |fl| blk: {
            single[0] = .{ .file_line = fl };
            break :blk &single;
        },
    };
    for (members) |m| {
        switch (try buildCond(gpa, io, &watcher, m)) {
            .refused => |txt| {
                for (entries.items) |*e| e.cond.deinit(gpa);
                entries.deinit(gpa);
                return .{ .refused = refused(txt) };
            },
            .ok => |c| try entries.append(gpa, .{ .name = @tagName(m), .cond = c }),
        }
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

    // Every pidfd plus the call's ONE inotify fd, polled together in one syscall. `max_any_of_members`
    // bounds the pidfds, so every fd a condition has fits; a condition with no fd of its own
    // (inotify unavailable for it) is re-checked on every fallback tick instead, without blocking
    // the others from waking early on their own fds.
    var pollfds: [max_any_of_members + 1]std.posix.pollfd = undefined;
    var poll_entry: [max_any_of_members + 1]?usize = undefined; // null: the shared inotify fd
    var poll_len: usize = 0;
    var any_fallback = false;
    var any_watch = false;
    for (owned, 0..) |*e, i| switch (e.cond.kind) {
        .process_exits => {
            pollfds[poll_len] = .{ .fd = e.cond.pidfd, .events = std.posix.POLL.IN, .revents = 0 };
            poll_entry[poll_len] = i;
            poll_len += 1;
        },
        .file_exists, .file_line => if (e.cond.wd >= 0) {
            any_watch = true;
        } else {
            any_fallback = true;
        },
    };
    if (any_watch) {
        pollfds[poll_len] = .{ .fd = watcher.fd, .events = std.posix.POLL.IN, .revents = 0 };
        poll_entry[poll_len] = null;
        poll_len += 1;
    }

    var fired_wds: std.ArrayList(i32) = .empty;
    defer fired_wds.deinit(gpa);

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
        for (owned) |*e| if (e.cond.backlog) {
            bound_ms = 0; // unread bytes are already waiting: re-evaluate without blocking
        };
        const bound: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(bound_ms), .clock = .awake } };

        var woke_by_own_fd = [_]bool{false} ** (max_any_of_members + 1);
        fired_wds.clearRetainingCapacity();
        if (poll_len > 0) {
            for (pollfds[0..poll_len]) |*pfd| pfd.revents = 0;
            const ready = proc.pollDeadline(io, pollfds[0..poll_len], bound) catch 0;
            if (ready > 0) {
                for (pollfds[0..poll_len], 0..) |pfd, slot| {
                    if (pfd.revents != 0) woke_by_own_fd[slot] = true;
                }
            }
            // Drained every pass, whether or not poll saw it: level-triggered readiness would
            // otherwise spin the loop.
            watcher.drain(&fired_wds, gpa);
        } else {
            Io.sleep(io, .fromMilliseconds(bound_ms), .awake) catch {};
        }

        for (owned, 0..) |*e, i| {
            if (try evalOnce(gpa, io, &e.cond)) |hit| {
                var mode: []const u8 = "poll";
                switch (e.cond.kind) {
                    .process_exits => for (poll_entry[0..poll_len], 0..) |entry_idx, slot| {
                        if (entry_idx == i and woke_by_own_fd[slot]) mode = "pidfd";
                    },
                    .file_exists, .file_line => if (e.cond.wd >= 0 and std.mem.indexOfScalar(i32, fired_wds.items, e.cond.wd) != null) {
                        mode = "inotify";
                    },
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
        .condition = .{ .process_exits = .{ .pid = 2_000_000_000 } },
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
        .condition = .{ .process_exits = .{ .pid = pid } },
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
        .condition = .{ .process_exits = .{ .pid = pid } },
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
        .condition = .{ .file_exists = .{ .path = file_path } },
        .timeout_s = 0.15,
    }, null);
    try testing.expect(not_yet == .ok);
    try testing.expect(not_yet.ok.timed_out);

    try tmp.dir.writeFile(io, .{ .sub_path = "marker", .data = "x" });
    const now_there = try wait(gpa, io, arena, .{
        .condition = .{ .file_exists = .{ .path = file_path } },
        .timeout_s = 1.0,
    }, null);
    try testing.expect(now_there == .ok);
    try testing.expect(now_there.ok.satisfied);
}

test "01M2JST7B: wait's observed file_line is a lossy JSON string for a Latin-1 line; a UTF-8 line and a line the 1 MiB bound cut mid-character are not lossy" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel: mcp.Cancel = .{};

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const long = try gpa.alloc(u8, max_line_bytes + 3);
    defer gpa.free(long);
    @memset(long[0 .. max_line_bytes - 1], 'L');
    @memcpy(long[max_line_bytes - 1 ..], "\xe2\x82\xac\n"); // the bound falls after the euro sign's first byte
    try tmp.dir.writeFile(io, .{ .sub_path = "log.txt", .data = "PASS caf\xe9\nOK caf\xc3\xa9\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "long.txt", .data = long });
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const log_path = try std.fs.path.join(gpa, &.{ dir_path, "log.txt" });
    defer gpa.free(log_path);
    const long_path = try std.fs.path.join(gpa, &.{ dir_path, "long.txt" });
    defer gpa.free(long_path);

    const Observe = struct {
        fn line(a: Allocator, g: Allocator, i: Io, c: *mcp.Cancel, path: []const u8, contains: []const u8) !std.json.Value {
            const out = waitHandler({}, g, i, a, .{ .condition = .{ .file_line = .{ .path = path, .contains = contains, .from = .start } }, .timeout_s = 2.0 }, c);
            try testing.expect(!out.is_error);
            const v = try std.json.parseFromSliceLeaky(std.json.Value, a, out.text, .{});
            return v.object.get("observed").?.object.get("file_line").?;
        }
    };

    const latin = try Observe.line(arena, gpa, io, &cancel, log_path, "PASS");
    try testing.expectEqualStrings("PASS caf\u{FFFD}", latin.object.get("line").?.string);
    try testing.expect(latin.object.get("lossy").?.bool);

    const utf8 = try Observe.line(arena, gpa, io, &cancel, log_path, "OK");
    try testing.expectEqualStrings("OK caf\xc3\xa9", utf8.object.get("line").?.string);
    try testing.expect(!utf8.object.get("lossy").?.bool);

    const cut = try Observe.line(arena, gpa, io, &cancel, long_path, "LLL");
    try testing.expectEqual(max_line_bytes - 1, cut.object.get("line").?.string.len);
    try testing.expect(!cut.object.get("lossy").?.bool);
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
        .condition = .{ .file_line = .{ .path = file_path, .contains = "PASS", .from = .end } },
        .timeout_s = 0.2,
    }, null);
    try testing.expect(from_end == .ok);
    try testing.expect(from_end.ok.timed_out); // the stale line must NOT satisfy it

    const from_start = try wait(gpa, io, arena, .{
        .condition = .{ .file_line = .{ .path = file_path, .contains = "PASS", .from = .start } },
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
        .condition = .{ .file_line = .{ .path = file_path, .contains = "hello", .from = .start } },
        .timeout_s = 1.0,
    }, null);
    try testing.expect(first == .ok);
    try testing.expect(first.ok.satisfied);
    const off = first.ok.observed.file_line.?.offset;
    try testing.expectEqual(@as(u64, "hello world\n".len), off);

    // Second wait, passed that exact offset, on the SAME unchanged file: must NOT re-match.
    const second = try wait(gpa, io, arena, .{
        .condition = .{ .file_line = .{ .path = file_path, .contains = "hello", .from = .{ .offset = off } } },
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
        .condition = .{ .any_of = &.{
            .{ .file_line = .{ .path = file_path, .contains = "PASS", .from = .start } },
            .{ .process_exits = .{ .pid = pid } },
        } },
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
        .condition = .{ .any_of = &.{
            .{ .file_line = .{ .path = file_path, .contains = "PASS", .from = .start } },
            .{ .process_exits = .{ .pid = pid } },
        } },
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
        .condition = .{ .file_exists = .{ .path = "/nonexistent-xyz" } },
        .timeout_s = 901,
    }, null);
    try testing.expect(too_long == .refused);

    const negative = try wait(gpa, io, arena, .{
        .condition = .{ .file_exists = .{ .path = "/nonexistent-xyz" } },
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
        .condition = .{ .file_line = .{ .path = "relative.txt", .contains = "x", .from = .start } },
        .timeout_s = 0.1,
    }, null);
    try testing.expect(rel == .refused);

    const neither = try wait(gpa, io, arena, .{
        .condition = .{ .file_line = .{ .path = "/tmp/x", .from = .start } },
        .timeout_s = 0.1,
    }, null);
    try testing.expect(neither == .refused);

    const both = try wait(gpa, io, arena, .{
        .condition = .{ .file_line = .{ .path = "/tmp/x", .contains = "a", .regex = "b", .from = .start } },
        .timeout_s = 0.1,
    }, null);
    try testing.expect(both == .refused);
}

test "wait args on the wire: each condition's own fields are required by the schema AND the parser (pid, path, from), in docs/server.md's notation" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The schema: `condition` is a oneOf, and each payload requires exactly its own condition's
    // fields -- a flat struct of every condition's fields could only advertise them all optional.
    const schema = try std.json.parseFromSliceLeaky(std.json.Value, arena, tool_table[0].schema, .{});
    const forms = schema.object.get("properties").?.object.get("condition").?.object.get("oneOf").?.array.items;
    const Want = struct { tag: []const u8, required: []const []const u8 };
    const wants = [_]Want{
        .{ .tag = "process_exits", .required = &.{"pid"} },
        .{ .tag = "file_exists", .required = &.{"path"} },
        .{ .tag = "file_line", .required = &.{ "path", "from" } },
    };
    for (wants, forms[0..3]) |want, form| {
        const payload = form.object.get("properties").?.object.get(want.tag).?.object;
        const req = payload.get("required").?.array.items;
        try testing.expectEqual(want.required.len, req.len);
        for (want.required, req) |w, r| try testing.expectEqualStrings(w, r.string);
    }

    const Case = struct { json: []const u8, err: []const u8 };
    const refusals = [_]Case{
        .{ .json = "{\"condition\":{\"process_exits\":{}},\"timeout_s\":1}", .err = "condition.process_exits.pid: missing required field" },
        .{ .json = "{\"condition\":{\"file_line\":{\"path\":\"/x\",\"contains\":\"a\"}},\"timeout_s\":1}", .err = "condition.file_line.from: missing required field" },
        .{ .json = "{\"condition\":{\"kind\":\"file_exists\",\"path\":\"/x\"},\"timeout_s\":1}", .err = "condition: expected exactly one variant key, one of \"process_exits\", \"file_exists\", \"file_line\", \"any_of\", got 2 keys" },
        .{ .json = "{\"condition\":{\"file_line\":{\"path\":\"/x\",\"contains\":\"a\",\"from\":{\"kind\":\"end\"}}},\"timeout_s\":1}", .err = "condition.file_line.from.kind: unknown variant tag; expected one of \"offset\"" },
        .{ .json = "{\"condition\":{\"any_of\":[{\"any_of\":[]}]},\"timeout_s\":1}", .err = "condition.any_of[0].any_of: unknown variant tag; expected one of \"process_exits\", \"file_exists\", \"file_line\"" },
    };
    for (refusals) |c| {
        const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, c.json, .{});
        switch (try mcp.parseArgsStrict(WaitArgs, arena, v)) {
            .ok => return error.TestUnexpectedResult,
            .err => |msg| try testing.expectEqualStrings(c.err, msg),
        }
    }

    // Paired positive: every form at once.
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"condition\":{\"any_of\":[{\"file_line\":{\"path\":\"/x\",\"regex\":\"a\",\"from\":{\"offset\":3}}},{\"file_exists\":{\"path\":\"/y\"}},{\"process_exits\":{\"pid\":1,\"start_time\":null}}]},\"timeout_s\":1}", .{});
    const args = switch (try mcp.parseArgsStrict(WaitArgs, arena, v)) {
        .ok => |a| a,
        .err => |msg| {
            std.debug.print("unexpected refusal: {s}\n", .{msg});
            return error.TestUnexpectedResult;
        },
    };
    const members = args.condition.any_of;
    try testing.expectEqual(@as(usize, 3), members.len);
    try testing.expectEqual(@as(u64, 3), members[0].file_line.from.offset);
    try testing.expectEqualStrings("a", members[0].file_line.regex.?);
    try testing.expectEqualStrings("/y", members[1].file_exists.path);
    try testing.expectEqual(@as(i32, 1), members[2].process_exits.pid);
    const end = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"condition\":{\"file_line\":{\"path\":\"/x\",\"contains\":\"a\",\"from\":\"end\"}},\"timeout_s\":1}", .{});
    try testing.expect((try mcp.parseArgsStrict(WaitArgs, arena, end)).ok.condition.file_line.from == .end);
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
        .condition = .{ .file_line = .{ .path = file_path, .regex = "count=[0-9]+", .from = .start } },
        .timeout_s = 1.0,
    }, null);
    try testing.expect(matched == .ok);
    try testing.expect(matched.ok.satisfied);

    const bad_pattern = try wait(gpa, io, arena, .{
        .condition = .{ .file_line = .{ .path = file_path, .regex = "(grouped)+", .from = .start } },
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
        .condition = .{ .any_of = &.{} },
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
        .condition = .{ .file_line = .{ .path = file_path, .contains = "PASS", .from = .start } },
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
        .condition = .{ .file_exists = .{ .path = file_path } },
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
        .condition = .{ .any_of = &.{
            .{ .file_line = .{ .path = file_path, .contains = "PASS", .from = .start } },
            .{ .process_exits = .{ .pid = pid } },
        } },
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
        .condition = .{ .file_line = .{ .path = file_path, .contains = "PASS", .from = .start } },
        .timeout_s = 5.0,
    }, null);
    try testing.expect(result == .ok);
    try testing.expect(result.ok.satisfied);
    try testing.expectEqualStrings("poll", result.ok.mode.?); // /mnt/ never even attempts inotify
    _ = try proc.waitDeadline(&writer, io, .none); // reap
}

test "Watcher.add: refuses a /mnt/ path outright, without ever creating an inotify instance" {
    const gpa = testing.allocator;
    var w: Watcher = .{};
    defer w.deinit();
    try testing.expectEqual(@as(i32, -1), w.add(gpa, "/mnt/c/whatever/path", linux.IN.CREATE));
    try testing.expectEqual(@as(std.posix.fd_t, -1), w.fd);
}

/// Absolute path of `name` inside `tmp` (caller-owned).
fn tmpPath(gpa: Allocator, io: Io, tmp: *testing.TmpDir, name: []const u8) ![]const u8 {
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    return std.fs.path.join(gpa, &.{ dir_path, name });
}

const WaitThread = struct {
    args: WaitArgs,
    result: ?Outcome(WaitResult) = null,
    arena_state: std.heap.ArenaAllocator,

    fn run(self: *WaitThread) void {
        self.result = wait(testing.allocator, testing.io, self.arena_state.allocator(), self.args, null) catch null;
    }
};

test "wait: file_line sees a line appended past 64 MiB -- no whole-file cap (A25)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(gpa, io, &tmp, "big.log");
    defer gpa.free(path);

    // A sparse 70 MiB file ending in a newline: the earlier 64 MiB whole-file read could never
    // reach an offset `from: end` recorded past its cap.
    const size: u64 = 70 << 20;
    {
        var f = try tmp.dir.createFile(io, "big.log", .{});
        defer f.close(io);
        try f.writePositionalAll(io, "\n", size - 1);
    }

    var t: WaitThread = .{ .args = .{
        .condition = .{ .file_line = .{ .path = path, .contains = "PASS", .from = .end } },
        .timeout_s = 10,
    }, .arena_state = .init(gpa) };
    defer t.arena_state.deinit();
    const th = try std.Thread.spawn(.{}, WaitThread.run, .{&t});
    try Io.sleep(io, .fromMilliseconds(300), .awake);
    {
        var f = try tmp.dir.openFile(io, "big.log", .{ .mode = .read_write });
        defer f.close(io);
        try f.writePositionalAll(io, "PASS\n", size);
    }
    th.join();

    const r = t.result.?;
    try testing.expect(r == .ok);
    try testing.expect(r.ok.satisfied);
    try testing.expectEqualStrings("PASS", r.ok.observed.file_line.?.line);
    try testing.expectEqual(size + 5, r.ok.observed.file_line.?.offset);
}

test "wait: file_line after a truncate-and-rewrite sees the new content from byte 0 (A25)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(gpa, io, &tmp, "gate.log");
    defer gpa.free(path);
    try tmp.dir.writeFile(io, .{ .sub_path = "gate.log", .data = "previous run line one\nprevious run PASS\nprevious run line three\n" });

    var t: WaitThread = .{ .args = .{
        .condition = .{ .file_line = .{ .path = path, .contains = "PASS", .from = .end } },
        .timeout_s = 10,
    }, .arena_state = .init(gpa) };
    defer t.arena_state.deinit();
    const th = try std.Thread.spawn(.{}, WaitThread.run, .{&t});
    try Io.sleep(io, .fromMilliseconds(300), .awake);
    // `make gate > gate.log`: same inode, truncated, and the new run is shorter than the old offset.
    try tmp.dir.writeFile(io, .{ .sub_path = "gate.log", .data = "new PASS\n" });
    th.join();

    const r = t.result.?;
    try testing.expect(r == .ok);
    try testing.expect(r.ok.satisfied);
    try testing.expectEqualStrings("new PASS", r.ok.observed.file_line.?.line);
    try testing.expectEqual(@as(u64, 9), r.ok.observed.file_line.?.offset);
}

test "wait: file_line on a file replaced by rename (a new inode, LONGER than the old offset) rescans it from byte 0 (A25)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(gpa, io, &tmp, "run.log");
    defer gpa.free(path);
    try tmp.dir.writeFile(io, .{ .sub_path = "run.log", .data = "old\n" });

    var t: WaitThread = .{ .args = .{
        .condition = .{ .file_line = .{ .path = path, .contains = "PASS", .from = .end } },
        .timeout_s = 10,
    }, .arena_state = .init(gpa) };
    defer t.arena_state.deinit();
    const th = try std.Thread.spawn(.{}, WaitThread.run, .{&t});
    try Io.sleep(io, .fromMilliseconds(300), .awake);
    // The match sits BEFORE the old 4-byte offset, in a file larger than it: only an inode check
    // (not a size check) can tell this is new content.
    try tmp.dir.writeFile(io, .{ .sub_path = "run.log.new", .data = "PASS\nand a good deal more after it\n" });
    try tmp.dir.rename("run.log.new", tmp.dir, "run.log", io);
    th.join();

    const r = t.result.?;
    try testing.expect(r == .ok);
    try testing.expect(r.ok.satisfied);
    try testing.expectEqual(@as(u64, 5), r.ok.observed.file_line.?.offset);
}

test "wait: file_line joins a line written in two pieces, and only a complete line matches" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(gpa, io, &tmp, "pieces.log");
    defer gpa.free(path);
    try tmp.dir.writeFile(io, .{ .sub_path = "pieces.log", .data = "first\nPA" });

    var t: WaitThread = .{ .args = .{
        .condition = .{ .file_line = .{ .path = path, .contains = "PASS", .from = .start } },
        .timeout_s = 10,
    }, .arena_state = .init(gpa) };
    defer t.arena_state.deinit();
    const th = try std.Thread.spawn(.{}, WaitThread.run, .{&t});
    try Io.sleep(io, .fromMilliseconds(200), .awake);
    {
        var f = try tmp.dir.openFile(io, "pieces.log", .{ .mode = .read_write });
        defer f.close(io);
        try f.writePositionalAll(io, "SS", 8); // "PASS" but still unterminated
    }
    try Io.sleep(io, .fromMilliseconds(200), .awake);
    try testing.expect(t.result == null); // an incomplete line never satisfies
    {
        var f = try tmp.dir.openFile(io, "pieces.log", .{ .mode = .read_write });
        defer f.close(io);
        try f.writePositionalAll(io, " ok\n", 10);
    }
    th.join();

    const r = t.result.?;
    try testing.expect(r == .ok);
    try testing.expectEqualStrings("PASS ok", r.ok.observed.file_line.?.line);
    try testing.expectEqual(@as(u64, 14), r.ok.observed.file_line.?.offset);
}

fn countInotifyInstances(io: Io) !usize {
    var dir = try Io.Dir.openDirAbsolute(io, "/proc/self/fd", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var n: usize = 0;
    var buf: [256]u8 = undefined;
    while (try it.next(io)) |entry| {
        const len = dir.readLink(io, entry.name, &buf) catch continue;
        if (std.mem.eql(u8, buf[0..len], "anon_inode:inotify")) n += 1;
    }
    return n;
}

test "wait: an any_of of several file conditions holds ONE inotify instance, not one per member (A26)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var members: [6]AnyOfMember = undefined;
    var paths: [6][]const u8 = undefined;
    for (0..6) |i| {
        const dir_name = try std.fmt.allocPrint(gpa, "d{d}", .{i});
        defer gpa.free(dir_name);
        try tmp.dir.createDirPath(io, dir_name);
        const rel = try std.fmt.allocPrint(gpa, "d{d}/ready", .{i});
        defer gpa.free(rel);
        paths[i] = try tmpPath(gpa, io, &tmp, rel);
        members[i] = if (i % 2 == 0) .{ .file_exists = .{ .path = paths[i] } } else .{ .file_line = .{ .path = paths[i], .contains = "PASS", .from = .start } };
    }
    defer for (paths) |p| gpa.free(p);

    const before = try countInotifyInstances(io);
    var t: WaitThread = .{ .args = .{ .condition = .{ .any_of = &members }, .timeout_s = 10 }, .arena_state = .init(gpa) };
    defer t.arena_state.deinit();
    const th = try std.Thread.spawn(.{}, WaitThread.run, .{&t});
    try Io.sleep(io, .fromMilliseconds(300), .awake);
    const during = try countInotifyInstances(io);
    // Satisfy member 5 (a file_line in its own directory): the event must be attributed to it.
    try tmp.dir.writeFile(io, .{ .sub_path = "d5/ready", .data = "PASS\n" });
    th.join();

    try testing.expectEqual(before + 1, during);
    const r = t.result.?;
    try testing.expect(r == .ok);
    try testing.expect(r.ok.satisfied);
    try testing.expectEqualStrings("file_line", r.ok.which.?);
    try testing.expectEqualStrings("inotify", r.ok.mode.?);
    try testing.expectEqual(before, try countInotifyInstances(io)); // and it is closed afterwards
}

test "wait: any_of accepts max_any_of_members members and refuses one more (A26)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "exists", .data = "" });
    const path = try tmpPath(gpa, io, &tmp, "exists");
    defer gpa.free(path);

    var members: [max_any_of_members + 1]AnyOfMember = undefined;
    for (&members) |*m| m.* = .{ .file_exists = .{ .path = path } };

    const at_cap = try wait(gpa, io, arena, .{ .condition = .{ .any_of = members[0..max_any_of_members] }, .timeout_s = 1 }, null);
    try testing.expect(at_cap == .ok);
    try testing.expect(at_cap.ok.satisfied);

    const over = try wait(gpa, io, arena, .{ .condition = .{ .any_of = &members }, .timeout_s = 1 }, null);
    try testing.expect(over == .refused);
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
        .condition = .{ .file_exists = .{ .path = never } },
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
        .condition = .{ .file_exists = .{ .path = never } },
        .timeout_s = 0.3,
    }, &idle);
    try testing.expect(bounded == .ok);
    try testing.expect(!bounded.ok.cancelled);
    try testing.expect(bounded.ok.timed_out);
}
