// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! MCP wiring for the scratch fs tool family (`docs/server.md` "Scratch fs"; `src/scratch.zig`'s
//! own module doc comment): `fs_mkdir`, `fs_rm`, `fs_cp`, `fs_mv`, confined to an allowlist of
//! scratch roots that `scratch.zig`'s own `config` submodule discovers from `home` -- never a
//! caller-facing parameter (`scratch.zig`, `scratch_config.zig`). `scratch.zig` itself is a plain
//! library; this file builds the four real `mcp.Tool(Ctx)` entries over it with `mcp.def`.
//!
//! **The `home` seam.** Every scratch verb takes `home` (the caller's `$HOME`, absolute) as an
//! explicit parameter rather than reading the environment itself (`scratch.zig`'s own doc comment:
//! "A future server's thin wrapper resolves that once per call from the real environment; tests
//! pass a fixture directory so no test ever touches the real `$HOME`."). `workbench_main.zig`'s
//! `main` resolves `Ctx.home` once, from `platform.homeDir(environ_map)`, before starting
//! `serve`; every test in this repository instead passes a `Ctx` naming a `testing.tmpDir`
//! fixture, so no test run ever resolves against the real `~/.local/share/workbench` or `~/.claude*`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mcp = @import("mcp");
const scratch = @import("scratch");
const platform = @import("platform");
const Ctx = @import("ctx").Ctx;

/// `Ctx.home` is null when the environment names no absolute home. Then every verb refuses
/// (`noHome`): the host config that holds the scratch roots cannot be located, and a guessed
/// location would be a cwd-relative path.
fn noHome(comptime tool: []const u8) mcp.Outcome {
    return mcp.Outcome.err(tool ++ ": " ++ platform.no_home_detail ++ "; the host config ~/.config/workbench/config.json cannot be located");
}

const jsonOk = mcp.jsonOk;

/// A refusal on the wire: `{reason, field, path, detail, lossy}` (docs/server.md "Scratch fs").
const RefusalJson = struct {
    reason: []const u8,
    field: []const u8,
    path: []const u8,
    detail: []const u8,
    /// A residue `detail` names the resolved destination and tombstones, whose real path (through a
    /// symlink) can hold bytes that are not UTF-8; each invalid sequence is then U+FFFD.
    lossy: bool = false,
};

fn refusal(arena: Allocator, r: scratch.Refused) mcp.Outcome {
    return mcp.jsonErr(arena, RefusalJson{ .reason = @tagName(r.reason), .field = @tagName(r.field), .path = r.path, .detail = r.detail });
}

// Every scratch.* call below is given `arena`, not `gpa`: the Ok/Refused payload is used only to
// build this call's JSON text (Ok has no `.deinit()` at all -- `scratch.zig` leaves that to a
// short-lived CLI's own arena, per its own doc comment), so `gpa` (the server's persistent
// allocator) would otherwise leak one allocation per call for the life of the process. `gpa` stays
// an unused parameter of the `mcp.def` calling convention.

/// The one handler all four verbs share: the verb's `Ok` payload as JSON, its refusal as the wire
/// refusal, and a Zig error as `<tool>: <error name>`.
fn handler(comptime tool: []const u8, comptime Args: type, comptime verb: anytype) fn (Ctx, Allocator, Io, Allocator, Args, *const mcp.Cancel) mcp.Outcome {
    return struct {
        fn call(ctx: Ctx, gpa: Allocator, io: Io, arena: Allocator, args: Args, _: *const mcp.Cancel) mcp.Outcome {
            _ = gpa;
            const home = ctx.home orelse return noHome(tool);
            const res = verb(io, arena, home, args) catch |e| return mcp.Outcome.err(arena.print(tool ++ ": {s}", .{@errorName(e)}) catch "oom");
            return switch (res) {
                .ok => |ok| jsonOk(arena, ok),
                .refused => |r| refusal(arena, r),
            };
        }
    }.call;
}

const fsMkdirHandler = handler("fs_mkdir", scratch.MkdirArgs, scratch.mkdir);
const fsRmHandler = handler("fs_rm", scratch.RmArgs, scratch.rm);
const fsCpHandler = handler("fs_cp", scratch.CpArgs, scratch.cp);
const fsMvHandler = handler("fs_mv", scratch.MvArgs, scratch.mv);

pub const tool_table = [_]mcp.Tool(Ctx){
    mcp.def(Ctx, scratch.MkdirArgs, "fs_mkdir", "Create a directory, and optionally its missing parents, inside an allowlisted scratch root.", .{ .cancel = .runs_to_completion }, fsMkdirHandler),
    mcp.def(Ctx, scratch.RmArgs, "fs_rm", "Remove a file, symlink, or directory inside an allowlisted scratch root.", .{ .cancel = .runs_to_completion, .destructive = true }, fsRmHandler),
    mcp.def(Ctx, scratch.CpArgs, "fs_cp", "Copy a file or (with recursive) a directory tree into an allowlisted scratch root. `from` is a read and may be any absolute path.", .{ .cancel = .runs_to_completion }, fsCpHandler),
    mcp.def(Ctx, scratch.MvArgs, "fs_mv", "Move (rename) a file, symlink, or directory between allowlisted scratch roots.", .{ .cancel = .runs_to_completion, .destructive = true }, fsMvHandler),
};

// ── tests ──────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "scratch_tools: one tool per fs_* verb" {
    try testing.expectEqual(@as(usize, 4), tool_table.len);
    const names = [_][]const u8{ "fs_mkdir", "fs_rm", "fs_cp", "fs_mv" };
    for (tool_table, names) |t, n| try testing.expectEqualStrings(n, t.name);
}

test "scratch_tools: fs_mkdir under a fixture HOME creates inside its scratch root, and refuses outside it -- never touches the real HOME" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const fake_home = buf[0..n];

    // No scratch root is configured for this fixture home, so an arbitrary absolute path under it is
    // not allowlisted. This asserts the wiring calls through with the fixture home (never the real
    // one) and that an unconfigured path is refused rather than silently allowed.
    const path = try Io.Dir.path.join(gpa, &.{ fake_home, "scratch-test-dir" });
    defer gpa.free(path);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const out = fsMkdirHandler(.{ .home = fake_home }, gpa, io, arena_state.allocator(), .{ .path = path, .parents = false }, undefined);
    // No scratch root is configured for this fixture home, so this must be a structured refusal
    // (isError), never a silent success against an unconfigured location.
    try testing.expect(out.is_error);
    try testing.expect(std.mem.find(u8, out.text, "outside_scratch_roots") != null);
}

test "01M2JST7B: a refusal whose detail names a non-UTF-8 real path is a lossy JSON string; a UTF-8 one is not" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct {
        fn detail(a: Allocator, d: []const u8) !std.json.Value {
            const out = refusal(a, .{ .reason = .copied_with_residue, .field = .to, .path = "/s/link/x", .detail = d });
            try testing.expect(out.is_error);
            return std.json.parseFromSliceLeaky(std.json.Value, a, out.text, .{});
        }
    };
    const latin = try Case.detail(arena, "the copy committed -- /s/caf\xe9/x holds the complete copy");
    try testing.expectEqualStrings("the copy committed -- /s/caf\u{FFFD}/x holds the complete copy", latin.object.get("detail").?.string);
    try testing.expect(latin.object.get("lossy").?.bool);
    const utf8 = try Case.detail(arena, "the copy committed -- /s/caf\xc3\xa9/x holds the complete copy");
    try testing.expect(!utf8.object.get("lossy").?.bool);
}

test "scratch_tools: a Zig error from a verb is reported by its name, not as a generic I/O error" {
    const Failing = struct {
        fn verb(_: Io, _: Allocator, _: []const u8, _: scratch.MkdirArgs) !scratch.MkdirOutcome {
            return error.AccessDenied;
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const out = handler("fs_mkdir", scratch.MkdirArgs, Failing.verb)(.{ .home = "/h" }, testing.allocator, testing.io, arena_state.allocator(), .{ .path = "/x", .parents = false }, undefined);
    try testing.expect(out.is_error);
    try testing.expectEqualStrings("fs_mkdir: AccessDenied", out.text);
}
