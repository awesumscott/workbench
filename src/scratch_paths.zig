// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! Path containment primitives for the scratch fs tool family (docs/server.md, "Paths" and
//! "Scratch fs"). Two rules from that doc drive every function here:
//!
//!   * "Resolve with realpath BEFORE the containment check" -- so a `..` segment, an intermediate
//!     symlink, and a root-prefix trick (`/a/scratch-evil` vs `/a/scratch`) cannot escape an
//!     allowlisted scratch root.
//!   * "Confinement is checked on real paths: the deepest existing ancestor of a target is
//!     resolved." This module resolves a target's PARENT chain through realpath but never
//!     dereferences the target's own final path component, even when that component exists and is
//!     itself a symlink -- every scratch-fs verb operates on the directory ENTRY named by that
//!     final component (unlink, rename, mkdir), never on whatever it points to, which is what lets
//!     `fs_rm` remove a symlink inside a root that points outside it (the link's dirent lives
//!     inside root; removing it never follows the link) while still refusing a target reached
//!     THROUGH a symlinked ancestor that leads outside every root.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Resolve `abs_path` (must already be absolute) to the canonical form every containment check
/// compares against: lexically normalize `.`/`..` first (so a `..` chain under a not-yet-existing
/// ancestor -- which the filesystem cannot resolve for us -- collapses exactly like one under an
/// existing ancestor does), then realpath the deepest EXISTING ancestor of the normalized path's
/// PARENT directory (following any symlinks along the way), and join the literal basename back on
/// unresolved. Caller owns the returned slice (`gpa.free`).
pub fn resolveForContainment(io: Io, gpa: Allocator, abs_path: []const u8) ![]const u8 {
    std.debug.assert(std.fs.path.isAbsolute(abs_path));
    const normalized = try std.fs.path.resolve(gpa, &.{abs_path});
    defer gpa.free(normalized);
    const parent = std.fs.path.dirname(normalized) orelse "/";
    const base = std.fs.path.basename(normalized);
    const real_parent = try resolveExistingAncestorReal(io, gpa, parent);
    defer gpa.free(real_parent);
    if (base.len == 0) return gpa.dupe(u8, real_parent); // abs_path normalized to "/" itself
    return std.fs.path.join(gpa, &.{ real_parent, base });
}

/// Resolve `abs_path` fully, INCLUDING its final component, following every symlink along the
/// way -- for resolving a configured scratch ROOT (a place things live in, not a dirent whose
/// identity as a link matters) rather than an fs-verb TARGET. Falls back to a lexically normalized
/// literal when `abs_path` (or some suffix of it) does not exist yet, so a root that will be
/// created later (e.g. a project's `zig-out` before the first build) still resolves to something
/// usable. Caller owns the returned slice.
pub fn resolveRoot(io: Io, gpa: Allocator, abs_path: []const u8) ![]const u8 {
    std.debug.assert(std.fs.path.isAbsolute(abs_path));
    const normalized = try std.fs.path.resolve(gpa, &.{abs_path});
    defer gpa.free(normalized);
    return resolveExistingAncestorReal(io, gpa, normalized);
}

/// Resolve the deepest existing ancestor of `dir_abs` (`dir_abs` itself included, if it exists) to
/// its canonical real path, following symlinks; any missing trailing segments are joined back on
/// literally afterward, since there is nothing on disk for them to resolve through.
fn resolveExistingAncestorReal(io: Io, gpa: Allocator, dir_abs: []const u8) ![]const u8 {
    var missing: std.ArrayList([]const u8) = .empty;
    defer missing.deinit(gpa);
    var cur: []const u8 = dir_abs;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    while (true) {
        if (Io.Dir.realPathFileAbsolute(io, cur, &buf)) |n| {
            var result = try gpa.dupe(u8, buf[0..n]);
            var i = missing.items.len;
            while (i > 0) {
                i -= 1;
                const joined = try std.fs.path.join(gpa, &.{ result, missing.items[i] });
                gpa.free(result);
                result = joined;
            }
            return result;
        } else |err| switch (err) {
            error.FileNotFound, error.NotDir => {
                const next_parent = std.fs.path.dirname(cur) orelse return err;
                const base = std.fs.path.basename(cur);
                try missing.append(gpa, base);
                cur = next_parent;
            },
            else => return err,
        }
    }
}

/// Does `resolved_abs` (as returned by `resolveForContainment`/`resolveRoot`) lie at or inside one
/// of `roots` (each already resolved the same way)? Segment-aligned: `/a/scratch-evil` is never
/// "inside" `/a/scratch` even though it shares that literal byte prefix (the root-prefix trick
/// `docs/server.md` names explicitly). Returns the matching root (borrowed from `roots`), or null.
pub fn containingRoot(resolved_abs: []const u8, roots: []const []const u8) ?[]const u8 {
    for (roots) |root| {
        if (std.mem.eql(u8, resolved_abs, root)) return root;
        if (resolved_abs.len > root.len and
            std.mem.startsWith(u8, resolved_abs, root) and
            resolved_abs[root.len] == '/')
        {
            return root;
        }
    }
    return null;
}

// ---- tests --------------------------------------------------------------------------------------

const testing = std.testing;

test "resolveForContainment: collapses a `..` escape even under a nonexistent ancestor" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root_real = buf[0..n];

    const outside = try std.fs.path.join(gpa, &.{ std.fs.path.dirname(root_real).?, "outside-target" });
    defer gpa.free(outside);

    const escape = try std.fs.path.join(gpa, &.{ root_real, "nonexistent", "..", "..", "outside-target" });
    defer gpa.free(escape);

    const resolved = try resolveForContainment(io, gpa, escape);
    defer gpa.free(resolved);
    try testing.expectEqualStrings(outside, resolved);
}

test "resolveForContainment: a symlinked ancestor resolves through to its real target" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root_real = buf[0..n];

    try tmp.dir.createDir(io, "outside", .default_dir);
    try tmp.dir.createDir(io, "root", .default_dir);
    const outside_dir = try std.fs.path.join(gpa, &.{ root_real, "outside" });
    defer gpa.free(outside_dir);
    const link_path = try std.fs.path.join(gpa, &.{ root_real, "root", "escape-link" });
    defer gpa.free(link_path);
    try Io.Dir.symLinkAbsolute(io, outside_dir, link_path, .{ .is_directory = true });

    const target = try std.fs.path.join(gpa, &.{ root_real, "root", "escape-link", "newdir" });
    defer gpa.free(target);
    const resolved = try resolveForContainment(io, gpa, target);
    defer gpa.free(resolved);

    const expected = try std.fs.path.join(gpa, &.{ root_real, "outside", "newdir" });
    defer gpa.free(expected);
    try testing.expectEqualStrings(expected, resolved);
}

test "resolveForContainment: never dereferences the target's OWN final symlink component" {
    // fs_rm removes the link, never what it points to -- so containment of the LINK itself must be
    // judged by where its dirent lives (inside root), not by where it points (outside root).
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root_real = buf[0..n];

    try tmp.dir.createDir(io, "root", .default_dir);
    const link_path = try std.fs.path.join(gpa, &.{ root_real, "root", "outward-link" });
    defer gpa.free(link_path);
    try Io.Dir.symLinkAbsolute(io, "/etc", link_path, .{ .is_directory = true });

    const resolved = try resolveForContainment(io, gpa, link_path);
    defer gpa.free(resolved);
    try testing.expectEqualStrings(link_path, resolved);
}

test "containingRoot: the root-prefix-sibling trick is refused" {
    const roots = [_][]const u8{"/a/scratch"};
    try testing.expect(containingRoot("/a/scratch-evil/file", &roots) == null);
    try testing.expect(containingRoot("/a/scratch/file", &roots) != null);
}

test "containingRoot: a path equal to the root itself is contained" {
    const roots = [_][]const u8{"/a/scratch"};
    try testing.expectEqualStrings("/a/scratch", containingRoot("/a/scratch", &roots).?);
}

test "containingRoot: unrelated path is refused" {
    const roots = [_][]const u8{ "/a/scratch", "/b/cache" };
    try testing.expect(containingRoot("/c/other", &roots) == null);
}
