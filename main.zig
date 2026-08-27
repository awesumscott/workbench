//! enixedit — the bulk edits `Edit` structurally cannot do (docs/design/process/enixedit.md,
//! tracker 01M0ZT0WJ).
//!
//! SCOPE, and it is deliberately narrow: multi-file, regex-driven and loop/programmatic edits. It is
//! NOT for single-site edits — the harness's own `Edit` does those with no shell, no quoting and no
//! heredoc, and 543 of the 721 measured shell-routed edits were exactly that shape. Building a CLI
//! for them would institutionalise the detour instead of removing it.
//!
//! TRANSPORT RULING (enixedit.md): only a file, or an fd the shell did not populate from text, gets
//! bytes past the shell untouched. So: single-line args for the simple verbs, a JSON plan for the
//! compound case, `--insert-file` for block text, and NO heredoc path at all. The simple verbs
//! desugar to a one-edit plan so there is exactly one execution path.
//!
//! STRICTNESS IS THE PRODUCT. A permissive bulk editor is MORE dangerous than the inline Python it
//! replaces, because it will be trusted more. An anchor matching 0 or >1 times is a refusal, never a
//! guess — that is precisely what `str.replace` gets wrong in both directions (silently rewriting
//! every occurrence, or silently doing nothing).

const std = @import("std");
const Io = std.Io;

pub const Op = enum { replace, insert_after, insert_before, delete };

/// One edit against one file. `count` is the REQUIRED number of matches: the run fails unless the
/// anchor matches exactly this many times. Default 1. `count = 0` is not "any" — it is a genuine
/// assertion that the anchor is absent, which makes an idempotence check expressible.
pub const Edit = struct {
    file: []const u8,
    op: Op = .replace,
    /// Literal anchor text. Literal, never a regex: a regex anchor in a plan is a footgun whose
    /// blast radius is invisible at review time, and the measured need for regex was 40 of 721 edits.
    /// A regex verb can be added behind its own op once something actually needs it.
    find: []const u8,
    /// Replacement / inserted text. Empty for `.delete`.
    replace: []const u8 = "",
    count: usize = 1,
};

pub const Plan = struct {
    edits: []const Edit,
};

pub const Outcome = struct {
    file: []const u8,
    matches: usize,
    required: usize,
    ok: bool,
};

pub const ApplyError = error{
    AnchorCountMismatch,
    OutOfMemory,
};

/// Count non-overlapping occurrences of `needle` in `hay`. An empty needle matches nothing: the
/// alternative (matching at every position) would make a typo'd plan silently rewrite the file at
/// every byte boundary, which is the exact class of silent-wrong this tool exists to refuse.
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

/// Apply one edit to `src`, returning freshly-allocated content. Caller frees.
/// Assumes the count has ALREADY been verified by the caller — the check is separated from the
/// mutation so the whole plan can be validated before ANY file is touched (invariant 2: a failed run
/// leaves the tree byte-identical).
pub fn applyToBuf(gpa: std.mem.Allocator, src: []const u8, e: Edit) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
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
        }
        i = at + e.find.len;
    }
    try out.appendSlice(gpa, src[i..]);
    return out.toOwnedSlice(gpa);
}

/// Validate every edit's anchor count against its file. Returns one Outcome per edit, in order.
/// This is the whole safety story: it runs to completion over the ENTIRE plan before any write, so a
/// plan that is wrong in its sixth edit never half-applies its first five.
pub fn validate(io: Io, gpa: std.mem.Allocator, dir: Io.Dir, plan: Plan, out: []Outcome) !bool {
    std.debug.assert(out.len >= plan.edits.len);
    var all_ok = true;
    for (plan.edits, 0..) |e, idx| {
        const src = dir.readFileAlloc(io, e.file, gpa, .limited(64 << 20)) catch |err| switch (err) {
            error.FileNotFound => {
                out[idx] = .{ .file = e.file, .matches = 0, .required = e.count, .ok = false };
                all_ok = false;
                continue;
            },
            else => return err,
        };
        defer gpa.free(src);
        const n = countOccurrences(src, e.find);
        const ok = (n == e.count);
        if (!ok) all_ok = false;
        out[idx] = .{ .file = e.file, .matches = n, .required = e.count, .ok = ok };
    }
    return all_ok;
}

const usage =
    \\enixedit — strict bulk edits (docs/design/process/enixedit.md)
    \\
    \\  enixedit apply --plan <plan.json> [--dry-run]
    \\  enixedit replace --file <f> --find <s> --to <s> [--count N] [--dry-run]
    \\
    \\A plan is JSON: {"edits":[{"file":"...","op":"replace","find":"...","replace":"...","count":1}]}
    \\ops: replace | insert_after | insert_before | delete      count defaults to 1
    \\
    \\Write the plan with the Write tool — never a heredoc. The content then never touches the shell.
    \\
    \\STRICT BY DESIGN: an anchor matching a number of times other than `count` FAILS THE WHOLE RUN and
    \\writes nothing. `count` is an assertion, not a limit; `count:0` asserts absence (an idempotence
    \\check). Nothing is written unless every edit in the plan validates.
;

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

    var dry_run = false;
    var plan_path: ?[]const u8 = null;
    var f_file: ?[]const u8 = null;
    var f_find: ?[]const u8 = null;
    var f_to: []const u8 = "";
    var f_count: usize = 1;

    const verb = argv[1];
    var i: usize = 2;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "--dry-run")) {
            dry_run = true;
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
        } else {
            var buf: [256]u8 = undefined;
            const m = try std.fmt.bufPrint(&buf, "enixedit: unknown argument '{s}'\n", .{a});
            try err_out.writeAll(m);
            try err_out.flush();
            std.process.exit(2);
        }
    }

    const cwd = Io.Dir.cwd();
    var plan: Plan = undefined;

    if (std.mem.eql(u8, verb, "apply")) {
        const p = plan_path orelse {
            try err_out.writeAll("enixedit apply: --plan <file.json> is required\n");
            try err_out.flush();
            std.process.exit(2);
        };
        const text = cwd.readFileAlloc(io, p, gpa, .limited(16 << 20)) catch {
            var buf: [512]u8 = undefined;
            const m = try std.fmt.bufPrint(&buf, "enixedit: cannot read plan '{s}'\n", .{p});
            try err_out.writeAll(m);
            try err_out.flush();
            std.process.exit(2);
        };
        const parsed = std.json.parseFromSlice(Plan, gpa, text, .{}) catch |err| {
            var buf: [512]u8 = undefined;
            const m = try std.fmt.bufPrint(&buf, "enixedit: plan '{s}' is not valid JSON ({s})\n", .{ p, @errorName(err) });
            try err_out.writeAll(m);
            try err_out.flush();
            std.process.exit(2);
        };
        plan = parsed.value;
    } else if (std.mem.eql(u8, verb, "replace")) {
        // Sugar: desugars to a one-edit plan so there is exactly ONE execution path, and the strict
        // validation below cannot be bypassed by taking the "simple" route.
        const file = f_file orelse {
            try err_out.writeAll("enixedit replace: --file is required\n");
            try err_out.flush();
            std.process.exit(2);
        };
        const find = f_find orelse {
            try err_out.writeAll("enixedit replace: --find is required\n");
            try err_out.flush();
            std.process.exit(2);
        };
        const one = try gpa.alloc(Edit, 1);
        one[0] = .{ .file = file, .op = .replace, .find = find, .replace = f_to, .count = f_count };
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
    var line: [1024]u8 = undefined;
    var nfail: usize = 0;
    for (outcomes) |o| {
        if (!o.ok) nfail += 1;
        const t = try std.fmt.bufPrint(&line, "{s} {s}  matches={d} required={d}\n", .{
            if (o.ok) "  ok  " else "  FAIL", o.file, o.matches, o.required,
        });
        try report.appendSlice(gpa, t);
    }

    if (!all_ok) {
        const t = try std.fmt.bufPrint(&line, "enixedit: REFUSED — {d} edit(s) did not match exactly; NOTHING was written.\n", .{nfail});
        try report.appendSlice(gpa, t);
        try err_out.writeAll(report.items);
        try err_out.flush();
        std.process.exit(1);
    }

    if (dry_run) {
        try report.appendSlice(gpa, "enixedit: DRY RUN — all edits validated; nothing written.\n");
        try out.writeAll(report.items);
        try out.flush();
        return;
    }

    // Validated whole-plan; now write. Files are read+rewritten one at a time, but every anchor was
    // already proven present the required number of times, so the remaining failure modes are I/O.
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
    try out.flush();
}

// ---- tests --------------------------------------------------------------------------------------

const testing = std.testing;

test "countOccurrences: non-overlapping, and an EMPTY needle matches nothing" {
    try testing.expectEqual(@as(usize, 3), countOccurrences("a.a.a", "a"));
    try testing.expectEqual(@as(usize, 1), countOccurrences("aaa", "aa")); // non-overlapping
    try testing.expectEqual(@as(usize, 0), countOccurrences("abc", "z"));
    // The load-bearing one: an empty needle must NOT match at every byte boundary, or a typo'd plan
    // silently rewrites the whole file.
    try testing.expectEqual(@as(usize, 0), countOccurrences("abc", ""));
}

test "applyToBuf: each op transforms the anchor as named" {
    const gpa = testing.allocator;
    const src = "hello WORLD end";
    {
        const got = try applyToBuf(gpa, src, .{ .file = "x", .op = .replace, .find = "WORLD", .replace = "zig" });
        defer gpa.free(got);
        try testing.expectEqualStrings("hello zig end", got);
    }
    {
        const got = try applyToBuf(gpa, src, .{ .file = "x", .op = .delete, .find = "WORLD " });
        defer gpa.free(got);
        try testing.expectEqualStrings("hello end", got);
    }
    {
        const got = try applyToBuf(gpa, src, .{ .file = "x", .op = .insert_after, .find = "WORLD", .replace = "!" });
        defer gpa.free(got);
        try testing.expectEqualStrings("hello WORLD! end", got);
    }
    {
        const got = try applyToBuf(gpa, src, .{ .file = "x", .op = .insert_before, .find = "WORLD", .replace = ">" });
        defer gpa.free(got);
        try testing.expectEqualStrings("hello >WORLD end", got);
    }
}

test "validate: an anchor matching the WRONG number of times is refused in BOTH directions" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "x x x" });

    var out: [1]Outcome = undefined;
    // TOO MANY: 3 matches where 1 was asserted.
    try testing.expect(!try validate(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .file = "a.txt", .find = "x", .count = 1 },
    } }, &out));
    try testing.expectEqual(@as(usize, 3), out[0].matches);

    // TOO FEW: 0 matches where 1 was asserted. Verifying only the over-match direction would leave
    // the silent-no-op half unproven — the two failures are opposite and BOTH must be caught.
    try testing.expect(!try validate(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .file = "a.txt", .find = "zzz", .count = 1 },
    } }, &out));
    try testing.expectEqual(@as(usize, 0), out[0].matches);

    // EXACT: 3 asserted, 3 present.
    try testing.expect(try validate(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .file = "a.txt", .find = "x", .count = 3 },
    } }, &out));

    // count:0 asserts ABSENCE — the idempotence check.
    try testing.expect(try validate(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .file = "a.txt", .find = "already-applied", .count = 0 },
    } }, &out));
}

test "validate: a MISSING file fails its edit rather than erroring the run" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var out: [1]Outcome = undefined;
    try testing.expect(!try validate(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .file = "nope.txt", .find = "a", .count = 1 },
    } }, &out));
    try testing.expect(!out[0].ok);
}

test "validate is WHOLE-PLAN: one bad edit condemns the run so nothing half-applies" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "alpha" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "beta" });

    var out: [2]Outcome = undefined;
    // The FIRST edit is perfectly good; the second is not. The point of this test is that a good
    // leading edit does not buy a partial apply — the atomicity invariant is what separates this
    // tool from the inline Python it replaces, where edit 1 lands and edit 2 throws.
    try testing.expect(!try validate(io, gpa, tmp.dir, .{ .edits = &.{
        .{ .file = "a.txt", .find = "alpha", .count = 1 },
        .{ .file = "b.txt", .find = "MISSING", .count = 1 },
    } }, &out));
    try testing.expect(out[0].ok);
    try testing.expect(!out[1].ok);
    // ...and a.txt is untouched, because validate never writes.
    const still = try tmp.dir.readFileAlloc(io, "a.txt", gpa, .limited(1024));
    defer gpa.free(still);
    try testing.expectEqualStrings("alpha", still);
}

test "plan JSON parses with op and count defaulted" {
    const gpa = testing.allocator;
    const text =
        \\{"edits":[{"file":"x.zig","find":"old","replace":"new"}]}
    ;
    const parsed = try std.json.parseFromSlice(Plan, gpa, text, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 1), parsed.value.edits.len);
    try testing.expectEqual(Op.replace, parsed.value.edits[0].op);
    try testing.expectEqual(@as(usize, 1), parsed.value.edits[0].count);
}
