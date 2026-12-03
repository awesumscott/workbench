//! edt -- CLI entry point. Thin shell over `edit.zig`, which owns every verb's logic, the
//! strictness contract, and the verb table `--help`/dispatch below read from (see edit.zig's own doc
//! comment for the full design rationale -- scope, transport ruling, why strictness is the product;
//! docs/design.md, tracker 01M0ZT0WJ). This file does exactly three things: parse
//! argv into the typed inputs `edit.zig`'s functions expect, call them, and render their typed
//! results/errors as today's stdout/stderr text and exit codes -- nothing here decides what a valid
//! plan is or whether an anchor count matched.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const edt = @import("edt");
const edit = edt.edit;
const config = @import("config");

const usage =
    \\edt — strict bulk edits (docs/design.md)
    \\
    \\  edt apply            --plan <plan.json> [--dry-run]
    \\  edt replace          --file <f>|--glob <g> --find <s> --to <s> [--count N]
    \\  edt regex            --file <f>|--glob <g> --find <pat> --to <s> [--count N]
    \\  edt replace_between  --file <f>|--glob <g> --find <s> --until <s> --to <s> [--count N]
    \\  edt append           --file <f>|--glob <g> --to <s>
    \\  edt conflict list|resolve --file <f> ...
    \\
    \\  edt help [<verb>]      every verb also takes --help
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
        const t = try std.mem.print(line, "  FAIL {s}  (glob matched no files)\n", .{g.pattern});
        try report.appendSlice(gpa, t);
    }
    for (res.outcomes) |o| {
        if (!o.ok) nfail += 1;
        const t = if (o.note.len != 0)
            try std.mem.print(line, "{s} {s}  matches={d} required={d}  ({s})\n", .{ if (o.ok) "  ok  " else "  FAIL", o.file, o.matches, o.required, o.note })
        else
            try std.mem.print(line, "{s} {s}  matches={d} required={d}\n", .{ if (o.ok) "  ok  " else "  FAIL", o.file, o.matches, o.required });
        try report.appendSlice(gpa, t);
    }
    if (!res.ok) {
        const t = try std.mem.print(line, "edt: REFUSED -- {d} edit(s) did not match exactly; NOTHING was written.\n", .{nfail});
        try report.appendSlice(gpa, t);
        try err_out.writeAll(report.items);
        try err_out.flush();
        std.process.exit(1);
    }
    if (res.dry_run) {
        try report.appendSlice(gpa, "edt: DRY RUN -- all edits validated; nothing written.\n");
        try out.writeAll(report.items);
        return;
    }
    const done = try std.mem.print(line, "edt: applied {d} edit(s) across {d} file(s).\n", .{ res.outcomes.len, res.files_written.len });
    try report.appendSlice(gpa, done);
    try out.writeAll(report.items);
}

// ---- `.workbench.json` `edt.exclude` discovery (docs/server.md "Config") ------------------------
//
// The hard cutover off edt's own pre-unification `.edt-exclude.json` (Enix 01M2JMMNH, built with
// 01M2HQBYF part 2): the CLI now reads project excludes the same way the MCP `edt_*` tools do
// (`edt_tools.zig`'s `configExcludes`) -- walk up from the call's own root to the first enclosing
// work tree top (`config.findWorkTreeTop`),
// read `.workbench.json` there strictly (`config.loadProjectConfig`), and rebase its raw
// `edt.exclude` entries onto the call's root (`config.rebaseExcludesForRoot`).
//
// The CLI's "root" is implicit (it has no `--root` flag; every path is relative to the process cwd),
// so it is derived here: the process cwd ordinarily, or -- when the call names exactly one target
// via a bare `--file` (never `--glob`, which discovers its own file set FROM cwd) -- that file's own
// directory. This matters even for a verb that never consults excludes at all (`--file` edits do
// not walk a directory tree), because config discovery is strict on every read: a malformed
// `.workbench.json` anywhere up from the CALL'S root is a hard error, so which tree gets discovered
// changes which config file's well-formedness is on the hook.

/// The call's own root per the rule above: `single_file`'s directory when set, else `cwd_abs`.
/// `cwd_abs` and the returned path are both absolute, `gpa`-owned (arena in this CLI, so never
/// freed individually).
fn resolveCallRoot(gpa: std.mem.Allocator, cwd_abs: []const u8, single_file: ?[]const u8) ![]const u8 {
    const target = single_file orelse return cwd_abs;
    const abs_file = if (Io.Dir.path.isAbsolute(target))
        try gpa.dupe(u8, target)
    else
        try Io.Dir.path.resolveAlloc(gpa, &.{ cwd_abs, target });
    return Io.Dir.path.dirname(abs_file) orelse cwd_abs;
}

/// `loadExtraExcludesOutcome`'s result: `ok` (possibly empty) excludes; `refused` for a malformed
/// `.workbench.json` (docs/server.md "strict on every read" -- the CLI's exit-1 REFUSED class,
/// exactly like a count mismatch); `failed` for anything else (an I/O error resolving the work tree
/// or reading the file, or an allocation failure) -- the CLI's ordinary exit-2 usage-class failure.
/// Split from the exit-driving wrapper below purely so this decision logic is unit-testable without
/// a live `std.process.exit` call.
const ExcludeLoadOutcome = union(enum) {
    ok: []const []const u8,
    refused: []const u8,
    failed: []const u8,
};

/// Computes `call_root_abs`'s effective `edt.exclude` list per the module doc comment above, never
/// calling `std.process.exit` itself. No work tree found, or a work tree with no `.workbench.json`,
/// is not an error -- `ok` with an empty list, meaning "no project excludes beyond the built-in set".
fn loadExtraExcludesOutcome(io: Io, gpa: std.mem.Allocator, call_root_abs: []const u8) !ExcludeLoadOutcome {
    const tree_top = config.findWorkTreeTop(io, gpa, call_root_abs) catch |e| {
        return .{ .failed = try gpa.print("cannot resolve work tree for '{s}': {s}", .{ call_root_abs, @errorName(e) }) };
    } orelse return .{ .ok = &[_][]const u8{} };

    const result = config.loadProjectConfig(io, gpa, tree_top) catch |e| {
        return .{ .failed = try gpa.print("cannot read '{s}{c}{s}': {s}", .{ tree_top, Io.Dir.path.sep, config.project_config_filename, @errorName(e) }) };
    };
    const cfg = switch (result) {
        .ok => |c| c,
        .invalid => |p| return .{ .refused = try gpa.print("config {s} (key '{s}'): {s}", .{ p.file, p.key, p.detail }) },
    };
    const rebased = config.rebaseExcludesForRoot(gpa, cfg.edt_exclude, tree_top, call_root_abs) catch |e| {
        return .{ .failed = try gpa.print("cannot rebase excludes: {s}", .{@errorName(e)}) };
    };
    return .{ .ok = rebased };
}

/// The CLI-facing wrapper: prints `loadExtraExcludesOutcome`'s refusal/failure and exits exactly
/// like every other CLI error path (`refused` -> REFUSED, stderr, exit 1; `failed` -> exit 2).
fn loadExtraExcludes(io: Io, gpa: std.mem.Allocator, err_out: *Io.Writer, call_root_abs: []const u8) ![]const []const u8 {
    return switch (try loadExtraExcludesOutcome(io, gpa, call_root_abs)) {
        .ok => |ex| ex,
        .refused => |msg| {
            const m = try gpa.print("edt: REFUSED -- {s}\n", .{msg});
            try err_out.writeAll(m);
            try err_out.flush();
            std.process.exit(1);
        },
        .failed => |msg| {
            const m = try gpa.print("edt: {s}\n", .{msg});
            try err_out.writeAll(m);
            try err_out.flush();
            std.process.exit(2);
        },
    };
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
    // `iterateAllocator`, not `iterate`: the Windows command line must be decoded into a buffer.
    var args_it = try init.minimal.args.iterateAllocator(init.arena.allocator());
    defer args_it.deinit();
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
                try err_out.writeAll("edt: --count must be a non-negative integer\n");
                try err_out.flush();
                std.process.exit(2);
            };
        } else if (std.mem.eql(u8, a, "--hunk") and i + 1 < argv.len) {
            i += 1;
            f_hunk = std.fmt.parseInt(usize, argv[i], 10) catch {
                try err_out.writeAll("edt: --hunk must be a non-negative integer\n");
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
                try err_out.writeAll("edt: --keep must be head, incoming or both\n");
                try err_out.flush();
                std.process.exit(2);
            }
        } else if (sub == null and a.len > 0 and a[0] != '-') {
            sub = a;
        } else {
            var buf: [256]u8 = undefined;
            const m = try std.mem.print(&buf, "edt: unknown argument '{s}' (try: edt {s} --help)\n", .{ a, verb });
            try err_out.writeAll(m);
            try err_out.flush();
            std.process.exit(2);
        }
    }

    const cwd = Io.Dir.cwd();
    var line: [2048]u8 = undefined;

    // Project-specific glob-excludes (01M2GMJN0; `.workbench.json`'s unified `edt.exclude`,
    // 01M2JMMNH/01M2HQBYF): the call's root is `f_file`'s own directory when a single `--file` names
    // the call's one target (never alongside `--glob`), else the process cwd -- see the discovery
    // helpers above.
    // `cwd.realPath` (not `realPathFile`) reads `/proc/self/fd/<handle>`, and `Io.Dir.cwd()`'s handle
    // is the `AT_FDCWD` sentinel, not a real fd -- `realPathFile(io, ".", ...)` opens a real fd for
    // "." first, which is why every other real-cwd resolution in this codebase uses that form.
    var cwd_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd_abs_n = cwd.realPathFile(io, ".", &cwd_buf) catch |err| {
        const m = try std.mem.print(&line, "edt: cannot resolve the current directory: {s}\n", .{@errorName(err)});
        try err_out.writeAll(m);
        try err_out.flush();
        std.process.exit(2);
    };
    const cwd_abs = try gpa.dupe(u8, cwd_buf[0..cwd_abs_n]);
    const single_file = if (f_glob == null) f_file else null;
    const call_root_abs = try resolveCallRoot(gpa, cwd_abs, single_file);
    const extra_excludes = try loadExtraExcludes(io, gpa, err_out, call_root_abs);

    if (std.mem.eql(u8, verb, "conflict")) {
        const file = f_file orelse {
            try err_out.writeAll("edt conflict: --file is required (try: edt conflict --help)\n");
            try err_out.flush();
            std.process.exit(2);
        };
        const sub_v = sub orelse "list";

        if (std.mem.eql(u8, sub_v, "list")) {
            const res = edit.conflictList(io, gpa, cwd, file) catch |err| switch (err) {
                error.CannotRead => {
                    const m = try std.mem.print(&line, "edt: cannot read '{s}'\n", .{file});
                    try err_out.writeAll(m);
                    try err_out.flush();
                    std.process.exit(2);
                },
                error.Unbalanced, error.Nested => {
                    const m = try std.mem.print(&line, "edt: REFUSED -- {s} conflict markers in '{s}'; nothing written.\n", .{ if (err == error.Nested) "nested" else "unbalanced", file });
                    try err_out.writeAll(m);
                    try err_out.flush();
                    std.process.exit(1);
                },
                else => return err,
            };
            const m0 = try std.mem.print(&line, "{s}: {d} conflict hunk(s)\n", .{ file, res.hunks.len });
            try out.writeAll(m0);
            for (res.hunks) |h| {
                const m1 = try std.mem.print(&line, "  hunk {d}  bytes {d}..{d}\n    head    : {s}\n", .{ h.index, h.start, h.end, h.head_preview });
                try out.writeAll(m1);
                const m2 = try std.mem.print(&line, "    incoming: {s}\n", .{h.incoming_preview});
                try out.writeAll(m2);
            }
            return;
        }
        if (!std.mem.eql(u8, sub_v, "resolve")) {
            try err_out.writeAll("edt conflict: subcommand must be `list` or `resolve`\n");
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
                const m = try std.mem.print(&line, "edt: cannot read '{s}'\n", .{file});
                try err_out.writeAll(m);
                try err_out.flush();
                std.process.exit(2);
            },
            error.Unbalanced, error.Nested => {
                const m = try std.mem.print(&line, "edt: REFUSED -- {s} conflict markers in '{s}'; nothing written.\n", .{ if (err == error.Nested) "nested" else "unbalanced", file });
                try err_out.writeAll(m);
                try err_out.flush();
                std.process.exit(1);
            },
            error.KeepRequired => {
                try err_out.writeAll("edt conflict resolve: --keep head|incoming|both is required\n");
                try err_out.flush();
                std.process.exit(2);
            },
            error.FlipRequiresKeepBoth => {
                try err_out.writeAll("edt: --flip only applies to --keep both (it selects which side comes FIRST)\n");
                try err_out.flush();
                std.process.exit(2);
            },
            error.HunkRequired => {
                try err_out.writeAll("edt conflict resolve: --hunk N is required (see `conflict list`)\n");
                try err_out.flush();
                std.process.exit(2);
            },
            else => return err,
        };
        switch (res) {
            .count_mismatch => |cm| {
                const m = try std.mem.print(&line, "edt: REFUSED -- '{s}' has {d} conflict(s), --count asserted {d}; nothing written.\n", .{ cm.file, cm.found, cm.wanted });
                try err_out.writeAll(m);
                try err_out.flush();
                std.process.exit(1);
            },
            .hunk_out_of_range => |ho| {
                const m = try std.mem.print(&line, "edt: REFUSED -- '{s}' has {d} hunk(s); --hunk {d} does not exist.\n", .{ ho.file, ho.found, ho.requested });
                try err_out.writeAll(m);
                try err_out.flush();
                std.process.exit(1);
            },
            .resolved => |r| {
                if (r.dry_run) {
                    const m = try std.mem.print(&line, "DRY RUN -- would resolve '{s}' hunk {d} keeping {s}{s}; {d} hunk(s) would remain.\n", .{ r.file, r.hunk, @tagName(r.keep), if (r.flipped) " (flipped)" else "", r.remaining });
                    try out.writeAll(m);
                    return;
                }
                const m = try std.mem.print(&line, "resolved '{s}' hunk {d} keeping {s}{s}; {d} hunk(s) remain.\n", .{ r.file, r.hunk, @tagName(r.keep), if (r.flipped) " (flipped)" else "", r.remaining });
                try out.writeAll(m);
                return;
            },
        }
    }

    if (flip) {
        try err_out.writeAll("edt: --flip only applies to `conflict resolve --keep both`\n");
        try err_out.flush();
        std.process.exit(2);
    }

    if (std.mem.eql(u8, verb, "apply")) {
        const p = plan_path orelse {
            try err_out.writeAll("edt apply: --plan <file.json> is required\n");
            try err_out.flush();
            std.process.exit(2);
        };
        const text = cwd.readFileAlloc(io, p, gpa, .limited(16 << 20)) catch {
            const m = try std.mem.print(&line, "edt: cannot read plan '{s}'\n", .{p});
            try err_out.writeAll(m);
            try err_out.flush();
            std.process.exit(2);
        };
        const parsed = std.json.parseFromSlice(edit.Plan, gpa, text, .{}) catch |err| {
            const m = try std.mem.print(&line, "edt: plan '{s}' is not valid JSON ({s})\n", .{ p, @errorName(err) });
            try err_out.writeAll(m);
            try err_out.flush();
            std.process.exit(2);
        };
        const res = edit.apply(io, gpa, cwd, parsed.value, .{ .dry_run = dry_run, .extra_excludes = extra_excludes }) catch |err| switch (err) {
            error.NoEdits => {
                try err_out.writeAll("edt: plan contains no edits\n");
                try err_out.flush();
                std.process.exit(2);
            },
            error.BothTargets => {
                try err_out.writeAll("edt: an edit cannot set both `file` and `glob`\n");
                try err_out.flush();
                std.process.exit(2);
            },
            error.MissingTarget => {
                try err_out.writeAll("edt: every edit needs `file` or `glob`\n");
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
            .extra_excludes = extra_excludes,
        }) catch |err| switch (err) {
            error.BothTargets => {
                const m = try std.mem.print(&line, "edt {s}: --file and --glob are mutually exclusive\n", .{verb});
                try err_out.writeAll(m);
                try err_out.flush();
                std.process.exit(2);
            },
            error.MissingTarget => {
                const m = try std.mem.print(&line, "edt {s}: --file or --glob is required (try: edt {s} --help)\n", .{ verb, verb });
                try err_out.writeAll(m);
                try err_out.flush();
                std.process.exit(2);
            },
            error.MissingFind => {
                const m = try std.mem.print(&line, "edt {s}: --find is required\n", .{verb});
                try err_out.writeAll(m);
                try err_out.flush();
                std.process.exit(2);
            },
            error.MissingUntil => {
                try err_out.writeAll("edt replace_between: --until is required (try: edt replace_between --help)\n");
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

// ---- `.workbench.json` `edt.exclude` discovery (the hard cutover, 01M2JMMNH/01M2HQBYF) ----------

const testing = std.testing;
const ts = @import("test_support");

fn realTmpPath(gpa: std.mem.Allocator, io: Io, tmp: *testing.TmpDir) ![]const u8 {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    return gpa.dupe(u8, buf[0..n]);
}

test "loadExtraExcludesOutcome: the CLI honours a .workbench.json exclude" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try realTmpPath(gpa, io, &tmp);
    defer gpa.free(root);
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = ".workbench.json", .data = "{\"edt\":{\"exclude\":[\"excluded_dir\"]}}" });

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const outcome = try loadExtraExcludesOutcome(io, arena_state.allocator(), root);
    try testing.expect(outcome == .ok);
    try testing.expectEqual(@as(usize, 1), outcome.ok.len);
    try testing.expectEqualStrings("excluded_dir", outcome.ok[0]);
}

test "loadExtraExcludesOutcome: a LONE .edt-exclude.json is NOT honoured -- proves the cutover" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try realTmpPath(gpa, io, &tmp);
    defer gpa.free(root);
    try tmp.dir.createDir(io, ".git", .default_dir);
    // ONLY the legacy file, naming the exact pre-unification filename -- no `.workbench.json` at all.
    try tmp.dir.writeFile(io, .{ .sub_path = ".edt-exclude.json", .data = "{\"exclude\":[\"excluded_dir\"]}" });

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const outcome = try loadExtraExcludesOutcome(io, arena_state.allocator(), root);
    try testing.expect(outcome == .ok);
    try testing.expectEqual(@as(usize, 0), outcome.ok.len);
}

test "loadExtraExcludesOutcome: a malformed .workbench.json is refused, naming the file and key" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try realTmpPath(gpa, io, &tmp);
    defer gpa.free(root);
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = ".workbench.json", .data = "{\"edt\":{\"exclude\":5}}" });

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const outcome = try loadExtraExcludesOutcome(io, arena_state.allocator(), root);
    try testing.expect(outcome == .refused);
    try testing.expect(std.mem.find(u8, outcome.refused, ".workbench.json") != null);
    try testing.expect(std.mem.find(u8, outcome.refused, "edt.exclude") != null);
}

test "resolveCallRoot + loadExtraExcludesOutcome: anchoring is rebased for a subdirectory call" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try realTmpPath(gpa, io, &tmp);
    defer gpa.free(root);
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.createDirPath(io, ".claude");
    try tmp.dir.writeFile(io, .{ .sub_path = ".workbench.json", .data = "{\"edt\":{\"exclude\":[\".claude/worktrees\"]}}" });

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const gp = arena_state.allocator();

    // A --glob call rooted at `.claude` (single_file = null: the call root falls back to cwd, which
    // this test sets to the subdirectory directly, mirroring a caller invoking `edt` from there).
    const sub_root = try Io.Dir.path.join(gp, &.{ root, ".claude" });
    const outcome = try loadExtraExcludesOutcome(io, gp, sub_root);
    try testing.expect(outcome == .ok);
    try testing.expectEqual(@as(usize, 1), outcome.ok.len);
    // Rebased onto the subdirectory root: ".claude/worktrees" (anchored at the tree top) becomes the
    // subdirectory-relative "worktrees", per config.rebaseExcludesForRoot's own rule.
    try testing.expectEqualStrings("worktrees", outcome.ok[0]);
}

test "resolveCallRoot: a single --file's own directory is the call root, not cwd" {
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const gp = arena_state.allocator();

    const cwd_abs = "/repo";
    // A relative --file under a subdirectory: the call root is that subdirectory, joined onto cwd.
    const root1 = try resolveCallRoot(gp, cwd_abs, "sub/dir/file.zig");
    try testing.expectEqualStrings(if (ts.is_windows) "\\repo\\sub\\dir" else "/repo/sub/dir", root1);

    // No --file (a --glob or --plan call): the call root is cwd itself.
    const root2 = try resolveCallRoot(gp, cwd_abs, null);
    try testing.expectEqualStrings(cwd_abs, root2);
}

// The `edit`/`rx` test-reachability forcer moved to `edt.zig` (the library's own module root) as
// part of the extraction (01M2GMJN0) -- `zig build test` runs a dedicated test artifact rooted at
// `edt.zig`, so main.zig no longer needs its own copy. See edt.zig's `test { refAllDecls(edit); }`
// for the mechanism and why it is needed at all.
