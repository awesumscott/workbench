//! enixedit — the bulk edits `Edit` structurally cannot do (docs/design/process/enixedit.md,
//! tracker 01M0ZT0WJ).
//!
//! SCOPE, deliberately narrow: multi-file, regex-driven and programmatic edits, plus per-hunk merge
//! conflict resolution. It is NOT for single-site edits — the harness's own `Edit` does those with no
//! shell, no quoting and no heredoc, and 543 of the 721 measured shell-routed edits were exactly that
//! shape. Building a CLI for them would institutionalise the detour instead of removing it.
//!
//! TRANSPORT RULING (enixedit.md): only a file, or an fd the shell did not populate from text, gets
//! bytes past the shell untouched. So: single-line args for the simple verbs, a JSON plan for the
//! compound case, and NO heredoc path at all. The simple verbs desugar to a one-edit plan so there is
//! exactly one execution path.
//!
//! STRICTNESS IS THE PRODUCT. A permissive bulk editor is MORE dangerous than the inline Python it
//! replaces, because it will be trusted more. An anchor matching a number of times other than `count`
//! is a refusal, never a guess — that is precisely what `str.replace` gets wrong in both directions
//! (silently rewriting every occurrence, or silently doing nothing).

const std = @import("std");
const Io = std.Io;
const rx = @import("rx.zig");

pub const Op = enum { replace, insert_after, insert_before, delete, append, regex };

/// One edit against one file. `count` is the REQUIRED number of matches: the run fails unless the
/// anchor matches exactly this many times. Default 1. `count = 0` is not "any" — it is a genuine
/// assertion that the anchor is absent, which makes an idempotence check expressible.
pub const Edit = struct {
    file: []const u8,
    op: Op = .replace,
    /// Literal anchor text, or a pattern when `op == .regex`. Ignored by `.append`.
    find: []const u8 = "",
    /// Replacement / inserted / appended text. Empty for `.delete`.
    replace: []const u8 = "",
    count: usize = 1,
};

pub const Plan = struct { edits: []const Edit };

pub const Outcome = struct {
    file: []const u8,
    matches: usize,
    required: usize,
    ok: bool,
    note: []const u8 = "",
};

/// Count non-overlapping occurrences. An empty needle matches nothing: the alternative (matching at
/// every position) would make a typo'd plan silently rewrite the file at every byte boundary, which
/// is the exact class of silent-wrong this tool exists to refuse.
pub fn countOccurrences(hay: []const u8, needle: []const u8) usize {
    if (needle.len == 0) return 0;
    var n: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, hay, i, needle)) |at| {
        n += 1;
        i = at + needle.len;
    }
    return n;
}

/// How many times this edit's anchor matches `src`. `.append` has no anchor, so its count is
/// definitionally 1.
pub fn matchCount(gpa: std.mem.Allocator, src: []const u8, e: Edit) !usize {
    return switch (e.op) {
        .append => 1,
        .regex => blk: {
            var re = try rx.compile(gpa, e.find);
            defer re.deinit(gpa);
            break :blk rx.count(re, src);
        },
        else => countOccurrences(src, e.find),
    };
}

/// Apply one edit to `src`, returning freshly-allocated content. Caller frees. Assumes the count has
/// ALREADY been verified — the check is separated from the mutation so the whole plan can be
/// validated before ANY file is touched (a failed run leaves the tree byte-identical).
pub fn applyToBuf(gpa: std.mem.Allocator, src: []const u8, e: Edit) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    if (e.op == .append) {
        try out.appendSlice(gpa, src);
        try out.appendSlice(gpa, e.replace);
        return out.toOwnedSlice(gpa);
    }
    if (e.op == .regex) {
        var re = try rx.compile(gpa, e.find);
        defer re.deinit(gpa);
        var i: usize = 0;
        while (i <= src.len) {
            const m = rx.find(re, src, i) orelse break;
            try out.appendSlice(gpa, src[i..m.start]);
            try out.appendSlice(gpa, e.replace);
            if (m.end > m.start) {
                i = m.end;
            } else {
                if (m.start < src.len) try out.append(gpa, src[m.start]);
                i = m.start + 1;
            }
        }
        if (i <= src.len) try out.appendSlice(gpa, src[i..]);
        return out.toOwnedSlice(gpa);
    }

    var i: usize = 0;
    while (std.mem.indexOfPos(u8, src, i, e.find)) |at| {
        try out.appendSlice(gpa, src[i..at]);
        switch (e.op) {
            .replace => try out.appendSlice(gpa, e.replace),
            .delete => {},
            .insert_after => {
                try out.appendSlice(gpa, e.find);
                try out.appendSlice(gpa, e.replace);
            },
            .insert_before => {
                try out.appendSlice(gpa, e.replace);
                try out.appendSlice(gpa, e.find);
            },
            .append, .regex => unreachable, // handled above
        }
        i = at + e.find.len;
    }
    try out.appendSlice(gpa, src[i..]);
    return out.toOwnedSlice(gpa);
}

/// Validate EVERY edit's anchor count against its file before any write. This is the whole safety
/// story: a plan wrong in its sixth edit never half-applies its first five.
pub fn validate(io: Io, gpa: std.mem.Allocator, dir: Io.Dir, plan: Plan, out: []Outcome) !bool {
    std.debug.assert(out.len >= plan.edits.len);
    var all_ok = true;
    for (plan.edits, 0..) |e, idx| {
        const src = dir.readFileAlloc(io, e.file, gpa, .limited(64 << 20)) catch |err| switch (err) {
            error.FileNotFound => {
                out[idx] = .{ .file = e.file, .matches = 0, .required = e.count, .ok = false, .note = "file not found" };
                all_ok = false;
                continue;
            },
            else => return err,
        };
        defer gpa.free(src);
        const n = matchCount(gpa, src, e) catch |err| {
            out[idx] = .{
                .file = e.file,
                .matches = 0,
                .required = e.count,
                .ok = false,
                .note = if (err == rx.Error.UnsupportedPattern)
                    "pattern uses groups/alternation/{m,n} -- unsupported, refused not guessed"
                else
                    "malformed pattern",
            };
            all_ok = false;
            continue;
        };
        const ok = (n == e.count);
        if (!ok) all_ok = false;
        out[idx] = .{ .file = e.file, .matches = n, .required = e.count, .ok = ok };
    }
    return all_ok;
}

// ---- merge-conflict hunks -----------------------------------------------------------------------

pub const Hunk = struct {
    start: usize,
    mid: usize,
    tail: usize,
    end: usize,
    head_from: usize,
    head_to: usize,
    inc_from: usize,
    inc_to: usize,
};

pub const ConflictError = error{ Unbalanced, Nested };

fn lineEnd(s: []const u8, from: usize) usize {
    const nl = std.mem.indexOfScalarPos(u8, s, from, '\n') orelse return s.len;
    return nl + 1;
}

/// Parse every conflict hunk. REFUSES on unbalanced or nested markers rather than guessing: a
/// malformed conflict is exactly where a resolver must stop, not improvise.
pub fn hunksOf(gpa: std.mem.Allocator, src: []const u8) !std.ArrayList(Hunk) {
    var out: std.ArrayList(Hunk) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < src.len) {
        const at_line_start = (i == 0) or (src[i - 1] == '\n');
        if (at_line_start and std.mem.startsWith(u8, src[i..], "<<<<<<<")) {
            const start = i;
            const head_from = lineEnd(src, i);
            var j = head_from;
            var mid: ?usize = null;
            var tail: ?usize = null;
            while (j < src.len) {
                const ls = (j == 0) or (src[j - 1] == '\n');
                if (ls and std.mem.startsWith(u8, src[j..], "<<<<<<<")) return ConflictError.Nested;
                if (ls and mid == null and std.mem.startsWith(u8, src[j..], "=======")) mid = j;
                if (ls and std.mem.startsWith(u8, src[j..], ">>>>>>>")) {
                    tail = j;
                    break;
                }
                j = lineEnd(src, j);
            }
            if (mid == null or tail == null) return ConflictError.Unbalanced;
            const m = mid.?;
            const t = tail.?;
            try out.append(gpa, .{
                .start = start,
                .mid = m,
                .tail = t,
                .end = lineEnd(src, t),
                .head_from = head_from,
                .head_to = m,
                .inc_from = lineEnd(src, m),
                .inc_to = t,
            });
            i = lineEnd(src, t);
            continue;
        }
        i = lineEnd(src, i);
    }
    return out;
}

pub const Keep = enum { head, incoming, both };

/// Rewrite ONE hunk, leaving every other hunk and the rest of the file untouched. One-at-a-time is
/// the safety property: every hand-written resolver found in this repo's history dropped one side
/// across the WHOLE file, which is silently wrong the moment two hunks need different answers.
pub fn resolveHunk(gpa: std.mem.Allocator, src: []const u8, h: Hunk, keep: Keep, flip: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, src[0..h.start]);
    switch (keep) {
        .head => try out.appendSlice(gpa, src[h.head_from..h.head_to]),
        .incoming => try out.appendSlice(gpa, src[h.inc_from..h.inc_to]),
        .both => {
            // `flip` puts the INCOMING side first. It matters whenever the conflicting region is a
            // sequence whose order carries meaning -- a CHANGELOG where newest goes on top, an import
            // block, a registry. Without it, "keep both" silently commits to file order.
            if (flip) {
                try out.appendSlice(gpa, src[h.inc_from..h.inc_to]);
                try out.appendSlice(gpa, src[h.head_from..h.head_to]);
            } else {
                try out.appendSlice(gpa, src[h.head_from..h.head_to]);
                try out.appendSlice(gpa, src[h.inc_from..h.inc_to]);
            }
        },
    }
    try out.appendSlice(gpa, src[h.end..]);
    return out.toOwnedSlice(gpa);
}

// ---- help ---------------------------------------------------------------------------------------

const VerbHelp = struct { verb: []const u8, text: []const u8 };

/// Per-verb help. Every verb MUST have an entry -- the test below enumerates `verbs` and asserts it,
/// so "every verb supports --help" is structural rather than aspirational.
///
/// Why this exists (trk's lesson, its cli.zig:228): agents reach for `<tool> <verb> --help`
/// reflexively, and without routing it BEFORE dispatch the flag is parsed as a VALUE. In trk that
/// minted a task literally named "--help"; here `enixedit replace --find --help` would search for the
/// literal string "--help". Explaining instead of executing is the only safe reading.
pub const verb_help = [_]VerbHelp{
    .{ .verb = "apply", .text =
    \\enixedit apply --plan <plan.json> [--dry-run]
    \\
    \\Apply a JSON plan atomically. EVERY edit is validated before ANY file is written, so a plan that
    \\is wrong in its sixth edit never half-applies its first five.
    \\
    \\  {"edits":[{"file":"src/x.zig","op":"replace","find":"old","replace":"new","count":1}]}
    \\
    \\  op     replace | insert_after | insert_before | delete | append | regex   (default replace)
    \\  count  REQUIRED number of matches (default 1). An assertion, not a limit: any other number
    \\         fails the whole run. count:0 asserts ABSENCE -- an idempotence check.
    \\
    \\Write the plan with the Write tool, never a heredoc; the content then never touches the shell.
    \\
    \\  enixedit apply --plan /tmp/p.json --dry-run
    },
    .{ .verb = "replace", .text =
    \\enixedit replace --file <f> --find <s> --to <s> [--count N] [--dry-run]
    \\
    \\Sugar for a one-edit plan. It desugars into the SAME strict path, so it cannot be used to skip
    \\validation: an anchor matching a number of times other than --count fails and writes nothing.
    \\
    \\  enixedit replace --file build.zig --find old_name --to new_name --count 3
    },
    .{ .verb = "regex", .text =
    \\enixedit regex --file <f> --find <pattern> --to <s> [--count N] [--dry-run]
    \\
    \\Regex replace over a whole file. SUPPORTED: literals, . [...] (ranges, ^ negation), * + ?,
    \\anchors ^ $, escapes \d \D \w \W \s \S.
    \\
    \\NOT SUPPORTED, and REFUSED rather than mis-parsed: capture groups, alternation |, {m,n}.
    \\Measured over 104 real regex edits in this repo's history, only 5 used a group and 2 a
    \\backreference -- groups buy ~5% of the need at most of an engine's complexity. A pattern using
    \\them is an ERROR, because a silently mis-parsed pattern is a confidently wrong edit.
    \\
    \\  enixedit regex --file x.zig --find f[0-9]+ --to bar --count 2
    },
    .{ .verb = "append", .text =
    \\enixedit append --file <f> --to <s> [--dry-run]
    \\
    \\Append text to the end of a file. There is no anchor, so --count does not apply.
    \\
    \\  enixedit append --file docs/NOTES.md --to "a trailing line"
    },
    .{ .verb = "conflict", .text =
    \\enixedit conflict list    --file <f>
    \\enixedit conflict resolve --file <f> --hunk N --keep head|incoming|both [--flip] [--count M]
    \\
    \\Per-hunk merge-conflict resolution -- which git's CLI does not offer (--ours/--theirs are
    \\WHOLE-FILE). `list` prints each hunk's index, byte span and a preview of both sides. `resolve`
    \\rewrites exactly ONE hunk and leaves every other byte alone.
    \\
    \\  --keep   which side SURVIVES. `both` keeps them in file order (head first).
    \\  --flip   only with --keep both: put the INCOMING side first. Passing it otherwise is an ERROR,
    \\           never silently ignored. It matters when the region is an ordered sequence -- a
    \\           CHANGELOG, an import block, a registry.
    \\  --count  assert the file still has exactly M conflicts, so a file that moved under you fails.
    \\
    \\REFUSES unbalanced or nested markers rather than guessing. One-at-a-time is deliberate: every
    \\hand-written resolver in this repo's history dropped one side across the WHOLE file, which is
    \\silently wrong the moment two hunks need different answers.
    \\
    \\  enixedit conflict list --file Makefile
    \\  enixedit conflict resolve --file Makefile --hunk 0 --keep both --flip
    },
};

pub const verbs = [_][]const u8{ "apply", "replace", "regex", "append", "conflict" };

const usage =
    \\enixedit — strict bulk edits (docs/design/process/enixedit.md)
    \\
    \\  enixedit apply    --plan <plan.json> [--dry-run]
    \\  enixedit replace  --file <f> --find <s> --to <s> [--count N]
    \\  enixedit regex    --file <f> --find <pat> --to <s> [--count N]
    \\  enixedit append   --file <f> --to <s>
    \\  enixedit conflict list|resolve --file <f> ...
    \\
    \\  enixedit help [<verb>]      every verb also takes --help
    \\
    \\STRICT BY DESIGN: `count` is an ASSERTION, not a limit. An anchor matching any other number of
    \\times fails the WHOLE run and writes nothing. count:0 asserts absence (an idempotence check).
    \\Nothing is written unless every edit validates.
;

fn helpFor(verb: []const u8) ?[]const u8 {
    for (verb_help) |h| if (std.mem.eql(u8, h.verb, verb)) return h.text;
    return null;
}

fn wantsHelp(args: []const []const u8) bool {
    for (args) |a| if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) return true;
    return false;
}

var prevbuf: [72]u8 = undefined;

/// One-line, whitespace-collapsed teaser of a hunk side, so `conflict list` stays scannable.
fn preview(s: []const u8) []const u8 {
    var n: usize = 0;
    var sp = false;
    for (s) |c| {
        if (n + 4 >= prevbuf.len) {
            prevbuf[n] = '.';
            prevbuf[n + 1] = '.';
            prevbuf[n + 2] = '.';
            return prevbuf[0 .. n + 3];
        }
        if (c == '\n' or c == '\t' or c == ' ') {
            if (!sp and n > 0) {
                prevbuf[n] = ' ';
                n += 1;
                sp = true;
            }
            continue;
        }
        sp = false;
        prevbuf[n] = c;
        n += 1;
    }
    if (n == 0) return "(empty)";
    return prevbuf[0..n];
}

// ---- driver -------------------------------------------------------------------------------------

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var arena_state = std.heap.ArenaAllocator.init(init.gpa);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();

    var out_buf: [4096]u8 = undefined;
    var out_w = Io.File.stdout().writer(io, &out_buf);
    const out = &out_w.interface;
    defer out.flush() catch {};
    var err_buf: [4096]u8 = undefined;
    var err_w = Io.File.stderr().writer(io, &err_buf);
    const err_out = &err_w.interface;
    defer err_out.flush() catch {};

    var argl: std.ArrayList([]const u8) = .empty;
    var args_it = init.minimal.args.iterate();
    while (args_it.next()) |a| try argl.append(gpa, a);
    const argv = argl.items;

    if (argv.len < 2) {
        try err_out.writeAll(usage ++ "\n");
        try err_out.flush();
        std.process.exit(2);
    }

    // Help routing BEFORE dispatch, so `--help` is never parsed as a flag VALUE.
    const verb = argv[1];
    if (std.mem.eql(u8, verb, "help") or std.mem.eql(u8, verb, "-h") or std.mem.eql(u8, verb, "--help")) {
        if (argv.len > 2) {
            if (helpFor(argv[2])) |t| {
                try out.writeAll(t);
                try out.writeAll("\n");
                return;
            }
        }
        try out.writeAll(usage ++ "\n");
        return;
    }
    if (wantsHelp(argv[2..])) {
        try out.writeAll(helpFor(verb) orelse usage);
        try out.writeAll("\n");
        return;
    }

    var dry_run = false;
    var flip = false;
    var plan_path: ?[]const u8 = null;
    var f_file: ?[]const u8 = null;
    var f_find: ?[]const u8 = null;
    var f_to: []const u8 = "";
    var f_count: ?usize = null;
    var f_hunk: ?usize = null;
    var f_keep: ?Keep = null;
    var sub: ?[]const u8 = null;

    var i: usize = 2;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, a, "--flip")) {
            flip = true;
        } else if (std.mem.eql(u8, a, "--plan") and i + 1 < argv.len) {
            i += 1;
            plan_path = argv[i];
        } else if (std.mem.eql(u8, a, "--file") and i + 1 < argv.len) {
            i += 1;
            f_file = argv[i];
        } else if (std.mem.eql(u8, a, "--find") and i + 1 < argv.len) {
            i += 1;
            f_find = argv[i];
        } else if (std.mem.eql(u8, a, "--to") and i + 1 < argv.len) {
            i += 1;
            f_to = argv[i];
        } else if (std.mem.eql(u8, a, "--count") and i + 1 < argv.len) {
            i += 1;
            f_count = std.fmt.parseInt(usize, argv[i], 10) catch {
                try err_out.writeAll("enixedit: --count must be a non-negative integer\n");
                try err_out.flush();
                std.process.exit(2);
            };
        } else if (std.mem.eql(u8, a, "--hunk") and i + 1 < argv.len) {
            i += 1;
            f_hunk = std.fmt.parseInt(usize, argv[i], 10) catch {
                try err_out.writeAll("enixedit: --hunk must be a non-negative integer\n");
                try err_out.flush();
                std.process.exit(2);
            };
        } else if (std.mem.eql(u8, a, "--keep") and i + 1 < argv.len) {
            i += 1;
            if (std.mem.eql(u8, argv[i], "head")) {
                f_keep = .head;
            } else if (std.mem.eql(u8, argv[i], "incoming")) {
                f_keep = .incoming;
            } else if (std.mem.eql(u8, argv[i], "both")) {
                f_keep = .both;
            } else {
                try err_out.writeAll("enixedit: --keep must be head, incoming or both\n");
                try err_out.flush();
                std.process.exit(2);
            }
        } else if (sub == null and a.len > 0 and a[0] != '-') {
            sub = a;
        } else {
            var buf: [256]u8 = undefined;
            const m = try std.fmt.bufPrint(&buf, "enixedit: unknown argument '{s}' (try: enixedit {s} --help)\n", .{ a, verb });
            try err_out.writeAll(m);
            try err_out.flush();
            std.process.exit(2);
        }
    }

    const cwd = Io.Dir.cwd();
    var line: [2048]u8 = undefined;

    if (std.mem.eql(u8, verb, "conflict")) {
        const file = f_file orelse {
            try err_out.writeAll("enixedit conflict: --file is required (try: enixedit conflict --help)\n");
            try err_out.flush();
            std.process.exit(2);
        };
        const src = cwd.readFileAlloc(io, file, gpa, .limited(64 << 20)) catch {
            const m = try std.fmt.bufPrint(&line, "enixedit: cannot read '{s}'\n", .{file});
            try err_out.writeAll(m);
            try err_out.flush();
            std.process.exit(2);
        };
        var hs = hunksOf(gpa, src) catch |err| {
            const m = try std.fmt.bufPrint(&line, "enixedit: REFUSED -- {s} conflict markers in '{s}'; nothing written.\n", .{ if (err == ConflictError.Nested) "nested" else "unbalanced", file });
            try err_out.writeAll(m);
            try err_out.flush();
            std.process.exit(1);
        };
        defer hs.deinit(gpa);

        const s = sub orelse "list";
        if (std.mem.eql(u8, s, "list")) {
            const m0 = try std.fmt.bufPrint(&line, "{s}: {d} conflict hunk(s)\n", .{ file, hs.items.len });
            try out.writeAll(m0);
            for (hs.items, 0..) |h, idx| {
                const hp = preview(src[h.head_from..h.head_to]);
                const m1 = try std.fmt.bufPrint(&line, "  hunk {d}  bytes {d}..{d}\n    head    : {s}\n", .{ idx, h.start, h.end, hp });
                try out.writeAll(m1);
                const ip = preview(src[h.inc_from..h.inc_to]);
                const m2 = try std.fmt.bufPrint(&line, "    incoming: {s}\n", .{ip});
                try out.writeAll(m2);
            }
            return;
        }
        if (!std.mem.eql(u8, s, "resolve")) {
            try err_out.writeAll("enixedit conflict: subcommand must be `list` or `resolve`\n");
            try err_out.flush();
            std.process.exit(2);
        }
        const keep = f_keep orelse {
            try err_out.writeAll("enixedit conflict resolve: --keep head|incoming|both is required\n");
            try err_out.flush();
            std.process.exit(2);
        };
        // Silently ignoring a flag that cannot apply is the anti-pattern this tool exists to avoid.
        if (flip and keep != .both) {
            try err_out.writeAll("enixedit: --flip only applies to --keep both (it selects which side comes FIRST)\n");
            try err_out.flush();
            std.process.exit(2);
        }
        if (f_count) |want| {
            if (hs.items.len != want) {
                const m = try std.fmt.bufPrint(&line, "enixedit: REFUSED -- '{s}' has {d} conflict(s), --count asserted {d}; nothing written.\n", .{ file, hs.items.len, want });
                try err_out.writeAll(m);
                try err_out.flush();
                std.process.exit(1);
            }
        }
        const hn = f_hunk orelse {
            try err_out.writeAll("enixedit conflict resolve: --hunk N is required (see `conflict list`)\n");
            try err_out.flush();
            std.process.exit(2);
        };
        if (hn >= hs.items.len) {
            const m = try std.fmt.bufPrint(&line, "enixedit: REFUSED -- '{s}' has {d} hunk(s); --hunk {d} does not exist.\n", .{ file, hs.items.len, hn });
            try err_out.writeAll(m);
            try err_out.flush();
            std.process.exit(1);
        }
        const next = try resolveHunk(gpa, src, hs.items[hn], keep, flip);
        if (dry_run) {
            const m = try std.fmt.bufPrint(&line, "DRY RUN -- would resolve '{s}' hunk {d} keeping {s}{s}; {d} hunk(s) would remain.\n", .{ file, hn, @tagName(keep), if (flip) " (flipped)" else "", hs.items.len - 1 });
            try out.writeAll(m);
            return;
        }
        try cwd.writeFile(io, .{ .sub_path = file, .data = next });
        const m = try std.fmt.bufPrint(&line, "resolved '{s}' hunk {d} keeping {s}{s}; {d} hunk(s) remain.\n", .{ file, hn, @tagName(keep), if (flip) " (flipped)" else "", hs.items.len - 1 });
        try out.writeAll(m);
        return;
    }

    if (flip) {
        try err_out.writeAll("enixedit: --flip only applies to `conflict resolve --keep both`\n");
        try err_out.flush();
        std.process.exit(2);
    }

    var plan: Plan = undefined;
    if (std.mem.eql(u8, verb, "apply")) {
        const p = plan_path orelse {
            try err_out.writeAll("enixedit apply: --plan <file.json> is required\n");
            try err_out.flush();
            std.process.exit(2);
        };
        const text = cwd.readFileAlloc(io, p, gpa, .limited(16 << 20)) catch {
            const m = try std.fmt.bufPrint(&line, "enixedit: cannot read plan '{s}'\n", .{p});
            try err_out.writeAll(m);
            try err_out.flush();
            std.process.exit(2);
        };
        const parsed = std.json.parseFromSlice(Plan, gpa, text, .{}) catch |err| {
            const m = try std.fmt.bufPrint(&line, "enixedit: plan '{s}' is not valid JSON ({s})\n", .{ p, @errorName(err) });
            try err_out.writeAll(m);
            try err_out.flush();
            std.process.exit(2);
        };
        plan = parsed.value;
    } else if (std.mem.eql(u8, verb, "replace") or std.mem.eql(u8, verb, "regex") or std.mem.eql(u8, verb, "append")) {
        const file = f_file orelse {
            const m = try std.fmt.bufPrint(&line, "enixedit {s}: --file is required (try: enixedit {s} --help)\n", .{ verb, verb });
            try err_out.writeAll(m);
            try err_out.flush();
            std.process.exit(2);
        };
        const is_append = std.mem.eql(u8, verb, "append");
        if (!is_append and f_find == null) {
            const m = try std.fmt.bufPrint(&line, "enixedit {s}: --find is required\n", .{verb});
            try err_out.writeAll(m);
            try err_out.flush();
            std.process.exit(2);
        }
        const one = try gpa.alloc(Edit, 1);
        one[0] = .{
            .file = file,
            .op = if (is_append) .append else if (std.mem.eql(u8, verb, "regex")) .regex else .replace,
            .find = f_find orelse "",
            .replace = f_to,
            .count = if (is_append) 1 else (f_count orelse 1),
        };
        plan = .{ .edits = one };
    } else {
        try err_out.writeAll(usage ++ "\n");
        try err_out.flush();
        std.process.exit(2);
    }

    if (plan.edits.len == 0) {
        try err_out.writeAll("enixedit: plan contains no edits\n");
        try err_out.flush();
        std.process.exit(2);
    }

    const outcomes = try gpa.alloc(Outcome, plan.edits.len);
    const all_ok = try validate(io, gpa, cwd, plan, outcomes);

    var report: std.ArrayList(u8) = .empty;
    var nfail: usize = 0;
    for (outcomes) |o| {
        if (!o.ok) nfail += 1;
        const t = if (o.note.len != 0)
            try std.fmt.bufPrint(&line, "{s} {s}  matches={d} required={d}  ({s})\n", .{ if (o.ok) "  ok  " else "  FAIL", o.file, o.matches, o.required, o.note })
        else
            try std.fmt.bufPrint(&line, "{s} {s}  matches={d} required={d}\n", .{ if (o.ok) "  ok  " else "  FAIL", o.file, o.matches, o.required });
        try report.appendSlice(gpa, t);
    }

    if (!all_ok) {
        const t = try std.fmt.bufPrint(&line, "enixedit: REFUSED -- {d} edit(s) did not match exactly; NOTHING was written.\n", .{nfail});
        try report.appendSlice(gpa, t);
        try err_out.writeAll(report.items);
        try err_out.flush();
        std.process.exit(1);
    }
    if (dry_run) {
        try report.appendSlice(gpa, "enixedit: DRY RUN -- all edits validated; nothing written.\n");
        try out.writeAll(report.items);
        return;
    }
    for (plan.edits) |e| {
        const src = try cwd.readFileAlloc(io, e.file, gpa, .limited(64 << 20));
        defer gpa.free(src);
        const next = try applyToBuf(gpa, src, e);
        defer gpa.free(next);
        try cwd.writeFile(io, .{ .sub_path = e.file, .data = next });
    }
    const done = try std.fmt.bufPrint(&line, "enixedit: applied {d} edit(s).\n", .{plan.edits.len});
    try report.appendSlice(gpa, done);
    try out.writeAll(report.items);
}

// ---- tests --------------------------------------------------------------------------------------

const testing = std.testing;

test "every verb has a --help entry (structural, not aspirational)" {
    // trk's lesson: agents type `<tool> <verb> --help` reflexively, and a verb without an entry
    // silently falls back to generic usage, which reads as "this verb has no options".
    try testing.expectEqual(verbs.len, verb_help.len);
    for (verbs) |v| try testing.expect(helpFor(v) != null);
    for (verb_help) |h| {
        try testing.expect(h.text.len > 80); // a stub is not help
        try testing.expect(std.mem.indexOf(u8, h.text, "enixedit ") != null); // carries a synopsis
    }
}

test "wantsHelp finds the flag anywhere in the args" {
    try testing.expect(wantsHelp(&.{ "--file", "x", "--help" }));
    try testing.expect(wantsHelp(&.{"-h"}));
    try testing.expect(!wantsHelp(&.{ "--file", "x" }));
}

test "countOccurrences: non-overlapping, and an EMPTY needle matches nothing" {
    try testing.expectEqual(@as(usize, 3), countOccurrences("a.a.a", "a"));
    try testing.expectEqual(@as(usize, 1), countOccurrences("aaa", "aa"));
    try testing.expectEqual(@as(usize, 0), countOccurrences("abc", "z"));
    // Load-bearing: an empty needle must NOT match at every byte boundary, or a typo'd plan silently
    // rewrites the whole file.
    try testing.expectEqual(@as(usize, 0), countOccurrences("abc", ""));
}

test "applyToBuf: each op transforms the anchor as named" {
    const gpa = testing.allocator;
    const src = "hello WORLD end";
    const a = try applyToBuf(gpa, src, .{ .file = "x", .op = .replace, .find = "WORLD", .replace = "zig" });
    defer gpa.free(a);
    try testing.expectEqualStrings("hello zig end", a);
    const b = try applyToBuf(gpa, src, .{ .file = "x", .op = .delete, .find = "WORLD " });
    defer gpa.free(b);
    try testing.expectEqualStrings("hello end", b);
    const c = try applyToBuf(gpa, src, .{ .file = "x", .op = .insert_after, .find = "WORLD", .replace = "!" });
    defer gpa.free(c);
    try testing.expectEqualStrings("hello WORLD! end", c);
    const d = try applyToBuf(gpa, src, .{ .file = "x", .op = .insert_before, .find = "WORLD", .replace = ">" });
    defer gpa.free(d);
    try testing.expectEqualStrings("hello >WORLD end", d);
    const e = try applyToBuf(gpa, src, .{ .file = "x", .op = .append, .replace = "!!" });
    defer gpa.free(e);
    try testing.expectEqualStrings("hello WORLD end!!", e);
}

test "regex op replaces every match and counts them" {
    const gpa = testing.allocator;
    const e: Edit = .{ .file = "x", .op = .regex, .find = "f[0-9]+", .replace = "N", .count = 2 };
    try testing.expectEqual(@as(usize, 2), try matchCount(gpa, "f1 and f22 and g3", e));
    const got = try applyToBuf(gpa, "f1 and f22 and g3", e);
    defer gpa.free(got);
    try testing.expectEqualStrings("N and N and g3", got);
}

test "validate: wrong match count is refused in BOTH directions; count:0 asserts absence" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "x x x" });
    var out: [1]Outcome = undefined;
    // TOO MANY, then TOO FEW -- verifying only one direction leaves the silent-no-op half unproven,
    // and the two failures are opposites.
    try testing.expect(!try validate(io, gpa, tmp.dir, .{ .edits = &.{.{ .file = "a.txt", .find = "x", .count = 1 }} }, &out));
    try testing.expectEqual(@as(usize, 3), out[0].matches);
    try testing.expect(!try validate(io, gpa, tmp.dir, .{ .edits = &.{.{ .file = "a.txt", .find = "zzz", .count = 1 }} }, &out));
    try testing.expect(try validate(io, gpa, tmp.dir, .{ .edits = &.{.{ .file = "a.txt", .find = "x", .count = 3 }} }, &out));
    try testing.expect(try validate(io, gpa, tmp.dir, .{ .edits = &.{.{ .file = "a.txt", .find = "gone", .count = 0 }} }, &out));
}

test "validate: an unsupported regex is a FAILED edit with a reason, never a guess" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "abab" });
    var out: [1]Outcome = undefined;
    try testing.expect(!try validate(io, gpa, tmp.dir, .{ .edits = &.{.{ .file = "a.txt", .op = .regex, .find = "(ab)+", .count = 1 }} }, &out));
    try testing.expect(std.mem.indexOf(u8, out[0].note, "unsupported") != null);
}

test "validate is WHOLE-PLAN: one bad edit condemns the run so nothing half-applies" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "alpha" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "beta" });
    var out: [2]Outcome = undefined;
    // A good LEADING edit must not buy a partial apply -- that atomicity is what separates this from
    // the inline Python it replaces, where edit 1 lands and edit 2 throws.
    try testing.expect(!try validate(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .file = "a.txt", .find = "alpha", .count = 1 },
        .{ .file = "b.txt", .find = "MISSING", .count = 1 },
    } }, &out));
    try testing.expect(out[0].ok);
    try testing.expect(!out[1].ok);
    const still = try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(1024));
    defer gpa.free(still);
    try testing.expectEqualStrings("alpha", still);
}

const CONFLICT = "top\n<<<<<<< HEAD\nmine\n=======\nyours\n>>>>>>> branch\nbottom\n";

test "hunksOf parses a conflict and REFUSES malformed markers" {
    const gpa = testing.allocator;
    var hs = try hunksOf(gpa, CONFLICT);
    defer hs.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), hs.items.len);
    try testing.expectEqualStrings("mine\n", CONFLICT[hs.items[0].head_from..hs.items[0].head_to]);
    try testing.expectEqualStrings("yours\n", CONFLICT[hs.items[0].inc_from..hs.items[0].inc_to]);
    // A malformed conflict is exactly where a resolver must stop, not improvise.
    try testing.expectError(ConflictError.Unbalanced, hunksOf(gpa, "a\n<<<<<<< HEAD\nmine\n"));
    try testing.expectError(ConflictError.Nested, hunksOf(gpa, "<<<<<<< a\n<<<<<<< b\n=======\nx\n>>>>>>> c\n"));
}

test "resolveHunk keeps the named side, and --flip reverses `both`" {
    const gpa = testing.allocator;
    var hs = try hunksOf(gpa, CONFLICT);
    defer hs.deinit(gpa);
    const h = hs.items[0];
    const a = try resolveHunk(gpa, CONFLICT, h, .head, false);
    defer gpa.free(a);
    try testing.expectEqualStrings("top\nmine\nbottom\n", a);
    const b = try resolveHunk(gpa, CONFLICT, h, .incoming, false);
    defer gpa.free(b);
    try testing.expectEqualStrings("top\nyours\nbottom\n", b);
    const c = try resolveHunk(gpa, CONFLICT, h, .both, false);
    defer gpa.free(c);
    try testing.expectEqualStrings("top\nmine\nyours\nbottom\n", c);
    // The flip: order carries meaning whenever the region is a sequence.
    const d = try resolveHunk(gpa, CONFLICT, h, .both, true);
    defer gpa.free(d);
    try testing.expectEqualStrings("top\nyours\nmine\nbottom\n", d);
}

test "resolveHunk touches ONE hunk and leaves the others byte-identical" {
    const gpa = testing.allocator;
    const two = "a\n<<<<<<< H\n1\n=======\n2\n>>>>>>> B\nmid\n<<<<<<< H\n3\n=======\n4\n>>>>>>> B\nz\n";
    var hs = try hunksOf(gpa, two);
    defer hs.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), hs.items.len);
    const got = try resolveHunk(gpa, two, hs.items[0], .head, false);
    defer gpa.free(got);
    try testing.expectEqualStrings("a\n1\nmid\n<<<<<<< H\n3\n=======\n4\n>>>>>>> B\nz\n", got);
}

test "plan JSON parses with op and count defaulted" {
    const gpa = testing.allocator;
    const parsed = try std.json.parseFromSlice(Plan, gpa,
        \\{"edits":[{"file":"x.zig","find":"old","replace":"new"}]}
    , .{});
    defer parsed.deinit();
    try testing.expectEqual(Op.replace, parsed.value.edits[0].op);
    try testing.expectEqual(@as(usize, 1), parsed.value.edits[0].count);
}
