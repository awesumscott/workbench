// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! `workbench` -- one Zig executable, four modes (`docs/server.md` "One binary, four modes"):
//! `serve` (the stdio MCP server over `registry.tool_table`), `scope-check` (the PreToolUse hook's
//! decision, `scope.decide`), `selftest` (drives `initialize`/`tools/list`/paired canned
//! scope-checks against a given binary or in-process), and `install` (build-and-promote, the same code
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
const builtin = @import("builtin");
const Io = std.Io;
const mcp = @import("mcp");
const registry = @import("registry.zig");
const scope = @import("scope.zig");
const selftest = @import("selftest.zig");
const scratch_tools = @import("scratch_tools.zig");
const server_tools = @import("server_tools.zig");
const exe_tools = @import("exe_tools");
const platform = @import("platform");
const build_options = @import("build_options");

/// This server's name: the MCP `serverInfo.name`, and the lead of every `scope-check` deny line
/// (`mcp.emitDecision` takes it from the caller, since that module is shared with other servers).
const server_name = "workbench";

/// This server's MCP `serverInfo.version`: the package's `build.zig.zon` `.version`, a function of
/// the source, so a configure with no source change recompiles nothing. It names a release, never a
/// build: the build id is `server_info`'s SHA-256 of the binary (docs/server.md "Registration,
/// install and updates"), and a second compiled-in id would be a second number for one build.
const server_version = build_options.version;

const usage =
    \\workbench -- the cross-project MCP server (docs/server.md)
    \\
    \\  workbench serve                 run the stdio MCP server over registry.tool_table
    \\  workbench scope-check           the PreToolUse hook's decision (reads JSON on stdin)
    \\  workbench selftest [<binary>]   drive initialize/tools/list/scope-check against <binary>,
    \\                                  or in-process when no binary is given
    \\  workbench install <source>      build from <source> (or "prev") and promote it
;

/// The `scope-check` mode: reads one PreToolUse hook input from `in`, decides, renders the decision
/// to `err_out`, and returns the exit code (0 allow, 2 deny). The input is read up to
/// `mcp.max_request_bytes`, the server's own request-line cap -- a smaller cap here denied an
/// orchestrator call the server would have accepted, before `agent_id` was even parsed (review
/// A24).
fn scopeCheck(arena: std.mem.Allocator, io: Io, in: *Io.Reader, err_out: *Io.Writer) Io.Writer.Error!u8 {
    const body = in.allocRemaining(arena, .limited(mcp.max_request_bytes)) catch
        return mcp.emitDecision(err_out, server_name, .{ .deny = "could not read hook input from stdin (or it exceeds the server's request size cap)" });
    const decision = switch (mcp.parseHookInput(arena, body)) {
        .refused => |d| d,
        .ok => |hi| scope.decide(arena, io, hi.tool_name, hi.tool_input, hi.agent_id != null),
    };
    return mcp.emitDecision(err_out, server_name, decision);
}

/// `<home>/.local/share/workbench` (docs/server.md "Registration, install and updates"), on both
/// platforms: the documented layout is `~`-relative, and `home` is the resolved, absolute one.
fn defaultInstallPrefix(gpa: std.mem.Allocator, home: []const u8) ![]const u8 {
    return Io.Dir.path.join(gpa, &.{ home, ".local", "share", "workbench" });
}

/// Resolve the home directory once (`platform.homeDir`) and hand it to every module that locates a
/// per-user file under it. Null leaves each of them refusing by name, never guessing a cwd-relative
/// path.
fn setHome(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) !void {
    const home = platform.homeDir(env);
    scratch_tools.home_dir = home;
    exe_tools.home_dir = home;
    server_tools.install_prefix = if (home) |h| try defaultInstallPrefix(gpa, h) else null;
}

pub fn main(init: std.process.Init) !void {
    // Before anything can install over this image: `server_info` hashes the build this process runs, which
    // on Windows only a handle opened at startup still names after an install (`platform.pinSelfImage`).
    platform.pinSelfImage();
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();

    // `arena` (never freed until process exit, per `std.process.Init`'s own doc comment) -- a
    // one-shot CLI's argv list has no reason to pay for `gpa`'s leak accounting.
    var argl: std.ArrayList([]const u8) = .empty;
    // `iterateAllocator`, not `iterate`: the Windows command line must be decoded into a buffer.
    var args_it = try init.minimal.args.iterateAllocator(arena);
    defer args_it.deinit();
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

    try setHome(arena, init.environ_map);

    const mode = argv[1];

    if (std.mem.eql(u8, mode, "serve")) {
        var srv = mcp.Server(void).init(gpa, io, {}, registry.tool_table, server_name, server_version);
        defer srv.deinit();
        srv.root_hint = server_tools.cwdWorkTreeTop;
        var in_buf: [65536]u8 = undefined;
        var in_r = Io.File.stdin().readerStreaming(io, &in_buf);
        try srv.serve(&in_r.interface, out);
        return;
    }

    if (std.mem.eql(u8, mode, "scope-check")) {
        var in_buf: [4096]u8 = undefined;
        var in_r = Io.File.stdin().readerStreaming(io, &in_buf);
        const code = try scopeCheck(arena, io, &in_r.interface, err_out);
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
        const outcome = switch (try server_tools.installFromSource(arena, io, argv[2])) {
            .bad_source => {
                try err_out.print("install FAILED: {s}\n", .{server_tools.bad_source_detail});
                try err_out.flush();
                std.process.exit(2);
            },
            .no_install_prefix => {
                try err_out.print("install FAILED: {s}\n", .{server_tools.no_install_prefix_detail});
                try err_out.flush();
                std.process.exit(1);
            },
            .done => |o| o,
        };
        const text = try server_tools.installText(arena, outcome);
        if (!outcome.succeeded()) {
            try err_out.print("install FAILED: {s}\n", .{text});
            try err_out.flush();
            std.process.exit(1);
        }
        try out.print("install OK: {s}\n", .{text});
        return;
    }

    try err_out.writeAll(usage ++ "\n");
    try err_out.flush();
    std.process.exit(2);
}

// ── tests ──────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;

/// The `serverInfo.version` in one `initialize` response line, owned by `gpa`.
fn initializeServerVersion(gpa: std.mem.Allocator, line: []const u8) ![]const u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, line, .{});
    defer parsed.deinit();
    const info = parsed.value.object.get("result").?.object.get("serverInfo").?.object;
    try testing.expectEqualStrings(server_name, info.get("name").?.string);
    return gpa.dupe(u8, info.get("version").?.string);
}

const initialize_request = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}\n";

test "serve: initialize's serverInfo.version is build.zig.zon's .version, in-process and from the built binary (01M2K2W12)" {
    const gpa = testing.allocator;
    const io = testing.io;

    // The expected value comes from the package manifest itself, parsed here, not from build.zig's
    // reading of it -- so a build.zig that sends anything else (the old configure timestamp) fails.
    const Manifest = struct { version: []const u8 };
    var manifest_arena: std.heap.ArenaAllocator = .init(gpa);
    defer manifest_arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const manifest = try std.zon.parse.fromSlice(Manifest, .{
        .gpa = gpa,
        .arena = manifest_arena.allocator(),
        .source = @embedFile("build_zon"),
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    });
    _ = try std.SemanticVersion.parse(manifest.version);

    var srv = mcp.Server(void).init(gpa, io, {}, registry.tool_table, server_name, server_version);
    defer srv.deinit();
    var reader: Io.Reader = .fixed(initialize_request);
    var writer: Io.Writer.Allocating = .init(gpa);
    defer writer.deinit();
    try srv.serve(&reader, &writer.writer);
    const in_process = try initializeServerVersion(gpa, std.mem.trim(u8, writer.written(), "\n"));
    defer gpa.free(in_process);
    try testing.expectEqualStrings(manifest.version, in_process);

    // The shipped executable's own options module, not the test build's.
    const bin = build_options.workbench_test_bin_path;
    if (bin.len == 0) return error.SkipZigTest;
    var child = try std.process.spawn(io, .{ .argv = &.{ bin, "serve" }, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore });
    defer child.kill(io);
    {
        var in_buf: [256]u8 = undefined;
        var in_w = child.stdin.?.writerStreaming(io, &in_buf);
        try in_w.interface.writeAll(initialize_request);
        try in_w.interface.flush();
        child.stdin.?.close(io);
        child.stdin = null;
    }
    var out_buf: [4096]u8 = undefined;
    var out_r = child.stdout.?.readerStreaming(io, &out_buf);
    const out = try out_r.interface.allocRemaining(gpa, .limited(1 << 20));
    defer gpa.free(out);
    _ = try child.wait(io);
    const from_binary = try initializeServerVersion(gpa, std.mem.trim(u8, out, "\n"));
    defer gpa.free(from_binary);
    try testing.expectEqualStrings(manifest.version, from_binary);
}

test "serve: tools/list includes every registered family, and an edt tool call applies a real edit under testing.tmpDir while a count mismatch refuses" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    try tmp.dir.writeFile(io, .{ .sub_path = "f.txt", .data = "alpha beta" });

    var srv = mcp.Server(void).init(gpa, io, {}, registry.tool_table, "workbench", "test");
    defer srv.deinit();

    const apply_req = try gpa.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}}\n" ++
        "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{{\"name\":\"edt_replace\",\"arguments\":{{\"root\":{f},\"file\":\"f.txt\",\"find\":\"beta\",\"to\":\"gamma\",\"count\":1}}}}}}\n" ++
        "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{{\"name\":\"edt_replace\",\"arguments\":{{\"root\":{f},\"file\":\"f.txt\",\"find\":\"nonexistent\",\"to\":\"x\",\"count\":1}}}}}}\n", .{ std.json.fmt(root, .{}), std.json.fmt(root, .{}) });
    defer gpa.free(apply_req);

    var reader: Io.Reader = .fixed(apply_req);
    var writer: Io.Writer.Allocating = .init(gpa);
    defer writer.deinit();
    try srv.serve(&reader, &writer.writer);

    const output = writer.written();
    for ([_][]const u8{ "edt_apply", "process_list", "wait", "fs_mkdir", "server_info" }) |name| {
        try testing.expect(std.mem.find(u8, output, name) != null);
    }
    const content = try tmp.dir.readFileAlloc(io, "f.txt", gpa, .limited(4096));
    defer gpa.free(content);
    try testing.expectEqualStrings("alpha gamma", content);
    try testing.expect(std.mem.find(u8, output, "\"isError\":true") != null);
}

test "scope-check: an orchestrator hook input larger than 1 MiB (but under the server's cap) is allowed; a subagent's orchestrator-only call of the same size is still denied (review A24)" {
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const big = try arena.alloc(u8, 2 * 1024 * 1024);
    @memset(big, 'x');
    for ([_]struct { agent: []const u8, tool: []const u8, code: u8 }{
        .{ .agent = "", .tool = "mcp__workbench__server_install", .code = 0 },
        .{ .agent = ",\"agent_id\":\"lane\"", .tool = "mcp__workbench__server_install", .code = 2 },
        .{ .agent = ",\"agent_id\":\"lane\"", .tool = "mcp__workbench__server_info", .code = 0 },
    }) |c| {
        const input = try arena.print("{{\"tool_name\":\"{s}\",\"tool_input\":{{\"source\":\"{s}\"}}{s}}}", .{ c.tool, big, c.agent });
        var reader: Io.Reader = .fixed(input);
        var err_w: Io.Writer.Allocating = .init(gpa);
        defer err_w.deinit();
        try testing.expectEqual(c.code, try scopeCheck(arena, testing.io, &reader, &err_w.writer));
    }

    // Paired: input beyond the cap is denied, never allowed.
    const huge = try arena.alloc(u8, mcp.max_request_bytes + 1);
    @memset(huge, ' ');
    var reader: Io.Reader = .fixed(huge);
    var err_w: Io.Writer.Allocating = .init(gpa);
    defer err_w.deinit();
    try testing.expectEqual(@as(u8, 2), try scopeCheck(arena, testing.io, &reader, &err_w.writer));
}

test "scope-check: a subagent's denied call names workbench in the deny line; an allowed call writes nothing (01M2JS4FC)" {
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var denied_in: Io.Reader = .fixed("{\"tool_name\":\"mcp__workbench__server_install\",\"agent_id\":\"lane\"}");
    var denied_err: Io.Writer.Allocating = .init(gpa);
    defer denied_err.deinit();
    try testing.expectEqual(@as(u8, 2), try scopeCheck(arena, testing.io, &denied_in, &denied_err.writer));
    try testing.expect(std.mem.startsWith(u8, denied_err.written(), "workbench scope-check: denied -- "));

    var allowed_in: Io.Reader = .fixed("{\"tool_name\":\"mcp__workbench__server_info\",\"agent_id\":\"lane\"}");
    var allowed_err: Io.Writer.Allocating = .init(gpa);
    defer allowed_err.deinit();
    try testing.expectEqual(@as(u8, 0), try scopeCheck(arena, testing.io, &allowed_in, &allowed_err.writer));
    try testing.expectEqual(@as(usize, 0), allowed_err.written().len);
}

test "serve: a relative root reaching the real registry (edt_replace \"main\", git_add \"\", server_info \"src\") is refused as isError and the server keeps serving (review A2)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var srv = mcp.Server(void).init(gpa, io, {}, registry.tool_table, "workbench", "test");
    defer srv.deinit();
    srv.root_hint = server_tools.cwdWorkTreeTop;
    const req =
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"edt_replace\",\"arguments\":{\"root\":\"main\",\"file\":\"f.txt\",\"find\":\"a\",\"to\":\"b\",\"count\":1}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"git_add\",\"arguments\":{\"root\":\"\",\"paths\":[\"x\"]}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"server_info\",\"arguments\":{\"root\":\"src\"}}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"server_info\",\"arguments\":{}}}\n";
    var reader: Io.Reader = .fixed(req);
    var writer: Io.Writer.Allocating = .init(gpa);
    defer writer.deinit();
    try srv.serve(&reader, &writer.writer);

    var refused: usize = 0;
    var answered: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, writer.written(), '\n');
    while (lines.next()) |line| {
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, line, .{});
        defer parsed.deinit();
        const result = parsed.value.object.get("result").?.object;
        const text = result.get("content").?.array.items[0].object.get("text").?.string;
        if (result.get("isError").?.bool) {
            refused += 1;
            try testing.expect(std.mem.find(u8, text, "absolute path") != null);
            try testing.expect(std.mem.find(u8, text, "did you mean") != null); // cwd is the workbench checkout
        } else {
            answered += 1;
            try testing.expect(std.mem.find(u8, text, "build_id") != null);
        }
    }
    try testing.expectEqual(@as(usize, 3), refused);
    try testing.expectEqual(@as(usize, 1), answered);
}

const abs_home = if (builtin.os.tag == .windows) "C:\\Users\\u" else "/home/u";

test "setHome: an absolute home feeds every consumer and the install prefix is <home>/.local/share/workbench" {
    const gpa = testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME", abs_home);
    const saved = .{ scratch_tools.home_dir, exe_tools.home_dir, server_tools.install_prefix };
    defer {
        scratch_tools.home_dir, exe_tools.home_dir, server_tools.install_prefix = saved;
    }
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    try setHome(arena_state.allocator(), &env);
    try testing.expectEqualStrings(abs_home, scratch_tools.home_dir.?);
    try testing.expectEqualStrings(abs_home, exe_tools.home_dir.?);
    const want = try Io.Dir.path.join(gpa, &.{ abs_home, ".local", "share", "workbench" });
    defer gpa.free(want);
    try testing.expectEqualStrings(want, server_tools.install_prefix.?);
    // The installed file is named the way the OS finds a program.
    try testing.expect(std.mem.endsWith(u8, server_tools.binary_name, if (builtin.os.tag == .windows) ".exe" else "workbench"));
}

test "no home in the environment: exe_run, fs_* and server_install refuse naming the variables, server_info still answers, and the server keeps serving (not a panic)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", "x");
    // A relative value is no home either.
    try env.put("HOME", "rel");
    if (builtin.os.tag == .windows) try env.put("USERPROFILE", "");
    const saved = .{ scratch_tools.home_dir, exe_tools.home_dir, server_tools.install_prefix };
    defer {
        scratch_tools.home_dir, exe_tools.home_dir, server_tools.install_prefix = saved;
    }
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    try setHome(arena_state.allocator(), &env);
    try testing.expect(scratch_tools.home_dir == null and exe_tools.home_dir == null and server_tools.install_prefix == null);

    var srv = mcp.Server(void).init(gpa, io, {}, registry.tool_table, "workbench", "test");
    defer srv.deinit();
    const exe_path = if (builtin.os.tag == .windows) "C:\\x\\a.exe" else "/x/a.exe";
    const dir_path = if (builtin.os.tag == .windows) "C:\\x\\d" else "/x/d";
    const src_path = if (builtin.os.tag == .windows) "C:\\x\\src" else "/x/src";
    const req = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{{\"name\":\"exe_run\",\"arguments\":{{\"exe\":{f},\"timeout_s\":1}}}}}}\n" ++
            "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{{\"name\":\"fs_mkdir\",\"arguments\":{{\"path\":{f}}}}}}}\n" ++
            "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{{\"name\":\"server_install\",\"arguments\":{{\"source\":{f}}}}}}}\n" ++
            "{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{{\"name\":\"server_info\",\"arguments\":{{}}}}}}\n",
        .{ std.json.fmt(exe_path, .{}), std.json.fmt(dir_path, .{}), std.json.fmt(src_path, .{}) },
    );
    defer gpa.free(req);
    var reader: Io.Reader = .fixed(req);
    var writer: Io.Writer.Allocating = .init(gpa);
    defer writer.deinit();
    try srv.serve(&reader, &writer.writer);

    var n: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, writer.written(), '\n');
    while (lines.next()) |line| {
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, line, .{});
        defer parsed.deinit();
        const result = parsed.value.object.get("result").?.object;
        const text = result.get("content").?.array.items[0].object.get("text").?.string;
        n += 1;
        if (n < 4) {
            try testing.expect(result.get("isError").?.bool);
            try testing.expect(std.mem.find(u8, text, "no absolute home directory") != null);
            try testing.expect(std.mem.find(u8, text, "HOME") != null);
            if (builtin.os.tag == .windows) try testing.expect(std.mem.find(u8, text, "USERPROFILE") != null);
        } else {
            try testing.expect(!result.get("isError").?.bool);
            try testing.expect(std.mem.find(u8, text, "install_unavailable") != null);
            try testing.expect(std.mem.find(u8, text, "\"installed\":null") != null);
        }
    }
    try testing.expectEqual(@as(usize, 4), n);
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
    std.testing.refAllDecls(@import("bin_inspect_tools.zig"));
    std.testing.refAllDecls(@import("scratch_tools.zig"));
    std.testing.refAllDecls(@import("server_tools.zig"));
    std.testing.refAllDecls(@import("scope.zig"));
    std.testing.refAllDecls(@import("registry.zig"));
    std.testing.refAllDecls(@import("selftest.zig"));
}
