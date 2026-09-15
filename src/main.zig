//! enixedit -- CLI entry point. Thin shell over `edit.zig`, which owns every verb's logic, the
//! strictness contract, and the verb table `--help`/dispatch below read from (see edit.zig's own doc
//! comment for the full design rationale -- scope, transport ruling, why strictness is the product;
//! docs/design/process/enixedit.md, tracker 01M0ZT0WJ). This file does exactly three things: parse
//! argv into the typed inputs `edit.zig`'s functions expect, call them, and render their typed
//! results/errors as today's stdout/stderr text and exit codes -- nothing here decides what a valid
//! plan is or whether an anchor count matched.

const std = @import("std");
const Io = std.Io;
const edit = @import("edit.zig");

const usage =
    \\enixedit — strict bulk edits (docs/design/process/enixedit.md)
    \\
    \\  enixedit apply            --plan <plan.json> [--dry-run]
    \\  enixedit replace          --file <f>|--glob <g> --find <s> --to <s> [--count N]
    \\  enixedit regex            --file <f>|--glob <g> --find <pat> --to <s> [--count N]
    \\  enixedit replace_between  --file <f>|--glob <g> --find <s> --until <s> --to <s> [--count N]
    \\  enixedit append           --file <f>|--glob <g> --to <s>
    \\  enixedit conflict list|resolve --file <f> ...
    \\
    \\  enixedit help [<verb>]      every verb also takes --help
    \\
    \\STRICT BY DESIGN: `count` is an ASSERTION, not a limit. An anchor matching any other number of
    \\times fails the WHOLE run and writes nothing. count:0 asserts absence (an idempotence check).
    \\Nothing is written unless every edit validates. --glob discovers the file set instead of naming
    \\it; count is then enforced PER FILE, and a glob matching zero files is its own refusal.
;

fn wantsHelp(args: []const []const u8) bool {
    for (args) |a| if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) return true;
    return false;
}

/// Render one `apply`/`simpleEdit` result exactly as the pre-split CLI printed it inline: every
/// empty-glob FAIL line, then every per-edit outcome line (ok or FAIL), then the whole-run verdict --
/// REFUSED (stderr, exit 1), DRY RUN (stdout), or applied-count (stdout).
fn renderApply(gpa: std.mem.Allocator, out: *Io.Writer, err_out: *Io.Writer, line: []u8, res: edit.ApplyResult) !void {
    var report: std.ArrayList(u8) = .empty;
    var nfail: usize = res.empty_globs.len;
    for (res.empty_globs) |g| {
        const t = try std.fmt.bufPrint(line, "  FAIL {s}  (glob matched no files)\n", .{g.pattern});
        try report.appendSlice(gpa, t);
    }
    for (res.outcomes) |o| {
        if (!o.ok) nfail += 1;
        const t = if (o.note.len != 0)
            try std.fmt.bufPrint(line, "{s} {s}  matches={d} required={d}  ({s})\n", .{ if (o.ok) "  ok  " else "  FAIL", o.file, o.matches, o.required, o.note })
        else
            try std.fmt.bufPrint(line, "{s} {s}  matches={d} required={d}\n", .{ if (o.ok) "  ok  " else "  FAIL", o.file, o.matches, o.required });
        try report.appendSlice(gpa, t);
    }
    if (!res.ok) {
        const t = try std.fmt.bufPrint(line, "enixedit: REFUSED -- {d} edit(s) did not match exactly; NOTHING was written.\n", .{nfail});
        try report.appendSlice(gpa, t);
        try err_out.writeAll(report.items);
        try err_out.flush();
        std.process.exit(1);
    }
    if (res.dry_run) {
        try report.appendSlice(gpa, "enixedit: DRY RUN -- all edits validated; nothing written.\n");
        try out.writeAll(report.items);
        return;
    }
    const done = try std.fmt.bufPrint(line, "enixedit: applied {d} edit(s) across {d} file(s).\n", .{ res.outcomes.len, res.files_written.len });
    try report.appendSlice(gpa, done);
    try out.writeAll(report.items);
}

// ---- driver -------------------------------------------------------------------------------------

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var arena_state = std.heap.ArenaAllocator.init(init.gpa);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();

    // STREAMING, not the default positional `writer()` — the same load-bearing choice enixdeploy's
    // `main` documents at length (01M1G7F9K, measured 2026-09-02; enixnet-zig's `sink.zig` carries
    // the full argument). `Io.File.writer()` writes POSITIONALLY: each writer owns a `pos` starting
    // at 0 and issues `pwrite`. On a TTY or a pipe that silently degrades to streaming, so the bug
    // is invisible; under `> log 2>&1` both fds are ONE regular file and `out` and `err_out` each
    // overwrite the other from offset 0. Constructing them once does not help — the collision is
    // BETWEEN the two writers.
    var out_buf: [4096]u8 = undefined;
    var out_w = Io.File.stdout().writerStreaming(io, &out_buf);
    const out = &out_w.interface;
    defer out.flush() catch {};
    var err_buf: [4096]u8 = undefined;
    var err_w = Io.File.stderr().writerStreaming(io, &err_buf);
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
            if (edit.helpFor(argv[2])) |t| {
                try out.writeAll(t);
                try out.writeAll("\n");
                return;
            }
        }
        try out.writeAll(usage ++ "\n");
        return;
    }
    if (wantsHelp(argv[2..])) {
        try out.writeAll(edit.helpFor(verb) orelse usage);
        try out.writeAll("\n");
        return;
    }

    var dry_run = false;
    var flip = false;
    var plan_path: ?[]const u8 = null;
    var f_file: ?[]const u8 = null;
    var f_glob: ?[]const u8 = null;
    var f_find: ?[]const u8 = null;
    var f_until: ?[]const u8 = null;
    var f_to: []const u8 = "";
    var f_count: ?usize = null;
    var f_hunk: ?usize = null;
    var f_keep: ?edit.Keep = null;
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
        } else if (std.mem.eql(u8, a, "--glob") and i + 1 < argv.len) {
            i += 1;
            f_glob = argv[i];
        } else if (std.mem.eql(u8, a, "--find") and i + 1 < argv.len) {
            i += 1;
            f_find = argv[i];
        } else if (std.mem.eql(u8, a, "--until") and i + 1 < argv.len) {
            i += 1;
            f_until = argv[i];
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
        const sub_v = sub orelse "list";

        if (std.mem.eql(u8, sub_v, "list")) {
            const res = edit.conflictList(io, gpa, cwd, file) catch |err| switch (err) {
                error.CannotRead => {
                    const m = try std.fmt.bufPrint(&line, "enixedit: cannot read '{s}'\n", .{file});
                    try err_out.writeAll(m);
                    try err_out.flush();
                    std.process.exit(2);
                },
                error.Unbalanced, error.Nested => {
                    const m = try std.fmt.bufPrint(&line, "enixedit: REFUSED -- {s} conflict markers in '{s}'; nothing written.\n", .{ if (err == error.Nested) "nested" else "unbalanced", file });
                    try err_out.writeAll(m);
                    try err_out.flush();
                    std.process.exit(1);
                },
                else => return err,
            };
            const m0 = try std.fmt.bufPrint(&line, "{s}: {d} conflict hunk(s)\n", .{ file, res.hunks.len });
            try out.writeAll(m0);
            for (res.hunks) |h| {
                const m1 = try std.fmt.bufPrint(&line, "  hunk {d}  bytes {d}..{d}\n    head    : {s}\n", .{ h.index, h.start, h.end, h.head_preview });
                try out.writeAll(m1);
                const m2 = try std.fmt.bufPrint(&line, "    incoming: {s}\n", .{h.incoming_preview});
                try out.writeAll(m2);
            }
            return;
        }
        if (!std.mem.eql(u8, sub_v, "resolve")) {
            try err_out.writeAll("enixedit conflict: subcommand must be `list` or `resolve`\n");
            try err_out.flush();
            std.process.exit(2);
        }

        const res = edit.conflictResolve(io, gpa, cwd, .{
            .file = file,
            .hunk = f_hunk,
            .keep = f_keep,
            .flip = flip,
            .count = f_count,
            .dry_run = dry_run,
        }) catch |err| switch (err) {
            error.CannotRead => {
                const m = try std.fmt.bufPrint(&line, "enixedit: cannot read '{s}'\n", .{file});
                try err_out.writeAll(m);
                try err_out.flush();
                std.process.exit(2);
            },
            error.Unbalanced, error.Nested => {
                const m = try std.fmt.bufPrint(&line, "enixedit: REFUSED -- {s} conflict markers in '{s}'; nothing written.\n", .{ if (err == error.Nested) "nested" else "unbalanced", file });
                try err_out.writeAll(m);
                try err_out.flush();
                std.process.exit(1);
            },
            error.KeepRequired => {
                try err_out.writeAll("enixedit conflict resolve: --keep head|incoming|both is required\n");
                try err_out.flush();
                std.process.exit(2);
            },
            error.FlipRequiresKeepBoth => {
                try err_out.writeAll("enixedit: --flip only applies to --keep both (it selects which side comes FIRST)\n");
                try err_out.flush();
                std.process.exit(2);
            },
            error.HunkRequired => {
                try err_out.writeAll("enixedit conflict resolve: --hunk N is required (see `conflict list`)\n");
                try err_out.flush();
                std.process.exit(2);
            },
            else => return err,
        };
        switch (res) {
            .count_mismatch => |cm| {
                const m = try std.fmt.bufPrint(&line, "enixedit: REFUSED -- '{s}' has {d} conflict(s), --count asserted {d}; nothing written.\n", .{ cm.file, cm.found, cm.wanted });
                try err_out.writeAll(m);
                try err_out.flush();
                std.process.exit(1);
            },
            .hunk_out_of_range => |ho| {
                const m = try std.fmt.bufPrint(&line, "enixedit: REFUSED -- '{s}' has {d} hunk(s); --hunk {d} does not exist.\n", .{ ho.file, ho.found, ho.requested });
                try err_out.writeAll(m);
                try err_out.flush();
                std.process.exit(1);
            },
            .resolved => |r| {
                if (r.dry_run) {
                    const m = try std.fmt.bufPrint(&line, "DRY RUN -- would resolve '{s}' hunk {d} keeping {s}{s}; {d} hunk(s) would remain.\n", .{ r.file, r.hunk, @tagName(r.keep), if (r.flipped) " (flipped)" else "", r.remaining });
                    try out.writeAll(m);
                    return;
                }
                const m = try std.fmt.bufPrint(&line, "resolved '{s}' hunk {d} keeping {s}{s}; {d} hunk(s) remain.\n", .{ r.file, r.hunk, @tagName(r.keep), if (r.flipped) " (flipped)" else "", r.remaining });
                try out.writeAll(m);
                return;
            },
        }
    }

    if (flip) {
        try err_out.writeAll("enixedit: --flip only applies to `conflict resolve --keep both`\n");
        try err_out.flush();
        std.process.exit(2);
    }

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
        const parsed = std.json.parseFromSlice(edit.Plan, gpa, text, .{}) catch |err| {
            const m = try std.fmt.bufPrint(&line, "enixedit: plan '{s}' is not valid JSON ({s})\n", .{ p, @errorName(err) });
            try err_out.writeAll(m);
            try err_out.flush();
            std.process.exit(2);
        };
        const res = edit.apply(io, gpa, cwd, parsed.value, .{ .dry_run = dry_run }) catch |err| switch (err) {
            error.NoEdits => {
                try err_out.writeAll("enixedit: plan contains no edits\n");
                try err_out.flush();
                std.process.exit(2);
            },
            error.BothTargets => {
                try err_out.writeAll("enixedit: an edit cannot set both `file` and `glob`\n");
                try err_out.flush();
                std.process.exit(2);
            },
            error.MissingTarget => {
                try err_out.writeAll("enixedit: every edit needs `file` or `glob`\n");
                try err_out.flush();
                std.process.exit(2);
            },
            else => return err,
        };
        try renderApply(gpa, out, err_out, &line, res);
        return;
    }

    if (std.mem.eql(u8, verb, "replace") or std.mem.eql(u8, verb, "regex") or std.mem.eql(u8, verb, "append") or std.mem.eql(u8, verb, "replace_between")) {
        const op: edit.SimpleOp = if (std.mem.eql(u8, verb, "regex"))
            .regex
        else if (std.mem.eql(u8, verb, "append"))
            .append
        else if (std.mem.eql(u8, verb, "replace_between"))
            .replace_between
        else
            .replace;
        const res = edit.simpleEdit(io, gpa, cwd, .{
            .op = op,
            .file = f_file,
            .glob = f_glob,
            .find = f_find,
            .until = f_until,
            .replace = f_to,
            .count = f_count,
            .dry_run = dry_run,
        }) catch |err| switch (err) {
            error.BothTargets => {
                const m = try std.fmt.bufPrint(&line, "enixedit {s}: --file and --glob are mutually exclusive\n", .{verb});
                try err_out.writeAll(m);
                try err_out.flush();
                std.process.exit(2);
            },
            error.MissingTarget => {
                const m = try std.fmt.bufPrint(&line, "enixedit {s}: --file or --glob is required (try: enixedit {s} --help)\n", .{ verb, verb });
                try err_out.writeAll(m);
                try err_out.flush();
                std.process.exit(2);
            },
            error.MissingFind => {
                const m = try std.fmt.bufPrint(&line, "enixedit {s}: --find is required\n", .{verb});
                try err_out.writeAll(m);
                try err_out.flush();
                std.process.exit(2);
            },
            error.MissingUntil => {
                try err_out.writeAll("enixedit replace_between: --until is required (try: enixedit replace_between --help)\n");
                try err_out.flush();
                std.process.exit(2);
            },
            else => return err,
        };
        try renderApply(gpa, out, err_out, &line, res);
        return;
    }

    try err_out.writeAll(usage ++ "\n");
    try err_out.flush();
    std.process.exit(2);
}

// ---- tests --------------------------------------------------------------------------------------

test "wantsHelp finds the flag anywhere in the args" {
    try std.testing.expect(wantsHelp(&.{ "--file", "x", "--help" }));
    try std.testing.expect(wantsHelp(&.{"-h"}));
    try std.testing.expect(!wantsHelp(&.{ "--file", "x" }));
}

// `edit`'s own `test` blocks (and, transitively via ITS `test` blocks referencing `rx`, `rx.zig`'s)
// are only collected into this test binary when something in a TEST-reachable path references the
// file -- a plain call from `main()` (ordinary, non-test code) does not propagate that. Before the
// split, `main.zig`'s own test blocks called straight into what is now `edit.zig`'s logic, which is
// what pulled `rx.zig`'s tests in too; splitting the logic out silently dropped that path. This line
// restores it explicitly rather than leaving 39 tests uncollected while `zig build enixedit-test`
// still reports green.
test {
    std.testing.refAllDecls(edit);
}
