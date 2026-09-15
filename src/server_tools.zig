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

// ---- the per-root config-files-read record (docs/server.md "Server": server_info reports "the
// config files the last call on a given root read") ------------------------------------------------
//
// A small, server-wide, mutex-guarded record: LAST-WRITER-WINS per resolved root, never a history.
// `edt_tools.zig`'s exclude seam is the only writer today (`loadExcludesOrRefuse`); a future
// `git_tools.zig` config read could call this too, but that lane's own config reads (already wired
// for `git.push`/`git.commit.refuse_trailers`) are not yet threaded through this record -- named
// here as a known gap, not silently claimed as covered.
//
// **Always backed by `std.heap.page_allocator`, never a caller's `gpa`.** This record outlives any
// one call (by design -- it is the server's own state, not a call's), and a plain server process
// never asks it to account for leaks. Fixing the allocator here (rather than accepting whichever
// `gpa` a given call happens to carry) also means it is not `testing.allocator`'s business: dozens
// of unrelated tests exercise an `edt_*` handler and would otherwise have to remember to reset this
// record before their own leak check, for state they never asked about.

var config_files_mutex: Io.Mutex = .init;
var config_files_by_root: std.StringHashMapUnmanaged([]const []const u8) = .empty;

/// Records the config file(s) a call against `root_real` (an already-resolved real path) read,
/// REPLACING any previous record for that root. Best-effort: an allocation failure here drops the
/// record silently rather than failing the caller's actual tool call -- this is observability, not
/// correctness, and `server_info`'s own doc never promises a complete history, only the last call.
pub fn recordConfigFilesRead(io: Io, root_real: []const u8, files: []const []const u8) void {
    const gpa = std.heap.page_allocator;
    const owned_files = gpa.alloc([]const u8, files.len) catch return;
    var filled: usize = 0;
    for (files) |f| {
        owned_files[filled] = gpa.dupe(u8, f) catch {
            for (owned_files[0..filled]) |s| gpa.free(s);
            gpa.free(owned_files);
            return;
        };
        filled += 1;
    }
    const key = gpa.dupe(u8, root_real) catch {
        for (owned_files) |s| gpa.free(s);
        gpa.free(owned_files);
        return;
    };

    config_files_mutex.lockUncancelable(io);
    defer config_files_mutex.unlock(io);
    if (config_files_by_root.fetchRemove(key)) |kv| {
        gpa.free(kv.key);
        for (kv.value) |s| gpa.free(s);
        gpa.free(kv.value);
    }
    config_files_by_root.put(gpa, key, owned_files) catch {
        gpa.free(key);
        for (owned_files) |s| gpa.free(s);
        gpa.free(owned_files);
    };
}

fn configFilesFor(io: Io, root_real: []const u8) []const []const u8 {
    config_files_mutex.lockUncancelable(io);
    defer config_files_mutex.unlock(io);
    return config_files_by_root.get(root_real) orelse &.{};
}

/// Test-only: clears the record so one test's writes cannot leak into another's assertions (the
/// record is server-wide `pub var` state, same shape `install_prefix` below already needs a seam
/// for). Never called outside a test.
fn resetConfigFilesRecordForTest(io: Io) void {
    const gpa = std.heap.page_allocator;
    config_files_mutex.lockUncancelable(io);
    defer config_files_mutex.unlock(io);
    var it = config_files_by_root.iterator();
    while (it.next()) |kv| {
        gpa.free(kv.key_ptr.*);
        for (kv.value_ptr.*) |s| gpa.free(s);
        gpa.free(kv.value_ptr.*);
    }
    config_files_by_root.clearAndFree(gpa);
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
    /// Optional. When given, `config_files_read` reports the config file(s) the LAST call against
    /// this (resolved) root actually read (today, only `edt_tools.zig`'s exclude seam writes this
    /// record). Omitted, or a root nothing has touched yet, or one that fails to resolve -> empty --
    /// never fabricated.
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
        const resolved = roots.resolveRoot(io, arena, r) catch break :blk &[_][]const u8{};
        break :blk configFilesFor(io, resolved);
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
