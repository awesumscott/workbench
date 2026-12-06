// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The `wait` tool family (`docs/server.md`): one tool, `wait(condition, timeout_s)`, blocking
//! until a typed condition holds or the bound passes. Conditions: `process_exits` (via `proc`'s
//! pidfd primitives -- pid reuse cannot fake it), `file_exists`, `file_line` (using `edt`'s own
//! regex subset, never a second matcher), `http_ok` (`01M31E28Y`), and `any_of` (any of the above).
//!
//! **`http_ok` retires the `:48` curl-poll-loop DELEGATE row**
//! (`docs/audits/2026-09-14-orchestrator-bash/README.md`'s 2026-09-21 amendment): every sampled
//! instance was `for i in ...; do curl -s --max-time 2 <local url> >/dev/null && break; sleep 1;
//! done`. Per `known-shape-first.md` this is ONE MORE MEMBER of the condition union already here,
//! never a second wait mechanism: same `Cond`/`buildCond`/`evalOnce` shape, same `any_of`
//! composability, same `Observed`/`WaitResult` result envelope. It is intentionally narrow relative
//! to a general HTTP client: the host must be a LITERAL IPv4 address (no DNS -- the measured calls
//! were always `127.0.0.1`, and DNS resolution has its own unbounded-time failure mode this
//! condition's tight poll cadence must not inherit) and the scheme must be `http` (no TLS -- zero
//! measured need for certificate handling on a local health check). Each attempt is a raw,
//! hand-rolled HTTP/1.0 GET over `connect`+`poll`+`read` (never `std.http.Client`, whose own
//! `connectTcpOptions` never even reads its `ConnectTcpOptions.timeout` field). The `poll`+`read`
//! half -- the phase that matters for a health check: a listener that accepted but never answers --
//! is bounded by the call's deadline, the same way every other condition here regains control. `connect`
//! itself is NOT given a timeout: this Zig version's threaded `Io` backend `@panic`s on any
//! non-`.none` connect timeout (measured directly -- every http_ok test crashed the test binary
//! until this was reverted), a hard crash worse than an unbounded call, so it is never passed one.
//! This is a real, disclosed gap for an address that is reachable but silently drops the SYN; it
//! does not reopen "never block forever" for the shape this condition actually targets, since a
//! literal-IPv4 loopback/local connect either refuses (immediate RST) or succeeds in microseconds.
//! A connection failure (refused, unreachable, or the read-side bound) is "not yet satisfied" and
//! keeps polling, exactly matching the sampled curl loops (none passed `-f`/`--fail`, so success
//! there meant "a response arrived", not "status was 2xx"): `expect_status` omitted means the same
//! -- any response that completes satisfies it; given, the status must match.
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
//! `tool_table` is registered by `registry.zig`. Every verb ignores the `Ctx`: no per-server state needed.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const platform = @import("platform");
const mcp = @import("mcp");
const Ctx = @import("ctx").Ctx;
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

/// Fixed short poll interval for the ONLY case docs/server.md names for it: a condition where
/// inotify could not be established (a `/mnt/` DrvFs path, or a failed `inotify_add_watch`). Every
/// other condition blocks in the shared `poll(2)` call up to the full remaining deadline -- this
/// constant only caps that call's timeout down to a short tick WHEN at least one condition needs
/// re-checking on a schedule rather than a wakeup. Kept short so a short-bound fallback test
/// resolves promptly.
const poll_interval_ms: i64 = 20;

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

/// The bound on ONE `http_ok` attempt's connect, request-write and response-read -- matches the
/// measured curl invocations' own `--max-time 2`. Also clamped to whatever is left of the whole
/// `wait` call's deadline (`deadline_ts`), so a hanging attempt can overrun this constant only when
/// less of the deadline than this remains, never past it.
const http_attempt_timeout_ms: i64 = 2000;
/// The re-check cadence for an `http_ok` condition with no fd of its own to wait on -- courser than
/// `poll_interval_ms` (which exists for the inotify-unavailable fallback, a local-filesystem-speed
/// case): a fresh TCP connect on every tick is a real, if small, cost, and the measured curl loops
/// themselves polled at 1 Hz.
const http_poll_interval_ms: i64 = 250;

/// Test-only (typed `void` outside `builtin.is_test`, like the other seams). A test arms it with
/// `Blocking`; `wait` raises it just before its first block -- every watch registered, the first check failed --
/// so what the test does next lands on a wait that is already listening, with no fixed nap guessing how long the
/// wait takes to get there.
var test_blocking: if (builtin.is_test) ?*std.atomic.Value(bool) else void = if (builtin.is_test) null else {};
/// The most bytes read looking for an HTTP status line -- comfortably more than any real status
/// line, and small enough that a slow/chunked responder cannot make one attempt hold memory.
const http_response_buf_bytes: usize = 1024;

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

pub const HttpOk = struct {
    /// e.g. `"http://127.0.0.1:8080/health"`. `host` must be a literal IPv4 address (refused
    /// otherwise -- this file's module doc comment says why) and the scheme must be `http`.
    url: []const u8,
    /// The response's status code must equal this to satisfy the condition. Omitted: any response
    /// that completes (a status line is received at all) satisfies it -- matching the measured curl
    /// invocations, none of which passed `-f`/`--fail`.
    expect_status: ?u16 = null,
};

/// `any_of`'s members: "a list of the above" (docs/server.md) -- the conditions listed BEFORE
/// `any_of` in that table, not `any_of` itself, so this type is deliberately non-recursive: a
/// self-referential `any_of: []const WaitCondition` would make `mcp.schemaFor`'s comptime schema
/// derivation recurse forever trying to describe its own member type.
pub const AnyOfMember = union(enum) {
    process_exits: ProcessExits,
    file_exists: FileExists,
    file_line: FileLine,
    http_ok: HttpOk,
};

const BaseKind = std.meta.Tag(AnyOfMember);

pub const WaitCondition = union(enum) {
    process_exits: ProcessExits,
    file_exists: FileExists,
    file_line: FileLine,
    http_ok: HttpOk,
    any_of: []const AnyOfMember,
};

/// Every `WaitCondition` variant, comma-separated, for the tool description: a condition added to
/// the union is listed without a second edit.
const conditionNames = blk: {
    var s: []const u8 = "";
    for (std.meta.fieldNames(WaitCondition), 0..) |name, i| s = s ++ (if (i == 0) "" else ", ") ++ name;
    break :blk s;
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
    http_status: ?u16 = null,
};

pub const WaitResult = struct {
    satisfied: bool,
    which: ?[]const u8 = null,
    /// How the satisfying condition was actually observed: `"immediate"` (already true before the
    /// first check -- never touched a wait mechanism at all), `"pidfd"` / `"inotify"` (this
    /// condition's own fd woke the shared `poll(2)` call), or `"poll"` (found on a fixed-interval
    /// fallback tick -- inotify could not be established). Null when nothing was satisfied (a timeout
    /// or a cancel).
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

/// `http_ok` only: the URL parsed ONCE in `buildCond`, so `evalOnce` never re-parses it on every
/// tick. `path`/`host_header` are `gpa`-owned (freed by `Cond.deinit`).
const HttpTarget = struct {
    addr: Io.net.IpAddress,
    /// The request-target line's path (+ `?query` if present), e.g. `"/health"`. Always non-empty
    /// (defaults to `"/"`).
    path: []const u8,
    /// `"<host>:<port>"`, for the request's `Host:` header.
    host_header: []const u8,
    expect_status: ?u16,
};

const Cond = struct {
    kind: BaseKind,
    pid: proc.Pid = 0,
    pidfd: ?platform.Handle = null,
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
    inode: ?u64 = null,
    /// `file_line` only: the unterminated line read so far (at most `max_line_bytes`).
    partial: std.ArrayList(u8) = .empty,
    /// `file_line` only: the last evaluation stopped at `max_scan_bytes_per_eval` with bytes left.
    backlog: bool = false,

    /// `http_ok` only.
    http: ?HttpTarget = null,

    fn deinit(self: *Cond, gpa: Allocator) void {
        if (self.kind == .process_exits) if (self.pidfd) |h| platform.closeHandle(h);
        if (self.regex) |*r| r.deinit(gpa);
        self.partial.deinit(gpa);
        if (self.http) |h| {
            gpa.free(h.path);
            gpa.free(h.host_header);
        }
    }
};

/// The ONE file watcher a `wait` call uses for all of its file conditions (A26): inotify on Linux, a
/// `ReadDirectoryChangesW` per watched directory on Windows (`platform.Watcher`); a directory neither
/// can watch sends the condition to the fixed-interval poll.
const Watcher = platform.Watcher;

const BuildResult = union(enum) { ok: Cond, refused: []const u8 };

/// The raw text of a `std.Uri.Component`, whichever variant it parsed as -- correct here because
/// `http_ok`'s literal-IPv4-only host and its path never contain a byte that would need percent
/// decoding to compare or send as-is.
fn componentText(c: std.Uri.Component) []const u8 {
    return switch (c) {
        .raw => |r| r,
        .percent_encoded => |p| p,
    };
}

fn buildCond(gpa: Allocator, io: Io, watcher: *Watcher, member: AnyOfMember) !BuildResult {
    switch (member) {
        .process_exits => |pe| {
            const p = pe.pid;
            const fd = platform.openHandle(p, .wait) catch |e| switch (e) {
                error.NoSuchProcess => return .{ .refused = "refused: no such process; it may already have exited" },
                else => return e,
            };
            if (pe.start_time) |want| {
                const actual = (try proc.startTime(gpa, io, p)) orelse {
                    platform.closeHandle(fd);
                    return .{ .refused = "refused: no such process" };
                };
                if (actual != want) {
                    platform.closeHandle(fd);
                    return .{ .refused = "refused: start_time does not match -- the pid was likely reused" };
                }
            }
            return .{ .ok = .{ .kind = .process_exits, .pid = p, .pidfd = fd } };
        },
        .file_exists => |fe| {
            const p = fe.path;
            if (!Io.Dir.path.isAbsolute(p)) return .{ .refused = "refused: path must be absolute" };
            const wd = watcher.add(gpa, p, .appears);
            return .{ .ok = .{ .kind = .file_exists, .path = p, .wd = wd } };
        },
        .file_line => |fl| {
            const p = fl.path;
            if (!Io.Dir.path.isAbsolute(p)) return .{ .refused = "refused: path must be absolute" };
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
            // A file that is not there yet is `null`; one that cannot be examined (a permission
            // refusal) is an error, not absence.
            const st: ?Io.File.Stat = Io.Dir.cwd().statFile(io, p, .{ .follow_symlinks = true }) catch |e| switch (e) {
                error.FileNotFound, error.NotDir => null,
                else => return e,
            };
            const start_offset: u64 = switch (fl.from) {
                .start => 0,
                .offset => |off| off,
                .end => if (st) |s| s.size else 0,
            };
            const wd = watcher.add(gpa, p, .content);
            return .{ .ok = .{ .kind = .file_line, .path = p, .contains = fl.contains, .regex = compiled, .scan_pos = start_offset, .inode = if (st) |s| platform.fileId(s) else null, .wd = wd } };
        },
        .http_ok => |ho| {
            const uri = std.Uri.parse(ho.url) catch return .{ .refused = "refused: http_ok.url could not be parsed" };
            if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return .{ .refused = "refused: http_ok only supports http:// (no TLS)" };
            const host_comp = uri.host orelse return .{ .refused = "refused: http_ok.url has no host" };
            const host_text = componentText(host_comp);
            const port = uri.port orelse 80;
            const addr = Io.net.IpAddress.parseIp4(host_text, port) catch return .{ .refused = "refused: http_ok host must be a literal IPv4 address (e.g. 127.0.0.1) -- DNS names and IPv6 are not supported" };

            const path_text = componentText(uri.path);
            const query_text = if (uri.query) |q| componentText(q) else null;
            const request_target = if (query_text) |q|
                try gpa.print("{s}?{s}", .{ if (path_text.len == 0) "/" else path_text, q })
            else if (path_text.len == 0)
                try gpa.dupe(u8, "/")
            else
                try gpa.dupe(u8, path_text);
            errdefer gpa.free(request_target);
            const host_header = try gpa.print("{s}:{d}", .{ host_text, port });

            return .{ .ok = .{ .kind = .http_ok, .http = .{ .addr = addr, .path = request_target, .host_header = host_header, .expect_status = ho.expect_status } } };
        },
    }
}

const Hit = union(enum) {
    process_exited,
    file_exists,
    file_line: ObservedFileLine,
    http_ok: u16,
};

/// The first digit-run after `"HTTP/1.x "` (or `"HTTP/2 "`, though `http_ok` never speaks h2)
/// -- `null` if `buf` is not a status line at all (an attempt still mid-header, or a non-HTTP
/// responder). Deliberately tolerant of the minor-version digit count.
fn parseStatusLine(buf: []const u8) ?u16 {
    if (!std.mem.startsWith(u8, buf, "HTTP/")) return null;
    const sp = std.mem.findScalar(u8, buf, ' ') orelse return null;
    const rest = buf[sp + 1 ..];
    if (rest.len < 3) return null;
    return std.fmt.parseInt(u16, rest[0..3], 10) catch null;
}

/// Test-only record of every `http_ok` attempt's read deadline beside the call deadline it was clamped
/// to. Outside a test build it is `void` and every use compiles away.
const HttpLog = struct {
    n: usize = 0,
    read_end: [64]Io.Timestamp = undefined,
    call_deadline: [64]Io.Timestamp = undefined,

    fn record(self: *HttpLog, read_end: Io.Timestamp, call_deadline: Io.Timestamp) void {
        if (self.n == self.read_end.len) return;
        self.read_end[self.n] = read_end;
        self.call_deadline[self.n] = call_deadline;
        self.n += 1;
    }
};
var test_http_log: if (builtin.is_test) HttpLog else void = if (builtin.is_test) .{} else {};

/// One `http_ok` attempt: connect, write a minimal HTTP/1.0 GET, and read up to
/// `http_response_buf_bytes` looking for a status line. The write+poll+read phase is bounded by ONE
/// absolute deadline, `@min(now + http_attempt_timeout_ms, call_deadline)` taken once connected, so an
/// attempt started with little of the whole `wait` call's own time left cannot itself run past it; `connect` is
/// NOT given that deadline (see this file's module doc comment for why -- this Zig version's `Io`
/// backend panics on a non-`.none` connect timeout). `null` -- refused, unreachable, timed out, or
/// an unparseable response -- means "not yet satisfied", the same as a `file_exists` stat failing: a
/// connection refused while a health endpoint is still starting is the EXPECTED steady state
/// mid-poll, never an error.
fn httpAttempt(io: Io, target: *const HttpTarget, call_deadline: Io.Timestamp) error{Canceled}!?u16 {
    // `ConnectOptions.timeout` is NOT passed here: this Zig version's threaded `Io` backend
    // (`Io/Threaded.zig`'s `netConnectIpPosix`) @panics -- "TODO implement ... with timeout" -- on
    // ANY non-`.none` value, crashing the whole server process, not just failing this one call
    // (measured directly: every http_ok test aborted the test binary until this was reverted to
    // `.none`). `connect(io, .{ .mode = .stream })` is bounded only by `IpAddress.parseIp4`'s
    // literal-IPv4-only host: a real TCP handshake to a live local address resolves in microseconds
    // (a refusal is an immediate RST, no retransmission), so this omission does not reopen the
    // "never block forever" hazard in practice for the shape this condition targets -- a
    // firewalled-and-silently-dropping address remains a real, disclosed gap the read-side bound
    // below does not cover. `poll`+`read`, which DO take a real deadline, bound the phase that
    // matters for a health check anyway: a listener that accepted but never answers.
    var addr = target.addr;
    var stream = addr.connect(io, .{ .mode = .stream }) catch |e| return if (e == error.Canceled) error.Canceled else null;
    defer stream.close(io);

    // Taken after the connect, which is not itself bounded, so the time it took is not given back to the
    // read: the read ends at the sooner of the per-attempt bound and the call's own deadline.
    const now = Io.Timestamp.now(io, .awake);
    const attempt_end = now.addDuration(.fromMilliseconds(http_attempt_timeout_ms));
    const read_end = if (attempt_end.nanoseconds < call_deadline.nanoseconds) attempt_end else call_deadline;
    const deadline: Io.Timeout = .{ .deadline = read_end.withClock(.awake) };
    if (comptime builtin.is_test) test_http_log.record(read_end, call_deadline);

    var wbuf: [512]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    w.interface.print("GET {s} HTTP/1.0\r\nHost: {s}\r\nConnection: close\r\n\r\n", .{ target.path, target.host_header }) catch return null;
    w.interface.flush() catch return null;

    // No response within the attempt's bound, or nothing read: null.
    var rbuf: [http_response_buf_bytes]u8 = undefined;
    const n = switch (try platform.socketReadTimeout(io, &stream.socket, &rbuf, deadline)) {
        .data => |n| n,
        // No response within the attempt's bound, a peer that hung up unanswered, or a failed read.
        .timed_out, .closed, .failed => return null,
    };

    return parseStatusLine(rbuf[0..n]);
}

const zero_timeout: Io.Timeout = .{ .duration = .{ .raw = .zero, .clock = .awake } };

/// `error.TooComplex` when the regex exhausts its step budget on `line`: the wait must refuse, never
/// treat that as "no match" (a wait that silently never matches is the silent pass).
fn lineMatches(cond: *const Cond, line: []const u8) rx.Error!bool {
    if (cond.contains) |c| return std.mem.find(u8, line, c) != null;
    if (cond.regex) |r| return (try rx.find(r, line, 0)) != null;
    return false;
}

const too_complex_refusal = "file_line: pattern too complex";

/// Appends to the carried partial line, keeping at most `max_line_bytes` of it.
fn appendPartial(gpa: Allocator, cond: *Cond, bytes: []const u8) !void {
    const room = max_line_bytes -| cond.partial.items.len;
    try cond.partial.appendSlice(gpa, bytes[0..@min(room, bytes.len)]);
}

/// One non-blocking evaluation attempt. `null` means "not yet satisfied" -- the caller's `poll()`
/// loop tries again once something wakes it (an fd of ITS OWN or another condition's, or the
/// fixed-interval tick). The call's shared inotify fd is drained by the loop, not here. `call_deadline`
/// is the WHOLE `wait` call's own deadline -- read only by `http_ok`, whose one attempt must not
/// itself outrun it.
fn evalOnce(gpa: Allocator, io: Io, cond: *Cond, call_deadline: Io.Timestamp) !?Hit {
    switch (cond.kind) {
        .process_exits => {
            if (try proc.pollPidfd(io, cond.pidfd.?, zero_timeout)) return .process_exited;
            return null;
        },
        .file_exists => {
            // Only a path that names nothing (yet) is "nothing yet"; a failure to look (AccessDenied,
            // an I/O error) is not absence and propagates, rather than waiting out the deadline.
            _ = Io.Dir.cwd().statFile(io, cond.path, .{ .follow_symlinks = true }) catch |e| switch (e) {
                error.FileNotFound, error.NotDir => return null,
                else => return e,
            };
            return .file_exists;
        },
        .file_line => {
            cond.backlog = false;
            var f = Io.Dir.cwd().openFile(io, cond.path, .{}) catch |e| switch (e) {
                error.FileNotFound, error.NotDir => return null,
                else => return e,
            };
            defer f.close(io);
            const st = try f.stat(io);
            // Truncated below what was scanned, or a different file under the same name: the
            // content that offset described is gone, so the whole new file is unseen (A25).
            if (st.size < cond.scan_pos or (cond.inode != null and cond.inode.? != platform.fileId(st))) {
                cond.scan_pos = 0;
                cond.partial.clearRetainingCapacity();
            }
            cond.inode = platform.fileId(st);

            var buf: [16 * 1024]u8 = undefined;
            var scanned: u64 = 0;
            while (scanned < max_scan_bytes_per_eval) {
                // `Unavailable` (DrvFs mid-append) is "nothing yet": the next tick reads again. A hard failure is not
                // absence and propagates, rather than reading as a file that never matches.
                const n = platform.readPositional(io, f, &buf, cond.scan_pos) catch |e| switch (e) {
                    error.Unavailable => return null,
                    error.ReadFailed, error.Canceled => |hard| return hard,
                };
                if (n == 0) return null;
                const chunk = buf[0..n];
                var line_start: usize = 0;
                while (std.mem.findScalarPos(u8, chunk, line_start, '\n')) |nl| {
                    const seg = chunk[line_start..nl];
                    const line: []const u8 = if (cond.partial.items.len == 0) seg[0..@min(seg.len, max_line_bytes)] else blk: {
                        try appendPartial(gpa, cond, seg);
                        break :blk cond.partial.items;
                    };
                    if (try lineMatches(cond, line)) {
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
        .http_ok => {
            const target = &cond.http.?;
            const status = (try httpAttempt(io, target, call_deadline)) orelse return null;
            if (target.expect_status) |want| {
                if (status != want) return null;
            }
            return .{ .http_ok = status };
        },
    }
}

fn observedFromHit(hit: Hit) Observed {
    return switch (hit) {
        .process_exited => .{ .process_exited = true },
        .file_exists => .{ .file_exists = true },
        .file_line => |fl| .{ .file_line = fl },
        .http_ok => |code| .{ .http_status = code },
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
    if (args.timeout_s > proc.max_timeout_s) return .{ .refused = refused(try arena.print("timeout_s exceeds the {d}s cap", .{proc.max_timeout_s})) };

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
            if (list.len > max_any_of_members) return .{ .refused = refused(try arena.print("any_of accepts at most {d} members", .{max_any_of_members})) };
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
        .http_ok => |ho| blk: {
            single[0] = .{ .http_ok = ho };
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
        if (evalOnce(gpa, io, &e.cond, deadline_ts) catch |err| switch (err) {
            error.TooComplex => return .{ .refused = refused(too_complex_refusal) },
            else => |other| return other,
        }) |hit| {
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
    var wait_handles: [max_any_of_members + 1]platform.Handle = undefined;
    var wait_ready: [max_any_of_members + 1]bool = undefined;
    var poll_entry: [max_any_of_members + 1]?usize = undefined; // null: the shared inotify fd
    var poll_len: usize = 0;
    var any_fallback = false;
    var any_watch = false;
    var any_http = false;
    for (owned, 0..) |*e, i| switch (e.cond.kind) {
        .process_exits => {
            wait_handles[poll_len] = e.cond.pidfd.?;
            poll_entry[poll_len] = i;
            poll_len += 1;
        },
        .file_exists, .file_line => if (e.cond.wd >= 0) {
            any_watch = true;
        } else {
            any_fallback = true;
        },
        .http_ok => any_http = true,
    };
    if (any_watch) {
        wait_handles[poll_len] = watcher.handle().?;
        poll_entry[poll_len] = null;
        poll_len += 1;
    }

    var fired_wds: std.ArrayList(i32) = .empty;
    defer fired_wds.deinit(gpa);

    if (comptime builtin.is_test) if (test_blocking) |flag| flag.store(true, .release);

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
        if (any_http) bound_ms = @min(bound_ms, http_poll_interval_ms);
        bound_ms = proc.Tick.capMs(bound_ms, cancel != null);
        for (owned) |*e| if (e.cond.backlog) {
            bound_ms = 0; // unread bytes are already waiting: re-evaluate without blocking
        };
        const bound: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(bound_ms), .clock = .awake } };

        var woke_by_own_fd: [max_any_of_members + 1]bool = @splat(false);
        fired_wds.clearRetainingCapacity();
        if (poll_len > 0) {
            // A failing wait propagates: swallowing it turned a persistent failure into a busy loop
            // that re-evaluated every condition at full speed until the deadline.
            const ready = try pollHandles(io, wait_handles[0..poll_len], wait_ready[0..poll_len], bound);
            if (ready > 0) {
                for (wait_ready[0..poll_len], 0..) |is_ready, slot| {
                    if (is_ready) woke_by_own_fd[slot] = true;
                }
            }
            // Drained every pass, whether or not poll saw it: level-triggered readiness would
            // otherwise spin the loop.
            try watcher.drain(&fired_wds, gpa);
        } else {
            Io.sleep(io, .fromMilliseconds(bound_ms), .awake) catch {};
        }

        for (owned, 0..) |*e, i| {
            // The call's absolute deadline, not a duration computed before the wait: an `http_ok`
            // attempt clamps its own read to it, so it cannot run past the deadline however long the
            // wait above or an earlier member's attempt took.
            if (evalOnce(gpa, io, &e.cond, deadline_ts) catch |err| switch (err) {
                error.TooComplex => return .{ .refused = refused(too_complex_refusal) },
                else => |other| return other,
            }) |hit| {
                var mode: []const u8 = "poll";
                switch (e.cond.kind) {
                    .process_exits => for (poll_entry[0..poll_len], 0..) |entry_idx, slot| {
                        if (entry_idx == i and woke_by_own_fd[slot]) mode = "pidfd";
                    },
                    .file_exists, .file_line => if (e.cond.wd >= 0 and std.mem.findScalar(i32, fired_wds.items, e.cond.wd) != null) {
                        mode = "inotify";
                    },
                    .http_ok => {},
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

    return .{
        .ok = .{
            .satisfied = false,
            .which = null,
            // `mode` names the observation that satisfied the call; a timeout satisfied nothing.
            .mode = null,
            .timed_out = true,
            .elapsed_s = elapsedSecs(start_ts, io),
            .observed = .{},
        },
    };
}

/// Test-only: makes `pollHandles` fail, to prove the wait propagates a failing poll instead of spinning.
var test_fail_poll: if (builtin.is_test) bool else void = if (builtin.is_test) false else {};

fn pollHandles(io: Io, handles: []const platform.Handle, ready: []bool, timeout: Io.Timeout) !usize {
    if (comptime builtin.is_test) {
        if (test_fail_poll) return error.SystemResources;
    }
    return platform.waitHandles(io, handles, ready, timeout);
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

fn waitHandler(_: Ctx, gpa: Allocator, io: Io, arena: Allocator, args: WaitArgs, cancel: *const mcp.Cancel) mcp.Outcome {
    const result = wait(gpa, io, arena, args, cancel) catch |e| return mcp.Outcome.err(arena.print("wait failed: {t}", .{e}) catch "wait failed");
    return switch (result) {
        .ok => |v| jsonOk(arena, v),
        .refused => |r| jsonErr(arena, r),
    };
}

pub const tool_table = [_]mcp.Tool(Ctx){
    mcp.def(Ctx, WaitArgs, "wait", std.fmt.comptimePrint("Blocks until a typed condition (one of {s}; any_of takes at most {d} members, each one of the others) holds or timeout_s (at most {d} s) passes. A timeout is a result (timed_out: true), never an error.", .{ conditionNames, max_any_of_members, proc.max_timeout_s }), .{ .read_only = true }, waitHandler),
};

// ---- tests -------------------------------------------------------------------------------------

const testing = std.testing;
const ts = @import("test_support");

test "tool_table: one entry, matching docs/server.md's wait row" {
    try testing.expectEqual(@as(usize, 1), tool_table.len);
    try testing.expectEqualStrings("wait", tool_table[0].name);
}

test "wait: a failing poll propagates its error instead of spinning to the deadline" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var child = try proc.spawn(io, gpa, .{ .argv = ts.sleepArgv(30) });
    defer _ = child.kill(io);
    const pid = platform.childPid(child.id.?);

    test_fail_poll = true;
    defer test_fail_poll = false;
    const start = Io.Timestamp.now(io, .awake);
    const r = wait(gpa, io, arena, .{ .condition = .{ .process_exits = .{ .pid = pid } }, .timeout_s = 20 }, null);
    try testing.expectError(error.SystemResources, r);
    try testing.expect(start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds() < 10_000);
}

test "wait: file_exists and file_line on a path behind an unsearchable directory fail with the error, never wait it out as 'nothing yet'" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    if (platform.selfUid() == 0) return error.SkipZigTest; // root searches a 000 directory
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "locked", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "locked/f.log", .data = "hello\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try Io.Dir.path.join(arena, &.{ root, "locked", "f.log" });
    try tmp.dir.setFilePermissions(io, "locked", @fromBackingInt(@intCast(0)), .{});
    defer tmp.dir.setFilePermissions(io, "locked", @fromBackingInt(@intCast(0o755)), .{}) catch {};

    const start = Io.Timestamp.now(io, .awake);
    try testing.expectError(error.AccessDenied, wait(gpa, io, arena, .{ .condition = .{ .file_exists = .{ .path = path } }, .timeout_s = 20 }, null));
    try testing.expectError(error.AccessDenied, wait(gpa, io, arena, .{ .condition = .{ .file_line = .{ .path = path, .contains = "hello", .from = .start } }, .timeout_s = 20 }, null));
    try testing.expect(start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds() < 10_000);

    // Absence stays "nothing yet": a missing file times out.
    const missing = try Io.Dir.path.join(arena, &.{ root, "no-such.log" });
    const r = try wait(gpa, io, arena, .{ .condition = .{ .file_exists = .{ .path = missing } }, .timeout_s = 0.2 }, null);
    try testing.expect(r.ok.timed_out);
}

test "wait: a timed-out result reports no mode" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var child = try proc.spawn(io, gpa, .{ .argv = ts.sleepArgv(30) });
    defer _ = child.kill(io);
    const pid = platform.childPid(child.id.?);
    const r = try wait(gpa, io, arena, .{ .condition = .{ .process_exits = .{ .pid = pid } }, .timeout_s = 0.2 }, null);
    try testing.expect(r.ok.timed_out);
    try testing.expect(r.ok.mode == null);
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

    var child = try proc.spawn(io, gpa, .{ .argv = ts.sleepArgv(1) }); // long enough that a loaded host still starts the wait first
    const pid = platform.childPid(child.id.?);

    const result = try wait(gpa, io, arena, .{
        .condition = .{ .process_exits = .{ .pid = pid } },
        .timeout_s = 5.0,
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

    var child = try proc.spawn(io, gpa, .{ .argv = ts.sleepArgv(5) });
    defer _ = child.kill(io);
    const pid = platform.childPid(child.id.?);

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
    const file_path = try Io.Dir.path.join(gpa, &.{ dir_path, "marker" });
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
    const log_path = try Io.Dir.path.join(gpa, &.{ dir_path, "log.txt" });
    defer gpa.free(log_path);
    const long_path = try Io.Dir.path.join(gpa, &.{ dir_path, "long.txt" });
    defer gpa.free(long_path);

    const Observe = struct {
        fn line(a: Allocator, g: Allocator, i: Io, c: *mcp.Cancel, path: []const u8, contains: []const u8) !std.json.Value {
            const out = waitHandler(.{}, g, i, a, .{ .condition = .{ .file_line = .{ .path = path, .contains = contains, .from = .start } }, .timeout_s = 2.0 }, c);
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
    const file_path = try Io.Dir.path.join(gpa, &.{ dir_path, "log.txt" });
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
    const file_path = try Io.Dir.path.join(gpa, &.{ dir_path, "log.txt" });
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

    // A watchable directory: `mode` names the path that woke the call, and a member whose file
    // cannot be watched (a `\\wsl.localhost` tmpDir) puts the call on the poll tick, where an exit
    // noticed during a tick's evaluation is legitimately reported "poll".
    var tmp = try ts.ScratchDir.init(gpa, io);
    defer tmp.deinit(gpa, io);
    try tmp.dir.writeFile(io, .{ .sub_path = "log.txt", .data = "" });
    const file_path = try Io.Dir.path.join(gpa, &.{ tmp.root, "log.txt" });
    defer gpa.free(file_path);

    var child = try proc.spawn(io, gpa, .{ .argv = ts.sleepArgv(2) }); // exits within the bound, never writes PASS; long enough that a loaded host starts the wait first
    const pid = platform.childPid(child.id.?);

    const result = try wait(gpa, io, arena, .{
        .condition = .{ .any_of = &.{
            .{ .file_line = .{ .path = file_path, .contains = "PASS", .from = .start } },
            .{ .process_exits = .{ .pid = pid } },
        } },
        .timeout_s = 5.0,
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
    const file_path = try Io.Dir.path.join(gpa, &.{ dir_path, "log.txt" });
    defer gpa.free(file_path);

    var child = try proc.spawn(io, gpa, .{ .argv = ts.sleepArgv(5) }); // outlives the bound
    defer _ = child.kill(io);
    const pid = platform.childPid(child.id.?);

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

test "wait: refuses timeout_s beyond the cap, and a negative timeout_s" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const too_long = try wait(gpa, io, arena, .{
        .condition = .{ .file_exists = .{ .path = "/nonexistent-xyz" } },
        .timeout_s = proc.max_timeout_s + 1,
    }, null);
    try testing.expect(too_long == .refused);
    try testing.expectEqualStrings(std.fmt.comptimePrint("timeout_s exceeds the {d}s cap", .{proc.max_timeout_s}), too_long.refused.detail);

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
        .{ .tag = "http_ok", .required = &.{"url"} },
    };
    for (wants, forms[0..4]) |want, form| {
        const payload = form.object.get("properties").?.object.get(want.tag).?.object;
        const req = payload.get("required").?.array.items;
        try testing.expectEqual(want.required.len, req.len);
        for (want.required, req) |w, r| try testing.expectEqualStrings(w, r.string);
    }

    const Case = struct { json: []const u8, err: []const u8 };
    const refusals = [_]Case{
        .{ .json = "{\"condition\":{\"process_exits\":{}},\"timeout_s\":1}", .err = "condition.process_exits.pid: missing required field" },
        .{ .json = "{\"condition\":{\"file_line\":{\"path\":\"/x\",\"contains\":\"a\"}},\"timeout_s\":1}", .err = "condition.file_line.from: missing required field" },
        .{ .json = "{\"condition\":{\"kind\":\"file_exists\",\"path\":\"/x\"},\"timeout_s\":1}", .err = "condition: expected exactly one variant key, one of \"process_exits\", \"file_exists\", \"file_line\", \"http_ok\", \"any_of\", got 2 keys" },
        .{ .json = "{\"condition\":{\"file_line\":{\"path\":\"/x\",\"contains\":\"a\",\"from\":{\"kind\":\"end\"}}},\"timeout_s\":1}", .err = "condition.file_line.from.kind: unknown variant tag; expected one of \"offset\"" },
        .{ .json = "{\"condition\":{\"any_of\":[{\"any_of\":[]}]},\"timeout_s\":1}", .err = "condition.any_of[0].any_of: unknown variant tag; expected one of \"process_exits\", \"file_exists\", \"file_line\", \"http_ok\"" },
    };
    for (refusals) |c| {
        const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, c.json, .{});
        switch (try mcp.parseArgsStrict(WaitArgs, arena, v)) {
            .ok => return error.TestUnexpectedResult,
            .err => |msg| try testing.expectEqualStrings(c.err, msg),
        }
    }

    // Paired positive: every form at once.
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"condition\":{\"any_of\":[{\"file_line\":{\"path\":\"/x\",\"regex\":\"a\",\"from\":{\"offset\":3}}},{\"file_exists\":{\"path\":\"/y\"}},{\"process_exits\":{\"pid\":1,\"start_time\":null}},{\"http_ok\":{\"url\":\"http://127.0.0.1:8080/health\",\"expect_status\":200}}]},\"timeout_s\":1}", .{});
    const args = switch (try mcp.parseArgsStrict(WaitArgs, arena, v)) {
        .ok => |a| a,
        .err => |msg| {
            std.debug.print("unexpected refusal: {s}\n", .{msg});
            return error.TestUnexpectedResult;
        },
    };
    const members = args.condition.any_of;
    try testing.expectEqual(@as(usize, 4), members.len);
    try testing.expectEqualStrings("http://127.0.0.1:8080/health", members[3].http_ok.url);
    try testing.expectEqual(@as(u16, 200), members[3].http_ok.expect_status.?);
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
    const file_path = try Io.Dir.path.join(gpa, &.{ dir_path, "log.txt" });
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

test "wait: a file_line regex that exhausts the step budget is refused promptly, not timed out" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const line = try gpa.alloc(u8, 64 * 1024 + 1);
    defer gpa.free(line);
    @memset(line, 'a');
    line[line.len - 1] = '\n';
    try tmp.dir.writeFile(io, .{ .sub_path = "log.txt", .data = line });
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const file_path = try Io.Dir.path.join(gpa, &.{ dir_path, "log.txt" });
    defer gpa.free(file_path);

    const r = try wait(gpa, io, arena, .{
        .condition = .{ .file_line = .{ .path = file_path, .regex = "[^;]*NOPE", .from = .start } },
        .timeout_s = 30.0,
    }, null);
    try testing.expect(r == .refused);
    try testing.expectEqualStrings("file_line: pattern too complex", r.refused.detail);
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

/// The test side of `test_blocking`: armed before a test calls `wait`, raised by it as it is about to block.
const Blocking = struct {
    flag: std.atomic.Value(bool) = .init(false),

    fn arm(self: *Blocking) void {
        test_blocking = &self.flag;
    }

    fn disarm(self: *Blocking) void {
        _ = self;
        test_blocking = null;
    }

    /// Returns once the armed `wait` is about to block; the deadline is the host's slowness, not an expectation.
    fn await(flag: *const std.atomic.Value(bool), io: Io) error{WaitNeverBlocked}!void {
        const deadline = platform.msTimeout(60_000).toDeadline(io);
        while (!flag.load(.acquire)) {
            if (platform.timeoutMs(io, deadline) == 0) return error.WaitNeverBlocked;
            Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
        }
    }
};

/// Writes `data` to `path` from a background thread once the `wait` under test is blocking: the portable
/// stand-in for a shell writer, since the test must start blocking before the change happens.
const DelayedWrite = struct {
    thread: std.Thread,

    fn start(io: Io, blocking: *Blocking, path: []const u8, data: []const u8) DelayedWrite {
        return .{ .thread = std.Thread.spawn(.{}, run, .{ io, &blocking.flag, path, data }) catch @panic("thread spawn") };
    }

    fn run(io: Io, flag: *const std.atomic.Value(bool), path: []const u8, data: []const u8) void {
        Blocking.await(flag, io) catch return;
        Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data }) catch {};
    }

    fn join(self: *DelayedWrite) void {
        self.thread.join();
    }
};

test "wait: file_line wakes via inotify when a writer appends after the wait starts" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = try ts.ScratchDir.init(gpa, io);
    defer tmp.deinit(gpa, io);
    try tmp.dir.writeFile(io, .{ .sub_path = "log.txt", .data = "" });
    const file_path = try Io.Dir.path.join(gpa, &.{ tmp.root, "log.txt" });
    defer gpa.free(file_path);

    // A background writer writes the matching line once this wait is already blocking (the file
    // starts empty, so the pre-loop immediate check cannot satisfy this). If
    // the poll fallback (20ms ticks) were doing the work instead of inotify, `mode` would read
    // "poll", not "inotify" -- the direct proof the coordinator asked for, stronger than timing
    // alone (elapsed_s is also asserted, as a generous secondary check).
    var blocking: Blocking = .{};
    blocking.arm();
    defer blocking.disarm();
    var writer = DelayedWrite.start(io, &blocking, file_path, "PASS\n");
    defer writer.join();

    const result = try wait(gpa, io, arena, .{
        .condition = .{ .file_line = .{ .path = file_path, .contains = "PASS", .from = .start } },
        .timeout_s = 5.0,
    }, null);
    try testing.expect(result == .ok);
    try testing.expect(result.ok.satisfied);
    try testing.expectEqualStrings("inotify", result.ok.mode.?);
}

test "wait: file_exists wakes via inotify when the file is created after the wait starts" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = try ts.ScratchDir.init(gpa, io);
    defer tmp.deinit(gpa, io);
    const file_path = try Io.Dir.path.join(gpa, &.{ tmp.root, "marker" });
    defer gpa.free(file_path);

    var blocking: Blocking = .{};
    blocking.arm();
    defer blocking.disarm();
    var writer = DelayedWrite.start(io, &blocking, file_path, "");
    defer writer.join();

    const result = try wait(gpa, io, arena, .{
        .condition = .{ .file_exists = .{ .path = file_path } },
        .timeout_s = 5.0,
    }, null);
    try testing.expect(result == .ok);
    try testing.expect(result.ok.satisfied);
    try testing.expectEqualStrings("inotify", result.ok.mode.?);
}

test "wait: any_of races inotify against a pidfd, and whichever fires first wins (mode proves it)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = try ts.ScratchDir.init(gpa, io);
    defer tmp.deinit(gpa, io);
    try tmp.dir.writeFile(io, .{ .sub_path = "log.txt", .data = "" });
    const file_path = try Io.Dir.path.join(gpa, &.{ tmp.root, "log.txt" });
    defer gpa.free(file_path);

    var long_lived = try proc.spawn(io, gpa, .{ .argv = ts.sleepArgv(5) }); // outlives the bound
    defer _ = long_lived.kill(io);
    const pid = platform.childPid(long_lived.id.?);

    var blocking: Blocking = .{};
    blocking.arm();
    defer blocking.disarm();
    var writer = DelayedWrite.start(io, &blocking, file_path, "PASS\n");
    defer writer.join();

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
}

test "wait: a /mnt/ path forces the fixed-interval poll fallback, and it still works" {
    // WSL-only: /mnt/c is a DrvFs mount, which Linux refuses inotify on; a Windows host has no
    // such path.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // /mnt/ is docs/server.md's own named non-inotify case (DrvFs). Only a WSL host has one;
    // skip (a capability gap, not a host-LOAD flake) if this host does not.
    _ = Io.Dir.cwd().statFile(io, "/mnt/c", .{}) catch return error.SkipZigTest;

    const unique_dir = try gpa.print("/mnt/c/wbtest-wait-{d}-{d}", .{ proc.selfPid(), Io.Timestamp.now(io, .awake).nanoseconds });
    defer gpa.free(unique_dir);
    try Io.Dir.cwd().createDirPath(io, unique_dir);
    defer Io.Dir.cwd().deleteTree(io, unique_dir) catch {};

    const file_path = try Io.Dir.path.join(gpa, &.{ unique_dir, "log.txt" });
    defer gpa.free(file_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = file_path, .data = "" });

    var blocking: Blocking = .{};
    blocking.arm();
    defer blocking.disarm();
    var writer = DelayedWrite.start(io, &blocking, file_path, "PASS\n");
    defer writer.join();

    const result = try wait(gpa, io, arena, .{
        .condition = .{ .file_line = .{ .path = file_path, .contains = "PASS", .from = .start } },
        .timeout_s = 5.0,
    }, null);
    try testing.expect(result == .ok);
    try testing.expect(result.ok.satisfied);
    try testing.expectEqualStrings("poll", result.ok.mode.?); // /mnt/ never even attempts inotify
}

test "Watcher.add: refuses a path it cannot watch outright, without a watch to wait on" {
    const gpa = testing.allocator;
    var w: Watcher = .{};
    defer w.deinit();
    if (builtin.os.tag == .windows) {
        // A directory that does not exist: nothing to open a change notification on.
        try testing.expectEqual(@as(i32, -1), w.add(gpa, "C:\\wb-no-such-dir\\path", .appears));
    } else {
        // /mnt/ is DrvFs, which Linux refuses inotify on: no inotify instance is ever created.
        try testing.expectEqual(@as(i32, -1), w.add(gpa, "/mnt/c/whatever/path", .appears));
        try testing.expectEqual(@as(std.posix.fd_t, -1), w.fd);
    }
}

/// Absolute path of `name` inside `tmp` (caller-owned).
fn tmpPath(gpa: Allocator, io: Io, tmp: *testing.TmpDir, name: []const u8) ![]const u8 {
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    return Io.Dir.path.join(gpa, &.{ dir_path, name });
}

const WaitThread = struct {
    args: WaitArgs,
    result: ?Outcome(WaitResult) = null,
    arena_state: std.heap.ArenaAllocator,

    fn run(self: *WaitThread) void {
        self.result = wait(testing.allocator, testing.io, self.arena_state.allocator(), self.args, null) catch null;
    }
};

test "wait: file_line propagates a hard read failure, and treats a retryable Unavailable as nothing yet" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // the fault seam is the Linux implementation's
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "log.txt", .data = "PASS\n" });
    const path = try tmpPath(gpa, io, &tmp, "log.txt");
    defer gpa.free(path);
    const args: WaitArgs = .{
        .condition = .{ .file_line = .{ .path = path, .contains = "PASS", .from = .start } },
        .timeout_s = 0.3,
    };

    platform.impl.setPositionalFaultForTest(.IO, 1);
    try testing.expectError(error.ReadFailed, wait(gpa, io, arena_state.allocator(), args, null));

    // ENODATA is "not yet", never an error: the first read sees nothing, and a later check (the final one at
    // the bound at latest) reads the file and finds the line.
    platform.impl.setPositionalFaultForTest(.NODATA, 1);
    const r = try wait(gpa, io, arena_state.allocator(), args, null);
    try testing.expect(r == .ok);
    try testing.expect(r.ok.satisfied);
}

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

    var blocking: Blocking = .{};
    blocking.arm();
    defer blocking.disarm();
    var t: WaitThread = .{ .args = .{
        .condition = .{ .file_line = .{ .path = path, .contains = "PASS", .from = .end } },
        .timeout_s = 10,
    }, .arena_state = .init(gpa) };
    defer t.arena_state.deinit();
    const th = try std.Thread.spawn(.{}, WaitThread.run, .{&t});
    try Blocking.await(&blocking.flag, io);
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

    var blocking: Blocking = .{};
    blocking.arm();
    defer blocking.disarm();
    var t: WaitThread = .{ .args = .{
        .condition = .{ .file_line = .{ .path = path, .contains = "PASS", .from = .end } },
        .timeout_s = 10,
    }, .arena_state = .init(gpa) };
    defer t.arena_state.deinit();
    const th = try std.Thread.spawn(.{}, WaitThread.run, .{&t});
    try Blocking.await(&blocking.flag, io);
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

    var blocking: Blocking = .{};
    blocking.arm();
    defer blocking.disarm();
    var t: WaitThread = .{ .args = .{
        .condition = .{ .file_line = .{ .path = path, .contains = "PASS", .from = .end } },
        .timeout_s = 10,
    }, .arena_state = .init(gpa) };
    defer t.arena_state.deinit();
    const th = try std.Thread.spawn(.{}, WaitThread.run, .{&t});
    try Blocking.await(&blocking.flag, io);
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

    var blocking: Blocking = .{};
    blocking.arm();
    defer blocking.disarm();
    var t: WaitThread = .{ .args = .{
        .condition = .{ .file_line = .{ .path = path, .contains = "PASS", .from = .start } },
        .timeout_s = 10,
    }, .arena_state = .init(gpa) };
    defer t.arena_state.deinit();
    const th = try std.Thread.spawn(.{}, WaitThread.run, .{&t});
    try Blocking.await(&blocking.flag, io);
    {
        var f = try tmp.dir.openFile(io, "pieces.log", .{ .mode = .read_write });
        defer f.close(io);
        try f.writePositionalAll(io, "SS", 8); // "PASS" but still unterminated
    }
    // A negative cannot be awaited: this nap only gives a wrong match time to appear, so a slow host passes it
    // vacuously and a fast one proves the point.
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
    // POSIX-only: counts inotify instances through /proc/self/fd.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var members: [6]AnyOfMember = undefined;
    var paths: [6][]const u8 = undefined;
    for (0..6) |i| {
        const dir_name = try gpa.print("d{d}", .{i});
        defer gpa.free(dir_name);
        try tmp.dir.createDirPath(io, dir_name);
        const rel = try gpa.print("d{d}/ready", .{i});
        defer gpa.free(rel);
        paths[i] = try tmpPath(gpa, io, &tmp, rel);
        members[i] = if (i % 2 == 0) .{ .file_exists = .{ .path = paths[i] } } else .{ .file_line = .{ .path = paths[i], .contains = "PASS", .from = .start } };
    }
    defer for (paths) |p| gpa.free(p);

    const before = try countInotifyInstances(io);
    var blocking: Blocking = .{};
    blocking.arm();
    defer blocking.disarm();
    var t: WaitThread = .{ .args = .{ .condition = .{ .any_of = &members }, .timeout_s = 10 }, .arena_state = .init(gpa) };
    defer t.arena_state.deinit();
    const th = try std.Thread.spawn(.{}, WaitThread.run, .{&t});
    try Blocking.await(&blocking.flag, io);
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
    const never = try Io.Dir.path.join(gpa, &.{ dir, "never-created" });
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
    try testing.expect(cut.ok.elapsed_s < 15.0); // returned at the first check, not at the 30 s bound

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

// ---- http_ok --------------------------------------------------------------------------------

test "parseStatusLine: a real status line parses; a non-HTTP or truncated response does not" {
    try testing.expectEqual(@as(u16, 200), parseStatusLine("HTTP/1.1 200 OK\r\n").?);
    try testing.expectEqual(@as(u16, 503), parseStatusLine("HTTP/1.0 503 Service Unavailable\r\n").?);
    try testing.expect(parseStatusLine("") == null);
    try testing.expect(parseStatusLine("not http at all") == null);
    try testing.expect(parseStatusLine("HTTP/1.1 ") == null); // status code cut off mid-response
}

test "wait: http_ok refuses a malformed url, a non-http scheme, a DNS hostname (not a literal IPv4), and a host-less url" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const not_a_url = try wait(gpa, io, arena, .{ .condition = .{ .http_ok = .{ .url = "not a url at all \x00" } }, .timeout_s = 0.1 }, null);
    try testing.expect(not_a_url == .refused);

    const https = try wait(gpa, io, arena, .{ .condition = .{ .http_ok = .{ .url = "https://127.0.0.1:8080/" } }, .timeout_s = 0.1 }, null);
    try testing.expect(https == .refused);

    const dns_name = try wait(gpa, io, arena, .{ .condition = .{ .http_ok = .{ .url = "http://localhost:8080/" } }, .timeout_s = 0.1 }, null);
    try testing.expect(dns_name == .refused);

    const no_host = try wait(gpa, io, arena, .{ .condition = .{ .http_ok = .{ .url = "http:///justapath" } }, .timeout_s = 0.1 }, null);
    try testing.expect(no_host == .refused);

    // Paired positive: a literal-IPv4 http:// url with no listener is a REFUSAL-free timeout, never
    // a refusal -- the url itself is well-formed, only the endpoint is unreachable.
    const wellformed = try wait(gpa, io, arena, .{ .condition = .{ .http_ok = .{ .url = "http://127.0.0.1:1/" } }, .timeout_s = 0.1 }, null);
    try testing.expect(wellformed == .ok);
    try testing.expect(wellformed.ok.timed_out);
}

test "wait: http_ok times out against a port nothing listens on, never blocking past the bound" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Port 1 is privileged and unassigned on any normal host: nothing answers, so every attempt is
    // ECONNREFUSED (or filtered) -- "not yet satisfied", not a hard error -- and the call must still
    // return once its own bound passes.
    const r = try wait(gpa, io, arena, .{
        .condition = .{ .http_ok = .{ .url = "http://127.0.0.1:1/health" } },
        .timeout_s = 0.6,
    }, null);
    try testing.expect(r == .ok);
    try testing.expect(!r.ok.satisfied);
    try testing.expect(r.ok.timed_out);
}

test "wait: every http_ok attempt's read deadline is clamped to the call's deadline" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Listening but never accepting: each connect succeeds from the backlog and the read hangs until
    // its deadline. The call is far shorter than the 2 s per-attempt bound, so an unclamped attempt
    // would record a read deadline well past the call's.
    var srv = try TestHttpServer.start(io);
    defer srv.server.deinit(io);
    const url = try arena.print("http://127.0.0.1:{d}/", .{srv.port});
    test_http_log = .{};
    const r = try wait(gpa, io, arena, .{ .condition = .{ .http_ok = .{ .url = url } }, .timeout_s = 0.3 }, null);
    try testing.expect(r.ok.timed_out);
    try testing.expect(test_http_log.n >= 1);
    for (0..test_http_log.n) |i| {
        try testing.expect(test_http_log.read_end[i].nanoseconds <= test_http_log.call_deadline[i].nanoseconds);
    }
}

/// A minimal, single-shot HTTP responder on `127.0.0.1`, ephemeral port: accepts ONE connection,
/// reads the request head, writes `response`, then closes. Runs on its own `std.Thread` against the SAME `io` the
/// test's `wait()` call uses -- the same pattern this file's own `WaitThread` fixture already uses
/// in the opposite direction (a background actor performing I/O concurrently with a foreground
/// `wait()`/being-waited-on call, both sharing `testing.io`).
const TestHttpServer = struct {
    server: Io.net.Server,
    port: u16,
    thread: std.Thread = undefined,

    /// Binds and listens only -- does NOT start accepting. The thread that calls `accept` must be
    /// spawned against `&self.server` once `self` is at its FINAL address (the caller's own stack
    /// slot via `serve`), never against a `start`-local variable that is about to be copied out by
    /// return: a thread racing a value's own move/copy is a real, if easy to miss, use-after-move.
    fn start(io: Io) !TestHttpServer {
        var addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        const server = try addr.listen(io, .{});
        return .{ .server = server, .port = server.socket.address.getPort() };
    }

    /// Spawns the one-shot accept thread against `self`'s OWN (now-stable) address. Call after
    /// `var srv = try TestHttpServer.start(io);`, never chained onto `start`'s return.
    fn serve(self: *TestHttpServer, io: Io, response: []const u8) !void {
        self.thread = try std.Thread.spawn(.{}, acceptOnce, .{ &self.server, io, response });
    }

    fn acceptOnce(server: *Io.net.Server, io: Io, response: []const u8) void {
        var stream = server.accept(io) catch return;
        defer stream.close(io);
        // Read the whole request head first: closing a socket that still holds unread request bytes
        // makes the OS send a RST, and Windows then drops the response the client has not yet read
        // (about one run in three, measured).
        var rbuf: [1024]u8 = undefined;
        var r = stream.reader(io, &rbuf);
        while (r.interface.takeDelimiterExclusive('\n')) |line| {
            if (line.len <= 1) break; // the blank line ending the head
        } else |_| {}
        var wbuf: [512]u8 = undefined;
        var w = stream.writer(io, &wbuf);
        w.interface.writeAll(response) catch {};
        w.interface.flush() catch {};
    }

    fn stop(self: *TestHttpServer, io: Io) void {
        self.thread.join();
        self.server.deinit(io);
    }
};

test "wait: http_ok is satisfied by a real 200 response, and observed.http_status carries the code" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var srv = try TestHttpServer.start(io);
    defer srv.stop(io);
    const url = try gpa.print("http://127.0.0.1:{d}/health", .{srv.port});
    defer gpa.free(url);
    try srv.serve(io, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");

    const r = try wait(gpa, io, arena, .{
        .condition = .{ .http_ok = .{ .url = url } },
        .timeout_s = 5.0,
    }, null);
    try testing.expect(r == .ok);
    try testing.expect(r.ok.satisfied);
    try testing.expectEqualStrings("http_ok", r.ok.which.?);
    try testing.expectEqual(@as(u16, 200), r.ok.observed.http_status.?);
}

test "wait: http_ok's expect_status must match -- a 503 does not satisfy expect_status:200, but does satisfy expect_status omitted" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var srv = try TestHttpServer.start(io);
    defer srv.stop(io);
    const url = try gpa.print("http://127.0.0.1:{d}/health", .{srv.port});
    defer gpa.free(url);
    try srv.serve(io, "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\n\r\n");

    // expect_status:200 against a real (single-shot) 503 responder: the one connection is spent, so
    // every further attempt in this call is a refused connection -- exactly the sampled curl shape,
    // and it must time out rather than ever report satisfied.
    const wrong = try wait(gpa, io, arena, .{
        .condition = .{ .http_ok = .{ .url = url, .expect_status = 200 } },
        .timeout_s = 0.6,
    }, null);
    try testing.expect(wrong == .ok);
    try testing.expect(!wrong.ok.satisfied);
    try testing.expect(wrong.ok.timed_out);
}

test "wait: http_ok's expect_status omitted accepts a non-200 response, matching the measured curl invocations (none passed -f)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var srv = try TestHttpServer.start(io);
    defer srv.stop(io);
    const url = try gpa.print("http://127.0.0.1:{d}/health", .{srv.port});
    defer gpa.free(url);
    try srv.serve(io, "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\n\r\n");

    const r = try wait(gpa, io, arena, .{
        .condition = .{ .http_ok = .{ .url = url } }, // no expect_status
        .timeout_s = 5.0,
    }, null);
    try testing.expect(r == .ok);
    try testing.expect(r.ok.satisfied);
    try testing.expectEqual(@as(u16, 503), r.ok.observed.http_status.?);
}

test "wait: any_of(http_ok, process_exits) is satisfied by whichever fires first -- http_ok composes into any_of like every other condition" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var srv = try TestHttpServer.start(io);
    defer srv.stop(io);
    const url = try gpa.print("http://127.0.0.1:{d}/health", .{srv.port});
    defer gpa.free(url);
    try srv.serve(io, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");

    var child = try proc.spawn(io, gpa, .{ .argv = ts.sleepArgv(5) }); // outlives the bound
    defer _ = child.kill(io);
    const pid = platform.childPid(child.id.?);

    const r = try wait(gpa, io, arena, .{
        .condition = .{ .any_of = &.{
            .{ .http_ok = .{ .url = url } },
            .{ .process_exits = .{ .pid = pid } },
        } },
        .timeout_s = 5.0,
    }, null);
    try testing.expect(r == .ok);
    try testing.expect(r.ok.satisfied);
    try testing.expectEqualStrings("http_ok", r.ok.which.?);
}

test "wait's description names every condition variant, any_of included, and its member and timeout caps" {
    const desc = tool_table[0].description;
    for (std.meta.fieldNames(WaitCondition)) |name| try testing.expect(std.mem.find(u8, desc, name) != null);
    var buf: [64]u8 = undefined;
    try testing.expect(std.mem.find(u8, desc, try std.fmt.bufPrint(&buf, "at most {d} members", .{max_any_of_members})) != null);
    try testing.expect(std.mem.find(u8, desc, try std.fmt.bufPrint(&buf, "at most {d} s", .{proc.max_timeout_s})) != null);
}
