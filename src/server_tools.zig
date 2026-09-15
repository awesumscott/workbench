// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! `server_info` and `server_install` (`docs/server.md` "Server", "Registration, install and
//! updates"): the two tools that manage the running workbench binary itself.
//!
//! **Build id vs. installed/prev build id.** `build_options.build_id` and
//! `.source_commit` are embedded at COMPILE time (`build.zig`; the source commit is `git rev-parse
//! HEAD` in the checkout being built, "unknown" outside a git checkout) -- they identify THIS
//! running binary. The INSTALLED and PREVIOUS binaries on disk may be different builds than the one
//! answering the call (skew is expected: "the hook runs the installed binary on every call", `docs/
//! server.md` "Registration, install and updates"), so their ids are read from small sidecar files
//! `install.zig` writes next to the binaries it manages (`workbench.buildid`,
//! `workbench.prev.buildid`) rather than by re-invoking either binary -- see `install.zig`'s own doc
//! comment for why a sidecar is the chosen shape (OPEN_QUESTION in this task's report: server.md
//! does not spell out the mechanism, only the field).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mcp = @import("mcp");
const build_options = @import("build_options");
const install = @import("install.zig");

fn jsonOk(arena: Allocator, value: anytype) mcp.Outcome {
    const text = std.json.Stringify.valueAlloc(arena, value, .{}) catch return mcp.Outcome.err("oom");
    return mcp.Outcome.ok(text);
}

/// Overridable in tests (`Prefix` seam) so `server_info`/`server_install` never resolve against the
/// real `~/.local/share/workbench`.
pub var install_prefix: []const u8 = "";

fn readSidecar(io: Io, gpa: Allocator, path: []const u8) []const u8 {
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(256)) catch return "";
    return std.mem.trim(u8, bytes, " \t\r\n");
}

pub const ServerInfoArgs = struct {};

pub const ServerInfoResult = struct {
    build_id: []const u8,
    source_commit: []const u8,
    installed_build_id: []const u8,
    prev_build_id: []const u8,
    /// Config files the last call on a given root read. Always empty: `.workbench.json`/host config
    /// discovery belongs to `config.zig` (sibling lane "config-git", not yet built in this
    /// repository) -- reported honestly as empty rather than fabricated. See this task's report.
    config_files_read: []const []const u8 = &.{},
};

fn serverInfoHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: ServerInfoArgs, _: *const mcp.Cancel) mcp.Outcome {
    _ = args;
    const bin_dir = std.fs.path.join(gpa, &.{ install_prefix, "bin" }) catch return mcp.Outcome.err("oom");
    defer gpa.free(bin_dir);
    const cur_sidecar = std.fs.path.join(gpa, &.{ bin_dir, "workbench.buildid" }) catch return mcp.Outcome.err("oom");
    defer gpa.free(cur_sidecar);
    const prev_sidecar = std.fs.path.join(gpa, &.{ bin_dir, "workbench.prev.buildid" }) catch return mcp.Outcome.err("oom");
    defer gpa.free(prev_sidecar);

    return jsonOk(arena, ServerInfoResult{
        .build_id = build_options.build_id,
        .source_commit = build_options.source_commit,
        .installed_build_id = readSidecar(io, arena, cur_sidecar),
        .prev_build_id = readSidecar(io, arena, prev_sidecar),
    });
}

pub const ServerInstallArgs = struct {
    /// An absolute path to a source checkout to build from, or the literal string "prev" to swap
    /// the current and previously-installed binaries back without building anything.
    source: []const u8,
};

fn serverInstallHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: ServerInstallArgs, _: *const mcp.Cancel) mcp.Outcome {
    // `arena`, not `gpa`: every string `install.installOrSwap` returns is used only to build this
    // call's JSON text; `gpa` (the server's persistent allocator) would otherwise leak per call.
    _ = gpa;
    const res = install.installOrSwap(arena, io, .{ .prefix = install_prefix, .source = args.source }) catch |err|
        return mcp.Outcome.err(std.fmt.allocPrint(arena, "server_install: {s}", .{@errorName(err)}) catch "server_install: error");
    const text = std.json.Stringify.valueAlloc(arena, res, .{}) catch return mcp.Outcome.err("oom");
    return .{ .text = text, .is_error = !res.ok };
}

pub const tool_table = [_]mcp.Tool(void){
    mcp.def(void, ServerInfoArgs, "server_info", "Reports this running server's build id and source commit, the installed and previous binaries' build ids, and config files read.", .{ .read_only = true }, serverInfoHandler),
    mcp.def(void, ServerInstallArgs, "server_install", "Builds workbench from a named source checkout (or swaps back with source: \"prev\"), self-tests it, then promotes it -- never touching a running server's own file.", .{ .destructive = true }, serverInstallHandler),
};

// ── tests ──────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "server_tools: server_info reports this build's own compiled-in id and commit, and empty sidecars when none exist" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);

    const saved = install_prefix;
    install_prefix = buf[0..n];
    defer install_prefix = saved;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const out = serverInfoHandler({}, gpa, io, arena_state.allocator(), .{}, undefined);
    try testing.expect(!out.is_error);
    try testing.expect(std.mem.indexOf(u8, out.text, build_options.build_id) != null);
    try testing.expect(std.mem.indexOf(u8, out.text, "\"installed_build_id\":\"\"") != null);
}
