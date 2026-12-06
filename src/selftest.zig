// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! `selftest` (`docs/server.md` "One binary, four modes"): spawns a given binary's `serve` over
//! pipes and drives `initialize`, `tools/list`, and canned `scope-check` calls. `install`/
//! `server_install` gate every promotion on this passing.
//!
//! **A staged binary is untrusted input.** Whatever it prints, however it exits, and however long
//! it runs, selftest returns a `SelftestResult` -- it never panics the process running it (the live
//! server, for `server_install`) and never blocks it past `Options.timeout_ms`: every read of the
//! child's output and every wait on it is bounded by one deadline, a line that is not a JSON object
//! is a failure rather than a union access on the wrong field, and end of output before both
//! responses arrived is a failure rather than a `toss` past the end of the buffer (review A3).
//!
//! **The scope-check legs are paired** (review A22): a subagent's orchestrator-only call must be
//! denied (exit 2) both bare and in the `mcp__workbench__` form a hook really delivers, AND a
//! subagent's subagent-callable call in that same prefixed form must be allowed (exit 0). A build
//! whose `scope-check` denied everything -- or whose prefix stripping regressed -- used to pass, and
//! would then have denied every subagent call in every project once installed.
//!
//! **In-process fallback.** When no binary path is available (e.g. a test build with no
//! `zig-out/bin/workbench` reachable), `run(gpa, io, null)` drives the SAME checks against
//! `registry.tool_table`/`scope.decide` directly, in this process, instead of spawning anything.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mcp = @import("mcp");
const Ctx = @import("ctx").Ctx;
const proc = @import("proc");
const registry = @import("registry.zig");
const scope = @import("scope.zig");

pub const SelftestResult = struct { ok: bool, detail: []const u8 };

pub const Options = struct {
    /// The bound on each spawned leg (the `serve` exchange, and each `scope-check`), from spawn to
    /// exit. A staged binary still running at the deadline is killed and the selftest fails.
    timeout_ms: i64 = 30_000,
};

/// The canned scope-check cases, shared by the spawned and in-process legs so the two can never
/// check different things. The hook input is built from `tool_name` by `hookInput`.
const ScopeCase = struct {
    tool_name: []const u8,
    want_exit: u8,

    /// Exactly what a PreToolUse hook delivers on stdin.
    fn hookInput(comptime self: ScopeCase) []const u8 {
        return "{\"tool_name\":\"" ++ self.tool_name ++ "\",\"tool_input\":{},\"agent_id\":\"selftest-subagent\"}\n";
    }
};
const scope_cases = [_]ScopeCase{
    .{ .tool_name = "server_install", .want_exit = 2 },
    .{ .tool_name = "mcp__workbench__server_install", .want_exit = 2 },
    .{ .tool_name = "mcp__workbench__server_info", .want_exit = 0 },
};

/// A failure whose detail is allocated from `gpa`. (It used to be formatted into a stack buffer
/// local to the formatting function and returned -- a slice of a dead frame.)
fn failAlloc(gpa: Allocator, comptime fmt: []const u8, args: anytype) SelftestResult {
    const msg = gpa.print(fmt, args) catch fmt;
    return .{ .ok = false, .detail = msg };
}

/// The canned scope-check leg in-process: `scope.decide` over the same cases the spawned leg sends.
fn checkScopeDecisions(gpa: Allocator, io: Io) ?SelftestResult {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (scope_cases) |c| {
        const decision = scope.decide(arena, io, c.tool_name, .null, "selftest", .{});
        const got: u8 = if (decision == .deny) 2 else 0;
        if (got != c.want_exit)
            return failAlloc(gpa, "canned scope-check: a subagent's {s} expected exit {d}, got {d}", .{ c.tool_name, c.want_exit, got });
    }
    return null;
}

/// The integer `id` of a JSON-RPC response line, or null for anything else -- including a line that
/// is not JSON or not an object.
fn responseId(gpa: Allocator, line: []const u8) ?i64 {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, line, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const id = parsed.value.object.get("id") orelse return null;
    return switch (id) {
        .integer => |n| n,
        else => null,
    };
}

fn hasResultKey(gpa: Allocator, line: []const u8, key: []const u8) bool {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, line, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const result = parsed.value.object.get("result") orelse return false;
    if (result != .object) return false;
    return result.object.get(key) != null;
}

/// What `scanResponses` found among the output lines.
const Responses = union(enum) {
    /// Both responses arrived and are well formed.
    complete,
    /// A response arrived with the wrong content; its failure.
    bad: SelftestResult,
    /// A response is missing; which ones were seen.
    missing: struct { init: bool, list: bool },
};

/// Matches the initialize (id 1) and tools/list (id 2) responses, by id, among newline-separated `output`.
fn scanResponses(gpa: Allocator, output: []const u8) Responses {
    var saw_init = false;
    var saw_list = false;
    var it = std.mem.splitScalar(u8, output, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const id = responseId(gpa, line) orelse continue;
        if (id == 1) {
            if (!hasResultKey(gpa, line, "serverInfo")) return .{ .bad = failAlloc(gpa, "initialize response missing serverInfo: {s}", .{line}) };
            saw_init = true;
        } else if (id == 2) {
            if (!hasResultKey(gpa, line, "tools")) return .{ .bad = failAlloc(gpa, "tools/list response missing tools: {s}", .{line}) };
            saw_list = true;
        }
    }
    if (!saw_init or !saw_list) return .{ .missing = .{ .init = saw_init, .list = saw_list } };
    return .complete;
}

fn missingResponses(gpa: Allocator, init: bool, list: bool) SelftestResult {
    return failAlloc(gpa, "did not see both initialize and tools/list responses (initialize: {}, tools/list: {})", .{ init, list });
}

/// The failure for `output`, or null when both responses are present and sane.
fn checkResponses(gpa: Allocator, output: []const u8) ?SelftestResult {
    return switch (scanResponses(gpa, output)) {
        .complete => null,
        .bad => |failure| failure,
        .missing => |m| missingResponses(gpa, m.init, m.list),
    };
}

/// The most output the serve leg reads: two response lines, the tool list included, fit far inside.
const max_serve_output: usize = 16 * 1024 * 1024;

/// Spawns `binary_path serve`, sends `initialize` and `tools/list`, closes stdin, and checks both
/// answered sanely. Responses can arrive in either order (the loop dispatches each call
/// concurrently), so this matches by JSON-RPC `id` rather than assuming send order. A correct server
/// exits on its own once stdin is closed; one that does not is a failure too.
fn serveLeg(gpa: Allocator, io: Io, binary_path: []const u8, opts: Options) !?SelftestResult {
    const res = proc.runCaptured(gpa, io, &.{ binary_path, "serve" }, .{
        .input = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}\n",
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(opts.timeout_ms), .clock = .awake } },
        .stdout = .{ .stop = max_serve_output },
    }) catch |e| return failAlloc(gpa, "could not run '{s} serve': {s}", .{ binary_path, @errorName(e) });
    defer res.deinit(gpa);
    if (res.timed_out) {
        // A response with the wrong content is that failure. Otherwise the output says whether the
        // build never answered (neither id seen), answered in part, or answered and never exited.
        switch (scanResponses(gpa, res.stdout)) {
            .bad => |failure| return failure,
            .missing => |m| {
                if (!m.init and !m.list)
                    return failAlloc(gpa, "'{s} serve' did not answer within {d} ms", .{ binary_path, opts.timeout_ms });
                return missingResponses(gpa, m.init, m.list);
            },
            .complete => {},
        }
        return failAlloc(gpa, "'{s} serve' did not exit at end of input within {d} ms", .{ binary_path, opts.timeout_ms });
    }
    if (res.stdout_dropped > 0) return failAlloc(gpa, "serve printed over {d} bytes without two response lines", .{max_serve_output});
    if (checkResponses(gpa, res.stdout)) |failure| return failure;
    return null;
}

/// Spawns `binary_path scope-check`, feeds it `case.hookInput()`, and checks its exit code.
fn scopeLeg(gpa: Allocator, io: Io, binary_path: []const u8, comptime case: ScopeCase, opts: Options) !?SelftestResult {
    const res = proc.runCaptured(gpa, io, &.{ binary_path, "scope-check" }, .{
        .input = case.hookInput(),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(opts.timeout_ms), .clock = .awake } },
    }) catch |e| return failAlloc(gpa, "could not run '{s} scope-check': {s}", .{ binary_path, @errorName(e) });
    defer res.deinit(gpa);
    if (res.timed_out) return failAlloc(gpa, "'{s} scope-check' did not exit within {d} ms", .{ binary_path, opts.timeout_ms });
    const code: u8 = switch (res.term.?) {
        .exited => |c| c,
        else => 255,
    };
    if (code != case.want_exit)
        return failAlloc(gpa, "canned scope-check: a subagent's {s} expected exit {d}, got {d}", .{ case.tool_name, case.want_exit, code });
    return null;
}

fn runAgainstBinary(gpa: Allocator, io: Io, binary_path: []const u8, opts: Options) !SelftestResult {
    if (try serveLeg(gpa, io, binary_path, opts)) |failure| return failure;
    inline for (scope_cases) |c| if (try scopeLeg(gpa, io, binary_path, c, opts)) |failure| return failure;
    return .{ .ok = true, .detail = "initialize, tools/list and the canned scope-checks (a denied and an allowed subagent call) all passed" };
}

fn runInProcess(gpa: Allocator, io: Io) !SelftestResult {
    if (checkScopeDecisions(gpa, io)) |failure| return failure;

    var srv = mcp.Server(Ctx).init(gpa, io, .{}, registry.tool_table, "workbench", "in-process-selftest");
    defer srv.deinit();
    const input = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}\n";
    var reader: Io.Reader = .fixed(input);
    var writer: Io.Writer.Allocating = .init(gpa);
    defer writer.deinit();
    try srv.serve(&reader, &writer.writer);

    if (checkResponses(gpa, writer.written())) |failure| return failure;
    return .{ .ok = true, .detail = "in-process initialize, tools/list and the canned scope-checks all passed" };
}

/// Drives `initialize`, `tools/list` and the canned `scope-check` cases against either a real
/// spawned `<binary_path>` (when given) or, when `binary_path` is null, this same process's own
/// registry (see this file's doc comment for the in-process fallback). A failure's `detail` is
/// allocated from `gpa` (callers pass an arena).
pub fn run(gpa: Allocator, io: Io, binary_path: ?[]const u8) !SelftestResult {
    return runWith(gpa, io, binary_path, .{});
}

pub fn runWith(gpa: Allocator, io: Io, binary_path: ?[]const u8, opts: Options) !SelftestResult {
    if (binary_path) |p| return runAgainstBinary(gpa, io, p, opts);
    return runInProcess(gpa, io);
}

// ── tests ──────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;
const ts = @import("test_support");
const build_options = @import("build_options");

test "selftest: in-process fallback passes against this build's own registry" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const res = try run(arena_state.allocator(), testing.io, null);
    try testing.expect(res.ok);
}

test "selftest: against the freshly built workbench binary, if this test build can locate one" {
    const path: ?[]const u8 = build_options.workbench_test_bin_path;
    if (path == null or path.?.len == 0) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const res = try run(arena_state.allocator(), testing.io, path);
    if (!res.ok) std.debug.print("selftest against built binary failed: {s}\n", .{res.detail});
    try testing.expect(res.ok);
}

/// Writes an executable `/bin/sh` script standing in for a staged binary, returning its absolute
/// path (arena-owned). `$1` is the mode (`serve` or `scope-check`).
fn fakeBinary(arena: Allocator, io: Io, dir: Io.Dir, name: []const u8, body: []const u8) ![]const u8 {
    const script = try arena.print("#!/bin/sh\n{s}\n", .{body});
    try dir.writeFile(io, .{ .sub_path = name, .data = script, .flags = .{ .permissions = .executable_file } });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try dir.realPath(io, &buf);
    return Io.Dir.path.join(arena, &.{ buf[0..n], name });
}

/// A `serve` that answers both requests correctly, then exits at end of input.
const good_serve =
    \\if [ "$1" = serve ]; then
    \\  cat >/dev/null
    \\  printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"serverInfo":{"name":"fake"}}}' '{"jsonrpc":"2.0","id":2,"result":{"tools":[]}}'
    \\  exit 0
    \\fi
;

/// A `scope-check` with the real table's behaviour for the canned cases.
const good_scope =
    \\input=$(cat)
    \\case "$input" in
    \\  *server_install*) exit 2 ;;
    \\  *) exit 0 ;;
    \\esac
;

test "selftest: a staged binary that crashes, prints a non-object line, or hangs FAILS the selftest instead of panicking or blocking the installer; a well-behaved one passes (review A3)" {
    // POSIX-only: every stand-in binary is a `#!/bin/sh` script (`cat`, `printf`, `sleep`),
    // which Windows cannot execute.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const opts: Options = .{ .timeout_ms = 1500 };

    const Case = struct { name: []const u8, body: []const u8, detail: []const u8 };
    const bad = [_]Case{
        // exits at once with no output: end of stream before any line
        .{ .name = "silent", .body = "exit 1", .detail = "did not see both" },
        // one response, then exits: end of stream after a line with no trailing second one
        .{ .name = "oneline", .body = "cat >/dev/null; printf '%s' '{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"serverInfo\":{}}}'", .detail = "did not see both" },
        // JSON lines that are not objects, and an object whose result is not one
        .{ .name = "nonobject", .body = "cat >/dev/null; printf '%s\\n' '[1]' '{\"id\":1,\"result\":[]}' '\"x\"'", .detail = "missing serverInfo" },
        // never answers
        .{ .name = "hang", .body = "exec sleep 30", .detail = "did not answer within" },
    };
    for (bad) |c| {
        const path = try fakeBinary(arena, io, tmp.dir, c.name, c.body);
        const start = Io.Clock.awake.now(io);
        const res = try runWith(arena, io, path, opts);
        const elapsed_ms = @divTrunc(Io.Clock.awake.now(io).nanoseconds - start.nanoseconds, std.time.ns_per_ms);
        if (res.ok or std.mem.find(u8, res.detail, c.detail) == null) {
            std.debug.print("case {s}: ok={} detail={s}\n", .{ c.name, res.ok, res.detail });
            return error.TestUnexpectedResult;
        }
        try testing.expect(elapsed_ms < 5000); // bounded by the deadline, never the child's 30 s
    }

    const good = try fakeBinary(arena, io, tmp.dir, "good", good_serve ++ "\n" ++ good_scope);
    const res = try runWith(arena, io, good, opts);
    if (!res.ok) std.debug.print("well-behaved fake failed: {s}\n", .{res.detail});
    try testing.expect(res.ok);
}

test "selftest: a notification line before the responses passes; a timeout with one response and a notification is judged by the ids seen" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const opts: Options = .{ .timeout_ms = 3000 };

    const notified = try fakeBinary(arena, io, tmp.dir, "notified",
        \\if [ "$1" = serve ]; then
        \\  cat >/dev/null
        \\  printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/message","params":{}}' '{"jsonrpc":"2.0","id":2,"result":{"tools":[]}}' '{"jsonrpc":"2.0","id":1,"result":{"serverInfo":{"name":"fake"}}}'
        \\  exit 0
        \\fi
        \\
    ++ good_scope);
    const ok = try runWith(arena, io, notified, opts);
    if (!ok.ok) std.debug.print("notification before the responses failed: {s}\n", .{ok.detail});
    try testing.expect(ok.ok);

    // A notification and one response, then a hang: two lines, but only one response id.
    const half = try fakeBinary(arena, io, tmp.dir, "half", "printf '%s\\n' '{\"method\":\"x\"}' '{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"serverInfo\":{}}}'; exec sleep 30");
    const bad = try runWith(arena, io, half, .{ .timeout_ms = 1000 });
    try testing.expect(!bad.ok);
    try testing.expect(std.mem.find(u8, bad.detail, "initialize: true, tools/list: false") != null);

    // A malformed response and then a hang is reported as the malformed response.
    const wrong = try fakeBinary(arena, io, tmp.dir, "wrong", "printf '%s\\n' '{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}'; exec sleep 30");
    const wrong_res = try runWith(arena, io, wrong, .{ .timeout_ms = 1000 });
    try testing.expect(!wrong_res.ok);
    try testing.expect(std.mem.find(u8, wrong_res.detail, "missing serverInfo") != null);
}

test "selftest: a staged build whose scope-check denies everything FAILS; one whose prefix stripping regressed FAILS; the correct one passes (review A22)" {
    // POSIX-only: every stand-in binary is a `#!/bin/sh` script (`cat`, `printf`, `sleep`),
    // which Windows cannot execute.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const opts: Options = .{ .timeout_ms = 5000 };

    const deny_all = try fakeBinary(arena, io, tmp.dir, "deny-all", good_serve ++ "\ncat >/dev/null\nexit 2");
    const r1 = try runWith(arena, io, deny_all, opts);
    try testing.expect(!r1.ok);
    try testing.expect(std.mem.find(u8, r1.detail, "mcp__workbench__server_info expected exit 0") != null);

    // Knows only bare names: a prefixed name is "unknown" and denied, the prefixed install included
    // -- so the paired allow is what catches it.
    const no_strip = try fakeBinary(arena, io, tmp.dir, "no-strip", good_serve ++
        \\
        \\input=$(cat)
        \\case "$input" in
        \\  *'"tool_name":"server_install"'*) exit 2 ;;
        \\  *'"tool_name":"server_info"'*) exit 0 ;;
        \\  *) exit 2 ;;
        \\esac
    );
    const r2 = try runWith(arena, io, no_strip, opts);
    try testing.expect(!r2.ok);

    const allow_all = try fakeBinary(arena, io, tmp.dir, "allow-all", good_serve ++ "\ncat >/dev/null\nexit 0");
    const r3 = try runWith(arena, io, allow_all, opts);
    try testing.expect(!r3.ok);
    try testing.expect(std.mem.find(u8, r3.detail, "expected exit 2") != null);

    const correct = try fakeBinary(arena, io, tmp.dir, "correct", good_serve ++ "\n" ++ good_scope);
    const r4 = try runWith(arena, io, correct, opts);
    if (!r4.ok) std.debug.print("correct fake failed: {s}\n", .{r4.detail});
    try testing.expect(r4.ok);
}
