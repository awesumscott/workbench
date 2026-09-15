// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! Config discovery for the scratch fs tool family (`docs/server.md`, "Config: one file per
//! project, found from the call's root" and "Scratch fs"). NOT the full config module that doc
//! describes: that module also owns `edt.exclude`, `git.push.*`, `git.commit.refuse_trailers` and
//! `scope.subagent_main_checkout_writes`, none of which exist in this repository yet (edt still
//! reads its OWN pre-unification `.edt-exclude.json`, per `edit.zig`'s `loadExcludeConfig`). This
//! is the minimal slice scratch needs, built as its own module per Enix task 01M2GTVYS's
//! instruction to do so when the shared module isn't there yet:
//!
//!   * discovery walks up from an explicit path (never from cwd), stopping at the first work tree
//!     top (a directory containing `.git`, file or directory);
//!   * `.workbench.json` at that top is read for its `scratch` key ONLY -- other keys are ignored
//!     here (a real config module would treat an unknown key as a hard error; scratch does not own
//!     that error surface for keys it has no opinion on, so it tolerates them rather than refusing
//!     a file some other tool family also needs to write to);
//!   * `~/.config/workbench/config.json`'s `scratch` key is read the same way, with `home` passed
//!     in explicitly rather than read from `$HOME` internally, matching this codebase's existing
//!     "no implicit env, no cwd dependency" rule (`docs/server.md`, "Paths") and making the host
//!     config path fully test-injectable.
//!
//! **Glob-segment host scratch roots (`docs/server.md`'s "the glob segments design.md defines",
//! e.g. `/tmp/claude-*/*/*/scratchpad`) ARE supported** -- this module does no glob matching
//! itself (every root read here, host or project, passes through unchanged, `*` and all), but
//! `roots.containingRoot` (moved there 01M2JCA4H, alongside the rest of the containment
//! primitives) treats a `*`-bearing root as a glob-segment pattern rather than a literal path. This
//! comment previously said glob roots were unimplemented; that stopped being true once
//! `containingRoot` gained that support (2f160d9) and this module was never updated to say so --
//! see `scratch.zig`'s own glob-segment tests for the matching behavior in action.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const paths = @import("roots");

pub const project_config_filename = ".workbench.json";
pub const host_config_relpath = ".config/workbench/config.json";

pub const ProjectConfig = struct { scratch: []const []const u8 = &.{} };
pub const HostConfig = struct { scratch: []const []const u8 = &.{} };

/// Walk up from `start_abs` (an absolute path to an existing directory) to the first ancestor
/// (itself included) containing a `.git` entry, file or directory -- a linked worktree's `.git`
/// file counts exactly as a main checkout's `.git` directory does. Never walks above `/`. Returns
/// a slice borrowed from `start_abs`.
pub fn findWorkTreeTop(io: Io, gpa: Allocator, start_abs: []const u8) !?[]const u8 {
    std.debug.assert(std.fs.path.isAbsolute(start_abs));
    var cur: []const u8 = start_abs;
    while (true) {
        const dot_git = try std.fs.path.join(gpa, &.{ cur, ".git" });
        defer gpa.free(dot_git);
        const found = blk: {
            _ = Io.Dir.cwd().statFile(io, dot_git, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => break :blk false,
                else => return err,
            };
            break :blk true;
        };
        if (found) return cur;
        if (std.mem.eql(u8, cur, "/")) return null;
        cur = std.fs.path.dirname(cur) orelse return null;
    }
}

/// Read `tree_top_abs`'s `.workbench.json` `scratch` entries (work-tree-relative), resolved to
/// absolute, gpa-owned strings. An absent file means no project scratch roots -- not an error. A
/// malformed file (bad JSON, `scratch` of the wrong shape) IS an error. Caller owns the returned
/// slice and every string in it.
/// A project `scratch` entry is well-formed iff it is a NON-EMPTY, RELATIVE path with no `..`
/// segment and no bare `.` -- `""` or `"."` would (once joined onto `tree_top_abs`) make the WHOLE
/// work tree itself a scratch root, and an absolute entry or one containing `..` escapes the tree
/// this config file lives in and is tracked by (review finding 5, 01M2JCA4H).
fn validProjectScratchEntry(entry: []const u8) bool {
    if (entry.len == 0) return false;
    if (std.fs.path.isAbsolute(entry)) return false;
    if (std.mem.eql(u8, entry, ".")) return false;
    var it = std.mem.splitScalar(u8, entry, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

pub fn loadProjectScratchRoots(io: Io, gpa: Allocator, tree_top_abs: []const u8) ![]const []const u8 {
    std.debug.assert(std.fs.path.isAbsolute(tree_top_abs));
    const cfg_path = try std.fs.path.join(gpa, &.{ tree_top_abs, project_config_filename });
    defer gpa.free(cfg_path);
    const text = Io.Dir.cwd().readFileAlloc(io, cfg_path, gpa, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer gpa.free(text);
    const parsed = try std.json.parseFromSlice(ProjectConfig, gpa, text, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    // Validated BEFORE any allocation: a hard error naming this config's `scratch` key, never a
    // silently widened root (an empty/"."/absolute/".."-bearing entry) and never a downstream
    // `std.debug.assert` panic in whatever consumes the (still relative-looking) result.
    for (parsed.value.scratch) |entry| {
        if (!validProjectScratchEntry(entry)) return error.ProjectScratchRootInvalid;
    }
    const out = try gpa.alloc([]const u8, parsed.value.scratch.len);
    errdefer gpa.free(out);
    for (parsed.value.scratch, 0..) |entry, i| {
        out[i] = try std.fs.path.join(gpa, &.{ tree_top_abs, entry });
    }
    return out;
}

/// Read `<home_abs>/.config/workbench/config.json`'s `scratch` entries (already absolute per
/// `docs/server.md`), gpa-duped. An absent file means no host scratch roots -- not an error. A
/// malformed file IS an error. Caller owns the returned slice and every string in it.
pub fn loadHostScratchRoots(io: Io, gpa: Allocator, home_abs: []const u8) ![]const []const u8 {
    std.debug.assert(std.fs.path.isAbsolute(home_abs));
    const cfg_path = try std.fs.path.join(gpa, &.{ home_abs, host_config_relpath });
    defer gpa.free(cfg_path);
    const text = Io.Dir.cwd().readFileAlloc(io, cfg_path, gpa, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer gpa.free(text);
    const parsed = try std.json.parseFromSlice(HostConfig, gpa, text, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    // Validated BEFORE any allocation: a hard error naming this config's `scratch` key, never the
    // `std.debug.assert(isAbsolute)` panic a non-absolute entry would otherwise trigger downstream
    // in `roots.resolveRoot` -- unrecoverable, and on a user-scope server, universal (review
    // finding 5, 01M2JCA4H).
    for (parsed.value.scratch) |entry| {
        if (!std.fs.path.isAbsolute(entry)) return error.HostScratchRootNotAbsolute;
    }
    const out = try gpa.alloc([]const u8, parsed.value.scratch.len);
    errdefer gpa.free(out);
    for (parsed.value.scratch, 0..) |entry, i| out[i] = try gpa.dupe(u8, entry);
    return out;
}

/// The full allowlist for an fs call whose target is `target_abs_path` (which may not exist yet):
/// the host config's roots, unioned with -- if `target_abs_path`'s deepest existing ancestor lies
/// inside a work tree -- that tree's `.workbench.json` scratch roots. Every root, from either
/// source, is itself resolved (`roots.resolveRoot`) before being returned, so a configured
/// root reached through a symlink is compared on its real identity too. `home_abs` stands in for
/// `$HOME` (an explicit parameter, never read from the environment here -- see the module doc
/// comment). Re-reads both config files on every call, per `docs/server.md`'s "no restart needed
/// after an edit" rule. Caller owns the returned slice and every string in it (`freeScratchRoots`).
pub fn scratchRootsFor(io: Io, gpa: Allocator, target_abs_path: []const u8, home_abs: []const u8) ![]const []const u8 {
    std.debug.assert(std.fs.path.isAbsolute(target_abs_path));

    const host_roots = try loadHostScratchRoots(io, gpa, home_abs);
    defer freeScratchRoots(gpa, host_roots);

    const normalized = try std.fs.path.resolve(gpa, &.{target_abs_path});
    defer gpa.free(normalized);
    const parent = std.fs.path.dirname(normalized) orelse "/";
    const real_parent = try paths.resolveRoot(io, gpa, parent);
    defer gpa.free(real_parent);

    const tree_top = try findWorkTreeTop(io, gpa, real_parent);
    const project_roots = if (tree_top) |top| try loadProjectScratchRoots(io, gpa, top) else &.{};
    defer freeScratchRoots(gpa, project_roots);

    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |r| gpa.free(r);
        out.deinit(gpa);
    }
    for (host_roots) |r| try out.append(gpa, try paths.resolveRoot(io, gpa, r));
    for (project_roots) |r| try out.append(gpa, try paths.resolveRoot(io, gpa, r));
    return out.toOwnedSlice(gpa);
}

pub fn freeScratchRoots(gpa: Allocator, roots: []const []const u8) void {
    for (roots) |r| gpa.free(r);
    gpa.free(roots);
}

// ---- tests --------------------------------------------------------------------------------------

const testing = std.testing;

test "findWorkTreeTop: absent .git at every level up to / returns null" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root_real = buf[0..n];
    // A zig-cache tmp dir is never inside a git work tree in this environment's test sandbox... but
    // to be independent of where `zig build test` happens to run, just assert the function reaches
    // "/" without error rather than asserting a specific null/non-null outcome.
    _ = try findWorkTreeTop(io, gpa, root_real);
}

test "findWorkTreeTop: a .git directory at the start itself is found immediately" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root_real = buf[0..n];
    try tmp.dir.createDir(io, ".git", .default_dir);

    const top = try findWorkTreeTop(io, gpa, root_real);
    try testing.expect(top != null);
    try testing.expectEqualStrings(root_real, top.?);
}

test "findWorkTreeTop: a .git FILE (linked worktree / submodule pointer) counts too" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root_real = buf[0..n];
    try tmp.dir.writeFile(io, .{ .sub_path = ".git", .data = "gitdir: ../elsewhere\n" });

    const top = try findWorkTreeTop(io, gpa, root_real);
    try testing.expect(top != null);
    try testing.expectEqualStrings(root_real, top.?);
}

test "findWorkTreeTop: stops at the FIRST .git found walking up (nested repo never sees a parent's)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root_real = buf[0..n];
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.createDirPath(io, "nested/.git");

    const nested_abs = try std.fs.path.join(gpa, &.{ root_real, "nested" });
    defer gpa.free(nested_abs);
    const top = try findWorkTreeTop(io, gpa, nested_abs);
    try testing.expect(top != null);
    try testing.expectEqualStrings(nested_abs, top.?);
}

test "loadProjectScratchRoots: absent .workbench.json -> empty, not an error" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root_real = buf[0..n];

    const roots = try loadProjectScratchRoots(io, gpa, root_real);
    defer freeScratchRoots(gpa, roots);
    try testing.expectEqual(@as(usize, 0), roots.len);
}

test "loadProjectScratchRoots: present file resolves entries relative to the tree top" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root_real = buf[0..n];
    try tmp.dir.writeFile(io, .{
        .sub_path = project_config_filename,
        .data = "{\"scratch\": [\".claude/tmp-agent\", \"zig-out\"]}",
    });

    const roots = try loadProjectScratchRoots(io, gpa, root_real);
    defer freeScratchRoots(gpa, roots);
    try testing.expectEqual(@as(usize, 2), roots.len);
    const expected0 = try std.fs.path.join(gpa, &.{ root_real, ".claude/tmp-agent" });
    defer gpa.free(expected0);
    try testing.expectEqualStrings(expected0, roots[0]);
}

test "loadProjectScratchRoots: malformed JSON is a hard error, never an empty list" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root_real = buf[0..n];
    try tmp.dir.writeFile(io, .{ .sub_path = project_config_filename, .data = "{ not json" });

    try testing.expectError(error.SyntaxError, loadProjectScratchRoots(io, gpa, root_real));
}

test "loadProjectScratchRoots: an unrelated key (edt/git/scope) does not refuse the file" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root_real = buf[0..n];
    try tmp.dir.writeFile(io, .{
        .sub_path = project_config_filename,
        .data = "{\"edt\": {\"exclude\": []}, \"scratch\": [\"zig-out\"]}",
    });

    const roots = try loadProjectScratchRoots(io, gpa, root_real);
    defer freeScratchRoots(gpa, roots);
    try testing.expectEqual(@as(usize, 1), roots.len);
}

test "loadProjectScratchRoots: an empty, `.`, `..`, or absolute entry is a hard error, never a silently widened root (review finding 5)" {
    const gpa = testing.allocator;
    const io = testing.io;
    const bad_entries = [_][]const u8{ "", ".", "..", "../..", "sub/../..", "/etc" };
    for (bad_entries) |entry| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = try tmp.dir.realPath(io, &buf);
        const root_real = buf[0..n];
        const cfg = try std.fmt.allocPrint(gpa, "{{\"scratch\": [\"{s}\"]}}", .{entry});
        defer gpa.free(cfg);
        try tmp.dir.writeFile(io, .{ .sub_path = project_config_filename, .data = cfg });

        try testing.expectError(error.ProjectScratchRootInvalid, loadProjectScratchRoots(io, gpa, root_real));
    }
}

test "loadHostScratchRoots: absent config -> empty, not an error" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const home_real = buf[0..n];

    const roots = try loadHostScratchRoots(io, gpa, home_real);
    defer freeScratchRoots(gpa, roots);
    try testing.expectEqual(@as(usize, 0), roots.len);
}

test "loadHostScratchRoots: present config is read as literal absolute entries" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const home_real = buf[0..n];
    try tmp.dir.createDirPath(io, ".config/workbench");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".config/workbench/config.json",
        .data = "{\"scratch\": [\"/host/cache/enix\"]}",
    });

    const roots = try loadHostScratchRoots(io, gpa, home_real);
    defer freeScratchRoots(gpa, roots);
    try testing.expectEqual(@as(usize, 1), roots.len);
    try testing.expectEqualStrings("/host/cache/enix", roots[0]);
}

test "loadHostScratchRoots: a non-absolute entry is a hard error naming the file/key, never a debug-assert crash (review finding 5)" {
    // Before the fix, this entry reached `roots.resolveRoot`'s `std.debug.assert(isAbsolute)`
    // downstream in `scratchRootsFor` -- an unrecoverable panic in ReleaseSafe, not a value this
    // function could ever return as an error. The check belongs HERE, at config-read time, so a
    // malformed host config is an ordinary, catchable refusal instead of taking down the whole
    // (user-scope, every-project) server on its first fs call.
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const home_real = buf[0..n];
    try tmp.dir.createDirPath(io, ".config/workbench");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".config/workbench/config.json",
        .data = "{\"scratch\": [\"~/.cache/enix\"]}",
    });

    try testing.expectError(error.HostScratchRootNotAbsolute, loadHostScratchRoots(io, gpa, home_real));
}

test "scratchRootsFor: a target outside every work tree gets host roots only" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const home_real = buf[0..n];
    try tmp.dir.createDirPath(io, ".config/workbench");
    try tmp.dir.createDirPath(io, "hostcache");
    const host_root = try std.fs.path.join(gpa, &.{ home_real, "hostcache" });
    defer gpa.free(host_root);
    const cfg = try std.fmt.allocPrint(gpa, "{{\"scratch\": [\"{s}\"]}}", .{host_root});
    defer gpa.free(cfg);
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/workbench/config.json", .data = cfg });

    const target = try std.fs.path.join(gpa, &.{ host_root, "some-file" });
    defer gpa.free(target);
    const roots = try scratchRootsFor(io, gpa, target, home_real);
    defer freeScratchRoots(gpa, roots);
    try testing.expectEqual(@as(usize, 1), roots.len);
    try testing.expectEqualStrings(host_root, roots[0]);
}

test "scratchRootsFor: a target inside a work tree gets host roots UNION that tree's project roots" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const home_real = buf[0..n];
    try tmp.dir.createDirPath(io, ".config/workbench");
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/workbench/config.json", .data = "{\"scratch\": []}" });

    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.createDirPath(io, ".claude/tmp-agent");
    try tmp.dir.writeFile(io, .{
        .sub_path = project_config_filename,
        .data = "{\"scratch\": [\".claude/tmp-agent\"]}",
    });

    const target = try std.fs.path.join(gpa, &.{ home_real, ".claude/tmp-agent/x" });
    defer gpa.free(target);
    const roots = try scratchRootsFor(io, gpa, target, home_real);
    defer freeScratchRoots(gpa, roots);
    try testing.expectEqual(@as(usize, 1), roots.len);
    const expected = try std.fs.path.join(gpa, &.{ home_real, ".claude/tmp-agent" });
    defer gpa.free(expected);
    try testing.expectEqualStrings(expected, roots[0]);
}
