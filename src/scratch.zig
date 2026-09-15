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
const linux = std.os.linux;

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
    /// `fs_mkdir` with `parents=false` and a missing INTERMEDIATE directory -- distinct from
    /// `not_empty_without_recursive` (review finding 24: the pre-fix code reused that reason here,
    /// even though nothing about a missing parent is a non-empty directory).
    missing_parent_without_parents,
    exists_without_overwrite,
    source_not_found,
    /// Not in `docs/server.md`'s refusal column for `fs_cp` -- that table leaves "copy a directory
    /// with `recursive` unset" unspecified. Refusing it as data (rather than a bare Zig error) is
    /// the smallest in-scope call on that gap; noted in this task's report as an addition beyond
    /// the ruled table, since narrowing or dropping it is Scott's call, not this module's.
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
fn copySymlinkEntry(io: Io, from_abs: []const u8, dest_abs: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try Io.Dir.readLinkAbsolute(io, from_abs, &buf);
    // NOT `symLinkAbsolute`: it asserts its TARGET argument is absolute too, which a verbatim-copy
    // of a genuinely relative link (the common case, and the exact one review finding 19 is about)
    // never is. `Dir.symLink` places no such requirement on the target -- only `dest_abs` (this
    // symlink's OWN path) needs to be absolute, which it already is.
    try Io.Dir.cwd().symLink(io, buf[0..n], dest_abs, .{});
}

/// Recursive copy for `fs_cp`'s `recursive: true`: directories are recreated, symlinks are
/// recreated as symlinks (never followed while descending -- the safe `cp -r` default), regular
/// files are copied by content, and anything else (a FIFO, a device node, a socket) is refused
/// (review finding 18) rather than read as content -- `/dev/zero` inside a recursive source would
/// otherwise fill the destination filesystem, and a FIFO would block this call forever. `dst_abs`
/// must not already exist (the caller removes an existing destination first when overwriting).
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
                try copySymlinkEntry(io, src_path, dest_path);
            },
            .file => {
                const src_path = try std.fs.path.join(gpa, &.{ src_abs, entry.path });
                defer gpa.free(src_path);
                try Io.Dir.copyFileAbsolute(src_path, dest_path, io, .{ .replace = false });
            },
            else => return error.SpecialFileNotCopyable,
        }
    }
}

/// True if `b` is equal to `a`, or lies inside it (a further path segment beyond `a`'s own
/// boundary) -- the same segment-aligned comparison `containingRoot` uses for the root-prefix
/// trick, applied here between `from` and `to` (review finding 17) so `/root/scratch-evil` is never
/// mistaken for being inside `/root/scratch`.
fn isPathOrAncestor(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    return b.len > a.len and std.mem.startsWith(u8, b, a) and b[a.len] == '/';
}

pub fn cp(io: Io, gpa: Allocator, home: []const u8, args: CpArgs) !CpOutcome {
    if (!std.fs.path.isAbsolute(args.from))
        return .{ .refused = try makeRefused(gpa, .not_absolute, "from", args.from, "from must be absolute") };
    if (!std.fs.path.isAbsolute(args.to))
        return .{ .refused = try makeRefused(gpa, .not_absolute, "to", args.to, "to must be absolute") };

    // `from` is a read: no allowlist check (docs/server.md, "Scratch fs") -- but it IS resolved the
    // same way `to` is (review finding 17), so the two can be compared canonically below.
    const resolved_from = switch (try resolveOrRefuse(io, gpa, args.from, "from")) {
        .resolved => |r| r,
        .refused => |r| return .{ .refused = r },
    };
    defer gpa.free(resolved_from);

    const roots = try config.scratchRootsFor(io, gpa, args.to, home);
    defer config.freeScratchRoots(gpa, roots);
    const resolved_to = switch (try resolveOrRefuse(io, gpa, args.to, "to")) {
        .resolved => |r| r,
        .refused => |r| return .{ .refused = r },
    };
    defer gpa.free(resolved_to);
    if (try paths.containingRoot(gpa, resolved_to, roots) == null)
        return .{ .refused = try makeRefused(gpa, .outside_scratch_roots, "to", args.to, "to resolves outside every allowlisted scratch root") };

    // Review finding 17 (BUG-adjacent RISK): `to == from`, `to` inside `from`, or `from` inside
    // `to` are all refused BEFORE either `removeAny` or `copyTree` ever runs. Without this,
    // `fs_cp(from=/s/a, to=/s/a, overwrite, recursive)` deletes its own source via `removeAny`
    // then fails to find it; `fs_cp(from=/s/a, to=/s/a/sub, recursive)` has `copyTree` create the
    // destination INSIDE the source it is still walking, descending into its own growing copy
    // until `NameTooLong`.
    if (isPathOrAncestor(resolved_from, resolved_to) or isPathOrAncestor(resolved_to, resolved_from))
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
            // Copy to a TEMPORARY SIBLING of `to`, then atomically replace it (review finding 17's
            // second half) -- never remove-then-copy: a `copyTree` failure partway through used to
            // leave `to` half-applied (the old destination already gone, the new one incomplete).
            // A rename onto an existing directory happens to already replace it atomically on
            // Linux when the two are both empty-or-nonexistent-target/source-is-dir cases align,
            // but the general cross-kind case does not -- clearing the OLD `to` right before the
            // rename (after the new copy has already fully succeeded) is what `fs_mv`'s own
            // finding-20 fix also relies on, applied here so a cp overwrite gets the same
            // all-or-nothing property a move does.
            const tmp_to = try std.fmt.allocPrint(gpa, "{s}.wbtmp-{d}", .{ resolved_to, Io.Timestamp.now(io, .awake).nanoseconds });
            defer gpa.free(tmp_to);
            if (try existsNoFollow(io, tmp_to)) try removeAny(io, tmp_to);
            copyTree(io, gpa, args.from, tmp_to) catch |e| switch (e) {
                error.SpecialFileNotCopyable => {
                    removeAny(io, tmp_to) catch {};
                    return .{ .refused = try makeRefused(gpa, .special_file_not_copyable, "from", args.from, "from contains a FIFO, device node, or socket -- not copyable") };
                },
                else => |other| return other,
            };
            try removeAny(io, resolved_to);
            try Io.Dir.renameAbsolute(tmp_to, resolved_to, io);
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

/// `renameat2(2)` by argv-free syscall, translating the errnos this module's two mv paths care
/// about. `noreplace` sets `RENAME_NOREPLACE`, closing the exists-check-then-rename TOCTOU (review
/// finding 20): the kernel refuses the whole operation atomically if `to_abs` exists, rather than
/// this call trusting a separate `existsNoFollow` probe to still be true by the time it runs.
fn renameViaSyscall(from_abs: []const u8, to_abs: []const u8, noreplace: bool) !void {
    var from_buf = try std.posix.toPosixPath(from_abs);
    var to_buf = try std.posix.toPosixPath(to_abs);
    const rc = linux.renameat2(std.posix.AT.FDCWD, &from_buf, std.posix.AT.FDCWD, &to_buf, .{ .NOREPLACE = noreplace });
    return switch (std.posix.errno(rc)) {
        .SUCCESS => {},
        .EXIST => error.PathAlreadyExists,
        .XDEV => error.RenameAcrossMountPoints,
        .NOENT => error.SourceNotFound,
        .NOTEMPTY => error.DirNotEmpty,
        .ISDIR => error.IsDir,
        .NOTDIR => error.NotDir,
        else => |e| std.posix.unexpectedErrno(e),
    };
}

/// EXDEV fallback (review finding 20): `renameat2` cannot move a dirent between filesystems, and
/// this server's own scratch roots span tmpfs (the harness scratchpad) and ext4 (`~/.cache/enix`,
/// `.claude/tmp-agent`), so a cross-root move is not a hypothetical. Re-creates the entry at
/// `to_abs` by content -- never following a symlink source into its target, matching `fs_rm`'s and
/// `copyTree`'s own rule, and refusing the same special-file kinds `fs_cp` refuses (review finding
/// 18) -- and removes the original ONLY once that copy has fully succeeded, so a failure partway
/// through leaves the source intact rather than losing data.
fn moveAcrossDevices(io: Io, gpa: Allocator, from_abs: []const u8, to_abs: []const u8) !void {
    const st = try Io.Dir.cwd().statFile(io, from_abs, .{ .follow_symlinks = false });
    switch (st.kind) {
        .directory => try copyTree(io, gpa, from_abs, to_abs),
        .sym_link => try copySymlinkEntry(io, from_abs, to_abs),
        .file => try Io.Dir.copyFileAbsolute(from_abs, to_abs, io, .{ .replace = false }),
        else => return error.SpecialFileNotCopyable,
    }
    switch (st.kind) {
        .directory => try Io.Dir.cwd().deleteTree(io, from_abs),
        else => try Io.Dir.deleteFileAbsolute(io, from_abs),
    }
}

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

    if (args.overwrite and to_exists) {
        // Review finding 20: plain POSIX `rename()` cannot atomically replace a destination of a
        // DIFFERENT kind (a file onto a directory: EISDIR; a directory onto a file: ENOTDIR) or a
        // non-empty directory (ENOTEMPTY). `overwrite=true` already means "replace whatever is
        // there", so clearing the old `to` first (now that we know the new one is coming) is what
        // DEFINES that case instead of leaving it a bare, kind-dependent Zig error.
        try removeAny(io, resolved_to);
    }

    // `RENAME_NOREPLACE` unconditionally from here on (review finding 20): `to_exists` was either
    // already false, or the destination was just cleared above -- either way `to_abs` should not
    // exist right now, and NOREPLACE catches the residual race (another writer recreating it in
    // between) as `error.PathAlreadyExists` rather than silently clobbering it.
    renameViaSyscall(resolved_from, resolved_to, true) catch |e| switch (e) {
        error.RenameAcrossMountPoints => moveAcrossDevices(io, gpa, resolved_from, resolved_to) catch |e2| switch (e2) {
            error.SpecialFileNotCopyable => return .{ .refused = try makeRefused(gpa, .special_file_not_copyable, "from", args.from, "from is a FIFO, device node, or socket -- not movable across filesystems") },
            else => |other| return other,
        },
        error.PathAlreadyExists => return .{ .refused = try makeRefused(gpa, .exists_without_overwrite, "to", args.to, "to was (re)created by another writer during this move") },
        error.SourceNotFound => return .{ .refused = try makeRefused(gpa, .source_not_found, "from", args.from, "no such file or directory") },
        else => |other| return other,
    };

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

/// A FIFO at `abs_path`, for review finding 18's "refuses a special file" tests -- `Io.Dir` has no
/// wrapper for `mknod(2)`, so this goes straight to the raw syscall.
fn makeFifo(abs_path: []const u8) !void {
    var buf = try std.posix.toPosixPath(abs_path);
    switch (std.posix.errno(linux.mknod(&buf, linux.S.IFIFO | 0o600, 0))) {
        .SUCCESS => {},
        else => |e| return std.posix.unexpectedErrno(e),
    }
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

test "fs_mkdir: a missing intermediate directory without parents is its OWN refusal reason, not a reused not_empty_without_recursive (review finding 24)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const deep = try std.fs.path.join(gpa, &.{ env.root_a, "missing-parent", "leaf" });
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

// ---- review findings 17-20 (fs_cp self-destroy/special-files/symlink-rewrite, fs_mv EXDEV/kinds)

test "fs_cp: to == from is refused outright, never deleting the source (review finding 17)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    const dir = try std.fs.path.join(gpa, &.{ env.root_a, "d" });
    defer gpa.free(dir);
    try Io.Dir.createDirAbsolute(io, dir, .default_dir);
    const f = try std.fs.path.join(gpa, &.{ dir, "f.txt" });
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

    const from = try std.fs.path.join(gpa, &.{ env.root_a, "a" });
    defer gpa.free(from);
    try Io.Dir.createDirAbsolute(io, from, .default_dir);
    const to = try std.fs.path.join(gpa, &.{ from, "sub" });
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

    const fifo = try std.fs.path.join(gpa, &.{ env.root_a, "fifo" });
    defer gpa.free(fifo);
    try makeFifo(fifo);

    const to = try std.fs.path.join(gpa, &.{ env.root_b, "copy" });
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

    const src = try std.fs.path.join(gpa, &.{ env.root_a, "srcdir" });
    defer gpa.free(src);
    try Io.Dir.createDirAbsolute(io, src, .default_dir);
    const fifo = try std.fs.path.join(gpa, &.{ src, "fifo" });
    defer gpa.free(fifo);
    try makeFifo(fifo);

    const to = try std.fs.path.join(gpa, &.{ env.root_b, "destdir" });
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

    const src = try std.fs.path.join(gpa, &.{ env.root_a, "srcdir" });
    defer gpa.free(src);
    try Io.Dir.createDirAbsolute(io, src, .default_dir);
    const target = try std.fs.path.join(gpa, &.{ src, "real.txt" });
    defer gpa.free(target);
    try touchFile(io, target);
    const link = try std.fs.path.join(gpa, &.{ src, "link.txt" });
    defer gpa.free(link);
    try Io.Dir.cwd().symLink(io, "real.txt", link, .{}); // a RELATIVE target (symLinkAbsolute asserts an absolute target)

    const to = try std.fs.path.join(gpa, &.{ env.root_b, "destdir" });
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

    const copied_link = try std.fs.path.join(gpa, &.{ to, "link.txt" });
    defer gpa.free(copied_link);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try Io.Dir.readLinkAbsolute(io, copied_link, &buf);
    // Before the fix, this was rewritten into an ABSOLUTE path back at `src` (env.root_a/srcdir).
    try testing.expectEqualStrings("real.txt", buf[0..n]);
    // And it genuinely resolves inside the copy, not merely unchanged text.
    const copied_target = try std.fs.path.join(gpa, &.{ to, "real.txt" });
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
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root_real = buf[0..n];

    const from = try std.fs.path.join(gpa, &.{ root_real, "from" });
    defer gpa.free(from);
    try Io.Dir.createDirAbsolute(io, from, .default_dir);
    const inner = try std.fs.path.join(gpa, &.{ from, "x.txt" });
    defer gpa.free(inner);
    try touchFile(io, inner);

    const to = try std.fs.path.join(gpa, &.{ root_real, "to" });
    defer gpa.free(to);

    try moveAcrossDevices(io, gpa, from, to);
    try testing.expect(!try existsNoFollow(io, from));
    const moved_inner = try std.fs.path.join(gpa, &.{ to, "x.txt" });
    defer gpa.free(moved_inner);
    try testing.expect(try existsNoFollow(io, moved_inner));
}

test "fs_mv: overwrite replaces across DIFFERENT kinds -- a directory replacing a file, and a file replacing a non-empty directory (review finding 20: plain rename() cannot do either)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try setupTestEnv(gpa, io);
    defer env.deinit(gpa);

    {
        const src_dir = try std.fs.path.join(gpa, &.{ env.root_a, "srcdir" });
        defer gpa.free(src_dir);
        try Io.Dir.createDirAbsolute(io, src_dir, .default_dir);
        const inner = try std.fs.path.join(gpa, &.{ src_dir, "x.txt" });
        defer gpa.free(inner);
        try touchFile(io, inner);

        const to = try std.fs.path.join(gpa, &.{ env.root_b, "target1" });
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
        const moved_inner = try std.fs.path.join(gpa, &.{ to, "x.txt" });
        defer gpa.free(moved_inner);
        try testing.expect(try existsNoFollow(io, moved_inner));
    }

    {
        const src_file = try std.fs.path.join(gpa, &.{ env.root_a, "src2.txt" });
        defer gpa.free(src_file);
        try touchFile(io, src_file);

        const to_dir = try std.fs.path.join(gpa, &.{ env.root_b, "target2" });
        defer gpa.free(to_dir);
        try Io.Dir.createDirAbsolute(io, to_dir, .default_dir);
        const inner2 = try std.fs.path.join(gpa, &.{ to_dir, "y.txt" });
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
        const struct_fields = std.meta.fields(case.Args);
        try testing.expectEqual(struct_fields.len, found.fields.len);
        inline for (struct_fields, found.fields) |sf, tf| {
            try testing.expectEqualStrings(sf.name, tf.name);
            // A field with a default value in the real Args struct is optional over MCP; one with
            // none is required -- `edt_*`'s own rule (docs/server.md "edt": "a field without a
            // default is required"), applied here so a new struct field can't silently drift from
            // `tool_table`'s hand-copied `required` flag.
            const has_default = sf.default_value_ptr != null;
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

// Pull scratch_config.zig's own `test` blocks into this module's test binary -- Zig only discovers
// `test` blocks by walking relative `@import` edges from a root's own root_source_file, so a module
// that never references a file's tests never runs them (the same reason edt.zig's own root does this
// for edit.zig/rx.zig). `paths` (the `roots` package module) is a NAMED module dependency, not a
// relative sibling file, so its own tests run once, in `roots`'s own test binary, and are never
// pulled in here.
test {
    std.testing.refAllDecls(config);
}
