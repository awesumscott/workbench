// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! `selftest` (`docs/server.md` "One binary, four modes"): spawns a given binary's `serve` over
//! pipes and drives `initialize`, `tools/list`, and a canned `scope-check`. `install`/
//! `server_install` gate every promotion on this passing.
//!
//! **In-process fallback.** When no binary path is available (this task's own TESTS section: "run
//! it in-process" -- e.g. a test build with no `zig-out/bin/workbench` reachable), `run(gpa, io,
//! null)` drives the SAME three checks against `registry.tool_table`/`scope.decide` directly, in
//! this process, instead of spawning anything. The scope-check leg is ALWAYS in-process either
//! way: `scope.decide` is a pure function, so testing it needs no subprocess regardless of which
//! mode is exercising `initialize`/`tools/list`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mcp = @import("mcp");
const registry = @import("registry.zig");
const scope = @import("scope.zig");

pub const SelftestResult = struct { ok: bool, detail: []const u8 };

fn fail(comptime fmt: []const u8, args: anytype) SelftestResult {
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch fmt;
    return .{ .ok = false, .detail = msg[0..msg.len] };
}

/// Runs the canned scope-check leg in-process (see this file's own doc comment: it never needs a
/// subprocess). A subagent calling `server_install` (orchestrator-only) must be denied.
fn checkScopeDecision(gpa: Allocator, io: Io) ?SelftestResult {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const decision = scope.decide(arena, io, "server_install", .null, true);
    if (decision != .deny) return fail("canned scope-check: expected server_install to be denied for a subagent, got allow", .{});
    return null;
}

fn readLineAlloc(gpa: Allocator, r: *Io.Reader) ![]u8 {
    var line: Io.Writer.Allocating = .init(gpa);
    defer line.deinit();
    _ = try r.streamDelimiterLimit(&line.writer, '\n', .limited(1 << 20));
    // `streamDelimiterLimit` streams UP TO the delimiter without consuming it (mcp.zig's own read
    // loop `toss`es it explicitly) -- without this, the next call re-finds the SAME delimiter at
    // offset 0 and returns an empty "line", which silently starves every read after the first.
    r.toss(1);
    return gpa.dupe(u8, line.written());
}

fn jsonIdOf(gpa: Allocator, line: []const u8) !?i64 {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, line, .{}) catch return null;
    defer parsed.deinit();
    const id = parsed.value.object.get("id") orelse return null;
    return switch (id) {
        .integer => |n| n,
        else => null,
    };
}

fn hasResultKey(gpa: Allocator, line: []const u8, key: []const u8) bool {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, line, .{}) catch return false;
    defer parsed.deinit();
    const result = parsed.value.object.get("result") orelse return false;
    return result.object.get(key) != null;
}

/// Spawns `binary_path serve`, sends `initialize` and `tools/list`, and checks both answered
/// sanely. Responses can arrive in either order (the loop dispatches each call concurrently), so
/// this matches by JSON-RPC `id` rather than assuming send order.
fn runAgainstBinary(gpa: Allocator, io: Io, binary_path: []const u8) !SelftestResult {
    var child = std.process.spawn(io, .{
        .argv = &.{ binary_path, "serve" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch |e| return fail("could not spawn '{s} serve': {s}", .{ binary_path, @errorName(e) });

    var stdin_buf: [4096]u8 = undefined;
    var in_w = child.stdin.?.writerStreaming(io, &stdin_buf);
    var stdout_buf: [65536]u8 = undefined;
    var out_r = child.stdout.?.readerStreaming(io, &stdout_buf);

    in_w.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}\n") catch |e|
        return fail("write initialize: {s}", .{@errorName(e)});
    in_w.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}\n") catch |e|
        return fail("write tools/list: {s}", .{@errorName(e)});
    in_w.interface.flush() catch |e| return fail("flush stdin: {s}", .{@errorName(e)});
    child.stdin.?.close(io);
    child.stdin = null;

    var saw_init = false;
    var saw_list = false;
    var i: usize = 0;
    while (i < 2) : (i += 1) {
        const line = readLineAlloc(gpa, &out_r.interface) catch |e| {
            _ = child.kill(io);
            return fail("read response line: {s}", .{@errorName(e)});
        };
        defer gpa.free(line);
        const id = (jsonIdOf(gpa, line) catch null) orelse continue;
        if (id == 1) {
            if (!hasResultKey(gpa, line, "serverInfo")) {
                _ = child.kill(io);
                return fail("initialize response missing serverInfo: {s}", .{line});
            }
            saw_init = true;
        } else if (id == 2) {
            if (!hasResultKey(gpa, line, "tools")) {
                _ = child.kill(io);
                return fail("tools/list response missing tools: {s}", .{line});
            }
            saw_list = true;
        }
    }
    _ = child.wait(io) catch {};
    if (!saw_init or !saw_list) return fail("did not see both initialize and tools/list responses", .{});

    // The canned scope-check leg: spawn `<binary> scope-check` with a fixed hook input and confirm
    // a subagent's orchestrator-only call is denied (exit code 2, per docs/server.md's hook
    // contract).
    var sc_child = std.process.spawn(io, .{
        .argv = &.{ binary_path, "scope-check" },
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch |e| return fail("could not spawn '{s} scope-check': {s}", .{ binary_path, @errorName(e) });
    var sc_buf: [512]u8 = undefined;
    var sc_w = sc_child.stdin.?.writerStreaming(io, &sc_buf);
    sc_w.interface.writeAll("{\"tool_name\":\"server_install\",\"tool_input\":{},\"agent_id\":\"selftest-subagent\"}\n") catch {};
    sc_w.interface.flush() catch {};
    sc_child.stdin.?.close(io);
    sc_child.stdin = null;
    const sc_term = sc_child.wait(io) catch |e| return fail("wait scope-check: {s}", .{@errorName(e)});
    const sc_code: u8 = switch (sc_term) {
        .exited => |c| c,
        else => 255,
    };
    if (sc_code != 2) return fail("canned scope-check: expected exit 2 (denied), got {d}", .{sc_code});

    return .{ .ok = true, .detail = "initialize, tools/list and the canned scope-check all passed" };
}

fn runInProcess(gpa: Allocator, io: Io) !SelftestResult {
    if (checkScopeDecision(gpa, io)) |failure| return failure;

    var srv = mcp.Server(void).init(gpa, io, {}, registry.tool_table, "workbench", "in-process-selftest");
    defer srv.deinit();
    const input = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}\n";
    var reader: Io.Reader = .fixed(input);
    var writer: Io.Writer.Allocating = .init(gpa);
    defer writer.deinit();
    try srv.serve(&reader, &writer.writer);

    var saw_init = false;
    var saw_list = false;
    var it = std.mem.splitScalar(u8, writer.written(), '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const id = (jsonIdOf(gpa, line) catch null) orelse continue;
        if (id == 1 and hasResultKey(gpa, line, "serverInfo")) saw_init = true;
        if (id == 2 and hasResultKey(gpa, line, "tools")) saw_list = true;
    }
    if (!saw_init or !saw_list) return fail("in-process: did not see both initialize and tools/list responses", .{});
    return .{ .ok = true, .detail = "in-process initialize, tools/list and the canned scope-check all passed" };
}

/// Drives `initialize`, `tools/list` and a canned `scope-check` against either a real spawned
/// `<binary_path> serve` (when given) or, when `binary_path` is null, this same process's own
/// registry (see this file's doc comment for the in-process fallback).
pub fn run(gpa: Allocator, io: Io, binary_path: ?[]const u8) !SelftestResult {
    if (binary_path) |p| return runAgainstBinary(gpa, io, p);
    return runInProcess(gpa, io);
}

// ── tests ──────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;
const build_options = @import("build_options");

test "selftest: in-process fallback passes against this build's own registry" {
    const res = try run(testing.allocator, testing.io, null);
    try testing.expect(res.ok);
}

test "selftest: against the freshly built workbench binary, if this test build can locate one" {
    const path: ?[]const u8 = build_options.workbench_test_bin_path;
    if (path == null or path.?.len == 0) return error.SkipZigTest;
    const res = try run(testing.allocator, testing.io, path);
    if (!res.ok) std.debug.print("selftest against built binary failed: {s}\n", .{res.detail});
    try testing.expect(res.ok);
}
