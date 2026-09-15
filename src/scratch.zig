// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The scratch fs tool family (`docs/server.md`, "Scratch fs"; Enix task 01M2GTVYS): `fs_mkdir`,
//! `fs_rm`, `fs_cp`, `fs_mv`, confined to an allowlist of scratch roots that is config (Enix's
//! `.workbench.json` `scratch` entries plus the user's `~/.config/workbench/config.json`), never a
//! caller-facing parameter. Every write's target is resolved with the `roots` package module's
//! containment primitives BEFORE the containment check, so `..`, an intermediate symlink, and the
//! root-prefix-sibling trick cannot escape an allowlisted root -- those primitives moved from this
//! family's own `scratch_paths.zig` into `roots` (01M2JCA4H) so `edt_*`, `git_*` and `fs_*` share one
//! implementation; this module keeps no local copy. `scratch_config.zig` discovers the allowlist for
//! a given call.
//!
//! This module is a plain Zig library, NOT wired into an MCP server (that binary does not exist
//! yet -- 01M2GTVYS stays open until it does). `tool_table` below is the schema-derivation input a
//! future server reads, mirroring `edt.verb_table`'s role for `edt_*`: name, input fields,
//! refusals, taken verbatim from `docs/server.md`'s "Scratch fs" table.
//!
//! Every verb takes `home` explicitly (the caller's `$HOME`, absolute) rather than reading the
//! environment itself -- see `scratch_config.zig`'s module doc comment for why. A future server's
//! thin wrapper resolves that once per call from the real environment; tests pass a fixture
//! directory so no test ever touches the real `$HOME`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const paths = @import("roots");
pub const config = @import("scratch_config.zig");

// ---- shared result shape --------------------------------------------------------------------

/// Refusals a caller must be able to recover from without a shell -- expected, common outcomes of
/// a scratch-fs call, never a Zig error (a real I/O failure -- permission denied, disk full, a
/// path component that is a file where a directory was expected -- still surfaces as `!T`, per
/// this codebase's existing convention of Zig errors for the exceptional and result data for the
/// foreseeable; see `edit.zig`'s `ApplyResult`/`Outcome` split).
pub const Refusal = enum {
    not_absolute,
    outside_scratch_roots,
    is_scratch_root,
    not_empty_without_recursive,
    exists_without_overwrite,
    source_not_found,
    /// Not in `docs/server.md`'s refusal column for `fs_cp` -- that table leaves "copy a directory
    /// with `recursive` unset" unspecified. Refusing it as data (rather than a bare Zig error) is
    /// the smallest in-scope call on that gap; noted in this task's report as an addition beyond
    /// the ruled table, since narrowing or dropping it is Scott's call, not this module's.
    recursive_required,
};

pub const Refused = struct {
    reason: Refusal,
    /// Which argument the refusal is about: "path", "from", or "to".
    field: []const u8,
    /// The literal (caller-supplied) path value that triggered the refusal.
    path: []const u8,
    /// Human-readable detail, safe to surface directly in an MCP `isError` result.
    detail: []const u8,

    pub fn deinit(self: Refused, gpa: Allocator) void {
        gpa.free(self.path);
        gpa.free(self.detail);
    }
};

fn makeRefused(gpa: Allocator, reason: Refusal, field: []const u8, path: []const u8, detail: []const u8) !Refused {
    return .{
        .reason = reason,
        .field = field,
        .path = try gpa.dupe(u8, path),
        .detail = try gpa.dupe(u8, detail),
    };
}

/// `roots.resolveForContainment`, translated at this module's boundary: a `..` segment (refused
/// outright by that primitive, review finding 1) becomes an ordinary `Refused` value here, exactly
/// like any other "outside every allowlisted scratch root" outcome, rather than a raw Zig error a
/// caller would have to special-case.
fn resolveOrRefuse(io: Io, gpa: Allocator, path: []const u8, field: []const u8) !union(enum) { resolved: []const u8, refused: Refused } {
    const resolved = paths.resolveForContainment(io, gpa, path) catch |e| switch (e) {
        error.DotDotSegment => return .{ .refused = try makeRefused(gpa, .outside_scratch_roots, field, path, "a '..' path segment is refused outright, never resolved") },
        else => |other| return other,
    };
    return .{ .resolved = resolved };
}

pub fn Outcome(comptime Ok: type) type {
    return union(enum) {
        ok: Ok,
        refused: Refused,
    };
}

// ---- fs_mkdir ------------------------------------------------------------------------------

pub const MkdirArgs = struct {
    path: []const u8,
    parents: bool = false,
};

pub const MkdirOk = struct {
    /// Every directory this call actually created, root-to-leaf order. Empty when `path` already
    /// existed as a directory (idempotent success, nothing to do).
    created: []const []const u8,
};

pub const MkdirOutcome = Outcome(MkdirOk);

pub fn mkdir(io: Io, gpa: Allocator, home: []const u8, args: MkdirArgs) !MkdirOutcome {
    if (!std.fs.path.isAbsolute(args.path))
        return .{ .refused = try makeRefused(gpa, .not_absolute, "path", args.path, "path must be absolute") };

    const roots = try config.scratchRootsFor(io, gpa, args.path, home);
    defer config.freeScratchRoots(gpa, roots);

    const resolved = switch (try resolveOrRefuse(io, gpa, args.path, "path")) {
        .resolved => |r| r,
        .refused => |r| return .{ .refused = r },
    };
    defer gpa.free(resolved);
    if (try paths.containingRoot(gpa, resolved, roots) == null)
        return .{ .refused = try makeRefused(gpa, .outside_scratch_roots, "path", args.path, "path resolves outside every allowlisted scratch root") };

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // No `..` segment survives resolveForContainment's refusal above, so lexically normalizing
    // `args.path` here (to walk and create each missing prefix directory) cannot diverge from what
    // `resolved` already checked -- unlike `rm`/`cp`/`mv` below, mkdir's own prefix-by-prefix
    // `createDirAbsolute` calls resolve symlinks the normal (kernel) way at each step, so they land
    // exactly where the containment check says.
    const normalized = try std.fs.path.resolve(arena, &.{args.path});

    var prefixes: std.ArrayList([]const u8) = .empty;
    {
        var end: usize = 1; // skip the leading '/'
        while (end <= normalized.len) {
            const slash = std.mem.indexOfScalarPos(u8, normalized, end, '/') orelse normalized.len;
            if (slash > end or slash == normalized.len) {
                // Guard against a doubled separator; ordinary case is slash > 1-past-start.
            }
            try prefixes.append(arena, normalized[0..slash]);
            if (slash == normalized.len) break;
            end = slash + 1;
        }
    }
    if (prefixes.items.len == 0) {
        // normalized == "/": never a valid scratch target (the containment check above already
        // refused it, since no configured root is ever "/"), kept only for total-function safety.
        return .{ .ok = .{ .created = &.{} } };
    }

    var first_missing: usize = prefixes.items.len;
    for (prefixes.items, 0..) |p, i| {
        const st = Io.Dir.cwd().statFile(io, p, .{ .follow_symlinks = true }) catch |err| switch (err) {
            error.FileNotFound => {
                first_missing = i;
                break;
            },
            else => return err,
        };
        if (st.kind != .directory) return error.NotADirectory;
    }

    if (first_missing == prefixes.items.len) {
        // The whole path already exists as a directory.
        return .{ .ok = .{ .created = &.{} } };
    }

    if (!args.parents and first_missing != prefixes.items.len - 1) {
        return .{ .refused = try makeRefused(gpa, .not_empty_without_recursive, "path", args.path, "an intermediate directory is missing; pass parents=true") };
    }

    var created: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (created.items) |c| gpa.free(c);
        created.deinit(gpa);
    }
    var i = first_missing;
    while (i < prefixes.items.len) : (i += 1) {
        try Io.Dir.createDirAbsolute(io, prefixes.items[i], .default_dir);
        try created.append(gpa, try gpa.dupe(u8, prefixes.items[i]));
    }
    return .{ .ok = .{ .created = try created.toOwnedSlice(gpa) } };
}

// ---- fs_rm ---------------------------------------------------------------------------------

pub const RmArgs = struct {
    path: []const u8,
    recursive: bool = false,
};

pub const RmOk = struct {
    removed: []const []const u8,
};

pub const RmOutcome = Outcome(RmOk);

pub fn rm(io: Io, gpa: Allocator, home: []const u8, args: RmArgs) !RmOutcome {
    if (!std.fs.path.isAbsolute(args.path))
        return .{ .refused = try makeRefused(gpa, .not_absolute, "path", args.path, "path must be absolute") };

    const roots = try config.scratchRootsFor(io, gpa, args.path, home);
    defer config.freeScratchRoots(gpa, roots);

    const resolved = switch (try resolveOrRefuse(io, gpa, args.path, "path")) {
        .resolved => |r| r,
        .refused => |r| return .{ .refused = r },
    };
    defer gpa.free(resolved);
    const containment = try paths.containingRoot(gpa, resolved, roots) orelse
        return .{ .refused = try makeRefused(gpa, .outside_scratch_roots, "path", args.path, "path resolves outside every allowlisted scratch root") };

    if (containment.is_root_itself)
        return .{ .refused = try makeRefused(gpa, .is_scratch_root, "path", args.path, "refusing to remove a scratch root itself") };

    // Every operation below acts on `resolved` (the CHECKED path), never the raw `args.path`
    // (review finding 1): `resolved`'s ancestor chain is already the real, symlink-followed
    // location the containment check validated, so re-resolving the raw string a second time here
    // could only ever repeat that same answer -- and, before `..` was refused outright, could
    // instead land somewhere the check never saw at all.
    const st = Io.Dir.cwd().statFile(io, resolved, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .{ .refused = try makeRefused(gpa, .source_not_found, "path", args.path, "no such file or directory") },
        else => return err,
    };

    switch (st.kind) {
        .sym_link => try Io.Dir.deleteFileAbsolute(io, resolved), // removes the link; never follows it
        .directory => {
            if (args.recursive) {
                try Io.Dir.cwd().deleteTree(io, resolved);
            } else {
                Io.Dir.deleteDirAbsolute(io, resolved) catch |err| switch (err) {
                    error.DirNotEmpty => return .{ .refused = try makeRefused(gpa, .not_empty_without_recursive, "path", args.path, "directory is not empty; pass recursive=true") },
                    else => return err,
                };
            }
        },
        else => try Io.Dir.deleteFileAbsolute(io, resolved),
    }

    const removed = try gpa.alloc([]const u8, 1);
    removed[0] = try gpa.dupe(u8, args.path);
    return .{ .ok = .{ .removed = removed } };
}

// ---- fs_cp / fs_mv ---------------------------------------------------------------------------

pub const PathPair = struct { from: []const u8, to: []const u8 };

pub const CpArgs = struct {
    /// Any absolute path -- reading it is unrestricted (`docs/server.md`: "cp `from` outside roots
    /// allowed (it is a read)").
    from: []const u8,
    to: []const u8,
    recursive: bool = false,
    overwrite: bool = false,
};

pub const CpOk = struct { copied: []const PathPair };
pub const CpOutcome = Outcome(CpOk);

fn existsNoFollow(io: Io, abs_path: []const u8) !bool {
    _ = Io.Dir.cwd().statFile(io, abs_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

/// Remove whatever dirent currently lives at `abs_path` (file, directory, or symlink -- never
/// following the symlink case), so an overwrite can recreate it cleanly. Used only where the
/// underlying write primitive (`copyFileAbsolute`'s own `.replace`, `renameAbsolute`'s own
/// destination-replace) does not already do this atomically itself.
fn removeAny(io: Io, abs_path: []const u8) !void {
    const st = try Io.Dir.cwd().statFile(io, abs_path, .{ .follow_symlinks = false });
    switch (st.kind) {
        .directory => try Io.Dir.cwd().deleteTree(io, abs_path),
        else => try Io.Dir.deleteFileAbsolute(io, abs_path),
    }
}

/// Recreate the symlink at `from_abs` (found while walking a source tree) at `dest_abs`, exactly
/// as `fs_rm` treats a symlink: the dirent is the thing being copied, never what it points to. A
/// relative link target is rebased onto `from_abs`'s own directory, since `symLinkAbsolute`
/// requires an absolute target and a relative one copied byte-for-byte would resolve against the
/// DESTINATION's directory instead, silently changing what it points to.
fn copySymlinkEntry(io: Io, gpa: Allocator, from_abs: []const u8, dest_abs: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try Io.Dir.readLinkAbsolute(io, from_abs, &buf);
    const raw = buf[0..n];
    if (std.fs.path.isAbsolute(raw)) {
        try Io.Dir.symLinkAbsolute(io, raw, dest_abs, .{});
    } else {
        const base_dir = std.fs.path.dirname(from_abs) orelse "/";
        const abs_target = try std.fs.path.join(gpa, &.{ base_dir, raw });
        defer gpa.free(abs_target);
        const resolved_target = try std.fs.path.resolve(gpa, &.{abs_target});
        defer gpa.free(resolved_target);
        try Io.Dir.symLinkAbsolute(io, resolved_target, dest_abs, .{});
    }
}

/// Recursive copy for `fs_cp`'s `recursive: true`: directories are recreated, symlinks are
/// recreated as symlinks (never followed while descending -- the safe `cp -r` default), and
/// everything else is copied by content. `dst_abs` must not already exist (the caller removes an
/// existing destination first when overwriting).
fn copyTree(io: Io, gpa: Allocator, src_abs: []const u8, dst_abs: []const u8) !void {
    try Io.Dir.createDirAbsolute(io, dst_abs, .default_dir);
    var src_dir = try Io.Dir.openDirAbsolute(io, src_abs, .{ .iterate = true });
    defer src_dir.close(io);
    var walker = try src_dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        const dest_path = try std.fs.path.join(gpa, &.{ dst_abs, entry.path });
        defer gpa.free(dest_path);
        switch (entry.kind) {
            .directory => try Io.Dir.createDirAbsolute(io, dest_path, .default_dir),
            .sym_link => {
                const src_path = try std.fs.path.join(gpa, &.{ src_abs, entry.path });
                defer gpa.free(src_path);
                try copySymlinkEntry(io, gpa, src_path, dest_path);
            },
            else => {
                const src_path = try std.fs.path.join(gpa, &.{ src_abs, entry.path });
                defer gpa.free(src_path);
                try Io.Dir.copyFileAbsolute(src_path, dest_path, io, .{ .replace = false });
            },
        }
    }
}

pub fn cp(io: Io, gpa: Allocator, home: []const u8, args: CpArgs) !CpOutcome {
    if (!std.fs.path.isAbsolute(args.from))
        return .{ .refused = try makeRefused(gpa, .not_absolute, "from", args.from, "from must be absolute") };
    if (!std.fs.path.isAbsolute(args.to))
        return .{ .refused = try makeRefused(gpa, .not_absolute, "to", args.to, "to must be absolute") };

    // `from` is a read: no allowlist check (docs/server.md, "Scratch fs").
    const roots = try config.scratchRootsFor(io, gpa, args.to, home);
    defer config.freeScratchRoots(gpa, roots);
    const resolved_to = switch (try resolveOrRefuse(io, gpa, args.to, "to")) {
        .resolved => |r| r,
        .refused => |r| return .{ .refused = r },
    };
    defer gpa.free(resolved_to);
    if (try paths.containingRoot(gpa, resolved_to, roots) == null)
        return .{ .refused = try makeRefused(gpa, .outside_scratch_roots, "to", args.to, "to resolves outside every allowlisted scratch root") };

    // `to` acts on `resolved_to` (the CHECKED path) from here on, never the raw `args.to` (review
    // finding 1) -- `from` stays the raw `args.from` throughout, since it is an unrestricted read
    // with no containment check to keep it consistent with.
    const to_exists = try existsNoFollow(io, resolved_to);
    if (to_exists and !args.overwrite)
        return .{ .refused = try makeRefused(gpa, .exists_without_overwrite, "to", args.to, "to already exists; pass overwrite=true") };

    const from_st = Io.Dir.cwd().statFile(io, args.from, .{ .follow_symlinks = true }) catch |err| switch (err) {
        error.FileNotFound => return .{ .refused = try makeRefused(gpa, .source_not_found, "from", args.from, "no such file or directory") },
        else => return err,
    };

    if (from_st.kind == .directory) {
        if (!args.recursive)
            return .{ .refused = try makeRefused(gpa, .recursive_required, "from", args.from, "from is a directory; pass recursive=true") };
        if (to_exists) try removeAny(io, resolved_to);
        try copyTree(io, gpa, args.from, resolved_to);
    } else {
        try Io.Dir.copyFileAbsolute(args.from, resolved_to, io, .{ .replace = args.overwrite });
    }

    const copied = try gpa.alloc(PathPair, 1);
    copied[0] = .{ .from = try gpa.dupe(u8, args.from), .to = try gpa.dupe(u8, args.to) };
    return .{ .ok = .{ .copied = copied } };
}

pub const MvArgs = struct {
    from: []const u8,
    to: []const u8,
    overwrite: bool = false,
};

pub const MvOk = struct { moved: []const PathPair };
pub const MvOutcome = Outcome(MvOk);

pub fn mv(io: Io, gpa: Allocator, home: []const u8, args: MvArgs) !MvOutcome {
    if (!std.fs.path.isAbsolute(args.from))
        return .{ .refused = try makeRefused(gpa, .not_absolute, "from", args.from, "from must be absolute") };
    if (!std.fs.path.isAbsolute(args.to))
        return .{ .refused = try makeRefused(gpa, .not_absolute, "to", args.to, "to must be absolute") };

    // Unlike cp, mv's `from` IS checked: a move removes its source (docs/server.md, "Scratch fs").
    const roots_from = try config.scratchRootsFor(io, gpa, args.from, home);
    defer config.freeScratchRoots(gpa, roots_from);
    const resolved_from = switch (try resolveOrRefuse(io, gpa, args.from, "from")) {
        .resolved => |r| r,
        .refused => |r| return .{ .refused = r },
    };
    defer gpa.free(resolved_from);
    if (try paths.containingRoot(gpa, resolved_from, roots_from) == null)
        return .{ .refused = try makeRefused(gpa, .outside_scratch_roots, "from", args.from, "from resolves outside every allowlisted scratch root") };

    const roots_to = try config.scratchRootsFor(io, gpa, args.to, home);
    defer config.freeScratchRoots(gpa, roots_to);
    const resolved_to = switch (try resolveOrRefuse(io, gpa, args.to, "to")) {
        .resolved => |r| r,
        .refused => |r| return .{ .refused = r },
    };
    defer gpa.free(resolved_to);
    if (try paths.containingRoot(gpa, resolved_to, roots_to) == null)
        return .{ .refused = try makeRefused(gpa, .outside_scratch_roots, "to", args.to, "to resolves outside every allowlisted scratch root") };

    // Both ends act on their CHECKED path from here on, never the raw `args.from`/`args.to`
    // (review finding 1).
    const to_exists = try existsNoFollow(io, resolved_to);
    if (to_exists and !args.overwrite)
        return .{ .refused = try makeRefused(gpa, .exists_without_overwrite, "to", args.to, "to already exists; pass overwrite=true") };

    if (!try existsNoFollow(io, resolved_from))
        return .{ .refused = try makeRefused(gpa, .source_not_found, "from", args.from, "no such file or directory") };

    // POSIX rename() atomically replaces an existing destination and creates a fresh one
    // otherwise, for either case -- the exists+overwrite check above has already refused the one
    // case this wouldn't be safe for. Operates on the dirent, never following a symlink at either
    // end, exactly matching fs_rm's own rule for free.
    try Io.Dir.renameAbsolute(resolved_from, resolved_to, io);

    const moved = try gpa.alloc(PathPair, 1);
    moved[0] = .{ .from = try gpa.dupe(u8, args.from), .to = try gpa.dupe(u8, args.to) };
    return .{ .ok = .{ .moved = moved } };
}

// ---- verb tests -----------------------------------------------------------------------------
//
// Every refusal in docs/server.md's "Scratch fs" table, exercised in BOTH directions (the refused
// case and the nearest allowed case) per this task's brief. Fixture roots live under
// `testing.tmpDir`; the allowlist comes through the same `home`-config path a real caller would
// use (`~/.config/workbench/config.json`'s `scratch` list), never injected as a bypass parameter.

const testing = std.testing;

const TestEnv = struct {
    tmp: testing.TmpDir,
    home: []const u8,
    root_a: []const u8,
    root_b: []const u8,
    outside: []const u8,

    fn deinit(self: *TestEnv, gpa: Allocator) void {
        gpa.free(self.home);
        gpa.free(self.root_a);
        gpa.free(self.root_b);
        gpa.free(self.outside);
        self.tmp.cleanup();
    }
};

/// Two scratch roots (`root-a`, `root-b`, for cross-root `mv`) plus an `outside` directory that is
/// deliberately NOT allowlisted, all under one `testing.tmpDir` fixture used as `$HOME`.
fn setupTestEnv(gpa: Allocator, io: Io) !TestEnv {
    var tmp = testing.tmpDir(.{});
    errdefer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const home = try gpa.dupe(u8, buf[0..n]);
    errdefer gpa.free(home);

    try tmp.dir.createDirPath(io, "root-a");
    try tmp.dir.createDirPath(io, "root-b");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.createDirPath(io, ".config/workbench");

    const root_a = try std.fs.path.join(gpa, &.{ home, "root-a" });
    errdefer gpa.free(root_a);
    const root_b = try std.fs.path.join(gpa, &.{ home, "root-b" });
    errdefer gpa.free(root_b);
    const outside = try std.fs.path.join(gpa, &.{ home, "outside" });
    errdefer gpa.free(outside);

    const cfg = try std.fmt.allocPrint(gpa, "{{\"scratch\": [\"{s}\", \"{s}\"]}}", .{ root_a, root_b });
    defer gpa.free(cfg);
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/workbench/config.json", .data = cfg });

    return .{ .tmp = tmp, .home = home, .root_a = root_a, .root_b = root_b, .outside = outside };
}

fn touchFile(io: Io, abs_path: []const u8) !void {
    var f = try Io.Dir.createFileAbsolute(io, abs_path, .{});
    f.close(io);
}

fn expectRefused(outcome: anytype, reason: Refusal) !void {
    switch (outcome) {
        .refused => |r| {
            try testing.expectEqual(reason, r.reason);
        },
        .ok => return error.TestUnexpectedResult,
    }
}

fn freeRefused(gpa: Allocator, outcome: anytype) void {
    switch (outcome) {
        .refused => |r| r.deinit(gpa),
        .ok => {},
    }
}

test "fs_mkdir: outside every scratch root is refused; inside succeeds" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const bad = try std.fs.path.join(gpa, &.{ env.outside, "newdir" });
    defer gpa.free(bad);
    const bad_outcome = try mkdir(io, gpa, env.home, .{ .path = bad });
    try expectRefused(bad_outcome, .outside_scratch_roots);
    freeRefused(gpa, bad_outcome);

    const good = try std.fs.path.join(gpa, &.{ env.root_a, "newdir" });
    defer gpa.free(good);
    const good_outcome = try mkdir(io, gpa, env.home, .{ .path = good });
    switch (good_outcome) {
        .ok => |o| {
            try testing.expectEqual(@as(usize, 1), o.created.len);
            try testing.expectEqualStrings(good, o.created[0]);
            for (o.created) |c| gpa.free(c);
            gpa.free(o.created);
        },
        .refused => |r| {
            r.deinit(gpa);
            return error.TestUnexpectedResult;
        },
    }
}

test "fs_mkdir: any `..` segment is refused outright -- an escaping one AND a benign in-root one (review finding 1)" {
    // `roots.resolveForContainment` refuses a `..` segment unconditionally now (never lexically
    // collapses it), so this no longer distinguishes "escapes root" from "stays in root": both are
    // refused the same way `edt_*` already refuses any `..` in a `file`/`glob` (docs/server.md
    // "Paths"). Before the fix, an in-root `..` was lexically collapsed and allowed -- see
    // roots.zig's own primitive-level test for why that lexical collapse was itself the bug.
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const escape = try std.fs.path.join(gpa, &.{ env.root_a, "..", "outside", "newdir" });
    defer gpa.free(escape);
    const bad_outcome = try mkdir(io, gpa, env.home, .{ .path = escape });
    try expectRefused(bad_outcome, .outside_scratch_roots);
    freeRefused(gpa, bad_outcome);

    const benign = try std.fs.path.join(gpa, &.{ env.root_a, "sub", "..", "newdir2" });
    defer gpa.free(benign);
    const benign_outcome = try mkdir(io, gpa, env.home, .{ .path = benign });
    try expectRefused(benign_outcome, .outside_scratch_roots);
    freeRefused(gpa, benign_outcome);

    // No `..` at all still works.
    const clean = try std.fs.path.join(gpa, &.{ env.root_a, "newdir3" });
    defer gpa.free(clean);
    const good_outcome = try mkdir(io, gpa, env.home, .{ .path = clean });
    switch (good_outcome) {
        .ok => |o| {
            for (o.created) |c| gpa.free(c);
            gpa.free(o.created);
        },
        .refused => |r| {
            r.deinit(gpa);
            return error.TestUnexpectedResult;
        },
    }
}

test "fs_mkdir: the root-prefix-sibling trick is refused; the real root is not" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const sibling = try std.fmt.allocPrint(gpa, "{s}-evil/newdir", .{env.root_a});
    defer gpa.free(sibling);
    const bad_outcome = try mkdir(io, gpa, env.home, .{ .path = sibling });
    try expectRefused(bad_outcome, .outside_scratch_roots);
    freeRefused(gpa, bad_outcome);

    const real = try std.fs.path.join(gpa, &.{ env.root_a, "newdir" });
    defer gpa.free(real);
    const good_outcome = try mkdir(io, gpa, env.home, .{ .path = real });
    switch (good_outcome) {
        .ok => |o| {
            for (o.created) |c| gpa.free(c);
            gpa.free(o.created);
        },
        .refused => |r| {
            r.deinit(gpa);
            return error.TestUnexpectedResult;
        },
    }
}

test "fs_mkdir: a symlinked ancestor pointing outside every root is refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const link_path = try std.fs.path.join(gpa, &.{ env.root_a, "escape-link" });
    defer gpa.free(link_path);
    try Io.Dir.symLinkAbsolute(io, env.outside, link_path, .{ .is_directory = true });

    const via_link = try std.fs.path.join(gpa, &.{ link_path, "newdir" });
    defer gpa.free(via_link);
    const outcome = try mkdir(io, gpa, env.home, .{ .path = via_link });
    try expectRefused(outcome, .outside_scratch_roots);
    freeRefused(gpa, outcome);
}

test "fs_rm: a scratch root itself is refused; something inside it is removed" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const root_outcome = try rm(io, gpa, env.home, .{ .path = env.root_a });
    try expectRefused(root_outcome, .is_scratch_root);
    freeRefused(gpa, root_outcome);

    const file = try std.fs.path.join(gpa, &.{ env.root_a, "f.txt" });
    defer gpa.free(file);
    try touchFile(io, file);
    const ok_outcome = try rm(io, gpa, env.home, .{ .path = file });
    switch (ok_outcome) {
        .ok => |o| {
            try testing.expectEqual(@as(usize, 1), o.removed.len);
            for (o.removed) |p| gpa.free(p);
            gpa.free(o.removed);
        },
        .refused => |r| {
            r.deinit(gpa);
            return error.TestUnexpectedResult;
        },
    }
    try testing.expect(!try existsNoFollow(io, file));
}

test "fs_rm: outside every scratch root is refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const outcome = try rm(io, gpa, env.home, .{ .path = env.outside });
    try expectRefused(outcome, .outside_scratch_roots);
    freeRefused(gpa, outcome);
}

test "fs_rm: a non-empty directory without recursive is refused; with recursive it is removed" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const dir = try std.fs.path.join(gpa, &.{ env.root_a, "nonempty" });
    defer gpa.free(dir);
    try Io.Dir.createDirAbsolute(io, dir, .default_dir);
    const inner = try std.fs.path.join(gpa, &.{ dir, "f.txt" });
    defer gpa.free(inner);
    try touchFile(io, inner);

    const bad_outcome = try rm(io, gpa, env.home, .{ .path = dir, .recursive = false });
    try expectRefused(bad_outcome, .not_empty_without_recursive);
    freeRefused(gpa, bad_outcome);

    const good_outcome = try rm(io, gpa, env.home, .{ .path = dir, .recursive = true });
    switch (good_outcome) {
        .ok => |o| {
            for (o.removed) |p| gpa.free(p);
            gpa.free(o.removed);
        },
        .refused => |r| {
            r.deinit(gpa);
            return error.TestUnexpectedResult;
        },
    }
    try testing.expect(!try existsNoFollow(io, dir));
}

test "fs_rm: removes a symlink inside a root that points outside it, and never follows it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const victim = try std.fs.path.join(gpa, &.{ env.outside, "victim.txt" });
    defer gpa.free(victim);
    try touchFile(io, victim);

    const link_path = try std.fs.path.join(gpa, &.{ env.root_a, "outward-link" });
    defer gpa.free(link_path);
    try Io.Dir.symLinkAbsolute(io, victim, link_path, .{});

    const outcome = try rm(io, gpa, env.home, .{ .path = link_path });
    switch (outcome) {
        .ok => |o| {
            for (o.removed) |p| gpa.free(p);
            gpa.free(o.removed);
        },
        .refused => |r| {
            r.deinit(gpa);
            return error.TestUnexpectedResult;
        },
    }
    try testing.expect(!try existsNoFollow(io, link_path)); // the link is gone
    try testing.expect(try existsNoFollow(io, victim)); // its target is untouched
}

test "fs_rm: a symlink-then-`..` escape is refused, not silently resolved to somewhere outside every root (review finding 1)" {
    // root_a/escape-link -> env.outside (a directory OUTSIDE every scratch root). The raw path
    // `root_a/escape-link/../victim.txt` LEXICALLY collapses (std.fs.path.resolve, symlink-blind)
    // to `root_a/victim.txt` -- inside root_a, so a lexical-only containment check passes it. But
    // the kernel resolves the SAME raw string PHYSICALLY: it follows `escape-link` to
    // `env.outside`, then applies `..` relative to THAT real location (env.outside's parent is
    // `env.home`), landing on `env.home/victim.txt` -- a file outside every root entirely. Before
    // the fix, `rm` checked the lexical interpretation but deleted the raw path, so this call
    // actually removed `env.home/victim.txt`.
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const link_path = try std.fs.path.join(gpa, &.{ env.root_a, "escape-link" });
    defer gpa.free(link_path);
    try Io.Dir.symLinkAbsolute(io, env.outside, link_path, .{ .is_directory = true });

    const victim = try std.fs.path.join(gpa, &.{ env.home, "victim.txt" });
    defer gpa.free(victim);
    try touchFile(io, victim);

    const escape = try std.fs.path.join(gpa, &.{ link_path, "..", "victim.txt" });
    defer gpa.free(escape);

    const outcome = try rm(io, gpa, env.home, .{ .path = escape });
    switch (outcome) {
        .refused => |r| r.deinit(gpa), // correct: a `..` segment is refused outright
        .ok => |o| {
            for (o.removed) |p| gpa.free(p);
            gpa.free(o.removed);
            return error.TestUnexpectedResult; // the escape: victim.txt would already be gone
        },
    }
    try testing.expect(try existsNoFollow(io, victim)); // untouched either way
}

// ---- glob-segment host scratch roots (docs/server.md, "Config": the harness scratchpad shape,
// `/tmp/claude-*/*/*/scratchpad`) -- fixture built under testing.tmpDir with an equivalent pattern,
// never a real /tmp path.

const GlobTestEnv = struct {
    tmp: testing.TmpDir,
    home: []const u8,
    /// `<home>/claude-1000/sess/iter/scratchpad` -- matches `<home>/claude-*/*/*/scratchpad`
    /// exactly (4 segments beyond `home`, same as the pattern).
    scratchpad: []const u8,
    /// A sibling whose final segment fails the pattern's exact (non-wildcard) last segment.
    scratchpad_evil: []const u8,
    /// One segment short of the pattern -- no `*` may absorb the missing `/`.
    too_short: []const u8,

    fn deinit(self: *GlobTestEnv, gpa: Allocator) void {
        gpa.free(self.home);
        gpa.free(self.scratchpad);
        gpa.free(self.scratchpad_evil);
        gpa.free(self.too_short);
        self.tmp.cleanup();
    }
};

fn setupGlobTestEnv(gpa: Allocator, io: Io) !GlobTestEnv {
    var tmp = testing.tmpDir(.{});
    errdefer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const home = try gpa.dupe(u8, buf[0..n]);
    errdefer gpa.free(home);

    try tmp.dir.createDirPath(io, ".config/workbench");
    try tmp.dir.createDirPath(io, "claude-1000/sess/iter/scratchpad");
    try tmp.dir.createDirPath(io, "claude-1000/sess/iter/scratchpad-evil");

    const cfg = try std.fmt.allocPrint(gpa, "{{\"scratch\": [\"{s}/claude-*/*/*/scratchpad\"]}}", .{home});
    defer gpa.free(cfg);
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/workbench/config.json", .data = cfg });

    const scratchpad = try std.fs.path.join(gpa, &.{ home, "claude-1000/sess/iter/scratchpad" });
    errdefer gpa.free(scratchpad);
    const scratchpad_evil = try std.fs.path.join(gpa, &.{ home, "claude-1000/sess/iter/scratchpad-evil" });
    errdefer gpa.free(scratchpad_evil);
    const too_short = try std.fs.path.join(gpa, &.{ home, "claude-1000/sess/scratchpad" });
    errdefer gpa.free(too_short);

    return .{ .tmp = tmp, .home = home, .scratchpad = scratchpad, .scratchpad_evil = scratchpad_evil, .too_short = too_short };
}

test "fs_mkdir: a glob-segment host scratch root allows a path inside it, refuses a too-short one" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupGlobTestEnv(gpa, io);
    defer env.deinit(gpa);

    const inside = try std.fs.path.join(gpa, &.{ env.scratchpad, "newdir" });
    defer gpa.free(inside);
    const good_outcome = try mkdir(io, gpa, env.home, .{ .path = inside });
    switch (good_outcome) {
        .ok => |o| {
            for (o.created) |c| gpa.free(c);
            gpa.free(o.created);
        },
        .refused => |r| {
            r.deinit(gpa);
            return error.TestUnexpectedResult;
        },
    }

    // One segment short of the pattern: no `*` may span the missing `/`.
    const bad_outcome = try mkdir(io, gpa, env.home, .{ .path = env.too_short });
    try expectRefused(bad_outcome, .outside_scratch_roots);
    freeRefused(gpa, bad_outcome);
}

test "fs_rm: a glob-segment scratchpad root itself is refused; a scratchpad-evil sibling is outside" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupGlobTestEnv(gpa, io);
    defer env.deinit(gpa);

    const root_outcome = try rm(io, gpa, env.home, .{ .path = env.scratchpad });
    try expectRefused(root_outcome, .is_scratch_root);
    freeRefused(gpa, root_outcome);

    const evil_outcome = try rm(io, gpa, env.home, .{ .path = env.scratchpad_evil });
    try expectRefused(evil_outcome, .outside_scratch_roots);
    freeRefused(gpa, evil_outcome);
}

test "fs_cp: `to` outside every scratch root is refused; inside succeeds" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const src = try std.fs.path.join(gpa, &.{ env.outside, "src.txt" });
    defer gpa.free(src);
    try touchFile(io, src);

    const bad_to = try std.fs.path.join(gpa, &.{ env.outside, "dst.txt" });
    defer gpa.free(bad_to);
    const bad_outcome = try cp(io, gpa, env.home, .{ .from = src, .to = bad_to });
    try expectRefused(bad_outcome, .outside_scratch_roots);
    freeRefused(gpa, bad_outcome);

    const good_to = try std.fs.path.join(gpa, &.{ env.root_a, "dst.txt" });
    defer gpa.free(good_to);
    const good_outcome = try cp(io, gpa, env.home, .{ .from = src, .to = good_to });
    switch (good_outcome) {
        .ok => |o| {
            for (o.copied) |e| {
                gpa.free(e.from);
                gpa.free(e.to);
            }
            gpa.free(o.copied);
        },
        .refused => |r| {
            r.deinit(gpa);
            return error.TestUnexpectedResult;
        },
    }
}

test "fs_cp: `from` outside every scratch root is ALLOWED -- it is a read" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const src = try std.fs.path.join(gpa, &.{ env.outside, "unrestricted.txt" });
    defer gpa.free(src);
    try touchFile(io, src);

    const to = try std.fs.path.join(gpa, &.{ env.root_a, "copy.txt" });
    defer gpa.free(to);
    const outcome = try cp(io, gpa, env.home, .{ .from = src, .to = to });
    switch (outcome) {
        .ok => |o| {
            for (o.copied) |e| {
                gpa.free(e.from);
                gpa.free(e.to);
            }
            gpa.free(o.copied);
        },
        .refused => |r| {
            r.deinit(gpa);
            return error.TestUnexpectedResult;
        },
    }
}

test "fs_cp: an existing `to` without overwrite is refused; with overwrite it replaces" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const src = try std.fs.path.join(gpa, &.{ env.root_a, "src.txt" });
    defer gpa.free(src);
    try touchFile(io, src);
    const to = try std.fs.path.join(gpa, &.{ env.root_a, "dst.txt" });
    defer gpa.free(to);
    try touchFile(io, to);

    const bad_outcome = try cp(io, gpa, env.home, .{ .from = src, .to = to, .overwrite = false });
    try expectRefused(bad_outcome, .exists_without_overwrite);
    freeRefused(gpa, bad_outcome);

    const good_outcome = try cp(io, gpa, env.home, .{ .from = src, .to = to, .overwrite = true });
    switch (good_outcome) {
        .ok => |o| {
            for (o.copied) |e| {
                gpa.free(e.from);
                gpa.free(e.to);
            }
            gpa.free(o.copied);
        },
        .refused => |r| {
            r.deinit(gpa);
            return error.TestUnexpectedResult;
        },
    }
}

test "fs_mv: `from` outside every scratch root is refused (unlike cp, a move removes its source)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const src = try std.fs.path.join(gpa, &.{ env.outside, "src.txt" });
    defer gpa.free(src);
    try touchFile(io, src);
    const to = try std.fs.path.join(gpa, &.{ env.root_a, "dst.txt" });
    defer gpa.free(to);

    const outcome = try mv(io, gpa, env.home, .{ .from = src, .to = to });
    try expectRefused(outcome, .outside_scratch_roots);
    freeRefused(gpa, outcome);
    try testing.expect(try existsNoFollow(io, src)); // never touched
}

test "fs_mv: `to` outside every scratch root is refused; a same-tree move succeeds" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const src = try std.fs.path.join(gpa, &.{ env.root_a, "src.txt" });
    defer gpa.free(src);
    try touchFile(io, src);
    const bad_to = try std.fs.path.join(gpa, &.{ env.outside, "dst.txt" });
    defer gpa.free(bad_to);
    const bad_outcome = try mv(io, gpa, env.home, .{ .from = src, .to = bad_to });
    try expectRefused(bad_outcome, .outside_scratch_roots);
    freeRefused(gpa, bad_outcome);

    const good_to = try std.fs.path.join(gpa, &.{ env.root_b, "dst.txt" });
    defer gpa.free(good_to);
    const good_outcome = try mv(io, gpa, env.home, .{ .from = src, .to = good_to });
    switch (good_outcome) {
        .ok => |o| {
            for (o.moved) |e| {
                gpa.free(e.from);
                gpa.free(e.to);
            }
            gpa.free(o.moved);
        },
        .refused => |r| {
            r.deinit(gpa);
            return error.TestUnexpectedResult;
        },
    }
    try testing.expect(!try existsNoFollow(io, src));
    try testing.expect(try existsNoFollow(io, good_to));
}

test "fs_mv: an existing `to` without overwrite is refused; with overwrite it replaces" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const src = try std.fs.path.join(gpa, &.{ env.root_a, "src.txt" });
    defer gpa.free(src);
    try touchFile(io, src);
    const to = try std.fs.path.join(gpa, &.{ env.root_b, "dst.txt" });
    defer gpa.free(to);
    try touchFile(io, to);

    const bad_outcome = try mv(io, gpa, env.home, .{ .from = src, .to = to, .overwrite = false });
    try expectRefused(bad_outcome, .exists_without_overwrite);
    freeRefused(gpa, bad_outcome);
    try testing.expect(try existsNoFollow(io, src)); // refused: source untouched

    const good_outcome = try mv(io, gpa, env.home, .{ .from = src, .to = to, .overwrite = true });
    switch (good_outcome) {
        .ok => |o| {
            for (o.moved) |e| {
                gpa.free(e.from);
                gpa.free(e.to);
            }
            gpa.free(o.moved);
        },
        .refused => |r| {
            r.deinit(gpa);
            return error.TestUnexpectedResult;
        },
    }
    try testing.expect(!try existsNoFollow(io, src));
}

// ---- tool table (schema-derivation input for the future MCP server) --------------------------

pub const ToolField = struct {
    name: []const u8,
    required: bool = true,
    description: []const u8 = "",
};

pub const ToolSpec = struct {
    name: []const u8,
    description: []const u8,
    fields: []const ToolField,
    refusals: []const []const u8,
};

pub const tool_table = [_]ToolSpec{
    .{
        .name = "fs_mkdir",
        .description = "Create a directory, and optionally its missing parents, inside an allowlisted scratch root.",
        .fields = &.{
            .{ .name = "path", .description = "Absolute path of the directory to create." },
            .{ .name = "parents", .required = false, .description = "Create missing parent directories too (default false)." },
        },
        .refusals = &.{
            "a path outside every scratch root",
        },
    },
    .{
        .name = "fs_rm",
        .description = "Remove a file, symlink, or directory inside an allowlisted scratch root.",
        .fields = &.{
            .{ .name = "path", .description = "Absolute path to remove." },
            .{ .name = "recursive", .required = false, .description = "Remove a non-empty directory's contents too (default false)." },
        },
        .refusals = &.{
            "outside every scratch root",
            "a scratch root itself",
            "a non-empty directory without recursive",
        },
    },
    .{
        .name = "fs_cp",
        .description = "Copy a file or (with recursive) a directory tree into an allowlisted scratch root. `from` is a read and may be any absolute path.",
        .fields = &.{
            .{ .name = "from", .description = "Absolute path to read; any path, not confined to a scratch root." },
            .{ .name = "to", .description = "Absolute destination path; must resolve inside a scratch root." },
            .{ .name = "recursive", .required = false, .description = "Copy a directory's contents (default false)." },
            .{ .name = "overwrite", .required = false, .description = "Replace an existing `to` (default false)." },
        },
        .refusals = &.{
            "a `to` outside every scratch root",
            "an existing `to` without `overwrite`",
        },
    },
    .{
        .name = "fs_mv",
        .description = "Move (rename) a file, symlink, or directory between allowlisted scratch roots.",
        .fields = &.{
            .{ .name = "from", .description = "Absolute source path; must resolve inside a scratch root (a move removes its source)." },
            .{ .name = "to", .description = "Absolute destination path; must resolve inside a scratch root." },
            .{ .name = "overwrite", .required = false, .description = "Replace an existing `to` (default false)." },
        },
        .refusals = &.{
            "a `from` or `to` outside every scratch root (a move removes its source)",
        },
    },
};

test "tool_table: one entry per scratch-fs verb, matching docs/server.md's table" {
    try testing.expectEqual(@as(usize, 4), tool_table.len);
    const names = [_][]const u8{ "fs_mkdir", "fs_rm", "fs_cp", "fs_mv" };
    for (tool_table, names) |spec, name| {
        try testing.expectEqualStrings(name, spec.name);
        try testing.expect(spec.description.len > 0);
        try testing.expect(spec.fields.len > 0);
    }
}

// Pull scratch_config.zig's own `test` blocks into this module's test binary -- Zig only discovers
// `test` blocks by walking relative `@import` edges from a root's own root_source_file, so a module
// that never references a file's tests never runs them (the same reason edt.zig's own root does this
// for edit.zig/rx.zig). `paths` (the `roots` package module) is a NAMED module dependency, not a
// relative sibling file, so its own tests run once, in `roots`'s own test binary, and are never
// pulled in here.
test {
    std.testing.refAllDecls(config);
}
