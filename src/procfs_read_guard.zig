// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The procfs-read guard (Enix 01M2K666T): no `.zig` file under `src/` reads a `/proc` pseudo-file
//! through a STAT-SIZED whole-file read. A port of Enix's `scripts/procfs-read-guard.py` (01M2K49AR)
//! into `zig build test`, since workbench has no scripts tree; the scan rules are that script's.
//!
//! procfs reports st_size 0 for every pseudo-file whatever its content. Zig's
//! `Io.Dir.readFileAlloc` / `readFileAllocOptions` read through a positional `File.Reader`, whose
//! `allocRemaining` trusts that size, so the read SUCCEEDS and returns an EMPTY slice. Measured on
//! 0.16 (Enix finding-20260915110938): `readFileAlloc`, `readFileAllocOptions` and `openFile` +
//! `.reader` + `allocRemaining` all read 0 bytes of `/proc/self/stat`; `readFile` into a caller
//! buffer read 298. Unchanged in 0.17.1 (measured 2026-12-02: `readFileAlloc` 0 bytes, `readFile` 297).
//! It bit `git_tools.zig` twice: `buildEnv` handed every git child an empty inherited environment,
//! and the `processGone` test helper never saw a zombie.
//!
//! A HIT, per file, with `//` comments and string CONTENTS masked out of the code (so neither can
//! match) and block scope tracked by brace depth (a name is visible from its declaration until its
//! enclosing block closes):
//!   (1) a `readFileAlloc(` / `readFileAllocOptions(` call whose argument list holds a /proc path;
//!   (2) `NAME.reader(` where NAME was declared from `openFile(`/`openFileAbsolute(` of a /proc path
//!       (the positional reader; `readerStreaming(` is the fix and never matches).
//! A "/proc path" is a string literal whose content starts with `/proc/`, bare, inside a format
//! string or `++`-concatenated, or a name declared (`const`/`var`, in scope) from an expression
//! containing one. `readFile(` is not a hit: it fills a caller buffer, measured correct above.
//!
//! False negatives, stated rather than implied covered: a path handed in as a parameter, built by a
//! helper function, read relative to an opened `/proc` Dir, or reached through a struct field.
//!
//! No allowlist: Enix's script carries one for its own tree; workbench's `src/` has no excused hit.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");

const proc_prefix = "/proc/";

/// Named in every failure: what to write instead.
pub const blessed =
    "procfs reports st_size 0, so a stat-sized read returns an EMPTY slice with no error. Read it " ++
    "STREAMED: `proc.readWholeFile` / `proc.readWholeFileBounded`, or " ++
    "`file.readerStreaming(io, &buf)` + `.interface.allocRemaining(gpa, limit)`.";

pub const Kind = enum { read_file_alloc, read_file_alloc_options, positional_reader };

pub const Hit = struct {
    line: usize,
    kind: Kind,
    /// The file variable a positional reader was taken from (a slice of the scanned text); empty
    /// for a call hit.
    name: []const u8 = "",
};

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// The end of the word run starting at `pos`, or null when `pos` does not start one.
fn wordAt(code: []const u8, pos: usize) ?usize {
    if (pos >= code.len or !isWord(code[pos])) return null;
    if (pos > 0 and isWord(code[pos - 1])) return null;
    var e = pos;
    while (e < code.len and isWord(code[e])) e += 1;
    return e;
}

fn skipSpace(code: []const u8, pos: usize) usize {
    var p = pos;
    while (p < code.len and std.ascii.isWhitespace(code[p])) p += 1;
    return p;
}

/// `code` is `text` with comment text and string/char CONTENTS blanked to spaces (offsets and
/// newlines preserved); `proc_starts` holds the offset of every string literal whose content starts
/// with `/proc/`.
const Masked = struct {
    code: []u8,
    proc_starts: []usize,

    fn deinit(self: Masked, gpa: Allocator) void {
        gpa.free(self.code);
        gpa.free(self.proc_starts);
    }
};

fn mask(gpa: Allocator, text: []const u8) !Masked {
    const out = try gpa.dupe(u8, text);
    errdefer gpa.free(out);
    var starts: std.ArrayList(usize) = .empty;
    errdefer starts.deinit(gpa);

    const blank = struct {
        fn f(o: []u8, a: usize, b: usize) void {
            for (o[a..b]) |*ch| {
                if (ch.* != '\n') ch.* = ' ';
            }
        }
    }.f;

    const n = text.len;
    var i: usize = 0;
    while (i < n) {
        const c = text[i];
        if (std.mem.startsWith(u8, text[i..], "//")) {
            const j = std.mem.findScalarPos(u8, text, i, '\n') orelse n;
            blank(out, i, j);
            i = j;
        } else if (std.mem.startsWith(u8, text[i..], "\\\\")) { // a multiline string literal line
            const j = std.mem.findScalarPos(u8, text, i, '\n') orelse n;
            if (std.mem.startsWith(u8, text[i + 2 .. j], proc_prefix)) try starts.append(gpa, i);
            blank(out, i, j);
            i = j;
        } else if (c == '"' or c == '\'') {
            var j = i + 1;
            while (j < n and text[j] != c and text[j] != '\n') j += if (text[j] == '\\') 2 else 1;
            j = @min(j, n);
            if (c == '"' and std.mem.startsWith(u8, text[i + 1 .. j], proc_prefix)) try starts.append(gpa, i);
            blank(out, i + 1, j);
            i = j + 1;
        } else {
            i += 1;
        }
    }
    return .{ .code = out, .proc_starts = try starts.toOwnedSlice(gpa) };
}

/// Index of the bracket closing the `(` at `open_idx` (the code is masked, so no string holds one).
fn matchingClose(code: []const u8, open_idx: usize) usize {
    var depth: isize = 0;
    for (code[open_idx..], open_idx..) |ch, k| switch (ch) {
        '(', '[', '{' => depth += 1,
        ')', ']', '}' => {
            depth -= 1;
            if (depth == 0) return k;
        },
        else => {},
    };
    return code.len;
}

/// Index of the `;` ending the declaration whose right-hand side starts at `start`.
fn statementEnd(code: []const u8, start: usize) usize {
    var depth: isize = 0;
    for (code[start..], start..) |ch, k| switch (ch) {
        '(', '[', '{' => depth += 1,
        ')', ']', '}' => depth -= 1,
        ';' => if (depth <= 0) return k,
        else => {},
    };
    return code.len;
}

/// `word ws* (` at a word start: the offset of the `(`, or null.
fn callParen(code: []const u8, pos: usize, names: []const []const u8) ?usize {
    const e = wordAt(code, pos) orelse return null;
    for (names) |nm| if (std.mem.eql(u8, code[pos..e], nm)) {
        const p = skipSpace(code, e);
        return if (p < code.len and code[p] == '(') p else null;
    };
    return null;
}

const Event = struct {
    off: usize,
    order: u2,
    what: union(enum) {
        open,
        close,
        /// name, rhs start, rhs end
        decl: struct { name: []const u8, a: usize, b: usize },
        call: struct { kind: Kind, paren: usize, close: usize },
        reader: []const u8,
    },

    fn lessThan(_: void, x: Event, y: Event) bool {
        return x.off < y.off or (x.off == y.off and x.order < y.order);
    }
};

/// `(const|var) ws+ NAME ws* (: [^=;]*)? = (not =)` at `pos`: the name and the offset after `=`.
fn declAt(code: []const u8, pos: usize) ?struct { name: []const u8, end: usize } {
    const e = wordAt(code, pos) orelse return null;
    const kw = code[pos..e];
    if (!std.mem.eql(u8, kw, "const") and !std.mem.eql(u8, kw, "var")) return null;
    if (e >= code.len or !std.ascii.isWhitespace(code[e])) return null;
    const ns = skipSpace(code, e);
    if (ns >= code.len or !(std.ascii.isAlphabetic(code[ns]) or code[ns] == '_')) return null;
    var ne = ns;
    while (ne < code.len and isWord(code[ne])) ne += 1;
    var p = skipSpace(code, ne);
    if (p < code.len and code[p] == ':') {
        p += 1;
        while (p < code.len and code[p] != '=' and code[p] != ';') p += 1;
    }
    if (p >= code.len or code[p] != '=') return null;
    if (p + 1 < code.len and code[p + 1] == '=') return null;
    return .{ .name = code[ns..ne], .end = p + 1 };
}

const Scope = std.StringHashMapUnmanaged(usize);

fn hasProc(code: []const u8, proc_starts: []const usize, a: usize, b: usize, paths: *const Scope) bool {
    for (proc_starts) |s| if (a <= s and s < b) return true;
    const seg = code[a..@max(a, b)];
    var i: usize = 0;
    while (i < seg.len) {
        if (!isWord(seg[i])) {
            i += 1;
            continue;
        }
        var e = i;
        while (e < seg.len and isWord(seg[e])) e += 1;
        if (paths.contains(seg[i..e])) return true;
        i = e;
    }
    return false;
}

fn dropDeeper(gpa: Allocator, scope: *Scope, depth: usize) !void {
    var doomed: std.ArrayList([]const u8) = .empty;
    defer doomed.deinit(gpa);
    var it = scope.iterator();
    while (it.next()) |kv| if (kv.value_ptr.* > depth) try doomed.append(gpa, kv.key_ptr.*);
    for (doomed.items) |k| _ = scope.remove(k);
}

/// Every stat-sized read of a /proc path in `text`, in source order. Caller frees the slice.
pub fn scan(gpa: Allocator, text: []const u8) ![]Hit {
    var hits: std.ArrayList(Hit) = .empty;
    errdefer hits.deinit(gpa);
    // Every hit needs a `/proc/` literal, so a file without the text cannot hit.
    if (std.mem.find(u8, text, proc_prefix) == null) return hits.toOwnedSlice(gpa);

    const m = try mask(gpa, text);
    defer m.deinit(gpa);
    const code = m.code;

    var events: std.ArrayList(Event) = .empty;
    defer events.deinit(gpa);
    var decl_resume: usize = 0; // declaration matches never overlap, as with a regex finditer
    for (code, 0..) |ch, k| {
        switch (ch) {
            '{' => try events.append(gpa, .{ .off = k, .order = 0, .what = .open }),
            '}' => try events.append(gpa, .{ .off = k, .order = 0, .what = .close }),
            else => {},
        }
        if (wordAt(code, k) == null) continue;
        if (k >= decl_resume) if (declAt(code, k)) |d| {
            try events.append(gpa, .{ .off = k, .order = 1, .what = .{ .decl = .{ .name = d.name, .a = d.end, .b = statementEnd(code, d.end) } } });
            decl_resume = d.end;
        };
        if (callParen(code, k, &.{"readFileAlloc"})) |paren| {
            try events.append(gpa, .{ .off = k, .order = 2, .what = .{ .call = .{ .kind = .read_file_alloc, .paren = paren, .close = matchingClose(code, paren) } } });
        } else if (callParen(code, k, &.{"readFileAllocOptions"})) |paren| {
            try events.append(gpa, .{ .off = k, .order = 2, .what = .{ .call = .{ .kind = .read_file_alloc_options, .paren = paren, .close = matchingClose(code, paren) } } });
        }
        // NAME.reader ws* (   -- NAME starts with a letter or `_`.
        if (std.ascii.isAlphabetic(code[k]) or code[k] == '_') {
            const e = wordAt(code, k).?;
            if (std.mem.startsWith(u8, code[e..], ".reader")) {
                const p = skipSpace(code, e + ".reader".len);
                if (p < code.len and code[p] == '(')
                    try events.append(gpa, .{ .off = k, .order = 2, .what = .{ .reader = text[k..e] } }); // `text`, which outlives the masked copy; an identifier is never masked
            }
        }
    }
    std.sort.block(Event, events.items, {}, Event.lessThan);

    var depth: usize = 0;
    var paths: Scope = .empty;
    defer paths.deinit(gpa);
    var files: Scope = .empty;
    defer files.deinit(gpa);
    for (events.items) |ev| switch (ev.what) {
        .open => depth += 1,
        .close => {
            depth -|= 1;
            try dropDeeper(gpa, &paths, depth);
            try dropDeeper(gpa, &files, depth);
        },
        .decl => |d| {
            var lit = false;
            for (m.proc_starts) |s| {
                if (d.a <= s and s < d.b) lit = true;
            }
            if (lit) try paths.put(gpa, d.name, depth) else _ = paths.remove(d.name);
            _ = files.remove(d.name);
            var k = d.a;
            while (k < d.b) : (k += 1) {
                const paren = callParen(code, k, &.{ "openFile", "openFileAbsolute" }) orelse continue;
                if (hasProc(code, m.proc_starts, paren + 1, matchingClose(code, paren), &paths)) try files.put(gpa, d.name, depth);
            }
        },
        .call => |c| if (hasProc(code, m.proc_starts, c.paren, c.close, &paths)) {
            try hits.append(gpa, .{ .line = std.mem.countScalar(u8, text[0..ev.off], '\n') + 1, .kind = c.kind });
        },
        .reader => |name| if (files.contains(name)) {
            try hits.append(gpa, .{ .line = std.mem.countScalar(u8, text[0..ev.off], '\n') + 1, .kind = .positional_reader, .name = name });
        },
    };
    return hits.toOwnedSlice(gpa);
}

pub const TreeResult = struct { files: usize, hits: usize };

/// Scans every `.zig` file under `dir` (recursively, in path order), appending one
/// `path:line: what -- source line` line per hit to `report`.
pub fn checkTree(gpa: Allocator, io: Io, dir: Io.Dir, report: *std.ArrayList(u8)) !TreeResult {
    var paths: std.ArrayList([]const u8) = .empty;
    defer {
        for (paths.items) |p| gpa.free(p);
        paths.deinit(gpa);
    }
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |ent| {
        if (ent.kind != .file or !std.mem.endsWith(u8, ent.basename, ".zig")) continue;
        try paths.append(gpa, try gpa.dupe(u8, ent.path));
    }
    std.sort.block([]const u8, paths.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);

    var result: TreeResult = .{ .files = paths.items.len, .hits = 0 };
    for (paths.items) |p| {
        const text = try dir.readFileAlloc(io, p, gpa, .limited(64 << 20));
        defer gpa.free(text);
        const hits = try scan(gpa, text);
        defer gpa.free(hits);
        result.hits += hits.len;
        for (hits) |h| {
            var lines = std.mem.splitScalar(u8, text, '\n');
            var src: []const u8 = "";
            var ln: usize = 0;
            while (lines.next()) |l| {
                ln += 1;
                if (ln == h.line) {
                    src = std.mem.trim(u8, l, " \t\r");
                    break;
                }
            }
            switch (h.kind) {
                .read_file_alloc, .read_file_alloc_options => try report.print(gpa, "{s}:{d}: `{s}` of a /proc path -- {s}\n", .{
                    p, h.line, if (h.kind == .read_file_alloc) "readFileAlloc" else "readFileAllocOptions", src,
                }),
                .positional_reader => try report.print(gpa, "{s}:{d}: positional `{s}.reader(` on a file opened from a /proc path -- {s}\n", .{ p, h.line, h.name, src }),
            }
        }
    }
    return result;
}

// ── tests (both directions: each planted offender is named by line; each legitimate neighbour, in
// the same scan, is not) ────────────────────────────────────────────────────────────────────────────

const testing = std.testing;
const ts = @import("test_support");

const offenders =
    \\const std = @import("std");
    \\const Io = std.Io;
    \\
    \\fn literal(io: Io, gpa: std.mem.Allocator) ![]u8 {
    \\    return Io.Dir.cwd().readFileAlloc(io, "/proc/self/stat", gpa, .limited(4096));
    \\}
    \\
    \\fn inlineFormat(io: Io, gpa: std.mem.Allocator, pid: i32) ![]u8 {
    \\    return Io.Dir.cwd().readFileAlloc(
    \\        io,
    \\        try gpa.print("/proc/{d}/status", .{pid}),
    \\        gpa,
    \\        .limited(4096),
    \\    );
    \\}
    \\
    \\fn twoLine(io: Io, gpa: std.mem.Allocator, pid_text: []const u8) ![]u8 {
    \\    var buf: [64]u8 = undefined;
    \\    const p = try std.mem.print(&buf, "/proc/{s}/stat", .{pid_text});
    \\    return Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(4096));
    \\}
    \\
    \\fn options(io: Io, gpa: std.mem.Allocator) ![:0]u8 {
    \\    const url = "file:///x"; // a `//` inside a string must not hide what follows
    \\    _ = url; const e = "/proc/self/" ++ "environ"; return Io.Dir.cwd().readFileAllocOptions(io, e, gpa, .limited(1 << 20), .of(u8), 0);
    \\}
    \\
    \\fn positional(io: Io, gpa: std.mem.Allocator, pid: i32) ![]u8 {
    \\    var f = try Io.Dir.cwd().openFile(io, try gpa.print("/proc/{d}/stat", .{pid}), .{});
    \\    defer f.close(io);
    \\    var r = f.reader(io, &.{});
    \\    return r.interface.allocRemaining(gpa, .limited(4096));
    \\}
    \\
;

const clean =
    \\const std = @import("std");
    \\const Io = std.Io;
    \\
    \\// Io.Dir.cwd().readFileAlloc(io, "/proc/self/stat", gpa, .limited(4096)) is the bug -- a comment.
    \\fn streamed(io: Io, gpa: std.mem.Allocator, pid: i32) ![]u8 {
    \\    var f = try Io.Dir.cwd().openFile(io, try gpa.print("/proc/{d}/stat", .{pid}), .{});
    \\    defer f.close(io);
    \\    var buf: [4096]u8 = undefined;
    \\    var r = f.readerStreaming(io, &buf);
    \\    return r.interface.allocRemaining(gpa, .limited(4096));
    \\}
    \\
    \\fn regular(io: Io, gpa: std.mem.Allocator) ![]u8 {
    \\    const cfg = Io.Dir.cwd().readFileAlloc(io, "config.json", gpa, .limited(4096)); // not /proc/self
    \\    const note = "readFileAlloc(io, \"/proc/self/stat\")"; // a string naming the call
    \\    _ = note;
    \\    return cfg;
    \\}
    \\
    \\fn fixedBuffer(io: Io, buf: []u8) ![]u8 {
    \\    return Io.Dir.cwd().readFile(io, "/proc/self/stat", buf);
    \\}
    \\
    \\fn scopeA(buf: []u8) void {
    \\    const p = std.mem.print(buf, "/proc/{d}/stat", .{1}) catch return;
    \\    _ = p;
    \\}
    \\
    \\fn scopeB(io: Io, gpa: std.mem.Allocator, p: []const u8) ![]u8 {
    \\    return Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(64));
    \\}
    \\
    \\fn regularReader(io: Io, f: Io.File) !void {
    \\    var r = f.reader(io, &.{});
    \\    _ = &r;
    \\}
    \\
;

test "scan: every planted offender shape is named at its line, and nothing else" {
    const hits = try scan(testing.allocator, offenders);
    defer testing.allocator.free(hits);
    const want = [_]struct { line: usize, kind: Kind }{
        .{ .line = 5, .kind = .read_file_alloc }, // a string-literal /proc path
        .{ .line = 9, .kind = .read_file_alloc }, // an allocPrint format in a multi-line call
        .{ .line = 20, .kind = .read_file_alloc }, // the two-line bufPrint-into-a-name shape (processGone)
        .{ .line = 25, .kind = .read_file_alloc_options }, // a `++`-built name, after a `//` in a string
        .{ .line = 31, .kind = .positional_reader }, // a positional reader on a /proc-opened file
    };
    try testing.expectEqual(want.len, hits.len);
    for (want, hits) |w, h| {
        try testing.expectEqual(w.line, h.line);
        try testing.expectEqual(w.kind, h.kind);
    }
    try testing.expectEqualStrings("f", hits[4].name);
}

test "scan: a streamed read, /proc in a comment and a string, readFile, a same-named path in another scope, and a regular reader are clean" {
    const hits = try scan(testing.allocator, clean);
    defer testing.allocator.free(hits);
    try testing.expectEqual(@as(usize, 0), hits.len);
}

test "checkTree: a planted offender in a nested directory FAILS, named path:line; the clean neighbour does not" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // Walking a directory fails on a `\\wsl.localhost` share (passes on a drive letter).
    try ts.skipIfUnc(io, tmp.dir);
    try tmp.dir.createDirPath(io, "nested/deeper");
    try tmp.dir.writeFile(io, .{ .sub_path = "clean.zig", .data = clean });
    try tmp.dir.writeFile(io, .{ .sub_path = "nested/deeper/offenders.zig", .data = offenders });
    try tmp.dir.writeFile(io, .{ .sub_path = "nested/offenders.txt", .data = offenders }); // not .zig

    var report: std.ArrayList(u8) = .empty;
    defer report.deinit(gpa);
    const r = try checkTree(gpa, io, tmp.dir, &report);
    try testing.expectEqual(@as(usize, 2), r.files);
    try testing.expectEqual(@as(usize, 5), r.hits);
    // The walk reports the path in the platform's own separator.
    const offender_path = try Io.Dir.path.join(gpa, &.{ "nested", "deeper", "offenders.zig" });
    defer gpa.free(offender_path);
    const hit20 = try gpa.print("{s}:20: `readFileAlloc` of a /proc path -- return Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(4096));", .{offender_path});
    defer gpa.free(hit20);
    const hit31 = try gpa.print("{s}:31: positional `f.reader(`", .{offender_path});
    defer gpa.free(hit31);
    try testing.expect(std.mem.find(u8, report.items, hit20) != null);
    try testing.expect(std.mem.find(u8, report.items, hit31) != null);
    try testing.expect(std.mem.find(u8, report.items, "clean.zig") == null);

    // Paired positive: with the offender removed, the same tree passes.
    try tmp.dir.deleteFile(io, "nested/deeper/offenders.zig");
    report.clearRetainingCapacity();
    const r2 = try checkTree(gpa, io, tmp.dir, &report);
    try testing.expectEqual(@as(usize, 1), r2.files);
    try testing.expectEqual(@as(usize, 0), r2.hits);
}

test "procfs-read guard: workbench's own src/ has no stat-sized read of a /proc path" {
    const gpa = testing.allocator;
    const io = testing.io;
    var src = try Io.Dir.cwd().openDir(io, build_options.src_dir, .{ .iterate = true });
    defer src.close(io);
    var report: std.ArrayList(u8) = .empty;
    defer report.deinit(gpa);
    const r = try checkTree(gpa, io, src, &report);
    if (r.hits != 0) {
        std.debug.print("PROCFS-READ-GUARD FAIL -- {d} hit(s) under {s}:\n{s}  {s}\n", .{ r.hits, build_options.src_dir, report.items, blessed });
        return error.TestUnexpectedResult;
    }
    // A guard over nothing proves nothing: this very file is in the population.
    try testing.expect(r.files > 1);
}
