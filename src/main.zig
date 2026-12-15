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
const platform = @import("platform");
const mcp = @import("mcp");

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
    \\
    \\
++ edit.exit_legend;

fn wantsHelp(args: []const []const u8) bool {
    for (args) |a| if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) return true;
    return false;
}

/// How an `apply`/`simpleEdit` run ended, and so which stream the report goes to and the exit code.
/// Split from the printing (`renderApply`) the way `loadExtraExcludesOutcome` is split from its
/// exit-driving wrapper: the decision is unit-testable without a live `std.process.exit`.
const ApplyVerdict = enum {
    /// Every edit validated and every file was written: stdout, exit 0.
    applied,
    /// Every edit validated; `--dry-run` wrote nothing: stdout, exit 0.
    dry_run,
    /// An edit was refused (count mismatch, bad pattern/replacement, line endings; or a glob matched nothing); NOTHING was written: stderr, exit 1.
    refused,
    /// Validation passed but a file's write failed partway: stderr, exit 3. The tree may be partly
    /// changed, which is why this is not exit 1 ("nothing was written").
    write_failed,

    fn exitCode(v: ApplyVerdict) u8 {
        return switch (v) {
            .applied, .dry_run => 0,
            .refused => 1,
            .write_failed => 3,
        };
    }
};

fn applyVerdict(res: edit.ApplyResult) ApplyVerdict {
    // Exit 3 means the tree may be partly changed, so it needs a file to have been replaced. A write
    // failure with nothing replaced (a staging failure, or the very first rename) changed nothing: it
    // is a refusal, exit 1.
    if (res.write_failed != null and res.files_written.len != 0) return .write_failed;
    if (!res.ok) return .refused;
    return if (res.dry_run) .dry_run else .applied;
}

/// Render one `apply`/`simpleEdit` result: every empty-glob FAIL line, then every per-edit outcome
/// line (ok or FAIL), then the whole-run verdict. The report is written straight through the writer
/// (no fixed-size line buffer: a path of any length prints) to stdout, or to stderr for a refusal or a
/// failed write. Returns the verdict; the caller flushes and exits with `ApplyVerdict.exitCode`.
fn renderApply(out: *Io.Writer, err_out: *Io.Writer, res: edit.ApplyResult) Io.Writer.Error!ApplyVerdict {
    const verdict = applyVerdict(res);
    const w = switch (verdict) {
        .applied, .dry_run => out,
        .refused, .write_failed => err_out,
    };
    var nfail: usize = res.empty_globs.len;
    for (res.empty_globs) |g| try w.print("  FAIL {s}  (glob matched no files)\n", .{g.pattern});
    for (res.outcomes) |o| {
        if (!o.ok) nfail += 1;
        const mark = if (o.ok) "  ok  " else "  FAIL";
        if (o.note.len != 0)
            try w.print("{s} {s}  matches={d} required={d}  ({s})\n", .{ mark, o.file, o.matches, o.required, o.note })
        else
            try w.print("{s} {s}  matches={d} required={d}\n", .{ mark, o.file, o.matches, o.required });
        // Where each match is, and what it becomes: on a refusal, a dry run and an apply alike.
        for (o.sites) |site| {
            try w.print("       {s}:{d}:{d}  \"{s}\" -> \"{s}\"{s}\n", .{ o.file, site.line, site.col, site.before, site.after, if (site.truncated) "  (preview cut)" else "" });
        }
        if (o.sites_truncated != 0) try w.print("       ... and {d} more match(es) not listed\n", .{o.sites_truncated});
    }
    switch (verdict) {
        .refused => if (res.stage_failed) |sf| {
            try w.print("edt: REFUSED -- cannot write '{s}' ({s}); NOTHING was written.\n", .{ sf.file, @errorName(sf.err) });
        } else if (res.write_failed) |wf| {
            try w.print("edt: REFUSED -- renaming over '{s}' failed ({s}); NOTHING was written.\n", .{ wf.file, @errorName(wf.err) });
        } else try w.print("edt: REFUSED -- {d} edit(s) were refused (a count that did not match, a bad pattern or `$` replacement, or a line-ending refusal: see the notes above); NOTHING was written.\n", .{nfail}),
        .dry_run => try w.writeAll("edt: DRY RUN -- all edits validated; nothing written.\n"),
        .applied => try w.print("edt: applied {d} edit(s) across {d} file(s).\n", .{ res.outcomes.len, res.files_written.len }),
        .write_failed => {
            const wf = res.write_failed.?;
            try w.print("edt: WRITE FAILED on '{s}' ({s}) -- that file is unchanged; the plan is PARTLY APPLIED.\n", .{ wf.file, @errorName(wf.err) });
            try w.print("edt: {d} file(s) were written before it:\n", .{res.files_written.len});
            for (res.files_written) |f| try w.print("  wrote {s}\n", .{f});
            try w.writeAll("edt: every file after the failed one was not attempted.\n");
        },
    }
    // A temp file that could not be removed is the user's to delete: never silent.
    if (res.write_failed) |wf| if (wf.leftover_temp) |t| try w.print("edt: could not remove temp file '{s}'; delete it.\n", .{t});
    if (res.stage_failed) |sf| if (sf.leftover_temp) |t| try w.print("edt: could not remove temp file '{s}'; delete it.\n", .{t});
    for (res.leftover_temps) |t| try w.print("edt: could not remove temp file '{s}'; delete it.\n", .{t});
    return verdict;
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
    const tree_top = config.findWorkTreeTop(io, call_root_abs) catch |e| {
        return .{ .failed = try gpa.print("cannot resolve work tree for '{s}': {s}", .{ call_root_abs, @errorName(e) }) };
    } orelse return .{ .ok = &[_][]const u8{} };

    const result = config.loadProjectConfig(io, gpa, tree_top) catch |e| {
        return .{ .failed = try gpa.print("cannot read '{s}{c}{s}': {s}", .{ tree_top, Io.Dir.path.sep, config.project_config_filename, @errorName(e) }) };
    };
    const cfg = switch (result) {
        .ok => |c| c,
        .invalid => |p| return .{ .refused = try gpa.print("{f}", .{p}) },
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
        .refused => |msg| die(err_out, 1, "edt: REFUSED -- {s}", .{msg}),
        .failed => |msg| die(err_out, 2, "edt: {s}", .{msg}),
    };
}

// ---- argv parsing -------------------------------------------------------------------------------

/// Every flag any verb takes, spelled as `edit.verb_table` spells the param (`--dry-run` is
/// `dry_run`). The table is the one authority on which verb takes which: `parseFlags` accepts a flag
/// only for a verb whose `params` list it, so a flag can never be parsed and then ignored.
const Flag = enum { plan, dry_run, file, glob, find, until, to, to_file, count, hunk, keep, flip };

/// `--dry-run` and `--dry_run` both name `dry_run`.
fn flagOf(name: []const u8) ?Flag {
    inline for (@typeInfo(Flag).@"enum".field_names) |fname| {
        if (name.len == fname.len) {
            for (name, fname) |a, b| {
                if (a != b and !(a == '-' and b == '_')) break;
            } else return @field(Flag, fname);
        }
    }
    return null;
}

const Flags = struct {
    dry_run: bool = false,
    flip: bool = false,
    plan: ?[]const u8 = null,
    file: ?[]const u8 = null,
    glob: ?[]const u8 = null,
    find: ?[]const u8 = null,
    until: ?[]const u8 = null,
    to: []const u8 = "",
    /// `--to` was given (an empty `--to ""` is a real value for `conflict resolve --keep text`).
    to_given: bool = false,
    to_file: ?[]const u8 = null,
    count: ?usize = null,
    hunk: ?usize = null,
    keep: ?edit.KeepSide = null,
    /// `keep` and `flip` joined (`edit.keepOf`); set for `conflict resolve`, which requires it.
    keep_typed: ?edit.Keep = null,
    /// `conflict`'s `list`/`resolve` word.
    sub: ?[]const u8 = null,
};

fn isGiven(f: Flags, flag: Flag) bool {
    return switch (flag) {
        .plan => f.plan != null,
        .file => f.file != null,
        .glob => f.glob != null,
        .find => f.find != null,
        .until => f.until != null,
        .to => true, // defaults to empty
        .to_file => f.to_file != null,
        .count => f.count != null,
        .hunk => f.hunk != null,
        .keep => f.keep != null,
        .dry_run => f.dry_run,
        .flip => f.flip,
    };
}

/// A param name as its flag is spelled (`dry_run` is `--dry-run`; every other name is its own flag).
/// Only names `edit.verb_table` declares reach here, so one special case is enough.
fn dashed(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "dry_run")) return "dry-run";
    return name;
}

const ParsedFlags = union(enum) {
    ok: Flags,
    /// A ready-to-print usage message (newline-terminated): exit 2.
    usage: []const u8,
};

fn usageMsg(gpa: std.mem.Allocator, comptime fmt: []const u8, args: anytype) std.mem.Allocator.Error!ParsedFlags {
    return .{ .usage = try gpa.print(fmt ++ "\n", args) };
}

/// Parse `args` (everything after the verb) for `verb`. Pure: messages are allocated, never printed,
/// so there is no fixed buffer for a long argument to overflow, and a test sees exactly what the CLI
/// would say. A flag the verb's table entry does not declare is refused (exit 2) -- `apply --count 3`
/// used to drop the count and `replace --until X` the anchor.
fn parseFlags(gpa: std.mem.Allocator, verb: edit.VerbSpec, args: []const []const u8) std.mem.Allocator.Error!ParsedFlags {
    var f: Flags = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (a.len > 2 and std.mem.startsWith(u8, a, "--")) {
            const flag = flagOf(a[2..]) orelse return usageMsg(gpa, "edt: unknown argument '{s}' (try: edt {s} --help)", .{ a, verb.name });
            if (!edit.verbHasParam(verb, @tagName(flag)))
                return usageMsg(gpa, "edt {s}: {s} does not apply to `{s}` (try: edt {s} --help)", .{ verb.name, a, verb.name, verb.name });
            switch (flag) {
                .dry_run => f.dry_run = true,
                .flip => f.flip = true,
                else => {
                    i += 1;
                    if (i >= args.len) return usageMsg(gpa, "edt {s}: {s} needs a value (try: edt {s} --help)", .{ verb.name, a, verb.name });
                    const v = args[i];
                    switch (flag) {
                        .plan => f.plan = v,
                        .file => f.file = v,
                        .glob => f.glob = v,
                        .find => f.find = v,
                        .until => f.until = v,
                        .to => {
                            f.to = v;
                            f.to_given = true;
                        },
                        .to_file => f.to_file = v,
                        .count => f.count = std.fmt.parseInt(usize, v, 10) catch
                            return usageMsg(gpa, "edt: --count must be a non-negative integer", .{}),
                        .hunk => f.hunk = std.fmt.parseInt(usize, v, 10) catch
                            return usageMsg(gpa, "edt: --hunk must be a non-negative integer", .{}),
                        .keep => f.keep = std.meta.stringToEnum(edit.KeepSide, v) orelse
                            return usageMsg(gpa, "edt: --keep must be head, incoming, both or text", .{}),
                        .dry_run, .flip => unreachable,
                    }
                },
            }
        } else if (edit.verbHasParam(verb, "mode") and f.sub == null and a.len > 0 and a[0] != '-') {
            f.sub = a;
        } else {
            return usageMsg(gpa, "edt: unknown argument '{s}' (try: edt {s} --help)", .{ a, verb.name });
        }
    }
    if (edit.verbHasParam(verb, "mode")) {
        const sub = f.sub orelse "list";
        if (std.mem.eql(u8, sub, "list")) {
            // `list` carries only `file` and the optional `count` assertion; the rest is `resolve`'s.
            const resolve_only = [_]struct { name: []const u8, given: bool }{
                .{ .name = "--hunk", .given = f.hunk != null },
                .{ .name = "--keep", .given = f.keep != null },
                .{ .name = "--flip", .given = f.flip },
                .{ .name = "--to", .given = f.to_given },
                .{ .name = "--to-file", .given = f.to_file != null },
                .{ .name = "--dry-run", .given = f.dry_run },
            };
            for (resolve_only) |r| if (r.given)
                return usageMsg(gpa, "edt conflict list: {s} only applies to `conflict resolve`", .{r.name});
        } else if (!std.mem.eql(u8, sub, "resolve")) {
            return usageMsg(gpa, "edt conflict: subcommand must be `list` or `resolve`", .{});
        } else {
            // `flip` only means something under `--keep both`; the typed API makes the rest
            // unrepresentable, so the refusal is made here, where the two flags are still separate.
            // `--to-file`'s bytes are read later (this parse is pure), so a placeholder stands in for
            // them here: the shape checks need only whether the text was given.
            if (f.to_given and f.to_file != null) return usageMsg(gpa, "edt conflict resolve: --to and --to-file are mutually exclusive", .{});
            const to: ?[]const u8 = if (f.to_given) f.to else if (f.to_file != null) "" else null;
            f.keep_typed = edit.keepOf(f.keep, f.flip, to) catch |err| switch (err) {
                error.FlipRequiresKeepBoth => return usageMsg(gpa, "edt: --flip only applies to --keep both (it selects which side comes FIRST)", .{}),
                error.ArgNotApplicable => return usageMsg(gpa, "edt conflict resolve: --to / --to-file only apply to --keep text", .{}),
                error.TextRequired => return usageMsg(gpa, "edt conflict resolve: --keep text needs --to <s> or --to-file <path>", .{}),
                error.KeepRequired => null,
            };
            if (f.keep_typed == null) return usageMsg(gpa, "edt conflict resolve: --keep head|incoming|both|text is required", .{});
            if (f.hunk == null) return usageMsg(gpa, "edt conflict resolve: --hunk N is required (see `conflict list`)", .{});
        }
    }
    // Required arguments, from the table, and the file/glob pair: all usage failures, so all of them
    // come before any config is read.
    for (verb.params) |p| {
        if (!p.required or std.mem.eql(u8, p.name, "mode")) continue;
        const flag = flagOf(p.name).?;
        if (!isGiven(f, flag)) return usageMsg(gpa, "edt {s}: --{s} is required (try: edt {s} --help)", .{ verb.name, dashed(p.name), verb.name });
    }
    if (edit.verbHasParam(verb, "file") and edit.verbHasParam(verb, "glob")) {
        if (f.file != null and f.glob != null) return usageMsg(gpa, "edt {s}: --file and --glob are mutually exclusive", .{verb.name});
        if (f.file == null and f.glob == null) return usageMsg(gpa, "edt {s}: --file or --glob is required (try: edt {s} --help)", .{ verb.name, verb.name });
    }
    return .{ .ok = f };
}

/// What argv asks for before any file or config is touched: help text, a usage failure, or a verb to
/// run with its flags. Config discovery comes AFTER this, so `edt bogusverb` in a tree whose
/// `.workbench.json` is malformed says "usage", not the config error.
const Preflight = union(enum) {
    /// Print to stdout, exit 0.
    help: []const u8,
    /// Print to stderr, exit 2.
    usage: []const u8,
    run: struct { verb: edit.VerbSpec, flags: Flags },
};

fn preflight(gpa: std.mem.Allocator, argv: []const []const u8) std.mem.Allocator.Error!Preflight {
    if (argv.len < 2) return .{ .usage = usage ++ "\n" };
    // Help routing BEFORE dispatch, so `--help` is never parsed as a flag VALUE.
    const verb_name = argv[1];
    if (std.mem.eql(u8, verb_name, "help") or std.mem.eql(u8, verb_name, "-h") or std.mem.eql(u8, verb_name, "--help")) {
        if (argv.len > 2) {
            if (edit.helpFor(argv[2])) |t| return .{ .help = try gpa.print("{s}\n", .{t}) };
        }
        return .{ .help = usage ++ "\n" };
    }
    if (wantsHelp(argv[2..])) return .{ .help = try gpa.print("{s}\n", .{edit.helpFor(verb_name) orelse usage}) };
    const verb = edit.findVerb(verb_name) orelse return .{ .usage = usage ++ "\n" };
    return switch (try parseFlags(gpa, verb, argv[2..])) {
        .usage => |m| .{ .usage = m },
        .ok => |f| .{ .run = .{ .verb = verb, .flags = f } },
    };
}

/// The plan file's text as a typed `Plan`, or the one-line reason it is not. Parsed with the same strict
/// parser `edt_apply` uses (`mcp.parseArgsStrict`), not plain `std.json`: that accepts `"op":2` as an enum
/// ordinal, an unknown key as nothing, and a wrong-typed field as a coercion.
const PlanParse = union(enum) {
    ok: edit.Plan,
    invalid: []const u8,
};

fn parsePlan(gpa: std.mem.Allocator, path: []const u8, text: []const u8) std.mem.Allocator.Error!PlanParse {
    const value = std.json.parseFromSliceLeaky(std.json.Value, gpa, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .invalid = try gpa.print("plan '{s}' is not valid JSON ({s})", .{ path, @errorName(err) }) },
    };
    const pj = switch (try mcp.parseArgsStrict(edit.PlanJson, gpa, value)) {
        .ok => |p| p,
        .err => |m| return .{ .invalid = try gpa.print("plan '{s}' is invalid: {s}", .{ path, m }) },
    };
    return .{ .ok = edit.planOf(gpa, pj) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BothTargets => return .{ .invalid = try gpa.dupe(u8, "an edit cannot set both `file` and `glob`") },
        error.MissingTarget => return .{ .invalid = try gpa.dupe(u8, "every edit needs `file` or `glob`") },
    } };
}

// ---- driver -------------------------------------------------------------------------------------

/// Print the message through the writer (any length) and exit `code`.
fn die(err_out: *Io.Writer, code: u8, comptime fmt: []const u8, args: anytype) noreturn {
    err_out.print(fmt ++ "\n", args) catch {};
    err_out.flush() catch {};
    std.process.exit(code);
}

/// Write `text` verbatim to stderr and exit `code`.
fn dieRaw(err_out: *Io.Writer, code: u8, text: []const u8) noreturn {
    err_out.writeAll(text) catch {};
    err_out.flush() catch {};
    std.process.exit(code);
}

fn finishApply(out: *Io.Writer, err_out: *Io.Writer, res: edit.ApplyResult) !void {
    const verdict = try renderApply(out, err_out, res);
    if (verdict.exitCode() != 0) {
        out.flush() catch {};
        err_out.flush() catch {};
        std.process.exit(verdict.exitCode());
    }
}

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

    const run = switch (try preflight(gpa, argl.items)) {
        .help => |t| return out.writeAll(t),
        .usage => |m| dieRaw(err_out, 2, m),
        .run => |r| r,
    };
    const verb = run.verb;
    const flags = run.flags;

    const cwd = Io.Dir.cwd();

    // Project-specific glob-excludes (01M2GMJN0; `.workbench.json`'s unified `edt.exclude`,
    // 01M2JMMNH/01M2HQBYF): the call's root is `--file`'s own directory when a single `--file` names
    // the call's one target (never alongside `--glob`), else the process cwd -- see the discovery
    // helpers above.
    const cwd_abs = platform.realCwdAlloc(gpa, io) catch |err|
        die(err_out, 2, "edt: cannot resolve the current directory: {s}", .{@errorName(err)});
    const single_file = if (flags.glob == null) flags.file else null;
    const call_root_abs = try resolveCallRoot(gpa, cwd_abs, single_file);
    const extra_excludes = try loadExtraExcludes(io, gpa, err_out, call_root_abs);

    if (std.mem.eql(u8, verb.name, "conflict")) {
        const file = flags.file.?; // required: checked by `parseFlags`
        if (std.mem.eql(u8, flags.sub orelse "list", "list")) {
            const res = edit.conflictList(io, gpa, cwd, file) catch |err| switch (err) {
                error.Unbalanced, error.Nested => die(err_out, 1, "edt: REFUSED -- {s} conflict markers in '{s}'; nothing written.", .{ if (err == error.Nested) "nested" else "unbalanced", file }),
                else => die(err_out, 1, "edt: cannot read '{s}': {s}", .{ file, @errorName(err) }),
            };
            if (flags.count) |want| {
                if (res.hunks.len != want)
                    die(err_out, 1, "edt: REFUSED -- '{s}' has {d} conflict(s), --count asserted {d}; nothing written.", .{ file, res.hunks.len, want });
            }
            try out.print("{s}: {d} conflict hunk(s)\n", .{ file, res.hunks.len });
            for (res.hunks) |h| {
                try out.print("  hunk {d}  bytes {d}..{d}\n    head    : {s}\n", .{ h.index, h.start, h.end, h.head_preview });
                try out.print("    incoming: {s}\n", .{h.incoming_preview});
            }
            return;
        }

        var keep = flags.keep_typed;
        if (flags.to_file) |tf| {
            // The replacement is the file's bytes, read here so multi-line content never crosses a shell.
            const content = cwd.readFileAlloc(io, tf, gpa, .limited(16 << 20)) catch |err|
                die(err_out, 2, "edt: cannot read --to-file '{s}': {s}", .{ tf, @errorName(err) });
            keep = .{ .text = content };
        }
        const res = edit.conflictResolve(io, gpa, cwd, .{
            .file = file,
            .hunk = flags.hunk,
            .keep = keep,
            .count = flags.count,
            .dry_run = flags.dry_run,
        }) catch |err| switch (err) {
            error.Unbalanced, error.Nested => die(err_out, 1, "edt: REFUSED -- {s} conflict markers in '{s}'; nothing written.", .{ if (err == error.Nested) "nested" else "unbalanced", file }),
            error.KeepRequired, error.HunkRequired => die(err_out, 2, "edt conflict resolve: --keep and --hunk are required", .{}),
            else => die(err_out, 1, "edt: conflict resolve on '{s}' failed: {s}", .{ file, @errorName(err) }),
        };
        switch (res) {
            .count_mismatch => |cm| die(err_out, 1, "edt: REFUSED -- '{s}' has {d} conflict(s), --count asserted {d}; nothing written.", .{ cm.file, cm.found, cm.wanted }),
            // A single file is replaced atomically, so a failed write leaves it unchanged: nothing was
            // written, which is exit 1 whatever the error (read-only, out of space, ...). Only `apply`
            // can leave a tree partly changed (exit 3).
            .write_failed => |wf| {
                if (wf.leftover_temp) |t| err_out.print("edt: could not remove temp file '{s}'; delete it.\n", .{t}) catch {};
                die(err_out, 1, "edt: WRITE FAILED on '{s}' ({s}) -- the file is unchanged; nothing written.", .{ wf.file, @errorName(wf.err) });
            },
            .ending_refused => |er| die(err_out, 1, "edt: REFUSED -- '{s}': {s}; nothing written.", .{ er.file, er.note }),
            .hunk_out_of_range => |ho| die(err_out, 1, "edt: REFUSED -- '{s}' has {d} hunk(s); --hunk {d} does not exist.", .{ ho.file, ho.found, ho.requested }),
            .resolved => |r| {
                const flipped = if (r.flipped) " (flipped)" else "";
                if (r.note.len != 0) try out.print("note: {s}\n", .{r.note});
                if (r.dry_run)
                    try out.print("DRY RUN -- would resolve '{s}' hunk {d} keeping {s}{s}; {d} hunk(s) would remain.\n", .{ r.file, r.hunk, @tagName(r.keep), flipped, r.remaining })
                else
                    try out.print("resolved '{s}' hunk {d} keeping {s}{s}; {d} hunk(s) remain.\n", .{ r.file, r.hunk, @tagName(r.keep), flipped, r.remaining });
                return;
            },
        }
    }

    if (std.mem.eql(u8, verb.name, "apply")) {
        const p = flags.plan.?; // required: checked by `parseFlags`
        const text = cwd.readFileAlloc(io, p, gpa, .limited(16 << 20)) catch |err|
            die(err_out, 2, "edt: cannot read plan '{s}': {s}", .{ p, @errorName(err) });
        const plan = switch (try parsePlan(gpa, p, text)) {
            .ok => |pl| pl,
            .invalid => |m| die(err_out, 2, "edt: {s}", .{m}),
        };
        const res = edit.apply(io, gpa, cwd, plan, .{ .dry_run = flags.dry_run, .extra_excludes = extra_excludes }) catch |err| switch (err) {
            error.NoEdits => die(err_out, 2, "edt: plan contains no edits", .{}),
            else => die(err_out, 2, "edt: apply failed: {s}", .{@errorName(err)}),
        };
        return finishApply(out, err_out, res);
    }

    // The simple verbs: replace, regex, replace_between, append.
    const op: edit.SimpleOp = if (std.mem.eql(u8, verb.name, "regex"))
        .regex
    else if (std.mem.eql(u8, verb.name, "append"))
        .append
    else if (std.mem.eql(u8, verb.name, "replace_between"))
        .replace_between
    else
        .replace;
    const res = edit.simpleEdit(io, gpa, cwd, .{
        .op = op,
        .file = flags.file,
        .glob = flags.glob,
        .find = flags.find,
        .until = flags.until,
        .replace = flags.to,
        .count = flags.count,
        .dry_run = flags.dry_run,
        .extra_excludes = extra_excludes,
    }) catch |err| switch (err) {
        error.BothTargets => die(err_out, 2, "edt {s}: --file and --glob are mutually exclusive", .{verb.name}),
        error.MissingTarget => die(err_out, 2, "edt {s}: --file or --glob is required (try: edt {s} --help)", .{ verb.name, verb.name }),
        error.MissingFind => die(err_out, 2, "edt {s}: --find is required", .{verb.name}),
        error.MissingUntil => die(err_out, 2, "edt replace_between: --until is required (try: edt replace_between --help)", .{}),
        else => die(err_out, 2, "edt: {s} failed: {s}", .{ verb.name, @errorName(err) }),
    };
    return finishApply(out, err_out, res);
}

// ---- tests --------------------------------------------------------------------------------------

test "wantsHelp finds the flag anywhere in the args" {
    try std.testing.expect(wantsHelp(&.{ "--file", "x", "--help" }));
    try std.testing.expect(wantsHelp(&.{"-h"}));
    try std.testing.expect(!wantsHelp(&.{ "--file", "x" }));
}

fn expectUsage(args: []const []const u8, needle: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const verb = edit.findVerb(args[0]).?;
    const r = try parseFlags(arena_state.allocator(), verb, args[1..]);
    try testing.expect(r == .usage);
    try testing.expect(std.mem.find(u8, r.usage, needle) != null);
}

test "parseFlags: a flag the verb does not declare is refused, never parsed and dropped" {
    // `apply --count 3` used to drop the count; `replace --until X` the anchor.
    try expectUsage(&.{ "apply", "--plan", "p.json", "--count", "3" }, "--count does not apply to `apply`");
    try expectUsage(&.{ "replace", "--file", "f", "--find", "a", "--until", "X" }, "--until does not apply to `replace`");
    // `append --count 0` used to be forced to 1.
    try expectUsage(&.{ "append", "--file", "f", "--to", "x", "--count", "0" }, "--count does not apply to `append`");
    try expectUsage(&.{ "replace", "--file", "f", "--find", "a", "--plan", "p" }, "--plan does not apply");
    try expectUsage(&.{ "replace", "--file", "f", "--find", "a", "--flip" }, "--flip does not apply");
    try expectUsage(&.{ "conflict", "resolve", "--file", "f", "--find", "a" }, "--find does not apply");
}

test "parseFlags: required arguments and keepOf are checked before any config is read" {
    try expectUsage(&.{ "apply", "--dry-run" }, "--plan is required");
    try expectUsage(&.{ "replace", "--find", "a" }, "--file or --glob is required");
    try expectUsage(&.{ "replace", "--file", "f", "--glob", "g", "--find", "a" }, "mutually exclusive");
    try expectUsage(&.{ "replace", "--file", "f" }, "--find is required");
    try expectUsage(&.{ "replace_between", "--file", "f", "--find", "a" }, "--until is required");
    try expectUsage(&.{ "append", "--to", "x" }, "--file or --glob is required");
    try expectUsage(&.{ "conflict", "list" }, "--file is required");
    try expectUsage(&.{ "conflict", "resolve", "--file", "f", "--hunk", "0" }, "--keep");
    try expectUsage(&.{ "conflict", "resolve", "--file", "f", "--keep", "both" }, "--hunk N is required");
    try expectUsage(&.{ "conflict", "resolve", "--file", "f", "--hunk", "0", "--keep", "head", "--flip" }, "--flip only applies to --keep both");
    try expectUsage(&.{ "conflict", "resolve", "--file", "f", "--hunk", "0", "--keep", "head", "--to", "x" }, "only apply to --keep text");
    try expectUsage(&.{ "conflict", "resolve", "--file", "f", "--hunk", "0", "--keep", "text" }, "needs --to");
    try expectUsage(&.{ "conflict", "resolve", "--file", "f", "--hunk", "0", "--keep", "text", "--to", "x", "--to-file", "p" }, "mutually exclusive");
    try expectUsage(&.{ "conflict", "resolve", "--file", "f", "--hunk", "0", "--keep", "text", "--flip", "--to", "x" }, "--flip only applies");
    try expectUsage(&.{ "conflict", "list", "--file", "f", "--to", "x" }, "only applies to `conflict resolve`");
    try expectUsage(&.{ "replace", "--file", "f", "--find", "a", "--to-file", "p" }, "does not apply");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const ok = try parseFlags(arena_state.allocator(), edit.findVerb("conflict").?, &.{ "resolve", "--file", "f", "--hunk", "0", "--keep", "both", "--flip" });
    try testing.expect(ok.ok.keep_typed.?.both.flip);
    // An empty `--to ""` is a real value for keep text, not "not given".
    const empty = try parseFlags(arena_state.allocator(), edit.findVerb("conflict").?, &.{ "resolve", "--file", "f", "--hunk", "0", "--keep", "text", "--to", "" });
    try testing.expectEqualStrings("", empty.ok.keep_typed.?.text);
}

test "parseFlags: a stray positional is refused for every verb but conflict" {
    try expectUsage(&.{ "replace", "stray", "--file", "f" }, "unknown argument 'stray'");
    try expectUsage(&.{ "apply", "--plan", "p", "stray" }, "unknown argument 'stray'");
    try expectUsage(&.{ "conflict", "list", "again", "--file", "f" }, "unknown argument 'again'");
}

test "parseFlags: a 300-byte unknown flag is a usage failure (exit 2), not a fixed-buffer overflow" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const long = try gpa.alloc(u8, 300);
    @memset(long, 'x');
    long[0] = '-';
    long[1] = '-';
    try testing.expectEqual(@as(usize, 300), long.len);
    const r = try parseFlags(gpa, edit.findVerb("replace").?, &.{long});
    try testing.expect(r == .usage);
    try testing.expect(std.mem.find(u8, r.usage, long) != null);
}

test "parseFlags: --keep goes through the enum, and conflict list takes only resolve-free flags" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const conflict = edit.findVerb("conflict").?;
    const ok = try parseFlags(gpa, conflict, &.{ "resolve", "--file", "f", "--hunk", "2", "--keep", "both", "--flip", "--dry-run", "--count", "3" });
    try testing.expectEqual(edit.KeepSide.both, ok.ok.keep.?);
    try testing.expect(ok.ok.flip and ok.ok.dry_run);
    try testing.expectEqual(@as(?usize, 2), ok.ok.hunk);
    try expectUsage(&.{ "conflict", "resolve", "--file", "f", "--keep", "bogus" }, "--keep must be head, incoming, both or text");
    try expectUsage(&.{ "conflict", "--file", "f", "--hunk", "0" }, "--hunk only applies to `conflict resolve`");
    try expectUsage(&.{ "conflict", "list", "--file", "f", "--keep", "head" }, "--keep only applies to `conflict resolve`");
    try expectUsage(&.{ "conflict", "frobnicate", "--file", "f" }, "subcommand must be");
    const list = try parseFlags(gpa, conflict, &.{ "list", "--file", "f", "--count", "2" });
    try testing.expectEqual(@as(?usize, 2), list.ok.count);
}

test "parseFlags: every flag spelling maps to a declared param, and each param but `mode` has a flag" {
    inline for (@typeInfo(Flag).@"enum".field_names) |name| {
        var declared = false;
        for (edit.verb_table) |v| {
            if (edit.verbHasParam(v, name)) declared = true;
        }
        try testing.expect(declared);
    }
    for (edit.verb_table) |v| for (v.params) |p| {
        if (std.mem.eql(u8, p.name, "mode")) continue;
        try testing.expect(flagOf(p.name) != null);
    };
    try testing.expectEqual(Flag.dry_run, flagOf("dry-run").?);
}

test "preflight: an unknown verb is usage before any config is read; help routes first" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    try testing.expect((try preflight(gpa, &.{ "edt", "bogusverb", "--file", "x" })) == .usage);
    try testing.expect((try preflight(gpa, &.{"edt"})) == .usage);
    try testing.expect((try preflight(gpa, &.{ "edt", "replace", "--help" })) == .help);
    try testing.expect((try preflight(gpa, &.{ "edt", "help", "apply" })) == .help);
    try testing.expect((try preflight(gpa, &.{ "edt", "replace", "--file", "f", "--find", "a", "--to", "b" })) == .run);
}

test "parsePlan: strict -- an enum ordinal, an unknown key and a bad type are refused" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const ok = try parsePlan(gpa, "p.json",
        \\{"edits":[{"file":"a.txt","find":"x","replace":"y"},{"glob":"*.md","op":"delete","find":"z","count":0}]}
    );
    try testing.expect(ok == .ok);
    try testing.expectEqual(@as(usize, 2), ok.ok.edits.len);
    try testing.expectEqualStrings("a.txt", ok.ok.edits[0].target.file);
    try testing.expectEqualStrings("*.md", ok.ok.edits[1].target.glob);
    try testing.expectEqual(edit.Op.delete, ok.ok.edits[1].op);

    // plain std.json took `2` as the third Op tag.
    const ordinal = try parsePlan(gpa, "p.json",
        \\{"edits":[{"file":"a.txt","op":2,"find":"x"}]}
    );
    try testing.expect(ordinal == .invalid);
    try testing.expect(std.mem.find(u8, ordinal.invalid, "op") != null);
    const unknown = try parsePlan(gpa, "p.json",
        \\{"edits":[{"file":"a.txt","find":"x","fnid":"typo"}]}
    );
    try testing.expect(unknown == .invalid);
    const bad_count = try parsePlan(gpa, "p.json",
        \\{"edits":[{"file":"a.txt","find":"x","count":"1"}]}
    );
    try testing.expect(bad_count == .invalid);
    try testing.expect((try parsePlan(gpa, "p.json", "{not json")) == .invalid);
    const both = try parsePlan(gpa, "p.json",
        \\{"edits":[{"file":"a","glob":"*","find":"x"}]}
    );
    try testing.expect(both == .invalid);
    const neither = try parsePlan(gpa, "p.json",
        \\{"edits":[{"find":"x"}]}
    );
    try testing.expect(neither == .invalid);
}

test "renderApply: a 2100-byte path reports the applied edit instead of failing after the write" {
    const gpa = testing.allocator;
    const path = try gpa.alloc(u8, 2100);
    defer gpa.free(path);
    @memset(path, 'p');
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err_out: Io.Writer.Allocating = .init(gpa);
    defer err_out.deinit();
    const outcomes = [_]edit.Outcome{.{ .file = path, .matches = 1, .required = 1, .ok = true }};
    const written = [_][]const u8{path};
    const verdict = try renderApply(&out.writer, &err_out.writer, .{
        .ok = true,
        .dry_run = false,
        .outcomes = &outcomes,
        .empty_globs = &.{},
        .files_written = &written,
    });
    try testing.expectEqual(ApplyVerdict.applied, verdict);
    try testing.expectEqual(@as(u8, 0), verdict.exitCode());
    try testing.expect(std.mem.find(u8, out.written(), path) != null);
    try testing.expect(std.mem.find(u8, out.written(), "applied 1 edit(s) across 1 file(s)") != null);
    try testing.expectEqual(@as(usize, 0), err_out.written().len);
}

test "renderApply: a read-only refusal is exit 1 and says nothing was written; a first-file write failure says so too" {
    const gpa = testing.allocator;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err_out: Io.Writer.Allocating = .init(gpa);
    defer err_out.deinit();
    const good = [_]edit.Outcome{.{ .file = "b", .matches = 1, .required = 1, .ok = true }};
    const refused = try renderApply(&out.writer, &err_out.writer, .{ .ok = false, .dry_run = false, .outcomes = &good, .empty_globs = &.{}, .files_written = &.{}, .stage_failed = .{ .file = "b", .err = error.ReadOnlyFile }, .leftover_temps = &.{".edt-1.tmp"} });
    try testing.expectEqual(ApplyVerdict.refused, refused);
    try testing.expectEqual(@as(u8, 1), refused.exitCode());
    try testing.expect(std.mem.find(u8, err_out.written(), "cannot write 'b' (ReadOnlyFile)") != null);
    try testing.expect(std.mem.find(u8, err_out.written(), "NOTHING was written") != null);
    try testing.expect(std.mem.find(u8, err_out.written(), "could not remove temp file '.edt-1.tmp'") != null);
    err_out.clearRetainingCapacity();
    const failed = try renderApply(&out.writer, &err_out.writer, .{ .ok = false, .dry_run = false, .outcomes = &good, .empty_globs = &.{}, .files_written = &.{}, .write_failed = .{ .file = "b", .err = error.NoSpaceLeft } });
    // Nothing replaced: a refusal (exit 1), not "the tree may be partly changed" (exit 3).
    try testing.expectEqual(ApplyVerdict.refused, failed);
    try testing.expectEqual(@as(u8, 1), failed.exitCode());
    try testing.expect(std.mem.find(u8, err_out.written(), "NOTHING was written") != null);
    try testing.expect(std.mem.find(u8, err_out.written(), "PARTLY APPLIED") == null);
}

test "renderApply: verdicts pick the stream and the exit code (refused 1, failed write 3, dry run 0)" {
    const gpa = testing.allocator;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err_out: Io.Writer.Allocating = .init(gpa);
    defer err_out.deinit();
    const bad = [_]edit.Outcome{.{ .file = "a", .matches = 2, .required = 1, .ok = false }};
    const refused = try renderApply(&out.writer, &err_out.writer, .{ .ok = false, .dry_run = false, .outcomes = &bad, .empty_globs = &.{}, .files_written = &.{} });
    try testing.expectEqual(ApplyVerdict.refused, refused);
    try testing.expectEqual(@as(u8, 1), refused.exitCode());
    try testing.expect(std.mem.find(u8, err_out.written(), "REFUSED") != null);
    err_out.clearRetainingCapacity();

    const good = [_]edit.Outcome{ .{ .file = "a", .matches = 1, .required = 1, .ok = true }, .{ .file = "b", .matches = 1, .required = 1, .ok = true } };
    const done = [_][]const u8{"a"};
    const failed = try renderApply(&out.writer, &err_out.writer, .{
        .ok = false,
        .dry_run = false,
        .outcomes = &good,
        .empty_globs = &.{},
        .files_written = &done,
        .write_failed = .{ .file = "b", .err = error.NoSpaceLeft },
    });
    try testing.expectEqual(ApplyVerdict.write_failed, failed);
    try testing.expectEqual(@as(u8, 3), failed.exitCode());
    try testing.expect(std.mem.find(u8, err_out.written(), "WRITE FAILED on 'b' (NoSpaceLeft)") != null);
    try testing.expect(std.mem.find(u8, err_out.written(), "wrote a") != null);
    try testing.expectEqual(@as(usize, 0), out.written().len);

    const dry = try renderApply(&out.writer, &err_out.writer, .{ .ok = true, .dry_run = true, .outcomes = &good, .empty_globs = &.{}, .files_written = &.{} });
    try testing.expectEqual(ApplyVerdict.dry_run, dry);
    try testing.expectEqual(@as(u8, 0), dry.exitCode());
}

test "renderApply: every site prints file:line:col with both previews, and the omitted count" {
    const gpa = testing.allocator;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err_out: Io.Writer.Allocating = .init(gpa);
    defer err_out.deinit();
    const sites = [_]edit.Site{.{ .line = 3, .col = 5, .before = "old", .after = "new" }};
    const o = [_]edit.Outcome{.{ .file = "a.txt", .matches = 22, .required = 1, .ok = false, .sites = &sites, .sites_truncated = 21 }};
    _ = try renderApply(&out.writer, &err_out.writer, .{ .ok = false, .dry_run = false, .outcomes = &o, .empty_globs = &.{}, .files_written = &.{} });
    try testing.expect(std.mem.find(u8, err_out.written(), "a.txt:3:5  \"old\" -> \"new\"") != null);
    try testing.expect(std.mem.find(u8, err_out.written(), "21 more") != null);
    const dry = try renderApply(&out.writer, &err_out.writer, .{ .ok = true, .dry_run = true, .outcomes = &o, .empty_globs = &.{}, .files_written = &.{} });
    try testing.expectEqual(ApplyVerdict.dry_run, dry);
    try testing.expect(std.mem.find(u8, out.written(), "a.txt:3:5") != null);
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
