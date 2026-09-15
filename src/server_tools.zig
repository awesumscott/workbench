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
const roots = @import("roots");
const build_options = @import("build_options");
const install = @import("install.zig");
const config = @import("config");
const git_tools = @import("git_tools");

// ---- the per-root config-files-read record (docs/server.md "Server": server_info reports "the
// config files the last call on a given root read") ------------------------------------------------
//
// The record itself, and the ONE seam that writes it (`config.loadProjectConfigForRoot`), now live
// in `config.zig` -- not here, where the record was first written for the `edt_*` family alone.
// Reason: `git_tools.zig` is its OWN separate build module (`build.zig`'s `git_tools =
// b.createModule(...)`), so a relative `@import("server_tools.zig")` from it would compile a SECOND,
// independent copy of this file -- and of the record's module-level state -- rather than share the
// one this file's own `serverInfoHandler` reads from. `config` is the one module every
// project-config reader already imports (`edt_tools.zig`, `git_tools.zig`, `scope.zig`, and this
// file), so the record moved there. These three just forward, so `edt_tools.zig`'s existing call
// site (`loadExcludesOrRefuse`) keeps compiling and behaving exactly as before -- and `git_tools.zig`'s
// own config reads (`git.push.remotes`/`retry`, `git.commit.refuse_trailers`) now route through
// `config.loadProjectConfigForRoot` too, so `server_info(root)` reports them as well.

pub fn recordConfigFilesRead(io: Io, root_real: []const u8, files: []const []const u8) void {
    config.recordConfigFilesRead(io, root_real, files);
}

fn configFilesFor(io: Io, arena: Allocator, root_real: []const u8) Allocator.Error![]const []const u8 {
    return config.configFilesFor(io, arena, root_real);
}

/// `mcp.Server.root_hint` for the workbench server (docs/server.md "Paths": a refusal of `"main"` or
/// a relative root names "the enclosing work tree of the server's cwd"). Null when the cwd cannot be
/// resolved or lies in no work tree -- the refusal then carries no suggestion.
pub fn cwdWorkTreeTop(arena: Allocator, io: Io) ?[]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    // `realPathFile(".")`, not `cwd().realPath`: the latter reads /proc/self/fd/AT_FDCWD, which
    // never exists (eceac4c).
    const n = Io.Dir.cwd().realPathFile(io, ".", &buf) catch return null;
    const cwd_real = arena.dupe(u8, buf[0..n]) catch return null;
    return config.findWorkTreeTop(io, arena, cwd_real) catch null;
}

/// Test-only: clears the record so one test's writes cannot leak into another's assertions. Never
/// called outside a test.
fn resetConfigFilesRecordForTest(io: Io) void {
    config.resetConfigFilesRecordForTest(io);
}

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

pub const ServerInfoArgs = struct {
    /// Optional; absolute when given (a relative root is refused). `config_files_read` then reports
    /// the config file(s) the LAST call against this (resolved) root actually read (`edt_*`'s
    /// exclude load and `git_commit`/`git_push`'s config reads write this record). Omitted, or a
    /// root nothing has touched yet, or one that fails to resolve -> empty -- never fabricated.
    root: ?[]const u8 = null,
};

pub const ServerInfoResult = struct {
    build_id: []const u8,
    source_commit: []const u8,
    installed_build_id: []const u8,
    prev_build_id: []const u8,
    /// Config files the last call against `args.root` read (empty when `root` is omitted, unknown,
    /// or unresolvable) -- see `recordConfigFilesRead` above for who writes this.
    config_files_read: []const []const u8 = &.{},
};

fn serverInfoHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: ServerInfoArgs, _: *const mcp.Cancel) mcp.Outcome {
    const bin_dir = std.fs.path.join(gpa, &.{ install_prefix, "bin" }) catch return mcp.Outcome.err("oom");
    defer gpa.free(bin_dir);
    const cur_sidecar = std.fs.path.join(gpa, &.{ bin_dir, "workbench.buildid" }) catch return mcp.Outcome.err("oom");
    defer gpa.free(cur_sidecar);
    const prev_sidecar = std.fs.path.join(gpa, &.{ bin_dir, "workbench.prev.buildid" }) catch return mcp.Outcome.err("oom");
    defer gpa.free(prev_sidecar);

    const config_files_read: []const []const u8 = if (args.root) |r| blk: {
        // `roots.resolveRoot` asserts an absolute path. The protocol loop already refuses a
        // relative root for every tool; this handler refuses one itself too, since it is also
        // called directly.
        if (!std.fs.path.isAbsolute(r)) return mcp.Outcome.err("server_info: root must be an absolute path");
        const resolved = roots.resolveRoot(io, arena, r) catch break :blk &[_][]const u8{};
        break :blk configFilesFor(io, arena, resolved) catch return mcp.Outcome.err("oom");
    } else &.{};

    return jsonOk(arena, ServerInfoResult{
        .build_id = build_options.build_id,
        .source_commit = build_options.source_commit,
        .installed_build_id = readSidecar(io, arena, cur_sidecar),
        .prev_build_id = readSidecar(io, arena, prev_sidecar),
        .config_files_read = config_files_read,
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

test "server_tools: server_info(root) lists the config file(s) the last call against that root recorded, and empty for an untouched root" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];

    defer resetConfigFilesRecordForTest(io);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Untouched root: empty.
    const before = serverInfoHandler({}, gpa, io, arena, .{ .root = root }, undefined);
    try testing.expect(!before.is_error);
    try testing.expect(std.mem.indexOf(u8, before.text, "\"config_files_read\":[]") != null);

    // Record a read (as `edt_tools.zig`'s loader would after using a real `.workbench.json`), then
    // confirm server_info reports it for that root -- and ONLY that root.
    const cfg_path = try std.fs.path.join(gpa, &.{ root, ".workbench.json" });
    defer gpa.free(cfg_path);
    recordConfigFilesRead(io, root, &.{cfg_path});

    const after = serverInfoHandler({}, gpa, io, arena, .{ .root = root }, undefined);
    try testing.expect(!after.is_error);
    try testing.expect(std.mem.indexOf(u8, after.text, ".workbench.json") != null);

    // A different root, never recorded, still reports empty.
    try tmp.dir.createDir(io, "other", .default_dir);
    const other = try std.fs.path.join(gpa, &.{ root, "other" });
    defer gpa.free(other);
    const other_info = serverInfoHandler({}, gpa, io, arena, .{ .root = other }, undefined);
    try testing.expect(std.mem.indexOf(u8, other_info.text, "\"config_files_read\":[]") != null);
}

test "server_tools: server_info refuses a relative or empty root (isError) instead of asserting in the resolver; an absolute root answers (review A2)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "src", "", "main" }) |r| {
        const out = serverInfoHandler({}, gpa, io, arena, .{ .root = r }, undefined);
        try testing.expect(out.is_error);
        try testing.expect(std.mem.indexOf(u8, out.text, "absolute") != null);
    }
    const ok = serverInfoHandler({}, gpa, io, arena, .{ .root = "/" }, undefined);
    try testing.expect(!ok.is_error);
}

test "server_tools: cwdWorkTreeTop names the work tree enclosing the process cwd (this test runs inside the workbench checkout)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const top = cwdWorkTreeTop(arena_state.allocator(), testing.io) orelse return error.TestUnexpectedResult;
    try testing.expect(std.fs.path.isAbsolute(top));
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const build_zig = try std.fmt.bufPrint(&buf, "{s}/build.zig", .{top});
    _ = try Io.Dir.cwd().statFile(testing.io, build_zig, .{});
}

fn runGitForTest(dir: Io.Dir, io: Io, argv: []const []const u8) !void {
    const r = try std.process.run(testing.allocator, io, .{ .argv = argv, .cwd = .{ .dir = dir } });
    defer testing.allocator.free(r.stdout);
    defer testing.allocator.free(r.stderr);
    const ok = switch (r.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) {
        std.debug.print("git command failed (argv len {d}): {s}\n", .{ argv.len, r.stderr });
        return error.GitCommandFailed;
    }
}

test "server_tools + git_tools: server_info(root) lists the .workbench.json a git_commit call itself read against that root, and a root with no config lists none" {
    // This is the seam this task built: `git_tools.zig`'s `git_commit` (a SEPARATE build module
    // from `server_tools.zig`'s own) now routes its config read through `config.zig`'s shared
    // `loadProjectConfigForRoot`/record rather than `server_tools.zig`'s own (module-local) state,
    // so a `git_commit` call's config read shows up in `server_info(root)` exactly as an `edt_*`
    // call's already does.
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try runGitForTest(tmp.dir, io, &.{ "git", "init", "-q", "-b", "main" });
    try runGitForTest(tmp.dir, io, &.{ "git", "config", "user.email", "server-tools-test@example.com" });
    try runGitForTest(tmp.dir, io, &.{ "git", "config", "user.name", "server tools test" });
    try tmp.dir.writeFile(io, .{ .sub_path = "README", .data = "hello\n" });
    try runGitForTest(tmp.dir, io, &.{ "git", "add", "README" });
    try runGitForTest(tmp.dir, io, &.{ "git", "commit", "-q", "-m", "base" });

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = try gpa.dupe(u8, buf[0..n]);
    defer gpa.free(root);

    defer resetConfigFilesRecordForTest(io);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // No `.workbench.json` yet: server_info(root) reports none.
    const before = serverInfoHandler({}, gpa, io, arena, .{ .root = root }, undefined);
    try testing.expect(!before.is_error);
    try testing.expect(std.mem.indexOf(u8, before.text, "\"config_files_read\":[]") != null);

    // Add and commit a `.workbench.json` through `git_tools.gitCommit` itself.
    try tmp.dir.writeFile(io, .{ .sub_path = config.project_config_filename, .data = "{}" });
    const commit = try git_tools.gitCommit(gpa, io, arena, .{
        .root = root,
        .message = "add .workbench.json",
        .paths = &.{config.project_config_filename},
    });
    try testing.expect(commit == .ok);

    const after = serverInfoHandler({}, gpa, io, arena, .{ .root = root }, undefined);
    try testing.expect(!after.is_error);
    try testing.expect(std.mem.indexOf(u8, after.text, config.project_config_filename) != null);
}
