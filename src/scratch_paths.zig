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
const edt = @import("edt");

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

/// A configured root `containingRoot` matched, and whether `resolved_abs` IS that root (no further
/// segments) or lies properly inside it (further segments beyond the root's own boundary).
/// `fs_rm`'s "refuses a scratch root itself" rule keys on this bit; every other verb only cares
/// whether a match happened at all.
pub const Containment = struct {
    /// The matching entry from `roots` (borrowed) -- a literal absolute path, or a glob-segment
    /// pattern (`docs/server.md`, "Config": `/tmp/claude-*/*/*/scratchpad`).
    root: []const u8,
    is_root_itself: bool,
};

/// Does `resolved_abs` (as returned by `resolveForContainment`/`resolveRoot`) lie at or inside one
/// of `roots` (each already resolved/normalized the same way)? Two matching shapes per root entry:
///
///   * a LITERAL root (no `*`): segment-aligned byte comparison -- `/a/scratch-evil` is never
///     "inside" `/a/scratch` even though it shares that literal byte prefix (the root-prefix trick
///     `docs/server.md` names explicitly).
///   * a GLOB-SEGMENT root (contains `*`, e.g. the harness scratchpad's
///     `/tmp/claude-*/*/*/scratchpad`, `docs/server.md`'s "Config"): each `/`-separated pattern
///     segment is matched independently against the resolved path's corresponding segment by
///     `edt.edit.globSegMatch` (`*` matches WITHIN one segment, never across a `/` -- reused from
///     `edt`'s own `--glob` rule, docs/design.md, rather than a second matcher). The match is
///     applied to the resolved path's LEADING segments: a shorter path than the pattern never
///     matches, so this cannot reopen the prefix-sibling hole (`.../scratchpad-evil`'s final
///     segment fails the exact-match `globSegMatch("scratchpad", "scratchpad-evil")`).
///
/// Returns the matching root's `Containment` (see its doc comment for `is_root_itself`), or null.
pub fn containingRoot(gpa: Allocator, resolved_abs: []const u8, roots: []const []const u8) !?Containment {
    for (roots) |root| {
        if (std.mem.indexOfScalar(u8, root, '*') == null) {
            if (std.mem.eql(u8, resolved_abs, root)) return .{ .root = root, .is_root_itself = true };
            if (resolved_abs.len > root.len and
                std.mem.startsWith(u8, resolved_abs, root) and
                resolved_abs[root.len] == '/')
            {
                return .{ .root = root, .is_root_itself = false };
            }
            continue;
        }
        if (try globRootMatch(gpa, resolved_abs, root)) |is_root_itself| {
            return .{ .root = root, .is_root_itself = is_root_itself };
        }
    }
    return null;
}

fn splitAbsSegs(gpa: Allocator, abs: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(gpa);
    var it = std.mem.splitScalar(u8, abs, '/');
    while (it.next()) |seg| {
        if (seg.len == 0) continue; // the leading "" before an absolute path's first '/'
        try out.append(gpa, seg);
    }
    return out.toOwnedSlice(gpa);
}

/// Does glob-segment `pattern` match `resolved_abs`'s LEADING segments? Null if it does not match
/// at all (including when `pattern` has more segments than `resolved_abs`); otherwise true iff
/// `resolved_abs` has EXACTLY the pattern's segment count (the pattern names the root itself),
/// false iff it has further segments (something properly inside the root).
fn globRootMatch(gpa: Allocator, resolved_abs: []const u8, pattern: []const u8) !?bool {
    const path_segs = try splitAbsSegs(gpa, resolved_abs);
    defer gpa.free(path_segs);
    const pat_segs = try splitAbsSegs(gpa, pattern);
    defer gpa.free(pat_segs);
    if (pat_segs.len > path_segs.len) return null;
    for (pat_segs, 0..) |ps, i| {
        if (!edt.edit.globSegMatch(ps, path_segs[i])) return null;
    }
    return path_segs.len == pat_segs.len;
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
    const gpa = testing.allocator;
    const roots = [_][]const u8{"/a/scratch"};
    try testing.expect(try containingRoot(gpa, "/a/scratch-evil/file", &roots) == null);
    try testing.expect(try containingRoot(gpa, "/a/scratch/file", &roots) != null);
}

test "containingRoot: a path equal to the root itself is contained, and marked is_root_itself" {
    const gpa = testing.allocator;
    const roots = [_][]const u8{"/a/scratch"};
    const c = (try containingRoot(gpa, "/a/scratch", &roots)).?;
    try testing.expectEqualStrings("/a/scratch", c.root);
    try testing.expect(c.is_root_itself);

    const inside = (try containingRoot(gpa, "/a/scratch/file", &roots)).?;
    try testing.expect(!inside.is_root_itself);
}

test "containingRoot: unrelated path is refused" {
    const gpa = testing.allocator;
    const roots = [_][]const u8{ "/a/scratch", "/b/cache" };
    try testing.expect(try containingRoot(gpa, "/c/other", &roots) == null);
}

test "containingRoot: a glob-segment root (the harness scratchpad shape) matches its leading segments" {
    const gpa = testing.allocator;
    const roots = [_][]const u8{"/tmp/claude-*/*/*/scratchpad"};

    // Inside: enough segments beyond the pattern's own boundary.
    const inside = (try containingRoot(gpa, "/tmp/claude-1000/abc/def/scratchpad/file.txt", &roots)).?;
    try testing.expect(!inside.is_root_itself);

    // The scratchpad directory itself: exactly the pattern's segment count.
    const itself = (try containingRoot(gpa, "/tmp/claude-1000/abc/def/scratchpad", &roots)).?;
    try testing.expect(itself.is_root_itself);
}

test "containingRoot: a glob segment's `*` never spans a `/` -- a short path is outside" {
    const gpa = testing.allocator;
    const roots = [_][]const u8{"/tmp/claude-*/*/*/scratchpad"};
    // Only 3 segments after "tmp" instead of the pattern's 4: no `*` may absorb the missing "/".
    try testing.expect(try containingRoot(gpa, "/tmp/claude-1000/abc/scratchpad", &roots) == null);
}

test "containingRoot: a glob root's final segment is exact -- a sibling suffix is outside" {
    const gpa = testing.allocator;
    const roots = [_][]const u8{"/tmp/claude-*/*/*/scratchpad"};
    try testing.expect(try containingRoot(gpa, "/tmp/claude-1000/abc/def/scratchpad-evil", &roots) == null);
    try testing.expect(try containingRoot(gpa, "/tmp/claude-1000/abc/def/scratchpad-evil/file", &roots) == null);
}
