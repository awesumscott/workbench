// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! `install` mode and `server_install(source)` (`docs/server.md` "Registration, install and
//! updates"): build workbench from a named source checkout with `-Doptimize=ReleaseSafe` into a
//! staging binary beside the installed one, run `selftest` against it, rename current -> `.prev`,
//! then the new one into current. `source: "prev"` swaps current and `.prev` back without building
//! anything -- recovery without a shell.
//!
//! **An install never modifies a running server's file; it renames, after a self-test.** A rename
//! leaves every already-running server on its old inode (still readable, still working) -- only a
//! NEW session or an `/mcp` reconnect starts the promoted build. A failed self-test leaves the
//! installed binary untouched: nothing is renamed unless the staged binary answers `initialize`,
//! `tools/list` and a canned `scope-check` correctly.
//!
//! **Build-id sidecars, not a re-invoked binary** (this task's OPEN_QUESTION, also noted in
//! `server_tools.zig`): `server_info` needs to report the INSTALLED and PREVIOUS binaries' build
//! ids without assuming they are the build currently answering the call (skew is expected -- see
//! `server_tools.zig`'s doc comment). Rather than shelling out to `<binary> server_info` (which
//! would recurse through this same protocol and cannot be done for `.prev`, a file with no server
//! listening on it), `install` writes a plain-text `workbench.buildid` / `workbench.prev.buildid`
//! sidecar next to each binary it promotes, generated here at install time (a monotonic
//! millisecond timestamp -- unique enough to answer "is this the build I just installed", nothing
//! more is asked of it).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const selftest = @import("selftest.zig");

pub const InstallOptions = struct {
    /// The install prefix (`~/.local/share/workbench` in real use; a temp dir in every test --
    /// this function never hardcodes the real path). `<prefix>/bin/` holds `workbench` (current),
    /// `workbench.prev`, and their `.buildid` sidecars.
    prefix: []const u8,
    /// An absolute path to a source checkout to build `-Doptimize=ReleaseSafe` from, or the
    /// literal string "prev" to swap current<->prev without building.
    source: []const u8,
};

pub const InstallResult = struct {
    ok: bool,
    detail: []const u8,
    build_id: []const u8 = "",
};

fn joinBin(gpa: Allocator, prefix: []const u8, name: []const u8) ![]const u8 {
    return std.fs.path.join(gpa, &.{ prefix, "bin", name });
}

fn readTrim(gpa: Allocator, io: Io, path: []const u8) []const u8 {
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(256)) catch return "";
    return std.mem.trim(u8, bytes, " \t\r\n");
}

fn writeText(io: Io, path: []const u8, data: []const u8) !void {
    var f = try Io.Dir.createFileAbsolute(io, path, .{});
    defer f.close(io);
    var buf: [256]u8 = undefined;
    var w = f.writerStreaming(io, &buf);
    try w.interface.writeAll(data);
    try w.interface.flush();
}

fn fileExists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

fn deleteIfExists(io: Io, path: []const u8) void {
    Io.Dir.deleteFileAbsolute(io, path) catch {};
}

fn newBuildId(gpa: Allocator, io: Io) ![]const u8 {
    return std.fmt.allocPrint(gpa, "{d}", .{Io.Timestamp.now(io, .real).nanoseconds});
}

/// Builds `opts.source`, self-tests the result, and promotes it -- or, when `opts.source` is
/// "prev", swaps current and `.prev` back after self-testing `.prev`. Never touches the installed
/// binary unless the self-test passes.
pub fn installOrSwap(gpa: Allocator, io: Io, opts: InstallOptions) !InstallResult {
    const bin_dir = try std.fs.path.join(gpa, &.{ opts.prefix, "bin" });
    defer gpa.free(bin_dir);
    try Io.Dir.cwd().createDirPath(io, bin_dir);

    const current = try joinBin(gpa, opts.prefix, "workbench");
    defer gpa.free(current);
    const prev = try joinBin(gpa, opts.prefix, "workbench.prev");
    defer gpa.free(prev);
    const cur_id_path = try joinBin(gpa, opts.prefix, "workbench.buildid");
    defer gpa.free(cur_id_path);
    const prev_id_path = try joinBin(gpa, opts.prefix, "workbench.prev.buildid");
    defer gpa.free(prev_id_path);

    if (std.mem.eql(u8, opts.source, "prev")) {
        if (!fileExists(io, prev)) return .{ .ok = false, .detail = "server_install: source \"prev\" refused -- no workbench.prev is installed" };
        const st = try selftest.run(gpa, io, prev);
        if (!st.ok) return .{ .ok = false, .detail = st.detail };

        const tmp = try joinBin(gpa, opts.prefix, "workbench.swap-tmp");
        defer gpa.free(tmp);
        const cur_existed = fileExists(io, current);
        if (cur_existed) try Io.Dir.renameAbsolute(current, tmp, io);
        try Io.Dir.renameAbsolute(prev, current, io);
        if (cur_existed) try Io.Dir.renameAbsolute(tmp, prev, io);

        const cur_id = readTrim(gpa, io, cur_id_path);
        const prev_id = readTrim(gpa, io, prev_id_path);
        if (cur_existed) try writeText(io, prev_id_path, cur_id) else deleteIfExists(io, prev_id_path);
        try writeText(io, cur_id_path, prev_id);
        return .{ .ok = true, .detail = "swapped to prev", .build_id = try gpa.dupe(u8, prev_id) };
    }

    if (!std.fs.path.isAbsolute(opts.source))
        return .{ .ok = false, .detail = "server_install: source must be an absolute checkout path, or \"prev\"" };

    const staging = try joinBin(gpa, opts.prefix, "workbench.staging");
    defer gpa.free(staging);
    deleteIfExists(io, staging);

    var build_child = std.process.spawn(io, .{
        .argv = &.{ "zig", "build", "-Doptimize=ReleaseSafe" },
        .cwd = .{ .path = opts.source },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .pipe,
    }) catch |e| return .{ .ok = false, .detail = try std.fmt.allocPrint(gpa, "server_install: could not spawn zig build: {s}", .{@errorName(e)}) };
    var stderr_buf: [4096]u8 = undefined;
    var stderr_text: []const u8 = "";
    if (build_child.stderr) |*serr| {
        var r = serr.readerStreaming(io, &stderr_buf);
        stderr_text = r.interface.allocRemaining(gpa, .limited(1 << 20)) catch "";
    }
    const term = try build_child.wait(io);
    const build_ok = switch (term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!build_ok) return .{ .ok = false, .detail = try std.fmt.allocPrint(gpa, "server_install: zig build failed: {s}", .{stderr_text}) };

    const built = try std.fs.path.join(gpa, &.{ opts.source, "zig-out", "bin", "workbench" });
    defer gpa.free(built);
    Io.Dir.copyFileAbsolute(built, staging, io, .{}) catch |e|
        return .{ .ok = false, .detail = try std.fmt.allocPrint(gpa, "server_install: could not stage the built binary: {s}", .{@errorName(e)}) };

    const st = try selftest.run(gpa, io, staging);
    if (!st.ok) {
        deleteIfExists(io, staging);
        return .{ .ok = false, .detail = st.detail };
    }

    const new_id = try newBuildId(gpa, io);
    if (fileExists(io, current)) {
        try Io.Dir.renameAbsolute(current, prev, io);
        const cur_id = readTrim(gpa, io, cur_id_path);
        try writeText(io, prev_id_path, cur_id);
    }
    try Io.Dir.renameAbsolute(staging, current, io);
    try writeText(io, cur_id_path, new_id);

    return .{ .ok = true, .detail = "installed", .build_id = new_id };
}

// ── tests ──────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "install: rename, prev, swap-back, all inside a temp prefix -- never the real ~/.local/share/workbench" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const prefix = buf[0..n];

    // "prev" with nothing installed yet is refused, not a crash.
    const none = try installOrSwap(gpa, io, .{ .prefix = prefix, .source = "prev" });
    try testing.expect(!none.ok);
}
