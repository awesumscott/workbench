// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The scratch fs tool family (`docs/server.md`, "Scratch fs"; Enix task 01M2GTVYS): `fs_mkdir`,
//! `fs_rm`, `fs_cp`, `fs_mv`, confined to an allowlist of scratch roots that is config (Enix's
//! `.workbench.json` `scratch` entries plus the user's `~/.config/workbench/config.json`), never a
//! caller-facing parameter. Every write's target is resolved with the `roots` package module's
//! containment primitives BEFORE the containment check, so `..`, an intermediate symlink, and the
//! root-prefix-sibling trick cannot escape an allowlisted root -- those primitives moved from this
//! family's own `scratch_paths.zig` into `roots` (01M2JCA4H) so `edt_*`, `git_*` and `fs_*` share one
//! implementation; this module keeps no local copy. `config` (the unified config module, formerly
//! this family's own `scratch_config.zig`) discovers the allowlist for a given call.
//!
//! `tool_table` below is registered by `registry.zig` (through `scratch_tools.zig`), mirroring
//! `edt.verb_table`'s role for `edt_*`: name, input fields,
//! refusals, taken verbatim from `docs/server.md`'s "Scratch fs" table.
//!
//! Every verb takes `home` explicitly (the caller's `$HOME`, absolute) rather than reading the
//! environment itself -- see `config`'s own module doc comment for why. A future server's
//! thin wrapper resolves that once per call from the real environment; tests pass a fixture
//! directory so no test ever touches the real `$HOME`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const platform = @import("platform");

const paths = @import("roots");
pub const config = @import("config");

// ---- shared result shape --------------------------------------------------------------------

/// Refusals a caller must be able to recover from without a shell -- expected, common outcomes of
/// a scratch-fs call, never a Zig error (a real I/O failure -- permission denied, disk full, a
/// path component that is a file where a directory was expected -- still surfaces as `!T`, per
/// this codebase's existing convention of Zig errors for the exceptional and result data for the
/// foreseeable; see `edit.zig`'s `ApplyResult`/`Outcome` split).
pub const Refusal = enum {
    not_absolute,
    outside_scratch_roots,
    /// A config file the allowlist is read from (the host `config.json`, or the enclosing work tree's
    /// `.workbench.json`) is malformed: invalid JSON, an unknown key, a wrong-shaped value. `detail`
    /// names the file and the key (docs/server.md "Config": strict on every read); nothing was touched.
    config_invalid,
    is_scratch_root,
    not_empty_without_recursive,
    /// `fs_mkdir` with `parents=false` and a missing INTERMEDIATE directory -- distinct from
    /// `not_empty_without_recursive` (review finding 24: the pre-fix code reused that reason here,
    /// even though nothing about a missing parent is a non-empty directory).
    missing_parent_without_parents,
    exists_without_overwrite,
    source_not_found,
    /// `fs_cp` of a directory `from` with `recursive` unset. RULED to stand (orchestrator,
    /// confirmed, Enix 01M2GTVYS): it is the table's own semantics, not a scope call, and
    /// `docs/server.md`'s `fs_cp` row now names it.
    recursive_required,
    /// `fs_cp`'s resolved `to` equals `from`, or one lies inside the other (review finding 17): a
    /// self-destroying overwrite or an infinitely self-recursing copy, refused before either
    /// primitive (`removeAny`/`copyTree`) ever touches the filesystem.
    source_dest_overlap,
    /// `fs_cp`'s `from` (or, while walking a recursive copy, something found inside it) is not a
    /// regular file, directory, or symlink (review finding 18): a FIFO blocks forever, and a
    /// device node like `/dev/zero` fills the destination filesystem reading "content" that never
    /// ends.
    special_file_not_copyable,
    /// `fs_mv` COMMITTED -- `to` holds the complete move -- but cleaning up after it failed, so bytes
    /// remain under another name: the source's tombstone, the source itself (renaming it aside
    /// failed), or an overwrite's superseded old-`to` tombstone. `detail` names the committed
    /// destination and every residue path (Enix 01M2JZH7Y). Never a silent ok, and never a failure
    /// kind that would read as "nothing moved".
    moved_with_residue,
    /// `fs_cp` COMMITTED -- a recursive overwrite's complete copy is at `to` -- but deleting the
    /// superseded old `to`, set aside under a tombstone, failed. `detail` names the committed `to`
    /// and the tombstone (Enix 01M2K1TDW). A parallel kind, not `moved_with_residue`: nothing moved
    /// -- the source is only ever read -- and a copy's only residue is the old `to`, never the source.
    copied_with_residue,
    /// `fs_cp` (recursive overwrite) or `fs_mv` (overwrite) did NOT happen: after the old `to` was
    /// renamed aside, another writer (re)created `to`, so the install failed and putting the old `to`
    /// back failed too -- `to` is occupied. The old `to` survives only under its tombstone, and
    /// `detail` names that exact path (Enix 01M2K2SDZ). The tombstone is never deleted: the operation
    /// did not happen and the old `to` exists nowhere else. When the old `to` IS put back, the refusal
    /// is `exists_without_overwrite` instead, since nothing is left behind.
    raced_with_residue,
    /// `fs_cp` (recursive overwrite) or `fs_mv` (overwrite) did NOT happen, and putting the old `to`
    /// back from its tombstone failed for a reason OTHER than `to` being occupied (EACCES, EROFS, EIO,
    /// the tombstone moved away, ...). `detail` says the operation did not happen and names the
    /// put-back's error and the exact tombstone path (Enix 01M2K32NH). The tombstone is never
    /// deleted, for the same reason as `raced_with_residue`, whose detail would falsely claim another
    /// writer here.
    rollback_failed_with_residue,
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

/// `config.scratchRootsFor`, with a config problem (a typo'd key, a wrong-shaped value, in either
/// config file) translated at this module's boundary into a `config_invalid` refusal naming the file
/// and the key, rather than a raw Zig error a caller could only report as "I/O error".
fn rootsOrRefuse(io: Io, gpa: Allocator, field: []const u8, path: []const u8, home: []const u8) !union(enum) { roots: []const []const u8, refused: Refused } {
    switch (try config.scratchRootsFor(io, gpa, path, home)) {
        .ok => |roots| return .{ .roots = roots },
        .invalid => |p| {
            defer p.deinit(gpa);
            const detail = try gpa.print("{f}", .{p});
            defer gpa.free(detail);
            return .{ .refused = try makeRefused(gpa, .config_invalid, field, path, detail) };
        },
    }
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
    if (!Io.Dir.path.isAbsolute(args.path))
        return .{ .refused = try makeRefused(gpa, .not_absolute, "path", args.path, "path must be absolute") };

    const roots = switch (try rootsOrRefuse(io, gpa, "path", args.path, home)) {
        .roots => |r| r,
        .refused => |r| return .{ .refused = r },
    };
    defer config.freeStrings(gpa, roots);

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
    const normalized = try Io.Dir.path.resolveAlloc(arena, &.{args.path});

    var prefixes: std.ArrayList([]const u8) = .empty;
    {
        // Past the root: `/` on POSIX, `C:\` or `\\server\share\` on Windows -- a root is never created.
        var end: usize = Io.Dir.path.parsePath(normalized).root.len;
        while (end <= normalized.len) {
            const slash = std.mem.findAnyPos(u8, normalized, end, paths.path_seps) orelse normalized.len;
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
        return .{ .refused = try makeRefused(gpa, .missing_parent_without_parents, "path", args.path, "an intermediate directory is missing; pass parents=true") };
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
    if (!Io.Dir.path.isAbsolute(args.path))
        return .{ .refused = try makeRefused(gpa, .not_absolute, "path", args.path, "path must be absolute") };

    const roots = switch (try rootsOrRefuse(io, gpa, "path", args.path, home)) {
        .roots => |r| r,
        .refused => |r| return .{ .refused = r },
    };
    defer config.freeStrings(gpa, roots);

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
        .sym_link => try removeLink(io, resolved), // removes the link; never follows it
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

/// Remove the symlink dirent at `abs_path`, never following it. A Windows link to a directory (a
/// directory symlink, a junction) is a directory entry: `deleteFile` answers `IsDir` for it (std
/// 0.17.1), so that answer is retried as `deleteDir`, which removes the entry and leaves its target
/// and everything inside it alone.
fn removeLink(io: Io, abs_path: []const u8) RemoveError!void {
    Io.Dir.deleteFileAbsolute(io, abs_path) catch |e| switch (e) {
        error.IsDir => return Io.Dir.deleteDirAbsolute(io, abs_path),
        else => return e,
    };
}

/// Remove whatever dirent currently lives at `abs_path` (file, directory, or symlink -- never
/// following the symlink case), so an overwrite can recreate it cleanly. Used only where the
/// underlying write primitive (`copyFileAbsolute`'s own `.replace`, `renameAbsolute`'s own
/// destination-replace) does not already do this atomically itself.
fn removeAny(io: Io, abs_path: []const u8) RemoveError!void {
    const st = try Io.Dir.cwd().statFile(io, abs_path, .{ .follow_symlinks = false });
    switch (st.kind) {
        .directory => try Io.Dir.cwd().deleteTree(io, abs_path),
        .sym_link => try removeLink(io, abs_path),
        else => try Io.Dir.deleteFileAbsolute(io, abs_path),
    }
}

/// Recreate the symlink at `from_abs` (found while walking a source tree) at `dest_abs`, exactly
/// as `fs_rm` treats a symlink: the dirent is the thing being copied, never what it points to.
///
/// **Copies the link's target text VERBATIM (review finding 19)** -- the pre-fix version rebased a
/// RELATIVE target onto `from_abs`'s own directory, turning it into an ABSOLUTE path back into the
/// SOURCE tree: `libfoo.so -> libfoo.so.1` became `libfoo.so -> /src/.../libfoo.so.1` at the
/// destination, so a write through the copy modified the original, and (combined with review
/// finding 1, before that fix) planted an absolute link pointing outward. A relative target copied
/// byte-for-byte instead resolves relative to the symlink's OWN (new) directory at the
/// destination -- exactly where it needs to, since the whole tree moved together -- and an
/// already-absolute target is preserved exactly as it was, matching `cp -a`'s own default.
/// Test seam (typed `void` outside tests): the error `copySymlinkEntry`'s follow-stat answers.
var test_follow_error: if (builtin.is_test) ?Io.Dir.StatFileError else void = if (builtin.is_test) null else {};

fn followStat(io: Io, abs_path: []const u8) Io.Dir.StatFileError!Io.File.Stat {
    if (builtin.is_test) if (test_follow_error) |e| return e;
    return Io.Dir.cwd().statFile(io, abs_path, .{ .follow_symlinks = true });
}

fn copySymlinkEntry(io: Io, from_abs: []const u8, dest_abs: []const u8) !void {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try Io.Dir.readLinkAbsolute(io, from_abs, &buf);
    // NOT `symLinkAbsolute`: it asserts its TARGET argument is absolute too, which a verbatim-copy
    // of a genuinely relative link (the common case, and the exact one review finding 19 is about)
    // never is. `Dir.symLink` places no such requirement on the target -- only `dest_abs` (this
    // symlink's OWN path) needs to be absolute, which it already is.
    //
    // On Windows a link is a FILE link or a DIRECTORY link, fixed when it is created: the flag is
    // read off what the source link resolves to, so a directory link stays one (a file link to a
    // directory cannot be traversed). A dangling source resolves to nothing and is a file link. The
    // flag is ignored on POSIX.
    const is_directory = if (followStat(io, from_abs)) |st|
        st.kind == .directory
    else |e| switch (e) {
        error.FileNotFound, error.NotDir => false, // dangling: a file link
        else => return e,
    };
    try Io.Dir.cwd().symLink(io, buf[0..n], dest_abs, .{ .is_directory = is_directory });
}

/// Recursive copy for `fs_cp`'s `recursive: true`: directories are recreated, symlinks are
/// recreated as symlinks (never followed while descending -- the safe `cp -r` default), regular
/// files are copied by content, and anything else (a FIFO, a device node, a socket) is refused
/// (review finding 18) rather than read as content -- `/dev/zero` inside a recursive source would
/// otherwise fill the destination filesystem, and a FIFO would block this call forever. `dst_abs`
/// must not already exist (an overwriting caller copies to a staged sibling and swaps it in).
fn copyTree(io: Io, gpa: Allocator, src_abs: []const u8, dst_abs: []const u8) !void {
    try Io.Dir.createDirAbsolute(io, dst_abs, .default_dir);
    var src_dir = try Io.Dir.openDirAbsolute(io, src_abs, .{ .iterate = true });
    defer src_dir.close(io);
    var walker = try src_dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        const dest_path = try Io.Dir.path.join(gpa, &.{ dst_abs, entry.path });
        defer gpa.free(dest_path);
        switch (entry.kind) {
            .directory => try Io.Dir.createDirAbsolute(io, dest_path, .default_dir),
            .sym_link => {
                const src_path = try Io.Dir.path.join(gpa, &.{ src_abs, entry.path });
                defer gpa.free(src_path);
                try copySymlinkEntry(io, src_path, dest_path);
            },
            .file => {
                const src_path = try Io.Dir.path.join(gpa, &.{ src_abs, entry.path });
                defer gpa.free(src_path);
                try Io.Dir.copyFileAbsolute(src_path, dest_path, io, .{ .replace = false });
            },
            else => return error.SpecialFileNotCopyable,
        }
    }
}

/// Every filesystem step `cp` takes through a seam rather than directly; `.{}` is production.
const CpSeams = struct {
    /// A recursive overwrite's install rename of the staged copy into `to`: the commit point. A test
    /// passes one that recreates `to` first (another writer), to reach the pre-commit race.
    install_rename: Rename = renameViaSyscall,
    /// The rename of the old-`to` tombstone back to `to` after an uncommitted install; a test passes
    /// one that fails with something other than EEXIST, to reach `rollback_failed_with_residue`.
    put_back_rename: Rename = renameViaSyscall,
    /// The removal of a recursive overwrite's superseded old-`to` tombstone once the copy has
    /// committed; a test passes one that fails, to reach the post-commit residue path.
    remove_superseded: Remove = removeAny,
};

pub fn cp(io: Io, gpa: Allocator, home: []const u8, args: CpArgs) !CpOutcome {
    return cpWith(io, gpa, home, args, .{});
}

fn cpWith(io: Io, gpa: Allocator, home: []const u8, args: CpArgs, seams: CpSeams) !CpOutcome {
    if (!Io.Dir.path.isAbsolute(args.from))
        return .{ .refused = try makeRefused(gpa, .not_absolute, "from", args.from, "from must be absolute") };
    if (!Io.Dir.path.isAbsolute(args.to))
        return .{ .refused = try makeRefused(gpa, .not_absolute, "to", args.to, "to must be absolute") };

    // `from` is a read: no allowlist check (docs/server.md, "Scratch fs") -- but it IS resolved
    // (review finding 17), so the two can be compared canonically below. Resolved FOLLOWING a
    // final-component symlink, unlike `to`: the copy reads `from` by path, so a `from` that is a
    // link to a directory copies that directory, and the overlap check must see the directory --
    // otherwise `from=/s/link -> /s/dir, to=/s/dir/sub` passes as non-overlapping and `copyTree`
    // descends into its own growing copy.
    const resolved_from = paths.resolveForWriteThrough(io, gpa, args.from) catch |e| switch (e) {
        error.DotDotSegment => return .{ .refused = try makeRefused(gpa, .outside_scratch_roots, "from", args.from, "a '..' path segment is refused outright, never resolved") },
        error.DanglingSymlink => return .{ .refused = try makeRefused(gpa, .source_not_found, "from", args.from, "from is a symlink whose target does not exist") },
        else => |other| return other,
    };
    defer gpa.free(resolved_from);

    const roots = switch (try rootsOrRefuse(io, gpa, "to", args.to, home)) {
        .roots => |r| r,
        .refused => |r| return .{ .refused = r },
    };
    defer config.freeStrings(gpa, roots);
    const resolved_to = switch (try resolveOrRefuse(io, gpa, args.to, "to")) {
        .resolved => |r| r,
        .refused => |r| return .{ .refused = r },
    };
    defer gpa.free(resolved_to);
    const to_containment = try paths.containingRoot(gpa, resolved_to, roots) orelse
        return .{ .refused = try makeRefused(gpa, .outside_scratch_roots, "to", args.to, "to resolves outside every allowlisted scratch root") };
    // Review-2 finding A8: an overwrite of a root replaces the root itself (docs/server.md: "no
    // removal of a scratch root itself"), and a copy onto a missing root turns the root into a copy
    // of `from` -- a file, even. Copy INTO the root instead.
    if (to_containment.is_root_itself)
        return .{ .refused = try makeRefused(gpa, .is_scratch_root, "to", args.to, "to is a scratch root itself; copy to a path inside it") };

    // Review finding 17 (BUG-adjacent RISK): `to == from`, `to` inside `from`, or `from` inside
    // `to` are all refused BEFORE either `removeAny` or `copyTree` ever runs. Without this,
    // `fs_cp(from=/s/a, to=/s/a, overwrite, recursive)` deletes its own source via `removeAny`
    // then fails to find it; `fs_cp(from=/s/a, to=/s/a/sub, recursive)` has `copyTree` create the
    // destination INSIDE the source it is still walking, descending into its own growing copy
    // until `NameTooLong`.
    if (paths.isWithinOrEqual(resolved_from, resolved_to) or paths.isWithinOrEqual(resolved_to, resolved_from))
        return .{ .refused = try makeRefused(gpa, .source_dest_overlap, "to", args.to, "to and from overlap: one lies inside the other (or they are the same path)") };

    // `to` acts on `resolved_to` (the CHECKED path) from here on, never the raw `args.to` (review
    // finding 1) -- `from` stays the raw `args.from` for the actual read operations below, since it
    // is an unrestricted read with no containment check to keep it consistent with (the RESOLVED
    // form above exists only for the overlap comparison).
    const to_exists = try existsNoFollow(io, resolved_to);
    if (to_exists and !args.overwrite)
        return .{ .refused = try makeRefused(gpa, .exists_without_overwrite, "to", args.to, "to already exists; pass overwrite=true") };

    const from_st = Io.Dir.cwd().statFile(io, args.from, .{ .follow_symlinks = true }) catch |err| switch (err) {
        error.FileNotFound => return .{ .refused = try makeRefused(gpa, .source_not_found, "from", args.from, "no such file or directory") },
        else => return err,
    };

    // Review finding 18: `from` itself (after following any symlink AT the top level, per the
    // `follow_symlinks = true` stat above -- matching "from is a read") must resolve to a regular
    // file or a directory; a FIFO, device node, or socket is refused rather than read as content.
    if (from_st.kind != .directory and from_st.kind != .file)
        return .{ .refused = try makeRefused(gpa, .special_file_not_copyable, "from", args.from, "from is not a regular file or directory") };

    if (from_st.kind == .directory) {
        if (!args.recursive)
            return .{ .refused = try makeRefused(gpa, .recursive_required, "from", args.from, "from is a directory; pass recursive=true") };
        if (to_exists) {
            // Copy to a TEMPORARY SIBLING of `to`, then swap it into place (review finding 17's
            // second half) -- never remove-then-copy: a `copyTree` failure partway through used to
            // leave `to` half-applied (the old destination already gone, the new one incomplete).
            // The swap itself never deletes the old `to` before the new one is in place either
            // (`installReplacing`, review-2 finding A29).
            const tmp_to = try siblingName(io, gpa, resolved_to, "wbtmp");
            defer gpa.free(tmp_to);
            copyTree(io, gpa, args.from, tmp_to) catch |e| {
                removeAny(io, tmp_to) catch {};
                switch (e) {
                    error.SpecialFileNotCopyable => return .{ .refused = try makeRefused(gpa, .special_file_not_copyable, "from", args.from, "from contains a FIFO, device node, or socket -- not copyable") },
                    else => |other| return other,
                }
            };
            const installed = installReplacing(io, gpa, tmp_to, resolved_to, seams) catch |e| {
                removeAny(io, tmp_to) catch {};
                switch (e) {
                    error.PathAlreadyExists => return .{ .refused = try makeRefused(gpa, .exists_without_overwrite, "to", args.to, "to was (re)created by another writer during this copy") },
                    else => |other| return other,
                }
            };
            switch (installed) {
                .installed => {},
                // The copy has COMMITTED (Enix 01M2K1TDW): `to` holds the complete copy, so a failed
                // delete of the superseded old `to` is residue to report, never a failed copy.
                .superseded_residue => |r| {
                    defer gpa.free(r.tomb);
                    const detail = try gpa.print("the copy committed -- {s} holds the complete copy -- but cleanup left residue: the replaced to's tombstone {s} ({s}); remove the residue with fs_rm; the copy itself needs no retry", .{ resolved_to, r.tomb, @errorName(r.cause) });
                    defer gpa.free(detail);
                    return .{ .refused = try makeRefused(gpa, .copied_with_residue, "to", args.to, detail) };
                },
                // NOT committed, and the old `to` could not be put back (Enix 01M2K2SDZ, 01M2K32NH).
                .unrestored_residue => |r| {
                    defer gpa.free(r.tomb);
                    removeAny(io, tmp_to) catch {};
                    return .{ .refused = try unrestoredRefusal(gpa, "copy", args.to, resolved_to, r) };
                },
            }
        } else {
            copyTree(io, gpa, args.from, resolved_to) catch |e| switch (e) {
                error.SpecialFileNotCopyable => {
                    removeAny(io, resolved_to) catch {};
                    return .{ .refused = try makeRefused(gpa, .special_file_not_copyable, "from", args.from, "from contains a FIFO, device node, or socket -- not copyable") };
                },
                else => |other| return other,
            };
        }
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

/// `platform.rename`: the atomic rename `mv` builds on. `noreplace` closes the exists-check-then-rename
/// TOCTOU (review finding 20): the platform refuses the whole operation atomically if `to_abs`
/// exists, rather than this call trusting a separate `existsNoFollow` probe to still be true by the
/// time it runs.
fn renameViaSyscall(from_abs: []const u8, to_abs: []const u8, noreplace: bool) RenameError!void {
    return platform.rename(from_abs, to_abs, noreplace);
}

/// A fresh name beside `abs_path` (same directory, so the same filesystem and the same scratch
/// root) for a staged copy (`tag` "wbtmp") or a set-aside original ("wbtomb"). Caller owns it.
fn siblingName(io: Io, gpa: Allocator, abs_path: []const u8, tag: []const u8) ![]u8 {
    return gpa.print("{s}.{s}-{d}", .{ abs_path, tag, Io.Timestamp.now(io, .awake).nanoseconds });
}

/// Put the fully built `staged_abs` at `to_abs`, replacing whatever is there, without ever deleting
/// the old `to` before the new one is in place (review-2 finding A29): the old `to` is RENAMED
/// aside to a tombstone, `staged_abs` is renamed into place, and only then is the tombstone
/// deleted. A failed install renames the tombstone back. A crash at any point leaves every byte
/// under some name: the old `to` (or its tombstone), and the staged copy. `to_abs` having vanished
/// since the caller's existence check is fine -- there is simply nothing to set aside.
///
/// The install COMMITS when `staged_abs` is renamed into `to_abs` (Enix 01M2K1TDW, the ruling of
/// 01M2JZH7Y applied to `fs_cp`). An error returned from here is therefore always a pre-commit
/// failure, with the old `to` already put back; a failed delete of the superseded tombstone after
/// the commit is returned as `superseded_residue` instead, so nothing past the commit point may
/// fail with an error -- the tombstone's name is allocated before it. A pre-commit failure whose
/// put-back ALSO fails, for any reason, is `unrestored_residue` (Enix 01M2K2SDZ for EEXIST,
/// 01M2K32NH for every other errno): the tombstone then holds the only copy of the old `to` and is
/// kept. The caller still owns `staged_abs` whenever the install did not commit.
fn installReplacing(io: Io, gpa: Allocator, staged_abs: []const u8, to_abs: []const u8, seams: CpSeams) !InstallOutcome {
    const tomb = try siblingName(io, gpa, to_abs, "wbtomb");
    var tomb_owned = true;
    defer if (tomb_owned) gpa.free(tomb);
    var set_aside = true;
    renameViaSyscall(to_abs, tomb, true) catch |e| switch (e) {
        error.SourceNotFound => set_aside = false,
        else => return e,
    };
    seams.install_rename(staged_abs, to_abs, true) catch |e| {
        if (set_aside) seams.put_back_rename(tomb, to_abs, true) catch |back| {
            tomb_owned = false;
            return .{ .unrestored_residue = .{ .tomb = tomb, .cause = e, .put_back = back } };
        };
        return e;
    };
    // Committed: `to_abs` holds the complete staged copy.
    if (set_aside) seams.remove_superseded(io, tomb) catch |e| {
        tomb_owned = false;
        return .{ .superseded_residue = .{ .tomb = tomb, .cause = e } };
    };
    return .installed;
}

/// A non-error `installReplacing` result.
const InstallOutcome = union(enum) {
    /// Committed, and nothing is left behind.
    installed,
    /// COMMITTED, but the replaced `to` is still under its tombstone.
    superseded_residue: SupersededResidue,
    /// NOT committed, and the replaced `to` could not be put back.
    unrestored_residue: UnrestoredResidue,
};

/// What a COMMITTED `installReplacing` could not clean up: the replaced `to`, still under its tombstone.
const SupersededResidue = struct {
    /// The old `to`'s tombstone (owned).
    tomb: []u8,
    cause: RemoveError,
};

/// An UNCOMMITTED overwrite (`fs_cp` or `fs_mv`) whose old `to`, set aside under `tomb`, could not be
/// renamed back: the old `to` exists only under `tomb`, which is therefore KEPT and named, never
/// deleted (Enix 01M2K2SDZ, 01M2K32NH).
const UnrestoredResidue = struct {
    /// The old `to`'s tombstone (owned by whoever built this value).
    tomb: []u8,
    /// Why the install or move itself failed, before the put-back was attempted.
    cause: anyerror,
    /// Why the put-back failed.
    put_back: RenameError,
};

/// The refusal for an `UnrestoredResidue` of `verb` ("copy" or "move"), about `to` (`to_arg` as the
/// caller gave it, `to_abs` resolved). EEXIST means another writer (re)created `to`, and only then is
/// it `raced_with_residue` (Enix 01M2K2SDZ); any other put-back error -- EACCES, EROFS, EIO, a
/// tombstone moved away -- is `rollback_failed_with_residue` (Enix 01M2K32NH), whose detail makes no
/// claim about another writer. Both details say the operation did not happen and name the tombstone.
fn unrestoredRefusal(gpa: Allocator, verb: []const u8, to_arg: []const u8, to_abs: []const u8, r: UnrestoredResidue) !Refused {
    if (r.put_back == error.PathAlreadyExists) {
        const detail = try gpa.print("to was (re)created by another writer during this {s}, so the {s} did not happen ({s}) and the previous to could not be put back: it is preserved at {s}, while {s} holds the other writer's entry; nothing was deleted", .{ verb, verb, @errorName(r.cause), r.tomb, to_abs });
        defer gpa.free(detail);
        return makeRefused(gpa, .raced_with_residue, "to", to_arg, detail);
    }
    const detail = try gpa.print("the {s} did not happen ({s}), and putting the previous to back at {s} failed ({s}): the previous to was set aside at {s} and is kept there; nothing was deleted", .{ verb, @errorName(r.cause), to_abs, @errorName(r.put_back), r.tomb });
    defer gpa.free(detail);
    return makeRefused(gpa, .rollback_failed_with_residue, "to", to_arg, detail);
}

/// EXDEV fallback (review finding 20): `renameat2` cannot move a dirent between filesystems, and
/// this server's own scratch roots span tmpfs (the harness scratchpad) and ext4 (`~/.cache/enix`,
/// `.claude/tmp-agent`), so a cross-root move is not a hypothetical. Re-creates the entry by
/// content -- never following a symlink source into its target, matching `fs_rm`'s and `copyTree`'s
/// own rule, and refusing the same special-file kinds `fs_cp` refuses (review finding 18).
///
/// Ordered so no failure or crash loses data (review-2 finding A29): the copy is built at a staged
/// sibling of `to_abs`, never at `to_abs` itself, and renamed into place only once complete
/// (`to_abs` must not exist -- the caller has already set any old `to` aside); the source is then
/// renamed to a tombstone BEFORE it is deleted, so a crash mid-delete leaves a complete destination
/// and a partial `*.wbtomb-*` -- never a partial tree still under the source's own name, which a
/// retried `fs_mv(overwrite)` would move over the complete copy. On failure the staged copy is
/// removed and the source is untouched.
///
/// The move COMMITS when the complete copy is renamed into `to_abs` (Enix 01M2JZH7Y). An error
/// returned from here is therefore always a pre-commit failure, and a caller may roll back; a
/// source-cleanup failure after the commit is returned as a `SourceResidue` instead, so nothing past
/// the commit point may fail with an error -- the tombstone's name is allocated before it.
fn moveAcrossDevices(io: Io, gpa: Allocator, from_abs: []const u8, to_abs: []const u8, seams: MvSeams) !?SourceResidue {
    const st = try Io.Dir.cwd().statFile(io, from_abs, .{ .follow_symlinks = false });
    const staged = try siblingName(io, gpa, to_abs, "wbtmp");
    defer gpa.free(staged);
    const tomb = try siblingName(io, gpa, from_abs, "wbtomb");
    errdefer gpa.free(tomb);
    {
        errdefer removeAny(io, staged) catch {};
        switch (st.kind) {
            .directory => try copyTree(io, gpa, from_abs, staged),
            .sym_link => try copySymlinkEntry(io, from_abs, staged),
            .file => try Io.Dir.copyFileAbsolute(from_abs, staged, io, .{ .replace = false }),
            else => return error.SpecialFileNotCopyable,
        }
        try renameViaSyscall(staged, to_abs, true);
    }
    // Committed: `to_abs` holds the complete copy.
    seams.source_tombstone_rename(from_abs, tomb, true) catch |e| {
        gpa.free(tomb);
        return switch (e) {
            // Already gone (a concurrent writer removed it): nothing left to clean, the move is ok.
            error.SourceNotFound => null,
            else => .{ .tomb = null, .cause = e },
        };
    };
    seams.remove_source(io, tomb) catch |e| return .{ .tomb = tomb, .cause = e };
    gpa.free(tomb);
    return null;
}

/// What a COMMITTED cross-device move could not clean up: the source's bytes still under some name.
const SourceResidue = struct {
    /// The source's tombstone (owned) when removing it failed; null when renaming the source aside
    /// failed, so the residue is the source itself, still under its own name.
    tomb: ?[]u8,
    cause: CleanupError,

    const CleanupError = RenameError || RemoveError;
};

/// Move the dirent at `from_abs` to `to_abs` (which must not exist): `primary_rename` with
/// `RENAME_NOREPLACE`, falling back to `moveAcrossDevices` when it reports EXDEV. An error is a
/// move that did not commit; a non-null result is a committed move that left source residue.
fn moveEntry(io: Io, gpa: Allocator, from_abs: []const u8, to_abs: []const u8, seams: MvSeams) !?SourceResidue {
    seams.primary_rename(from_abs, to_abs, true) catch |e| switch (e) {
        error.RenameAcrossMountPoints => return moveAcrossDevices(io, gpa, from_abs, to_abs, seams),
        else => |other| return other,
    };
    return null;
}

/// A `renameat2` step of `mv`, as a seam: production passes `renameViaSyscall`.
const Rename = *const fn (from_abs: []const u8, to_abs: []const u8, noreplace: bool) RenameError!void;
const RenameError = platform.RenameError;

/// A tombstone removal of `mv` or `cp`, as a seam: production passes `removeAny`.
const Remove = *const fn (io: Io, abs_path: []const u8) RemoveError!void;
const RemoveError = Io.Dir.StatFileError || Io.Dir.DeleteTreeError || Io.Dir.DeleteFileError || Io.Dir.DeleteDirError;

/// Every filesystem step `mv` takes through a seam rather than directly; `.{}` is production.
const MvSeams = struct {
    /// The rename tried first; a test passes one that reports `RenameAcrossMountPoints`, since
    /// `testing.tmpDir` cannot supply two filesystems.
    primary_rename: Rename = renameViaSyscall,
    /// A committed cross-device move's rename of its source to a tombstone; a test passes one that
    /// fails, or that removes the source first (a concurrent writer), to reach the post-commit paths.
    source_tombstone_rename: Rename = renameViaSyscall,
    /// The removal of that tombstone; a test passes one that deletes part of the tree and then fails
    /// -- nothing in `testing.tmpDir` makes a real `deleteTree` fail partway, and a delete that fails
    /// partway is the only way a test can observe that the source was renamed aside BEFORE the delete
    /// began (review-2 A29).
    remove_source: Remove = removeAny,
    /// The rename of an overwrite's old-`to` tombstone back to `to` after an uncommitted move; a test
    /// passes one that fails with something other than EEXIST, to reach `rollback_failed_with_residue`.
    put_back_rename: Rename = renameViaSyscall,
    /// The removal of an overwrite's superseded old-`to` tombstone once the move has committed.
    remove_superseded: Remove = removeAny,
};

pub fn mv(io: Io, gpa: Allocator, home: []const u8, args: MvArgs) !MvOutcome {
    return mvWith(io, gpa, home, args, .{});
}

fn mvWith(io: Io, gpa: Allocator, home: []const u8, args: MvArgs, seams: MvSeams) !MvOutcome {
    if (!Io.Dir.path.isAbsolute(args.from))
        return .{ .refused = try makeRefused(gpa, .not_absolute, "from", args.from, "from must be absolute") };
    if (!Io.Dir.path.isAbsolute(args.to))
        return .{ .refused = try makeRefused(gpa, .not_absolute, "to", args.to, "to must be absolute") };

    // Unlike cp, mv's `from` IS checked: a move removes its source (docs/server.md, "Scratch fs").
    const roots_from = switch (try rootsOrRefuse(io, gpa, "from", args.from, home)) {
        .roots => |r| r,
        .refused => |r| return .{ .refused = r },
    };
    defer config.freeStrings(gpa, roots_from);
    const resolved_from = switch (try resolveOrRefuse(io, gpa, args.from, "from")) {
        .resolved => |r| r,
        .refused => |r| return .{ .refused = r },
    };
    defer gpa.free(resolved_from);
    const from_containment = try paths.containingRoot(gpa, resolved_from, roots_from) orelse
        return .{ .refused = try makeRefused(gpa, .outside_scratch_roots, "from", args.from, "from resolves outside every allowlisted scratch root") };
    // Review-2 finding A8: moving a root away removes it (docs/server.md: "no removal of a scratch
    // root itself").
    if (from_containment.is_root_itself)
        return .{ .refused = try makeRefused(gpa, .is_scratch_root, "from", args.from, "from is a scratch root itself; a move would remove it") };

    const roots_to = switch (try rootsOrRefuse(io, gpa, "to", args.to, home)) {
        .roots => |r| r,
        .refused => |r| return .{ .refused = r },
    };
    defer config.freeStrings(gpa, roots_to);
    const resolved_to = switch (try resolveOrRefuse(io, gpa, args.to, "to")) {
        .resolved => |r| r,
        .refused => |r| return .{ .refused = r },
    };
    defer gpa.free(resolved_to);
    const to_containment = try paths.containingRoot(gpa, resolved_to, roots_to) orelse
        return .{ .refused = try makeRefused(gpa, .outside_scratch_roots, "to", args.to, "to resolves outside every allowlisted scratch root") };
    // A8's other half: an overwrite of a root replaces the root itself, and a move onto a missing
    // root turns the root into `from`.
    if (to_containment.is_root_itself)
        return .{ .refused = try makeRefused(gpa, .is_scratch_root, "to", args.to, "to is a scratch root itself; move to a path inside it") };

    // Review-2 finding A7 (review finding 17's overlap guard, which `cp` had and `mv` lacked): with
    // `overwrite`, a `to` equal to `from` or an ancestor of it is replaced -- and `from` with it --
    // before the rename can run, and a `to` inside `from` is a directory moved into itself.
    if (paths.isWithinOrEqual(resolved_from, resolved_to) or paths.isWithinOrEqual(resolved_to, resolved_from))
        return .{ .refused = try makeRefused(gpa, .source_dest_overlap, "to", args.to, "to and from overlap: one lies inside the other (or they are the same path)") };

    // Both ends act on their CHECKED path from here on, never the raw `args.from`/`args.to`
    // (review finding 1).
    const to_exists = try existsNoFollow(io, resolved_to);
    if (to_exists and !args.overwrite)
        return .{ .refused = try makeRefused(gpa, .exists_without_overwrite, "to", args.to, "to already exists; pass overwrite=true") };

    if (!try existsNoFollow(io, resolved_from))
        return .{ .refused = try makeRefused(gpa, .source_not_found, "from", args.from, "no such file or directory") };

    // Review finding 20: plain POSIX `rename()` cannot replace a destination of a DIFFERENT kind (a
    // file onto a directory: EISDIR; a directory onto a file: ENOTDIR) or a non-empty directory
    // (ENOTEMPTY), so `overwrite=true` first gets the old `to` out of the way. It is RENAMED aside
    // to a tombstone, never deleted, until the move has fully succeeded (review-2 finding A29: the
    // pre-fix `removeAny` here meant a failed cross-device copy lost the old `to` AND the new one);
    // a failed move renames it back, or, when that rename back fails -- another writer has occupied
    // `to` since, or anything else -- keeps it under the tombstone and names it (Enix 01M2K2SDZ,
    // 01M2K32NH).
    var tomb: ?[]u8 = null;
    defer if (tomb) |t| gpa.free(t);
    if (args.overwrite and to_exists) {
        const t = try siblingName(io, gpa, resolved_to, "wbtomb");
        if (renameViaSyscall(resolved_to, t, true)) {
            tomb = t;
        } else |e| {
            gpa.free(t);
            switch (e) {
                error.SourceNotFound => {}, // already gone: nothing to set aside
                else => |other| return other,
            }
        }
    }

    // `RENAME_NOREPLACE` unconditionally (review finding 20): `to_abs` does not exist right now
    // (never did, or was just set aside), and NOREPLACE catches the residual race (another writer
    // recreating it in between) as `error.PathAlreadyExists` rather than silently clobbering it.
    const residue = moveEntry(io, gpa, resolved_from, resolved_to, seams) catch |e| {
        if (tomb) |t| seams.put_back_rename(t, resolved_to, true) catch |back| {
            // Enix 01M2K2SDZ, 01M2K32NH: the move did not happen and the old `to` could not be put
            // back, so it exists only under its tombstone -- kept and named, never deleted.
            return .{ .refused = try unrestoredRefusal(gpa, "move", args.to, resolved_to, .{ .tomb = t, .cause = e, .put_back = back }) };
        };
        switch (e) {
            error.SpecialFileNotCopyable => return .{ .refused = try makeRefused(gpa, .special_file_not_copyable, "from", args.from, "from contains a FIFO, device node, or socket -- not movable across filesystems") },
            error.PathAlreadyExists => return .{ .refused = try makeRefused(gpa, .exists_without_overwrite, "to", args.to, "to was (re)created by another writer during this move") },
            error.SourceNotFound => return .{ .refused = try makeRefused(gpa, .source_not_found, "from", args.from, "no such file or directory") },
            else => |other| return other,
        }
    };
    defer if (residue) |r| if (r.tomb) |t| gpa.free(t);

    // The move has COMMITTED (Enix 01M2JZH7Y): `to` holds the complete move, so nothing from here
    // on is a failed move to roll back. The old `to`'s tombstone existed only to undo an uncommitted
    // move and is superseded, so it is deleted and never renamed back -- `to` is occupied, so a
    // rename back could only fail and leave it behind untracked.
    var superseded_failure: ?RemoveError = null;
    if (tomb) |t| seams.remove_superseded(io, t) catch |e| {
        superseded_failure = e;
    };
    if (residue != null or superseded_failure != null) {
        var detail: std.ArrayList(u8) = .empty;
        defer detail.deinit(gpa);
        try detail.print(gpa, "the move committed -- {s} holds the complete move -- but cleanup left residue:", .{resolved_to});
        if (residue) |r| {
            if (r.tomb) |t|
                try detail.print(gpa, " the source's tombstone {s} ({s});", .{ t, @errorName(r.cause) })
            else
                try detail.print(gpa, " the source itself, {s}, which could not be renamed aside ({s});", .{ resolved_from, @errorName(r.cause) });
        }
        if (superseded_failure) |e|
            try detail.print(gpa, " the replaced to's tombstone {s} ({s});", .{ tomb.?, @errorName(e) });
        try detail.appendSlice(gpa, " remove the residue with fs_rm; the move itself needs no retry");
        return if (residue != null)
            .{ .refused = try makeRefused(gpa, .moved_with_residue, "from", args.from, detail.items) }
        else
            .{ .refused = try makeRefused(gpa, .moved_with_residue, "to", args.to, detail.items) };
    }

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
const ts = @import("test_support");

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
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const home = try gpa.dupe(u8, buf[0..n]);
    errdefer gpa.free(home);

    try tmp.dir.createDirPath(io, "root-a");
    try tmp.dir.createDirPath(io, "root-b");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.createDirPath(io, ".config/workbench");

    const root_a = try Io.Dir.path.join(gpa, &.{ home, "root-a" });
    errdefer gpa.free(root_a);
    const root_b = try Io.Dir.path.join(gpa, &.{ home, "root-b" });
    errdefer gpa.free(root_b);
    const outside = try Io.Dir.path.join(gpa, &.{ home, "outside" });
    errdefer gpa.free(outside);

    const cfg = try std.json.Stringify.valueAlloc(gpa, .{ .scratch = &[_][]const u8{ root_a, root_b } }, .{});
    defer gpa.free(cfg);
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/workbench/config.json", .data = cfg });

    return .{ .tmp = tmp, .home = home, .root_a = root_a, .root_b = root_b, .outside = outside };
}

fn touchFile(io: Io, abs_path: []const u8) !void {
    var f = try Io.Dir.createFileAbsolute(io, abs_path, .{});
    f.close(io);
}

/// A FIFO at `abs_path`, for review finding 18's "refuses a special file" tests.
fn makeFifo(abs_path: []const u8) !void {
    return platform.mkfifo(abs_path);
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

    const bad = try Io.Dir.path.join(gpa, &.{ env.outside, "newdir" });
    defer gpa.free(bad);
    const bad_outcome = try mkdir(io, gpa, env.home, .{ .path = bad });
    try expectRefused(bad_outcome, .outside_scratch_roots);
    freeRefused(gpa, bad_outcome);

    const good = try Io.Dir.path.join(gpa, &.{ env.root_a, "newdir" });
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

test "every fs verb refuses a typo'd key in the host or the project config, naming the file and the key, and touches nothing" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Case = struct { in_host: bool, body: []const u8, key: []const u8 };
    const cases = [_]Case{
        .{ .in_host = true, .body = "{\"scrach\": [\"/x\"]}", .key = "scrach" },
        .{ .in_host = false, .body = "{\"scratch\": [\"root-a\"], \"exes\": []}", .key = "exes" },
    };
    for (cases) |c| {
        var env = try setupTestEnv(gpa, io);
        defer env.deinit(gpa);
        // A work tree at the fixture home, so the project file is discovered from any target below it.
        try env.tmp.dir.createDir(io, ".git", .default_dir);
        const cfg_rel = if (c.in_host) ".config/workbench/config.json" else ".workbench.json";
        try env.tmp.dir.writeFile(io, .{ .sub_path = cfg_rel, .data = c.body });

        const a = try Io.Dir.path.join(gpa, &.{ env.root_a, "d" });
        defer gpa.free(a);
        const b = try Io.Dir.path.join(gpa, &.{ env.root_b, "d" });
        defer gpa.free(b);
        try touchFile(io, a);

        const outcomes = .{
            try mkdir(io, gpa, env.home, .{ .path = b }),
            try rm(io, gpa, env.home, .{ .path = a }),
            try cp(io, gpa, env.home, .{ .from = a, .to = b }),
            try mv(io, gpa, env.home, .{ .from = a, .to = b }),
        };
        inline for (outcomes) |o| {
            try expectRefused(o, .config_invalid);
            defer freeRefused(gpa, o);
            const want_file = if (c.in_host) host_config_name else ".workbench.json";
            try testing.expect(std.mem.find(u8, o.refused.detail, want_file) != null);
            try testing.expect(std.mem.find(u8, o.refused.detail, c.key) != null);
        }
        // Nothing moved, copied, removed or created.
        _ = try Io.Dir.cwd().statFile(io, a, .{});
        try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, b, .{}));
    }
}

const host_config_name = "config.json";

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

    const escape = try Io.Dir.path.join(gpa, &.{ env.root_a, "..", "outside", "newdir" });
    defer gpa.free(escape);
    const bad_outcome = try mkdir(io, gpa, env.home, .{ .path = escape });
    try expectRefused(bad_outcome, .outside_scratch_roots);
    freeRefused(gpa, bad_outcome);

    const benign = try Io.Dir.path.join(gpa, &.{ env.root_a, "sub", "..", "newdir2" });
    defer gpa.free(benign);
    const benign_outcome = try mkdir(io, gpa, env.home, .{ .path = benign });
    try expectRefused(benign_outcome, .outside_scratch_roots);
    freeRefused(gpa, benign_outcome);

    // No `..` at all still works.
    const clean = try Io.Dir.path.join(gpa, &.{ env.root_a, "newdir3" });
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

    const sibling = try gpa.print("{s}-evil/newdir", .{env.root_a});
    defer gpa.free(sibling);
    const bad_outcome = try mkdir(io, gpa, env.home, .{ .path = sibling });
    try expectRefused(bad_outcome, .outside_scratch_roots);
    freeRefused(gpa, bad_outcome);

    const real = try Io.Dir.path.join(gpa, &.{ env.root_a, "newdir" });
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

    const link_path = try Io.Dir.path.join(gpa, &.{ env.root_a, "escape-link" });
    defer gpa.free(link_path);
    try ts.symLinkAbsolute(io, env.outside, link_path, .{ .is_directory = true });

    const via_link = try Io.Dir.path.join(gpa, &.{ link_path, "newdir" });
    defer gpa.free(via_link);
    const outcome = try mkdir(io, gpa, env.home, .{ .path = via_link });
    try expectRefused(outcome, .outside_scratch_roots);
    freeRefused(gpa, outcome);
}

test "fs_mkdir: a missing intermediate directory without parents is its OWN refusal reason, not a reused not_empty_without_recursive (review finding 24)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const deep = try Io.Dir.path.join(gpa, &.{ env.root_a, "missing-parent", "leaf" });
    defer gpa.free(deep);
    const bad_outcome = try mkdir(io, gpa, env.home, .{ .path = deep, .parents = false });
    try expectRefused(bad_outcome, .missing_parent_without_parents);
    freeRefused(gpa, bad_outcome);

    const good_outcome = try mkdir(io, gpa, env.home, .{ .path = deep, .parents = true });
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

test "fs_rm: a scratch root itself is refused; something inside it is removed" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const root_outcome = try rm(io, gpa, env.home, .{ .path = env.root_a });
    try expectRefused(root_outcome, .is_scratch_root);
    freeRefused(gpa, root_outcome);

    const file = try Io.Dir.path.join(gpa, &.{ env.root_a, "f.txt" });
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

    const dir = try Io.Dir.path.join(gpa, &.{ env.root_a, "nonempty" });
    defer gpa.free(dir);
    try Io.Dir.createDirAbsolute(io, dir, .default_dir);
    const inner = try Io.Dir.path.join(gpa, &.{ dir, "f.txt" });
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

    const victim = try Io.Dir.path.join(gpa, &.{ env.outside, "victim.txt" });
    defer gpa.free(victim);
    try touchFile(io, victim);

    const link_path = try Io.Dir.path.join(gpa, &.{ env.root_a, "outward-link" });
    defer gpa.free(link_path);
    try ts.symLinkAbsolute(io, victim, link_path, .{});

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

test "fs_rm: removes a symlink to a DIRECTORY (a directory link on Windows), leaving the directory and its contents alone" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const real_dir = try Io.Dir.path.join(gpa, &.{ env.outside, "realdir" });
    defer gpa.free(real_dir);
    try Io.Dir.createDirAbsolute(io, real_dir, .default_dir);
    const inner = try Io.Dir.path.join(gpa, &.{ real_dir, "keep.txt" });
    defer gpa.free(inner);
    try touchFile(io, inner);

    const link_path = try Io.Dir.path.join(gpa, &.{ env.root_a, "dir-link" });
    defer gpa.free(link_path);
    try ts.symLinkAbsolute(io, real_dir, link_path, .{ .is_directory = true });

    // Recursive too: `deleteTree` must never be handed the link, or it would empty `real_dir`.
    for ([_]bool{ false, true }) |recursive| {
        const outcome = try rm(io, gpa, env.home, .{ .path = link_path, .recursive = recursive });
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
        try testing.expect(!try existsNoFollow(io, link_path));
        try testing.expect(try existsNoFollow(io, inner));
        if (!recursive) try ts.symLinkAbsolute(io, real_dir, link_path, .{ .is_directory = true });
    }
}

test "fs_rm: removes a directory link that needs no privilege (a junction on Windows), leaving its target and the contents alone" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const real_dir = try Io.Dir.path.join(gpa, &.{ env.outside, "realdir" });
    defer gpa.free(real_dir);
    try Io.Dir.createDirAbsolute(io, real_dir, .default_dir);
    const inner = try Io.Dir.path.join(gpa, &.{ real_dir, "keep.txt" });
    defer gpa.free(inner);
    try touchFile(io, inner);

    const junction = try Io.Dir.path.join(gpa, &.{ env.root_a, "junction" });
    defer gpa.free(junction);
    try ts.dirLink(io, "../outside/realdir", junction);
    for ([_]bool{ false, true }) |recursive| {
        const outcome = try rm(io, gpa, env.home, .{ .path = junction, .recursive = recursive });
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
        try testing.expect(!try existsNoFollow(io, junction));
        try testing.expect(try existsNoFollow(io, inner));
        if (!recursive) try ts.dirLink(io, "../outside/realdir", junction);
    }
}

test "fs_rm: a symlink-then-`..` escape is refused, not silently resolved to somewhere outside every root (review finding 1)" {
    // root_a/escape-link -> env.outside (a directory OUTSIDE every scratch root). The raw path
    // `root_a/escape-link/../victim.txt` LEXICALLY collapses (Io.Dir.path.resolveAlloc, symlink-blind)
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

    const link_path = try Io.Dir.path.join(gpa, &.{ env.root_a, "escape-link" });
    defer gpa.free(link_path);
    try ts.symLinkAbsolute(io, env.outside, link_path, .{ .is_directory = true });

    const victim = try Io.Dir.path.join(gpa, &.{ env.home, "victim.txt" });
    defer gpa.free(victim);
    try touchFile(io, victim);

    const escape = try Io.Dir.path.join(gpa, &.{ link_path, "..", "victim.txt" });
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
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const home = try gpa.dupe(u8, buf[0..n]);
    errdefer gpa.free(home);

    try tmp.dir.createDirPath(io, ".config/workbench");
    try tmp.dir.createDirPath(io, "claude-1000/sess/iter/scratchpad");
    try tmp.dir.createDirPath(io, "claude-1000/sess/iter/scratchpad-evil");

    const glob_root = try gpa.print("{s}/claude-*/*/*/scratchpad", .{home});
    defer gpa.free(glob_root);
    const cfg = try std.json.Stringify.valueAlloc(gpa, .{ .scratch = &[_][]const u8{glob_root} }, .{});
    defer gpa.free(cfg);
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/workbench/config.json", .data = cfg });

    const scratchpad = try Io.Dir.path.join(gpa, &.{ home, "claude-1000/sess/iter/scratchpad" });
    errdefer gpa.free(scratchpad);
    const scratchpad_evil = try Io.Dir.path.join(gpa, &.{ home, "claude-1000/sess/iter/scratchpad-evil" });
    errdefer gpa.free(scratchpad_evil);
    const too_short = try Io.Dir.path.join(gpa, &.{ home, "claude-1000/sess/scratchpad" });
    errdefer gpa.free(too_short);

    return .{ .tmp = tmp, .home = home, .scratchpad = scratchpad, .scratchpad_evil = scratchpad_evil, .too_short = too_short };
}

test "fs_mkdir: a glob-segment host scratch root allows a path inside it, refuses a too-short one" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupGlobTestEnv(gpa, io);
    defer env.deinit(gpa);

    const inside = try Io.Dir.path.join(gpa, &.{ env.scratchpad, "newdir" });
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

    const src = try Io.Dir.path.join(gpa, &.{ env.outside, "src.txt" });
    defer gpa.free(src);
    try touchFile(io, src);

    const bad_to = try Io.Dir.path.join(gpa, &.{ env.outside, "dst.txt" });
    defer gpa.free(bad_to);
    const bad_outcome = try cp(io, gpa, env.home, .{ .from = src, .to = bad_to });
    try expectRefused(bad_outcome, .outside_scratch_roots);
    freeRefused(gpa, bad_outcome);

    const good_to = try Io.Dir.path.join(gpa, &.{ env.root_a, "dst.txt" });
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

    const src = try Io.Dir.path.join(gpa, &.{ env.outside, "unrestricted.txt" });
    defer gpa.free(src);
    try touchFile(io, src);

    const to = try Io.Dir.path.join(gpa, &.{ env.root_a, "copy.txt" });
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

    const src = try Io.Dir.path.join(gpa, &.{ env.root_a, "src.txt" });
    defer gpa.free(src);
    try touchFile(io, src);
    const to = try Io.Dir.path.join(gpa, &.{ env.root_a, "dst.txt" });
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

    const src = try Io.Dir.path.join(gpa, &.{ env.outside, "src.txt" });
    defer gpa.free(src);
    try touchFile(io, src);
    const to = try Io.Dir.path.join(gpa, &.{ env.root_a, "dst.txt" });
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

    const src = try Io.Dir.path.join(gpa, &.{ env.root_a, "src.txt" });
    defer gpa.free(src);
    try touchFile(io, src);
    const bad_to = try Io.Dir.path.join(gpa, &.{ env.outside, "dst.txt" });
    defer gpa.free(bad_to);
    const bad_outcome = try mv(io, gpa, env.home, .{ .from = src, .to = bad_to });
    try expectRefused(bad_outcome, .outside_scratch_roots);
    freeRefused(gpa, bad_outcome);

    const good_to = try Io.Dir.path.join(gpa, &.{ env.root_b, "dst.txt" });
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

    const src = try Io.Dir.path.join(gpa, &.{ env.root_a, "src.txt" });
    defer gpa.free(src);
    try touchFile(io, src);
    const to = try Io.Dir.path.join(gpa, &.{ env.root_b, "dst.txt" });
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

// ---- review findings 17-20 (fs_cp self-destroy/special-files/symlink-rewrite, fs_mv EXDEV/kinds)

test "fs_cp: to == from is refused outright, never deleting the source (review finding 17)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const dir = try Io.Dir.path.join(gpa, &.{ env.root_a, "d" });
    defer gpa.free(dir);
    try Io.Dir.createDirAbsolute(io, dir, .default_dir);
    const f = try Io.Dir.path.join(gpa, &.{ dir, "f.txt" });
    defer gpa.free(f);
    try touchFile(io, f);

    // Before the fix: `removeAny(to)` deleted `dir` (== `from`) first, then `copyTree` failed to
    // find a source that no longer existed -- the source was gone either way.
    const outcome = try cp(io, gpa, env.home, .{ .from = dir, .to = dir, .recursive = true, .overwrite = true });
    try expectRefused(outcome, .source_dest_overlap);
    freeRefused(gpa, outcome);
    try testing.expect(try existsNoFollow(io, f)); // untouched
}

test "fs_cp: to inside from is refused outright, never descending into its own growing copy (review finding 17)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const from = try Io.Dir.path.join(gpa, &.{ env.root_a, "a" });
    defer gpa.free(from);
    try Io.Dir.createDirAbsolute(io, from, .default_dir);
    const to = try Io.Dir.path.join(gpa, &.{ from, "sub" });
    defer gpa.free(to);

    const outcome = try cp(io, gpa, env.home, .{ .from = from, .to = to, .recursive = true });
    try expectRefused(outcome, .source_dest_overlap);
    freeRefused(gpa, outcome);
}

test "fs_cp: refuses a FIFO instead of reading it as content (review finding 18)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const fifo = try Io.Dir.path.join(gpa, &.{ env.root_a, "fifo" });
    defer gpa.free(fifo);
    try makeFifo(fifo);

    const to = try Io.Dir.path.join(gpa, &.{ env.root_b, "copy" });
    defer gpa.free(to);
    const outcome = try cp(io, gpa, env.home, .{ .from = fifo, .to = to });
    try expectRefused(outcome, .special_file_not_copyable);
    freeRefused(gpa, outcome);
}

test "fs_cp: a FIFO found while walking a recursive copy is refused too, leaving no half-applied destination (review finding 18)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const src = try Io.Dir.path.join(gpa, &.{ env.root_a, "srcdir" });
    defer gpa.free(src);
    try Io.Dir.createDirAbsolute(io, src, .default_dir);
    const fifo = try Io.Dir.path.join(gpa, &.{ src, "fifo" });
    defer gpa.free(fifo);
    try makeFifo(fifo);

    const to = try Io.Dir.path.join(gpa, &.{ env.root_b, "destdir" });
    defer gpa.free(to);
    const outcome = try cp(io, gpa, env.home, .{ .from = src, .to = to, .recursive = true });
    try expectRefused(outcome, .special_file_not_copyable);
    freeRefused(gpa, outcome);
    try testing.expect(!try existsNoFollow(io, to)); // no debris left behind
}

test "fs_cp: a RELATIVE symlink is copied verbatim, so it resolves inside the COPY, never back into the source (review finding 19)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const src = try Io.Dir.path.join(gpa, &.{ env.root_a, "srcdir" });
    defer gpa.free(src);
    try Io.Dir.createDirAbsolute(io, src, .default_dir);
    const target = try Io.Dir.path.join(gpa, &.{ src, "real.txt" });
    defer gpa.free(target);
    try touchFile(io, target);
    const link = try Io.Dir.path.join(gpa, &.{ src, "link.txt" });
    defer gpa.free(link);
    try ts.symLink(io, "real.txt", link, .{}); // a RELATIVE target (symLinkAbsolute asserts an absolute target)

    const to = try Io.Dir.path.join(gpa, &.{ env.root_b, "destdir" });
    defer gpa.free(to);
    const outcome = try cp(io, gpa, env.home, .{ .from = src, .to = to, .recursive = true });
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

    const copied_link = try Io.Dir.path.join(gpa, &.{ to, "link.txt" });
    defer gpa.free(copied_link);
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try Io.Dir.readLinkAbsolute(io, copied_link, &buf);
    // Before the fix, this was rewritten into an ABSOLUTE path back at `src` (env.root_a/srcdir).
    try testing.expectEqualStrings("real.txt", buf[0..n]);
    // And it genuinely resolves inside the copy, not merely unchanged text.
    const copied_target = try Io.Dir.path.join(gpa, &.{ to, "real.txt" });
    defer gpa.free(copied_target);
    try testing.expect(try existsNoFollow(io, copied_target));
}

test "moveAcrossDevices: recreates a directory by content and removes the original only after (review finding 20's EXDEV fallback mechanism)" {
    // A real cross-filesystem EXDEV needs two actual separate mounts, which `testing.tmpDir`
    // cannot provide -- exercised directly (white-box) to prove the fallback mechanism
    // `renameViaSyscall`'s `error.RenameAcrossMountPoints` branch calls is itself correct.
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root_real = buf[0..n];

    const from = try Io.Dir.path.join(gpa, &.{ root_real, "from" });
    defer gpa.free(from);
    try Io.Dir.createDirAbsolute(io, from, .default_dir);
    const inner = try Io.Dir.path.join(gpa, &.{ from, "x.txt" });
    defer gpa.free(inner);
    try touchFile(io, inner);

    const to = try Io.Dir.path.join(gpa, &.{ root_real, "to" });
    defer gpa.free(to);

    try testing.expect(try moveAcrossDevices(io, gpa, from, to, .{}) == null);
    try testing.expect(!try existsNoFollow(io, from));
    const moved_inner = try Io.Dir.path.join(gpa, &.{ to, "x.txt" });
    defer gpa.free(moved_inner);
    try testing.expect(try existsNoFollow(io, moved_inner));
    try expectNoStagingDebris(io, root_real);
}

/// Fails if `dir_abs` holds a staged copy or tombstone (`*.wbtmp-*`, `*.wbtomb-*`) left behind.
fn expectNoStagingDebris(io: Io, dir_abs: []const u8) !void {
    var d = try Io.Dir.openDirAbsolute(io, dir_abs, .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |ent| {
        if (std.mem.find(u8, ent.name, ".wbtmp-") != null or std.mem.find(u8, ent.name, ".wbtomb-") != null) {
            std.debug.print("staging debris left in {s}: {s}\n", .{ dir_abs, ent.name });
            return error.TestUnexpectedResult;
        }
    }
}

fn readSmall(io: Io, gpa: Allocator, abs_path: []const u8) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(io, abs_path, gpa, .limited(4096));
}

fn writeSmall(io: Io, abs_path: []const u8, data: []const u8) !void {
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = abs_path, .data = data });
}

fn freeOk(gpa: Allocator, outcome: anytype) void {
    switch (outcome) {
        .ok => |o| {
            const pairs = if (@hasField(@TypeOf(o), "moved")) o.moved else o.copied;
            for (pairs) |e| {
                gpa.free(e.from);
                gpa.free(e.to);
            }
            gpa.free(pairs);
        },
        .refused => |r| r.deinit(gpa),
    }
}

fn expectOk(gpa: Allocator, outcome: anytype) !void {
    switch (outcome) {
        .ok => freeOk(gpa, outcome),
        .refused => |r| {
            std.debug.print("unexpected refusal: {s}: {s}\n", .{ @tagName(r.reason), r.detail });
            r.deinit(gpa);
            return error.TestUnexpectedResult;
        },
    }
}

test "fs_mv: overwrite onto its own source, or onto an ancestor of it, is refused and the source survives (review-2 A7)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const build = try Io.Dir.path.join(gpa, &.{ env.root_a, "build" });
    defer gpa.free(build);
    const out = try Io.Dir.path.join(gpa, &.{ build, "out" });
    defer gpa.free(out);
    try Io.Dir.cwd().createDirPath(io, out);
    const precious = try Io.Dir.path.join(gpa, &.{ out, "precious.txt" });
    defer gpa.free(precious);
    try writeSmall(io, precious, "keep me");

    // Before the fix: `removeAny(to)` deleteTree'd `build` -- and `out` inside it -- then the rename
    // found no source.
    const onto_ancestor = try mv(io, gpa, env.home, .{ .from = out, .to = build, .overwrite = true });
    try expectRefused(onto_ancestor, .source_dest_overlap);
    freeRefused(gpa, onto_ancestor);
    const onto_self = try mv(io, gpa, env.home, .{ .from = out, .to = out, .overwrite = true });
    try expectRefused(onto_self, .source_dest_overlap);
    freeRefused(gpa, onto_self);
    const inside = try Io.Dir.path.join(gpa, &.{ out, "sub" });
    defer gpa.free(inside);
    const into_self = try mv(io, gpa, env.home, .{ .from = out, .to = inside });
    try expectRefused(into_self, .source_dest_overlap);
    freeRefused(gpa, into_self);

    const body = try readSmall(io, gpa, precious);
    defer gpa.free(body);
    try testing.expectEqualStrings("keep me", body);

    // Paired positive: a sibling of the source is not an overlap (`out` -> `build/out2`).
    const sibling = try Io.Dir.path.join(gpa, &.{ build, "out2" });
    defer gpa.free(sibling);
    try expectOk(gpa, try mv(io, gpa, env.home, .{ .from = out, .to = sibling }));
    const moved = try Io.Dir.path.join(gpa, &.{ sibling, "precious.txt" });
    defer gpa.free(moved);
    try testing.expect(try existsNoFollow(io, moved));
}

test "fs_cp/fs_mv: a scratch root itself is refused as cp `to`, mv `from` and mv `to`; a path inside it is not (review-2 A8)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const keep_a = try Io.Dir.path.join(gpa, &.{ env.root_a, "keep.txt" });
    defer gpa.free(keep_a);
    try writeSmall(io, keep_a, "a");
    const keep_b = try Io.Dir.path.join(gpa, &.{ env.root_b, "keep.txt" });
    defer gpa.free(keep_b);
    try writeSmall(io, keep_b, "b");
    const src_dir = try Io.Dir.path.join(gpa, &.{ env.outside, "src" });
    defer gpa.free(src_dir);
    try Io.Dir.createDirAbsolute(io, src_dir, .default_dir);
    const src_file = try Io.Dir.path.join(gpa, &.{ src_dir, "s.txt" });
    defer gpa.free(src_file);
    try writeSmall(io, src_file, "s");
    const inner_a = try Io.Dir.path.join(gpa, &.{ env.root_a, "inner" });
    defer gpa.free(inner_a);
    try Io.Dir.createDirAbsolute(io, inner_a, .default_dir);

    // Before the fix: copied to `root_a.wbtmp-N` (outside every root), deleteTree'd root_a, renamed.
    const cp_root = try cp(io, gpa, env.home, .{ .from = src_dir, .to = env.root_a, .recursive = true, .overwrite = true });
    try expectRefused(cp_root, .is_scratch_root);
    freeRefused(gpa, cp_root);
    // Before the fix: root_b was renamed into root_a, leaving no root_b at all.
    const moved_root_to = try Io.Dir.path.join(gpa, &.{ env.root_a, "moved-root" });
    defer gpa.free(moved_root_to);
    const mv_from_root = try mv(io, gpa, env.home, .{ .from = env.root_b, .to = moved_root_to });
    try expectRefused(mv_from_root, .is_scratch_root);
    freeRefused(gpa, mv_from_root);
    // Before the fix: `removeAny(root_b)` deleted the whole root, then `inner` was renamed onto it.
    const mv_to_root = try mv(io, gpa, env.home, .{ .from = inner_a, .to = env.root_b, .overwrite = true });
    try expectRefused(mv_to_root, .is_scratch_root);
    freeRefused(gpa, mv_to_root);

    for ([_][]const u8{ keep_a, keep_b }) |p| try testing.expect(try existsNoFollow(io, p));
    try testing.expect(try existsNoFollow(io, inner_a));
    try expectNoStagingDebris(io, env.home);

    // Paired positives: the same calls aimed INSIDE the roots succeed.
    const cp_inside = try Io.Dir.path.join(gpa, &.{ env.root_a, "copied" });
    defer gpa.free(cp_inside);
    try expectOk(gpa, try cp(io, gpa, env.home, .{ .from = src_dir, .to = cp_inside, .recursive = true }));
    const mv_inside = try Io.Dir.path.join(gpa, &.{ env.root_b, "inner" });
    defer gpa.free(mv_inside);
    try expectOk(gpa, try mv(io, gpa, env.home, .{ .from = inner_a, .to = mv_inside }));
}

test "fs_cp: a recursive copy keeps a directory symlink a directory symlink (a file link to a directory cannot be traversed on Windows)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const src = try Io.Dir.path.join(gpa, &.{ env.root_a, "srcdir" });
    defer gpa.free(src);
    try Io.Dir.createDirAbsolute(io, src, .default_dir);
    const sub = try Io.Dir.path.join(gpa, &.{ src, "sub" });
    defer gpa.free(sub);
    try Io.Dir.createDirAbsolute(io, sub, .default_dir);
    const file_in_sub = try Io.Dir.path.join(gpa, &.{ sub, "f.txt" });
    defer gpa.free(file_in_sub);
    try touchFile(io, file_in_sub);
    const link = try Io.Dir.path.join(gpa, &.{ src, "sublink" });
    defer gpa.free(link);
    try ts.symLink(io, "sub", link, .{ .is_directory = true });

    const to = try Io.Dir.path.join(gpa, &.{ env.root_b, "destdir" });
    defer gpa.free(to);
    const outcome = try cp(io, gpa, env.home, .{ .from = src, .to = to, .recursive = true });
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

    const copied_link = try Io.Dir.path.join(gpa, &.{ to, "sublink" });
    defer gpa.free(copied_link);
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try Io.Dir.readLinkAbsolute(io, copied_link, &buf);
    try testing.expectEqualStrings("sub", buf[0..n]);
    // Opening it as a directory (and finding the file through it) only works for a directory link.
    var d = try Io.Dir.openDirAbsolute(io, copied_link, .{});
    defer d.close(io);
    _ = try d.statFile(io, "f.txt", .{});
}

test "fs_cp: a recursive overwrite onto a directory LINK replaces the link itself, leaving the link's old target alone (removeAny's link arm)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const src = try Io.Dir.path.join(gpa, &.{ env.root_a, "srcdir" });
    defer gpa.free(src);
    try Io.Dir.createDirAbsolute(io, src, .default_dir);
    const new_file = try Io.Dir.path.join(gpa, &.{ src, "new.txt" });
    defer gpa.free(new_file);
    try touchFile(io, new_file);

    const real_dir = try Io.Dir.path.join(gpa, &.{ env.root_b, "real" });
    defer gpa.free(real_dir);
    try Io.Dir.createDirAbsolute(io, real_dir, .default_dir);
    const keep = try Io.Dir.path.join(gpa, &.{ real_dir, "keep.txt" });
    defer gpa.free(keep);
    try touchFile(io, keep);
    const to = try Io.Dir.path.join(gpa, &.{ env.root_b, "to" });
    defer gpa.free(to);
    try ts.dirLink(io, "real", to);

    const outcome = try cp(io, gpa, env.home, .{ .from = src, .to = to, .recursive = true, .overwrite = true });
    switch (outcome) {
        .ok => |o| {
            for (o.copied) |e| {
                gpa.free(e.from);
                gpa.free(e.to);
            }
            gpa.free(o.copied);
        },
        .refused => |r| {
            std.debug.print("refused: {s}\n", .{r.detail});
            r.deinit(gpa);
            return error.TestUnexpectedResult;
        },
    }
    // This only discriminates on Windows: there a directory link must be removed as a directory
    // (`removeLink`'s IsDir retry), while on POSIX the plain unlink arm removes a link too.
    const st = try Io.Dir.cwd().statFile(io, to, .{ .follow_symlinks = false });
    try testing.expect(st.kind == .directory); // a real directory now, no longer the link
    const copied = try Io.Dir.path.join(gpa, &.{ to, "new.txt" });
    defer gpa.free(copied);
    try testing.expect(try existsNoFollow(io, copied));
    try testing.expect(try existsNoFollow(io, keep)); // the link's old target was never entered
}

test "copySymlinkEntry: only a dangling source is a file link; any other failure to look at the source is the copy's failure" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);
    const link = try Io.Dir.path.join(gpa, &.{ env.root_a, "l" });
    defer gpa.free(link);
    try ts.symLink(io, "missing-target", link, .{}); // dangling: follow-stat is FileNotFound
    const dest = try Io.Dir.path.join(gpa, &.{ env.root_b, "l-copy" });
    defer gpa.free(dest);
    const dest2 = try Io.Dir.path.join(gpa, &.{ env.root_b, "l-copy2" });
    defer gpa.free(dest2);

    try copySymlinkEntry(io, link, dest); // dangling copies as a (file) link
    try testing.expect(try existsNoFollow(io, dest));

    test_follow_error = error.AccessDenied;
    defer test_follow_error = null;
    try testing.expectError(error.AccessDenied, copySymlinkEntry(io, link, dest2));
    try testing.expect(!try existsNoFollow(io, dest2));
}

test "fs_cp: a `from` symlink to a directory is overlap-checked on the directory it names, so a copy into that directory is refused (A7's sibling in cp)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const dir = try Io.Dir.path.join(gpa, &.{ env.root_a, "dir" });
    defer gpa.free(dir);
    try Io.Dir.createDirAbsolute(io, dir, .default_dir);
    const f = try Io.Dir.path.join(gpa, &.{ dir, "f.txt" });
    defer gpa.free(f);
    try writeSmall(io, f, "f");
    const link = try Io.Dir.path.join(gpa, &.{ env.root_a, "link" });
    defer gpa.free(link);
    try ts.symLinkAbsolute(io, dir, link, .{ .is_directory = true });

    // Before the fix the overlap check compared `root_a/link` (the dirent) with `root_a/dir/sub`,
    // found no overlap, and `copyTree` walked `dir` while creating `dir/sub` inside it.
    const into_target = try Io.Dir.path.join(gpa, &.{ dir, "sub" });
    defer gpa.free(into_target);
    const refused = try cp(io, gpa, env.home, .{ .from = link, .to = into_target, .recursive = true });
    try expectRefused(refused, .source_dest_overlap);
    freeRefused(gpa, refused);
    try testing.expect(!try existsNoFollow(io, into_target));

    // A dangling `from` link is a missing source.
    const dangling = try Io.Dir.path.join(gpa, &.{ env.root_a, "dangling" });
    defer gpa.free(dangling);
    try ts.symLink(io, "no-such-target", dangling, .{});
    const elsewhere = try Io.Dir.path.join(gpa, &.{ env.root_b, "x" });
    defer gpa.free(elsewhere);
    const missing = try cp(io, gpa, env.home, .{ .from = dangling, .to = elsewhere });
    try expectRefused(missing, .source_not_found);
    freeRefused(gpa, missing);

    // Paired positive: the same link copied somewhere outside its target copies the directory.
    const copy = try Io.Dir.path.join(gpa, &.{ env.root_b, "copy" });
    defer gpa.free(copy);
    try expectOk(gpa, try cp(io, gpa, env.home, .{ .from = link, .to = copy, .recursive = true }));
    const copied_f = try Io.Dir.path.join(gpa, &.{ copy, "f.txt" });
    defer gpa.free(copied_f);
    try testing.expect(try existsNoFollow(io, copied_f));
}

fn renameReportingExdev(from_abs: []const u8, to_abs: []const u8, noreplace: bool) RenameError!void {
    _ = from_abs;
    _ = to_abs;
    _ = noreplace;
    return error.RenameAcrossMountPoints;
}

test "installReplacing: a failed install keeps the old `to` (set aside, then renamed back); a good install replaces it and leaves no tombstone (review-2 A29)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const to = try Io.Dir.path.join(gpa, &.{ env.root_a, "dst" });
    defer gpa.free(to);
    try Io.Dir.createDirAbsolute(io, to, .default_dir);
    const old_file = try Io.Dir.path.join(gpa, &.{ to, "old.txt" });
    defer gpa.free(old_file);
    try writeSmall(io, old_file, "old");

    // A staged copy that does not exist makes the install rename fail: the stand-in for any failure
    // between setting the old `to` aside and the new one landing. Deleting `to` first (the pre-fix
    // order) loses old.txt here.
    const missing_staged = try Io.Dir.path.join(gpa, &.{ env.root_a, "never-staged" });
    defer gpa.free(missing_staged);
    try testing.expectError(error.SourceNotFound, installReplacing(io, gpa, missing_staged, to, .{}));
    const old_body = try readSmall(io, gpa, old_file);
    defer gpa.free(old_body);
    try testing.expectEqualStrings("old", old_body);
    try expectNoStagingDebris(io, env.root_a);

    // Paired positive: a real staged copy replaces `to` and no tombstone survives.
    const staged = try Io.Dir.path.join(gpa, &.{ env.root_a, "staged" });
    defer gpa.free(staged);
    try Io.Dir.createDirAbsolute(io, staged, .default_dir);
    const staged_file = try Io.Dir.path.join(gpa, &.{ staged, "new.txt" });
    defer gpa.free(staged_file);
    try writeSmall(io, staged_file, "new");
    try testing.expect(try installReplacing(io, gpa, staged, to, .{}) == .installed);
    const new_file = try Io.Dir.path.join(gpa, &.{ to, "new.txt" });
    defer gpa.free(new_file);
    const new_body = try readSmall(io, gpa, new_file);
    defer gpa.free(new_body);
    try testing.expectEqualStrings("new", new_body);
    try testing.expect(!try existsNoFollow(io, old_file));
    try expectNoStagingDebris(io, env.root_a);
}

test "fs_mv: a failed cross-device overwrite keeps the old `to` and the source, and leaves no staged debris (review-2 A29)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    // The source holds a FIFO, so the cross-device copy fails partway -- the stand-in for ENOSPC.
    const src = try Io.Dir.path.join(gpa, &.{ env.root_a, "src" });
    defer gpa.free(src);
    try Io.Dir.createDirAbsolute(io, src, .default_dir);
    const src_file = try Io.Dir.path.join(gpa, &.{ src, "a.txt" });
    defer gpa.free(src_file);
    try writeSmall(io, src_file, "new");
    const fifo = try Io.Dir.path.join(gpa, &.{ src, "zz-fifo" });
    defer gpa.free(fifo);
    try makeFifo(fifo);

    const to = try Io.Dir.path.join(gpa, &.{ env.root_b, "dst" });
    defer gpa.free(to);
    try Io.Dir.createDirAbsolute(io, to, .default_dir);
    const old_file = try Io.Dir.path.join(gpa, &.{ to, "old.txt" });
    defer gpa.free(old_file);
    try writeSmall(io, old_file, "old");

    // Before the fix: `removeAny(to)` ran first, so old.txt was gone before the copy ever failed.
    const outcome = try mvWith(io, gpa, env.home, .{ .from = src, .to = to, .overwrite = true }, .{ .primary_rename = renameReportingExdev });
    try expectRefused(outcome, .special_file_not_copyable);
    freeRefused(gpa, outcome);
    const old_body = try readSmall(io, gpa, old_file);
    defer gpa.free(old_body);
    try testing.expectEqualStrings("old", old_body);
    try testing.expect(try existsNoFollow(io, src_file));
    try testing.expect(try existsNoFollow(io, fifo));
    try expectNoStagingDebris(io, env.root_a);
    try expectNoStagingDebris(io, env.root_b);

    // Paired positive: without the FIFO the same cross-device overwrite completes -- the new tree
    // replaces the old one, the source is gone, and neither staged copy nor tombstone remains.
    try Io.Dir.deleteFileAbsolute(io, fifo);
    try expectOk(gpa, try mvWith(io, gpa, env.home, .{ .from = src, .to = to, .overwrite = true }, .{ .primary_rename = renameReportingExdev }));
    const new_file = try Io.Dir.path.join(gpa, &.{ to, "a.txt" });
    defer gpa.free(new_file);
    const new_body = try readSmall(io, gpa, new_file);
    defer gpa.free(new_body);
    try testing.expectEqualStrings("new", new_body);
    try testing.expect(!try existsNoFollow(io, old_file));
    try testing.expect(!try existsNoFollow(io, src));
    try expectNoStagingDebris(io, env.root_a);
    try expectNoStagingDebris(io, env.root_b);
}

/// A `Remove` that deletes ONE entry of the directory at `abs_path` and then fails: the
/// stand-in for a source delete interrupted partway (EIO, a crash), leaving a partial tree under
/// whatever name it was handed.
fn removeOneEntryThenFail(io: Io, abs_path: []const u8) RemoveError!void {
    var d = Io.Dir.openDirAbsolute(io, abs_path, .{ .iterate = true }) catch return error.Unexpected;
    defer d.close(io);
    var it = d.iterate();
    const ent = (it.next(io) catch return error.Unexpected) orelse return error.Unexpected;
    try d.deleteFile(io, ent.name);
    return error.AccessDenied;
}

const tomb_test_files = [_][]const u8{ "a.txt", "b.txt", "c.txt" };

/// A directory at `dir_abs` holding `tomb_test_files`, each file's content its own name.
fn makeTombTestTree(io: Io, gpa: Allocator, dir_abs: []const u8) !void {
    try Io.Dir.createDirAbsolute(io, dir_abs, .default_dir);
    for (tomb_test_files) |name| {
        const f = try Io.Dir.path.join(gpa, &.{ dir_abs, name });
        defer gpa.free(f);
        try writeSmall(io, f, name);
    }
}

/// Fails unless `dir_abs` holds every `tomb_test_files` entry with its full content.
fn expectTombTestTreeComplete(io: Io, gpa: Allocator, dir_abs: []const u8) !void {
    for (tomb_test_files) |name| {
        const f = try Io.Dir.path.join(gpa, &.{ dir_abs, name });
        defer gpa.free(f);
        const body = try readSmall(io, gpa, f);
        defer gpa.free(body);
        try testing.expectEqualStrings(name, body);
    }
}

/// A `Remove` that fails without touching anything: the stand-in for a tombstone delete refused
/// outright (EACCES on its parent, a read-only remount).
fn removeRefused(io: Io, abs_path: []const u8) RemoveError!void {
    _ = io;
    _ = abs_path;
    return error.AccessDenied;
}

/// A `Rename` that deletes `from_abs` and then renames it: the stand-in for a concurrent writer
/// removing a cross-device move's source between the committed copy and its tombstone rename, so
/// the real `renameViaSyscall` reports the real `SourceNotFound`.
fn renameAfterSourceVanishes(from_abs: []const u8, to_abs: []const u8, noreplace: bool) RenameError!void {
    Io.Dir.cwd().deleteTree(testing.io, from_abs) catch return error.Unexpected;
    return renameViaSyscall(from_abs, to_abs, noreplace);
}

/// A `Rename` that reports a name collision without touching anything: any tombstone-rename
/// failure other than a vanished source.
fn renameColliding(from_abs: []const u8, to_abs: []const u8, noreplace: bool) RenameError!void {
    _ = from_abs;
    _ = to_abs;
    _ = noreplace;
    return error.PathAlreadyExists;
}

/// The absolute path of the ONLY entry in `dir_abs` whose name starts with `prefix` (caller owns
/// it); fails if there is none or more than one. With `exclusive`, any other entry fails too.
fn onlyEntryWithPrefix(io: Io, gpa: Allocator, dir_abs: []const u8, prefix: []const u8, exclusive: bool) ![]u8 {
    var found: ?[]u8 = null;
    errdefer if (found) |f| gpa.free(f);
    var d = try Io.Dir.openDirAbsolute(io, dir_abs, .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |ent| {
        const matches = std.mem.startsWith(u8, ent.name, prefix);
        if (!matches and !exclusive) continue;
        if (found != null or !matches) {
            std.debug.print("unexpected entry in {s}: {s}\n", .{ dir_abs, ent.name });
            return error.TestUnexpectedResult;
        }
        found = try Io.Dir.path.join(gpa, &.{ dir_abs, ent.name });
    }
    return found orelse {
        std.debug.print("no {s}* entry in {s}\n", .{ prefix, dir_abs });
        return error.TestUnexpectedResult;
    };
}

/// Fails unless `outcome` is a `reason` refusal (`moved_with_residue`, `copied_with_residue`,
/// `raced_with_residue` or `rollback_failed_with_residue`) about `field` whose detail names every path in `named`.
fn expectResidue(outcome: anytype, reason: Refusal, field: []const u8, named: []const []const u8) !void {
    switch (outcome) {
        .refused => |r| {
            try testing.expectEqual(reason, r.reason);
            try testing.expectEqualStrings(field, r.field);
            for (named) |p| if (std.mem.find(u8, r.detail, p) == null) {
                std.debug.print("refusal detail does not name {s}: {s}\n", .{ p, r.detail });
                return error.TestUnexpectedResult;
            };
        },
        .ok => return error.TestUnexpectedResult,
    }
}

test "fs_mv: a cross-device move whose source delete fails partway refuses as moved_with_residue naming the tombstone, with the destination complete and the partial source only under that tombstone (review-2 A29, 01M2JZH7Y case 3)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const src = try Io.Dir.path.join(gpa, &.{ env.root_a, "src" });
    defer gpa.free(src);
    try makeTombTestTree(io, gpa, src);
    const to = try Io.Dir.path.join(gpa, &.{ env.root_b, "dst" });
    defer gpa.free(to);

    const outcome = try mvWith(io, gpa, env.home, .{ .from = src, .to = to }, .{
        .primary_rename = renameReportingExdev,
        .remove_source = removeOneEntryThenFail,
    });
    defer freeOk(gpa, outcome);

    // Before the fix (deleting `from` in place): the partial tree is still named `src`, where a
    // retried `fs_mv(overwrite)` would move it over the complete copy.
    try testing.expect(!try existsNoFollow(io, src));
    // root-a now holds exactly one entry: the source's tombstone, partially deleted.
    const tomb_abs = try onlyEntryWithPrefix(io, gpa, env.root_a, "src.wbtomb-", true);
    defer gpa.free(tomb_abs);
    // Before 01M2JZH7Y this surfaced as a bare `error.AccessDenied`, as if nothing had moved.
    try expectResidue(outcome, .moved_with_residue, "from", &.{ to, tomb_abs });
    {
        var d = try Io.Dir.openDirAbsolute(io, tomb_abs, .{ .iterate = true });
        defer d.close(io);
        var it = d.iterate();
        var remaining: usize = 0;
        while (try it.next(io)) |_| remaining += 1;
        // The remover really ran on the tombstone, and really left it partial.
        try testing.expectEqual(tomb_test_files.len - 1, remaining);
    }
    try expectTombTestTreeComplete(io, gpa, to);
    try expectNoStagingDebris(io, env.root_b);

    // Paired positive: with the production remover the same cross-device move leaves neither the
    // source nor a tombstone, and the destination complete.
    try Io.Dir.cwd().deleteTree(io, tomb_abs);
    try makeTombTestTree(io, gpa, src);
    const to2 = try Io.Dir.path.join(gpa, &.{ env.root_b, "dst2" });
    defer gpa.free(to2);
    try expectOk(gpa, try mvWith(io, gpa, env.home, .{ .from = src, .to = to2 }, .{ .primary_rename = renameReportingExdev }));
    try testing.expect(!try existsNoFollow(io, src));
    try expectNoStagingDebris(io, env.root_a);
    try expectTombTestTreeComplete(io, gpa, to2);
    try expectNoStagingDebris(io, env.root_b);
}

test "fs_mv: a committed cross-device OVERWRITE whose source cleanup fails deletes the superseded old-`to` tombstone instead of restoring it (01M2JZH7Y case 1)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const src = try Io.Dir.path.join(gpa, &.{ env.root_a, "src" });
    defer gpa.free(src);
    try makeTombTestTree(io, gpa, src);
    const to = try Io.Dir.path.join(gpa, &.{ env.root_b, "dst" });
    defer gpa.free(to);
    try Io.Dir.createDirAbsolute(io, to, .default_dir);
    const old_file = try Io.Dir.path.join(gpa, &.{ to, "old.txt" });
    defer gpa.free(old_file);
    try writeSmall(io, old_file, "old");

    const outcome = try mvWith(io, gpa, env.home, .{ .from = src, .to = to, .overwrite = true }, .{
        .primary_rename = renameReportingExdev,
        .remove_source = removeOneEntryThenFail,
    });
    defer freeOk(gpa, outcome);

    const src_tomb = try onlyEntryWithPrefix(io, gpa, env.root_a, "src.wbtomb-", true);
    defer gpa.free(src_tomb);
    try expectResidue(outcome, .moved_with_residue, "from", &.{ to, src_tomb });
    // The new tree is `to`, and the old `to` is gone rather than left as `dst.wbtomb-*`: before the
    // fix mvWith tried to rename it back over the committed copy, NOREPLACE refused, and the
    // tombstone stayed behind untracked. (The pre-commit half -- a failed copy puts the old `to`
    // back -- is the "failed cross-device overwrite keeps the old `to`" test above.)
    try expectTombTestTreeComplete(io, gpa, to);
    try testing.expect(!try existsNoFollow(io, old_file));
    try expectNoStagingDebris(io, env.root_b);
}

test "fs_mv: a committed cross-device move whose source vanished before its tombstone rename is ok, never source_not_found (01M2JZH7Y case 2)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const src = try Io.Dir.path.join(gpa, &.{ env.root_a, "src" });
    defer gpa.free(src);
    try makeTombTestTree(io, gpa, src);
    const to = try Io.Dir.path.join(gpa, &.{ env.root_b, "dst" });
    defer gpa.free(to);

    // Before the fix: `refused: source_not_found` ("no such file or directory") for a move whose
    // destination was installed.
    try expectOk(gpa, try mvWith(io, gpa, env.home, .{ .from = src, .to = to }, .{
        .primary_rename = renameReportingExdev,
        .source_tombstone_rename = renameAfterSourceVanishes,
    }));
    try expectTombTestTreeComplete(io, gpa, to);
    try testing.expect(!try existsNoFollow(io, src));
    try expectNoStagingDebris(io, env.root_a);
    try expectNoStagingDebris(io, env.root_b);
}

test "fs_mv: a committed cross-device move whose source cannot be renamed aside refuses as moved_with_residue naming the source itself, and both copies stay complete (01M2JZH7Y case 3)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const src = try Io.Dir.path.join(gpa, &.{ env.root_a, "src" });
    defer gpa.free(src);
    try makeTombTestTree(io, gpa, src);
    const to = try Io.Dir.path.join(gpa, &.{ env.root_b, "dst" });
    defer gpa.free(to);

    // Before the fix: the collision read as `exists_without_overwrite` ("to was (re)created by
    // another writer") -- a claim about `to` that is false, for a move that committed.
    const outcome = try mvWith(io, gpa, env.home, .{ .from = src, .to = to }, .{
        .primary_rename = renameReportingExdev,
        .source_tombstone_rename = renameColliding,
    });
    defer freeOk(gpa, outcome);
    try expectResidue(outcome, .moved_with_residue, "from", &.{ to, src });
    try expectTombTestTreeComplete(io, gpa, src);
    try expectTombTestTreeComplete(io, gpa, to);
    try expectNoStagingDebris(io, env.root_a);
    try expectNoStagingDebris(io, env.root_b);
}

test "fs_mv: a committed overwrite whose superseded old-`to` tombstone cannot be deleted refuses as moved_with_residue naming it, never a bare error (01M2JZH7Y)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const src = try Io.Dir.path.join(gpa, &.{ env.root_a, "src" });
    defer gpa.free(src);
    try makeTombTestTree(io, gpa, src);
    const to = try Io.Dir.path.join(gpa, &.{ env.root_b, "dst" });
    defer gpa.free(to);
    try Io.Dir.createDirAbsolute(io, to, .default_dir);
    const old_file = try Io.Dir.path.join(gpa, &.{ to, "old.txt" });
    defer gpa.free(old_file);
    try writeSmall(io, old_file, "old");

    // Before the fix: `try removeAny(tomb)` returned `error.AccessDenied` for a committed move.
    const outcome = try mvWith(io, gpa, env.home, .{ .from = src, .to = to, .overwrite = true }, .{
        .primary_rename = renameReportingExdev,
        .remove_superseded = removeRefused,
    });
    defer freeOk(gpa, outcome);
    const dst_tomb = try onlyEntryWithPrefix(io, gpa, env.root_b, "dst.wbtomb-", false);
    defer gpa.free(dst_tomb);
    try expectResidue(outcome, .moved_with_residue, "to", &.{ to, dst_tomb });
    try expectTombTestTreeComplete(io, gpa, to);
    try testing.expect(!try existsNoFollow(io, src));
    try expectNoStagingDebris(io, env.root_a);

    // Paired positive: with the production remover the same overwrite is ok and leaves no tombstone.
    try Io.Dir.cwd().deleteTree(io, dst_tomb);
    try makeTombTestTree(io, gpa, src);
    try expectOk(gpa, try mvWith(io, gpa, env.home, .{ .from = src, .to = to, .overwrite = true }, .{ .primary_rename = renameReportingExdev }));
    try expectTombTestTreeComplete(io, gpa, to);
    try expectNoStagingDebris(io, env.root_b);
}

test "fs_cp: a failed recursive overwrite keeps the old `to` and leaves no staged debris; a clean one replaces it (A29's cp half)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const src = try Io.Dir.path.join(gpa, &.{ env.outside, "src" });
    defer gpa.free(src);
    try Io.Dir.createDirAbsolute(io, src, .default_dir);
    const src_file = try Io.Dir.path.join(gpa, &.{ src, "a.txt" });
    defer gpa.free(src_file);
    try writeSmall(io, src_file, "new");
    const fifo = try Io.Dir.path.join(gpa, &.{ src, "zz-fifo" });
    defer gpa.free(fifo);
    try makeFifo(fifo);

    const to = try Io.Dir.path.join(gpa, &.{ env.root_b, "dst" });
    defer gpa.free(to);
    try Io.Dir.createDirAbsolute(io, to, .default_dir);
    const old_file = try Io.Dir.path.join(gpa, &.{ to, "old.txt" });
    defer gpa.free(old_file);
    try writeSmall(io, old_file, "old");

    const refused = try cp(io, gpa, env.home, .{ .from = src, .to = to, .recursive = true, .overwrite = true });
    try expectRefused(refused, .special_file_not_copyable);
    freeRefused(gpa, refused);
    try testing.expect(try existsNoFollow(io, old_file));
    try expectNoStagingDebris(io, env.root_b);

    try Io.Dir.deleteFileAbsolute(io, fifo);
    try expectOk(gpa, try cp(io, gpa, env.home, .{ .from = src, .to = to, .recursive = true, .overwrite = true }));
    try testing.expect(!try existsNoFollow(io, old_file));
    const new_file = try Io.Dir.path.join(gpa, &.{ to, "a.txt" });
    defer gpa.free(new_file);
    try testing.expect(try existsNoFollow(io, new_file));
    try expectNoStagingDebris(io, env.root_b);
}

/// A recursive `fs_cp` overwrite fixture: a complete source tree outside every scratch root (`from`
/// is a read) and an existing `to` in root-b holding only `old.txt`. Returns `{from, to}`, both owned.
fn makeCpOverwriteFixture(io: Io, gpa: Allocator, env: *const TestEnv) !struct { from: []u8, to: []u8 } {
    const src = try Io.Dir.path.join(gpa, &.{ env.outside, "src" });
    errdefer gpa.free(src);
    try makeTombTestTree(io, gpa, src);
    const to = try Io.Dir.path.join(gpa, &.{ env.root_b, "dst" });
    errdefer gpa.free(to);
    try Io.Dir.createDirAbsolute(io, to, .default_dir);
    const old_file = try Io.Dir.path.join(gpa, &.{ to, "old.txt" });
    defer gpa.free(old_file);
    try writeSmall(io, old_file, "old");
    return .{ .from = src, .to = to };
}

test "fs_cp: a committed recursive overwrite whose superseded old-`to` tombstone cannot be deleted refuses as copied_with_residue naming `to` and the tombstone, never a bare error (01M2K1TDW)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);
    const fx = try makeCpOverwriteFixture(io, gpa, &env);
    defer gpa.free(fx.from);
    defer gpa.free(fx.to);

    // Before the fix: `try removeAny(tomb)` returned `error.AccessDenied` for a copy already at `to`.
    const outcome = try cpWith(io, gpa, env.home, .{ .from = fx.from, .to = fx.to, .recursive = true, .overwrite = true }, .{
        .remove_superseded = removeRefused,
    });
    defer freeOk(gpa, outcome);
    const dst_tomb = try onlyEntryWithPrefix(io, gpa, env.root_b, "dst.wbtomb-", false);
    defer gpa.free(dst_tomb);
    try expectResidue(outcome, .copied_with_residue, "to", &.{ fx.to, dst_tomb });

    // The refusal's claims are true: `to` holds the complete copy, the old `to` survives only under
    // the named tombstone, and the source is untouched.
    try expectTombTestTreeComplete(io, gpa, fx.to);
    const old_at_to = try Io.Dir.path.join(gpa, &.{ fx.to, "old.txt" });
    defer gpa.free(old_at_to);
    try testing.expect(!try existsNoFollow(io, old_at_to));
    const old_in_tomb = try Io.Dir.path.join(gpa, &.{ dst_tomb, "old.txt" });
    defer gpa.free(old_in_tomb);
    const old_body = try readSmall(io, gpa, old_in_tomb);
    defer gpa.free(old_body);
    try testing.expectEqualStrings("old", old_body);
    try expectTombTestTreeComplete(io, gpa, fx.from);

    // The tombstone is the ONLY residue: once it is removed, no staged copy remains either.
    try Io.Dir.cwd().deleteTree(io, dst_tomb);
    try expectNoStagingDebris(io, env.root_b);
}

test "fs_cp: a clean recursive overwrite through the production remover is ok, replaces `to`, and leaves no tombstone or staged copy (01M2K1TDW paired positive)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);
    const fx = try makeCpOverwriteFixture(io, gpa, &env);
    defer gpa.free(fx.from);
    defer gpa.free(fx.to);

    try expectOk(gpa, try cpWith(io, gpa, env.home, .{ .from = fx.from, .to = fx.to, .recursive = true, .overwrite = true }, .{}));
    try expectTombTestTreeComplete(io, gpa, fx.to);
    const old_at_to = try Io.Dir.path.join(gpa, &.{ fx.to, "old.txt" });
    defer gpa.free(old_at_to);
    try testing.expect(!try existsNoFollow(io, old_at_to));
    try expectTombTestTreeComplete(io, gpa, fx.from);
    // root-b holds exactly `dst`: no `dst.wbtomb-*`, no `dst.wbtmp-*`.
    const only = try onlyEntryWithPrefix(io, gpa, env.root_b, "dst", true);
    defer gpa.free(only);
    try testing.expectEqualStrings(fx.to, only);
}

const other_writer_body = "another writer's entry";

/// A `Rename` that first (re)creates `to_abs` as a file: the stand-in for another writer racing an
/// overwrite between the old `to` being set aside and the install rename, so the real
/// `renameViaSyscall` reports the real `PathAlreadyExists` -- and so does the put-back after it.
fn renameAfterToRecreated(from_abs: []const u8, to_abs: []const u8, noreplace: bool) RenameError!void {
    writeSmall(testing.io, to_abs, other_writer_body) catch return error.Unexpected;
    return renameViaSyscall(from_abs, to_abs, noreplace);
}

/// Like `renameAfterToRecreated`, but the other writer's entry is removed again once the install
/// rename has failed on it, so the put-back finds `to` free.
fn renameAfterToRecreatedThenRemoved(from_abs: []const u8, to_abs: []const u8, noreplace: bool) RenameError!void {
    writeSmall(testing.io, to_abs, other_writer_body) catch return error.Unexpected;
    renameViaSyscall(from_abs, to_abs, noreplace) catch |e| {
        Io.Dir.deleteFileAbsolute(testing.io, to_abs) catch return error.Unexpected;
        return e;
    };
}

/// A `Rename` that fails with EIO and touches nothing: an install or move that did not happen, for a
/// reason other than a recreated `to`.
fn renameFailingInputOutput(from_abs: []const u8, to_abs: []const u8, noreplace: bool) RenameError!void {
    _ = .{ from_abs, to_abs, noreplace };
    return error.InputOutput;
}

/// A `Rename` that fails with EACCES and touches nothing: a put-back refused by the parent's
/// permissions, with `to` still free.
fn renameFailingAccessDenied(from_abs: []const u8, to_abs: []const u8, noreplace: bool) RenameError!void {
    _ = .{ from_abs, to_abs, noreplace };
    return error.AccessDenied;
}

/// Fails unless `outcome` is `rollback_failed_with_residue` about `to` whose detail says the `verb`
/// did not happen, names the put-back's `AccessDenied` and the exact `tomb`, and makes no claim about
/// another writer (that is `raced_with_residue`'s, and untrue here).
fn expectRollbackFailed(outcome: anytype, verb: []const u8, tomb: []const u8) !void {
    var did_not_happen: [64]u8 = undefined;
    const phrase = try std.mem.print(&did_not_happen, "the {s} did not happen", .{verb});
    try expectResidue(outcome, .rollback_failed_with_residue, "to", &.{ phrase, "(AccessDenied)", tomb });
    if (std.mem.find(u8, outcome.refused.detail, "another writer") != null) {
        std.debug.print("rollback_failed_with_residue detail claims another writer: {s}\n", .{outcome.refused.detail});
        return error.TestUnexpectedResult;
    }
}

/// Fails unless `dir_abs` holds the overwrite fixtures' `old.txt` with its content "old".
fn expectOldTo(io: Io, gpa: Allocator, dir_abs: []const u8) !void {
    const old_file = try Io.Dir.path.join(gpa, &.{ dir_abs, "old.txt" });
    defer gpa.free(old_file);
    const body = try readSmall(io, gpa, old_file);
    defer gpa.free(body);
    try testing.expectEqualStrings("old", body);
}

/// Fails unless `abs_path` is the file `renameAfterToRecreated` wrote.
fn expectOtherWriterEntry(io: Io, gpa: Allocator, abs_path: []const u8) !void {
    const body = try readSmall(io, gpa, abs_path);
    defer gpa.free(body);
    try testing.expectEqualStrings(other_writer_body, body);
}

/// An `fs_mv` overwrite fixture: a complete source tree in root-a and an existing `to` in root-b
/// holding only `old.txt`. Returns `{from, to}`, both owned.
fn makeMvOverwriteFixture(io: Io, gpa: Allocator, env: *const TestEnv) !struct { from: []u8, to: []u8 } {
    const src = try Io.Dir.path.join(gpa, &.{ env.root_a, "src" });
    errdefer gpa.free(src);
    try makeTombTestTree(io, gpa, src);
    const to = try Io.Dir.path.join(gpa, &.{ env.root_b, "dst" });
    errdefer gpa.free(to);
    try Io.Dir.createDirAbsolute(io, to, .default_dir);
    const old_file = try Io.Dir.path.join(gpa, &.{ to, "old.txt" });
    defer gpa.free(old_file);
    try writeSmall(io, old_file, "old");
    return .{ .from = src, .to = to };
}

test "fs_cp: a recursive overwrite raced by another writer recreating `to` refuses as raced_with_residue naming the kept tombstone, which still holds the old `to` (01M2K2SDZ)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);
    const fx = try makeCpOverwriteFixture(io, gpa, &env);
    defer gpa.free(fx.from);
    defer gpa.free(fx.to);

    // Before the fix: `exists_without_overwrite`, the put-back's own EEXIST swallowed, and the old
    // `to` left as a `dst.wbtomb-*` that nothing named.
    const outcome = try cpWith(io, gpa, env.home, .{ .from = fx.from, .to = fx.to, .recursive = true, .overwrite = true }, .{
        .install_rename = renameAfterToRecreated,
    });
    defer freeOk(gpa, outcome);
    const dst_tomb = try onlyEntryWithPrefix(io, gpa, env.root_b, "dst.wbtomb-", false);
    defer gpa.free(dst_tomb);
    try expectResidue(outcome, .raced_with_residue, "to", &.{ fx.to, dst_tomb, "another writer" });

    // The refusal's claims are true: the old `to` survives, whole, under the named tombstone; the
    // other writer's entry is `to`, untouched; the source is untouched.
    try expectOldTo(io, gpa, dst_tomb);
    try expectOtherWriterEntry(io, gpa, fx.to);
    try expectTombTestTreeComplete(io, gpa, fx.from);
    // The tombstone is the ONLY residue: once it is removed, no staged copy remains either.
    try Io.Dir.cwd().deleteTree(io, dst_tomb);
    try expectNoStagingDebris(io, env.root_b);
}

test "fs_cp: a recursive overwrite whose install hits a recreated `to` that is gone again by the put-back refuses as exists_without_overwrite, with the old `to` restored and no residue (01M2K2SDZ paired positive)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);
    const fx = try makeCpOverwriteFixture(io, gpa, &env);
    defer gpa.free(fx.from);
    defer gpa.free(fx.to);

    const outcome = try cpWith(io, gpa, env.home, .{ .from = fx.from, .to = fx.to, .recursive = true, .overwrite = true }, .{
        .install_rename = renameAfterToRecreatedThenRemoved,
    });
    defer freeOk(gpa, outcome);
    try expectRefused(outcome, .exists_without_overwrite);
    try expectOldTo(io, gpa, fx.to);
    try expectTombTestTreeComplete(io, gpa, fx.from);
    try expectNoStagingDebris(io, env.root_b);
}

test "fs_mv: an overwrite raced by another writer recreating `to` refuses as raced_with_residue naming the kept tombstone, which still holds the old `to` (01M2K2SDZ)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);
    const fx = try makeMvOverwriteFixture(io, gpa, &env);
    defer gpa.free(fx.from);
    defer gpa.free(fx.to);

    // Before the fix: `exists_without_overwrite`, the put-back's own EEXIST swallowed, and the old
    // `to` left as a `dst.wbtomb-*` that nothing named.
    const outcome = try mvWith(io, gpa, env.home, .{ .from = fx.from, .to = fx.to, .overwrite = true }, .{
        .primary_rename = renameAfterToRecreated,
    });
    defer freeOk(gpa, outcome);
    const dst_tomb = try onlyEntryWithPrefix(io, gpa, env.root_b, "dst.wbtomb-", false);
    defer gpa.free(dst_tomb);
    try expectResidue(outcome, .raced_with_residue, "to", &.{ fx.to, dst_tomb, "another writer" });

    // The refusal's claims are true: nothing moved -- the source is whole under its own name -- the
    // old `to` survives, whole, under the named tombstone, and the other writer's entry is `to`.
    try expectTombTestTreeComplete(io, gpa, fx.from);
    try expectOldTo(io, gpa, dst_tomb);
    try expectOtherWriterEntry(io, gpa, fx.to);
    try expectNoStagingDebris(io, env.root_a);
    // The tombstone is the ONLY residue.
    try Io.Dir.cwd().deleteTree(io, dst_tomb);
    try expectNoStagingDebris(io, env.root_b);
}

test "fs_mv: an overwrite whose move hits a recreated `to` that is gone again by the put-back refuses as exists_without_overwrite, with the old `to` restored and no residue (01M2K2SDZ paired positive)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);
    const fx = try makeMvOverwriteFixture(io, gpa, &env);
    defer gpa.free(fx.from);
    defer gpa.free(fx.to);

    const outcome = try mvWith(io, gpa, env.home, .{ .from = fx.from, .to = fx.to, .overwrite = true }, .{
        .primary_rename = renameAfterToRecreatedThenRemoved,
    });
    defer freeOk(gpa, outcome);
    try expectRefused(outcome, .exists_without_overwrite);
    try expectOldTo(io, gpa, fx.to);
    try expectTombTestTreeComplete(io, gpa, fx.from);
    try expectNoStagingDebris(io, env.root_a);
    try expectNoStagingDebris(io, env.root_b);
}

test "fs_cp: a recursive overwrite whose install fails and whose put-back of the old `to` then fails with AccessDenied refuses as rollback_failed_with_residue naming the error and the kept tombstone, which still holds the old `to` (01M2K32NH)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);
    const fx = try makeCpOverwriteFixture(io, gpa, &env);
    defer gpa.free(fx.from);
    defer gpa.free(fx.to);

    // Before the fix: the put-back's AccessDenied swallowed, a bare `error.InputOutput` returned, and
    // the old `to` left as a `dst.wbtomb-*` that nothing named.
    const outcome = try cpWith(io, gpa, env.home, .{ .from = fx.from, .to = fx.to, .recursive = true, .overwrite = true }, .{
        .install_rename = renameFailingInputOutput,
        .put_back_rename = renameFailingAccessDenied,
    });
    defer freeOk(gpa, outcome);
    const dst_tomb = try onlyEntryWithPrefix(io, gpa, env.root_b, "dst.wbtomb-", false);
    defer gpa.free(dst_tomb);
    try expectRollbackFailed(outcome, "copy", dst_tomb);

    // The refusal's claims are true: the copy did not happen -- `to` is free, nothing was installed
    // -- and the old `to` survives, whole, under the named tombstone; the source is untouched.
    try testing.expect(!try existsNoFollow(io, fx.to));
    try expectOldTo(io, gpa, dst_tomb);
    try expectTombTestTreeComplete(io, gpa, fx.from);
    // The tombstone is the ONLY residue: once it is removed, no staged copy remains either.
    try Io.Dir.cwd().deleteTree(io, dst_tomb);
    try expectNoStagingDebris(io, env.root_b);
}

test "fs_mv: an overwrite whose move fails and whose put-back of the old `to` then fails with AccessDenied refuses as rollback_failed_with_residue naming the error and the kept tombstone, which still holds the old `to` (01M2K32NH)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);
    const fx = try makeMvOverwriteFixture(io, gpa, &env);
    defer gpa.free(fx.from);
    defer gpa.free(fx.to);

    // Before the fix: the put-back's AccessDenied swallowed, a bare `error.InputOutput` returned, and
    // the old `to` left as a `dst.wbtomb-*` that nothing named.
    const outcome = try mvWith(io, gpa, env.home, .{ .from = fx.from, .to = fx.to, .overwrite = true }, .{
        .primary_rename = renameFailingInputOutput,
        .put_back_rename = renameFailingAccessDenied,
    });
    defer freeOk(gpa, outcome);
    const dst_tomb = try onlyEntryWithPrefix(io, gpa, env.root_b, "dst.wbtomb-", false);
    defer gpa.free(dst_tomb);
    try expectRollbackFailed(outcome, "move", dst_tomb);

    // The refusal's claims are true: nothing moved -- the source is whole under its own name and `to`
    // is free -- and the old `to` survives, whole, under the named tombstone.
    try expectTombTestTreeComplete(io, gpa, fx.from);
    try testing.expect(!try existsNoFollow(io, fx.to));
    try expectOldTo(io, gpa, dst_tomb);
    try expectNoStagingDebris(io, env.root_a);
    // The tombstone is the ONLY residue.
    try Io.Dir.cwd().deleteTree(io, dst_tomb);
    try expectNoStagingDebris(io, env.root_b);
}

test "fs_mv: overwrite replaces across DIFFERENT kinds -- a directory replacing a file, and a file replacing a non-empty directory (review finding 20: plain rename() cannot do either)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    {
        const src_dir = try Io.Dir.path.join(gpa, &.{ env.root_a, "srcdir" });
        defer gpa.free(src_dir);
        try Io.Dir.createDirAbsolute(io, src_dir, .default_dir);
        const inner = try Io.Dir.path.join(gpa, &.{ src_dir, "x.txt" });
        defer gpa.free(inner);
        try touchFile(io, inner);

        const to = try Io.Dir.path.join(gpa, &.{ env.root_b, "target1" });
        defer gpa.free(to);
        try touchFile(io, to); // an existing FILE at `to`

        const outcome = try mv(io, gpa, env.home, .{ .from = src_dir, .to = to, .overwrite = true });
        switch (outcome) {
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
        try testing.expect(!try existsNoFollow(io, src_dir));
        const moved_inner = try Io.Dir.path.join(gpa, &.{ to, "x.txt" });
        defer gpa.free(moved_inner);
        try testing.expect(try existsNoFollow(io, moved_inner));
    }

    {
        const src_file = try Io.Dir.path.join(gpa, &.{ env.root_a, "src2.txt" });
        defer gpa.free(src_file);
        try touchFile(io, src_file);

        const to_dir = try Io.Dir.path.join(gpa, &.{ env.root_b, "target2" });
        defer gpa.free(to_dir);
        try Io.Dir.createDirAbsolute(io, to_dir, .default_dir);
        const inner2 = try Io.Dir.path.join(gpa, &.{ to_dir, "y.txt" });
        defer gpa.free(inner2);
        try touchFile(io, inner2); // a NON-EMPTY directory at `to`

        const outcome = try mv(io, gpa, env.home, .{ .from = src_file, .to = to_dir, .overwrite = true });
        switch (outcome) {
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
        try testing.expect(!try existsNoFollow(io, src_file));
        const st = try Io.Dir.cwd().statFile(io, to_dir, .{ .follow_symlinks = false });
        try testing.expect(st.kind == .file); // `to_dir` is now the moved FILE, not a directory
    }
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
            "a missing intermediate directory without `parents`",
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
            "a missing path",
            "a non-empty directory without `recursive`",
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
            "a `to` that is a scratch root itself",
            "a `from` and `to` that are the same path or one inside the other, a `from` symlink judged by where it points",
            "an existing `to` without `overwrite`",
            "a missing `from`",
            "a directory `from` without `recursive`",
            "a `from` that is, or contains, a FIFO, device node or socket",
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
            "a `from` or `to` that is a scratch root itself",
            "a `from` and `to` that are the same path or one inside the other",
            "an existing `to` without `overwrite`",
            "a missing `from`",
            "a cross-filesystem move of a tree containing a FIFO, device node or socket",
            "a move that committed but whose cleanup failed, with `detail` naming the destination and each leftover path",
        },
    },
};

test "tool_table: field names and requiredness match each verb's actual Args struct (review finding 24 -- tool_table hand-copies the Args structs with no test comparing them)" {
    const Case = struct { name: []const u8, Args: type };
    const cases = [_]Case{
        .{ .name = "fs_mkdir", .Args = MkdirArgs },
        .{ .name = "fs_rm", .Args = RmArgs },
        .{ .name = "fs_cp", .Args = CpArgs },
        .{ .name = "fs_mv", .Args = MvArgs },
    };
    inline for (cases) |case| {
        var spec: ?ToolSpec = null;
        for (tool_table) |s| {
            if (std.mem.eql(u8, s.name, case.name)) spec = s;
        }
        const found = spec orelse return error.ToolNotFoundInTable;
        const struct_info = @typeInfo(case.Args).@"struct";
        try testing.expectEqual(struct_info.field_names.len, found.fields.len);
        inline for (struct_info.field_names, struct_info.field_attrs, found.fields) |sf_name, sf_attrs, tf| {
            try testing.expectEqualStrings(sf_name, tf.name);
            // A field with a default value in the real Args struct is optional over MCP; one with
            // none is required -- `edt_*`'s own rule (docs/server.md "edt": "a field without a
            // default is required"), applied here so a new struct field can't silently drift from
            // `tool_table`'s hand-copied `required` flag.
            const has_default = sf_attrs.default_value_ptr != null;
            try testing.expectEqual(!has_default, tf.required);
        }
    }
}

test "tool_table: one entry per scratch-fs verb, matching docs/server.md's table" {
    try testing.expectEqual(@as(usize, 4), tool_table.len);
    const names = [_][]const u8{ "fs_mkdir", "fs_rm", "fs_cp", "fs_mv" };
    for (tool_table, names) |spec, name| {
        try testing.expectEqualStrings(name, spec.name);
        try testing.expect(spec.description.len > 0);
        try testing.expect(spec.fields.len > 0);
    }
}

// `config` is now a NAMED module dependency (01M2G69M9: scratch_config.zig migrated into the
// unified `config` module), not a relative sibling file -- its own tests run once, in `config`'s own
// test binary (build.zig's `config_test` step), and are never pulled into this one. No forcer needed
// here any more (contrast `edt.zig`'s own root, which still pulls in `edit.zig`/`rx.zig`'s tests
// because THOSE remain relative sibling files within the same module).
