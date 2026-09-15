// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! `workbench` -- one Zig executable, four modes (`docs/server.md` "One binary, four modes"):
//! `serve` (the stdio MCP server over `registry.tool_table`), `scope-check` (the PreToolUse hook's
//! decision, `scope.decide`), `selftest` (drives `initialize`/`tools/list`/a canned scope-check
//! against a given binary or in-process), and `install` (build-and-promote, the same code
//! `server_install` runs). `edt` stays its own CLI binary on `PATH`; this executable has no CLI
//! verbs of its own for git or processes -- humans already have git, and the arc's CLI-stays rule
//! protects existing CLIs, not new ones.
//!
//! **Registration is deliberately NOT done here.** `claude mcp add --scope user workbench -- ...`
//! and the PreToolUse hook's line in `~/.claude/settings.json` are claude-harness's installer's job
//! (a separate carrier, `docs/server.md` "Registration, install and updates") -- this binary never
//! writes `~/.claude.json` or `~/.claude/settings.json`. Filed as a follow-on per this task's own
//! instruction; see this task's tracker note.

const std = @import("std");
const Io = std.Io;
const mcp = @import("mcp");
const registry = @import("registry.zig");
const scope = @import("scope.zig");
const selftest = @import("selftest.zig");
const install = @import("install.zig");
const scratch_tools = @import("scratch_tools.zig");
const server_tools = @import("server_tools.zig");
const build_options = @import("build_options");

const usage =
    \\workbench -- the cross-project MCP server (docs/server.md)
    \\
    \\  workbench serve                 run the stdio MCP server over registry.tool_table
    \\  workbench scope-check           the PreToolUse hook's decision (reads JSON on stdin)
    \\  workbench selftest [<binary>]   drive initialize/tools/list/scope-check against <binary>,
    \\                                  or in-process when no binary is given
    \\  workbench install <source>      build from <source> (or "prev") and promote it
;

fn defaultInstallPrefix(gpa: std.mem.Allocator, home: []const u8) []const u8 {
    return std.fs.path.join(gpa, &.{ home, ".local", "share", "workbench" }) catch home;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();

    // `arena` (never freed until process exit, per `std.process.Init`'s own doc comment) -- a
    // one-shot CLI's argv list has no reason to pay for `gpa`'s leak accounting.
    var argl: std.ArrayList([]const u8) = .empty;
    var args_it = init.minimal.args.iterate();
    while (args_it.next()) |a| try argl.append(arena, a);
    const argv = argl.items;

    var out_buf: [4096]u8 = undefined;
    var out_w = Io.File.stdout().writerStreaming(io, &out_buf);
    const out = &out_w.interface;
    defer out.flush() catch {};
    var err_buf: [4096]u8 = undefined;
    var err_w = Io.File.stderr().writerStreaming(io, &err_buf);
    const err_out = &err_w.interface;
    defer err_out.flush() catch {};

    if (argv.len < 2) {
        try err_out.writeAll(usage ++ "\n");
        try err_out.flush();
        std.process.exit(2);
    }

    const home = init.environ_map.get("HOME") orelse "";
    scratch_tools.home_dir = home;
    server_tools.install_prefix = defaultInstallPrefix(arena, home);

    const mode = argv[1];

    if (std.mem.eql(u8, mode, "serve")) {
        var srv = mcp.Server(void).init(gpa, io, {}, registry.tool_table, "workbench", build_options.build_id);
        defer srv.deinit();
        var in_buf: [65536]u8 = undefined;
        var in_r = Io.File.stdin().readerStreaming(io, &in_buf);
        try srv.serve(&in_r.interface, out);
        return;
    }

    if (std.mem.eql(u8, mode, "scope-check")) {
        var in_buf: [4096]u8 = undefined;
        var in_r = Io.File.stdin().readerStreaming(io, &in_buf);
        const body = in_r.interface.allocRemaining(arena, .limited(1 << 20)) catch {
            const code = try mcp.emitDecision(err_out, .{ .deny = "could not read hook input from stdin" });
            std.process.exit(code);
        };
        const parsed = mcp.parseHookInput(arena, body);
        const decision = switch (parsed) {
            .refused => |d| d,
            .ok => |hi| scope.decide(arena, io, hi.tool_name, hi.tool_input, hi.agent_id != null),
        };
        const code = try mcp.emitDecision(err_out, decision);
        std.process.exit(code);
    }

    if (std.mem.eql(u8, mode, "selftest")) {
        const bin: ?[]const u8 = if (argv.len > 2) argv[2] else null;
        // `arena` (`init.arena`, cleaned automatically at process exit): a one-shot CLI invocation
        // never needs `gpa`'s leak accounting.
        const res = try selftest.run(arena, io, bin);
        if (!res.ok) {
            try err_out.print("selftest FAILED: {s}\n", .{res.detail});
            try err_out.flush();
            std.process.exit(1);
        }
        try out.print("selftest OK: {s}\n", .{res.detail});
        return;
    }

    if (std.mem.eql(u8, mode, "install")) {
        if (argv.len < 3) {
            try err_out.writeAll("workbench install: a source checkout path (or \"prev\") is required\n");
            try err_out.flush();
            std.process.exit(2);
        }
        const res = try install.installOrSwap(arena, io, .{ .prefix = server_tools.install_prefix, .source = argv[2] });
        if (!res.ok) {
            try err_out.print("install FAILED: {s}\n", .{res.detail});
            try err_out.flush();
            std.process.exit(1);
        }
        try out.print("install OK: {s} (build_id={s})\n", .{ res.detail, res.build_id });
        return;
    }

    try err_out.writeAll(usage ++ "\n");
    try err_out.flush();
    std.process.exit(2);
}

// ── tests ──────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "serve: tools/list includes every registered family, and an edt tool call applies a real edit under testing.tmpDir while a count mismatch refuses" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    try tmp.dir.writeFile(io, .{ .sub_path = "f.txt", .data = "alpha beta" });

    var srv = mcp.Server(void).init(gpa, io, {}, registry.tool_table, "workbench", "test");
    defer srv.deinit();

    const apply_req = try std.fmt.allocPrint(gpa, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}}\n" ++
        "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{{\"name\":\"edt_replace\",\"arguments\":{{\"root\":\"{s}\",\"file\":\"f.txt\",\"find\":\"beta\",\"to\":\"gamma\",\"count\":1}}}}}}\n" ++
        "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{{\"name\":\"edt_replace\",\"arguments\":{{\"root\":\"{s}\",\"file\":\"f.txt\",\"find\":\"nonexistent\",\"to\":\"x\",\"count\":1}}}}}}\n", .{ root, root });
    defer gpa.free(apply_req);

    var reader: Io.Reader = .fixed(apply_req);
    var writer: Io.Writer.Allocating = .init(gpa);
    defer writer.deinit();
    try srv.serve(&reader, &writer.writer);

    const output = writer.written();
    for ([_][]const u8{ "edt_apply", "process_list", "wait", "fs_mkdir", "server_info" }) |name| {
        try testing.expect(std.mem.indexOf(u8, output, name) != null);
    }
    const content = try tmp.dir.readFileAlloc(io, "f.txt", gpa, .limited(4096));
    defer gpa.free(content);
    try testing.expectEqualStrings("alpha gamma", content);
    try testing.expect(std.mem.indexOf(u8, output, "\"isError\":true") != null);
}

// Pulls every new module's own `test` blocks into `zig build test` (edt.zig's own doc comment on
// this exact mechanism: Zig only discovers `test` blocks by walking relative `@import` edges from
// a root's own root_source_file, and a bare re-export/import is not enough on its own -- something
// must actually REFERENCE the imported container's decls). `host_tools`/`wait_tools`'s own test
// blocks are already collected by their own dedicated `addTest` steps in `build.zig`; referencing
// `registry.zig` here (which only re-exports their VALUES, never their containers) does not
// duplicate them.
test {
    std.testing.refAllDecls(@import("edt_tools.zig"));
    std.testing.refAllDecls(@import("scratch_tools.zig"));
    std.testing.refAllDecls(@import("server_tools.zig"));
    std.testing.refAllDecls(@import("scope.zig"));
    std.testing.refAllDecls(@import("registry.zig"));
    std.testing.refAllDecls(@import("selftest.zig"));
    std.testing.refAllDecls(@import("install.zig"));
}
