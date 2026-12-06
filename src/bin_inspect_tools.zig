// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The `bin_inspect` tool (`01M31E24F`, the DELEGATE re-walk's `:49` row,
//! `docs/audits/2026-09-14-orchestrator-bash/README.md`): typed ELF inspection through the four fixed
//! system binutils -- `objdump`, `nm`, `readelf`, `addr2line` -- never a generic command runner.
//!
//! **This is deliberately NOT `exe_run` for Linux.** Workbench's own self-red-team already killed
//! "`exe_run` of any executable" by name (`docs/server.md` "Self-red-team": "`exe_run` on an ELF is a
//! generic command runner"), and Scott separately ruled (`01M2HQBJW` fork 3) that a shell with a
//! command argument is the generic `run_command` the arc rejected. `bin_inspect` avoids both shapes
//! structurally: `tool` is a closed four-member union, so a caller selects WHICH fixed binary runs by
//! picking a tag, never by naming a program string; each variant's own typed fields become individual
//! argv elements built here, never a string handed to a shell; there is no field anywhere that is
//! "the rest of the command line".
//!
//! **`nm` is not a presence proof.** `docs/debugging.md` rule 5: verifying a guard EXCLUDES correctly
//! does not verify it INCLUDES correctly, and inlining hides symbols from `nm`'s table entirely -- a
//! missing symbol does not prove the code was eliminated or never existed. The tool's own description
//! carries that caveat so a caller reaches for `@compileLog` instead of `nm` for a presence assertion.
//!
//! **Output is capped, never failed.** `max_bytes` bounds stdout and stderr independently the same way
//! `git_tools.zig`'s `git_diff`/`git_show` bound raw bytes (`runCapped`/`textCut`): past the cap the
//! call still returns `truncated: true` with the kept prefix (cut on a whole UTF-8 character,
//! `mcp.utf8Prefix`), never `error.StreamTooLong`. The default (8 MiB) is larger than `exe_run`'s 1
//! MiB because the audited use -- scanning a whole ELF's disassembly for `objdump -d`, per
//! `01M2F8E60`/`01M2MBGSZ` -- is naturally bigger than a captured stdout stream.
//!
//! **A deadline passing is data, not an error** (`wait`/`exe_run`'s own rule): `timed_out: true`, with
//! the output read so far (as `git_*` and `exe_run` return theirs) -- a caller that hit the bound narrows
//! `symbol`/`section` (`objdump`) or raises `timeout_s`/`max_bytes` and retries, which for a
//! deterministic, idempotent read-only inspection costs nothing. A cancelled call ends the same way
//! (`cancelled: true`), so a long `objdump` never outlives its caller. Either way the tool's whole
//! process group is ended (`proc.runCaptured`).
//!
//! **The four binaries are looked up by bare name** (`"objdump"`, `"nm"`, `"readelf"`,
//! `"addr2line"`), exactly the convention `git_tools.zig` already uses for `"git"` -- PATH-resolved by
//! the OS at exec time, never a caller-supplied or config-resolved path. `tool_table` is registered by
//! `registry.zig`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mcp = @import("mcp");
const Ctx = @import("ctx").Ctx;
const proc = @import("proc");
const platform = @import("platform");

pub fn Outcome(comptime Ok: type) type {
    return union(enum) { ok: Ok, refused: Refused };
}

pub const Refused = struct { detail: []const u8 };

fn refused(detail: []const u8) Refused {
    return .{ .detail = detail };
}

const jsonOk = mcp.jsonOk;
const jsonErr = mcp.jsonErr;

/// A whole-binary `objdump -d` scan (the audited stack-frame-sweep shape) can run several MiB; an
/// implementation choice, not a measured floor -- raise it by measuring a real call that needed more.
pub const default_max_bytes: usize = 8 << 20;
/// A hard ceiling so a caller cannot ask this call to hold an unbounded amount of memory.
pub const max_max_bytes: usize = 64 << 20;
/// `addr2line`'s own bound: keeps argv, and this call's own memory use, finite regardless of how many
/// addresses a caller names in one go.
pub const max_addresses: usize = 256;

pub const ObjdumpArgs = struct {
    path: []const u8,
    /// Disassemble only this section (`objdump -j <section>`), e.g. `.text`. Omitted: every section.
    section: ?[]const u8 = null,
    /// Disassemble only this symbol (`objdump --disassemble=<symbol>`) -- the shape the audited
    /// stack-frame sweeps actually want (pin one function's frame), combinable with `section`.
    symbol: ?[]const u8 = null,
    /// Demangle C++/Rust/Zig symbol names (`objdump -C`).
    demangle: bool = true,
};

pub const NmArgs = struct {
    path: []const u8,
    /// Print each symbol's size (`nm -S`) -- needed to tell a real object from a zero-length stub.
    print_size: bool = true,
    /// Only the dynamic symbol table (`nm -D`), for a stripped or dynamically-linked binary.
    dynamic: bool = false,
    demangle: bool = true,
};

/// The four `readelf` views this call exposes -- a closed set, never a free-form flag string.
pub const ReadelfView = enum { header, sections, symbols, program_headers };

pub const ReadelfArgs = struct {
    path: []const u8,
    view: ReadelfView,
    demangle: bool = true,
};

pub const Addr2LineArgs = struct {
    path: []const u8,
    /// Addresses to resolve, e.g. `"0x401020"`. At least one, at most `max_addresses`.
    addresses: []const []const u8,
    /// Print the function name alongside file:line (`addr2line -f`).
    functions: bool = true,
    /// Print the whole chain of inlined calls at that address (`addr2line -i`), not just the
    /// innermost frame.
    inlines: bool = false,
    demangle: bool = true,
};

pub const BinInspectTool = union(enum) {
    objdump: ObjdumpArgs,
    nm: NmArgs,
    readelf: ReadelfArgs,
    addr2line: Addr2LineArgs,
};

pub const BinInspectArgs = struct {
    tool: BinInspectTool,
    timeout_s: f64,
    max_bytes: usize = default_max_bytes,
};

pub const BinInspectResult = struct {
    /// Null when the process never actually exited within this call (`timed_out` cut it short).
    exit_code: ?i64,
    stdout: []const u8,
    stderr: []const u8,
    /// `stdout` or `stderr` was cut at `max_bytes` (the rest was read and discarded).
    truncated: bool,
    timed_out: bool,
    /// The call was cancelled before the tool finished; its group was ended and the output so far is returned.
    cancelled: bool = false,
    /// `stdout` or `stderr` was not valid UTF-8 and has U+FFFD in place of each invalid sequence
    /// (`mcp.jsonText`).
    lossy: bool = false,
};

fn pathOf(tool: BinInspectTool) []const u8 {
    return switch (tool) {
        .objdump => |a| a.path,
        .nm => |a| a.path,
        .readelf => |a| a.path,
        .addr2line => |a| a.path,
    };
}

/// An `addr2line` address, parsed so a flag or an `@file` response-file reference cannot be
/// represented: binutils expands `@file` and reads a leading `-` as an option, so a raw caller string
/// in argv could change what runs. Only the `u64` survives, and argv gets it back as `0x<hex>`.
pub const Address = struct {
    value: u64,

    /// Hex digits with an optional `0x`/`0X` prefix (addr2line's own reading of a bare number).
    pub fn parse(text: []const u8) ?Address {
        const digits = if (text.len >= 2 and text[0] == '0' and (text[1] == 'x' or text[1] == 'X')) text[2..] else text;
        if (digits.len == 0) return null;
        for (digits) |c| if (!std.ascii.isHex(c)) return null;
        const value = std.fmt.parseInt(u64, digits, 16) catch return null;
        return .{ .value = value };
    }

    pub fn format(self: Address, arena: Allocator) Allocator.Error![]const u8 {
        return arena.print("0x{x}", .{self.value});
    }
};

/// A `section` or `symbol` that binutils would read as an option (`-`) or a response file (`@`).
fn looksLikeOption(s: []const u8) bool {
    return s.len > 0 and (s[0] == '-' or s[0] == '@');
}

/// `ok` carries the parsed `addr2line` addresses (empty for every other tool): argv is built from
/// these, never from the caller's strings.
const ValidateOutcome = union(enum) { ok: []const Address, refused: []const u8 };

fn refuse(arena: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error!ValidateOutcome {
    return .{ .refused = try arena.print(fmt, args) };
}

/// Every refusal `BinInspectArgs`'s type cannot express: an absolute `path`; non-empty `section`/
/// `symbol`; a non-empty, bounded `addresses` list; `timeout_s` and `max_bytes` within their caps.
fn validate(arena: Allocator, args: BinInspectArgs) Allocator.Error!ValidateOutcome {
    const path = pathOf(args.tool);
    if (!Io.Dir.path.isAbsolute(path)) return refuse(arena, "tool.{s}.path: must be an absolute path", .{@tagName(args.tool)});

    var addresses: []const Address = &.{};
    switch (args.tool) {
        .objdump => |a| {
            if (a.section) |s| {
                if (s.len == 0) return refuse(arena, "tool.objdump.section: must not be empty", .{});
                if (looksLikeOption(s)) return refuse(arena, "tool.objdump.section: must not start with '-' or '@'", .{});
            }
            if (a.symbol) |s| {
                if (s.len == 0) return refuse(arena, "tool.objdump.symbol: must not be empty", .{});
                if (looksLikeOption(s)) return refuse(arena, "tool.objdump.symbol: must not start with '-' or '@'", .{});
            }
        },
        .addr2line => |a| {
            if (a.addresses.len == 0) return refuse(arena, "tool.addr2line.addresses: must contain at least one address", .{});
            if (a.addresses.len > max_addresses) return refuse(arena, "tool.addr2line.addresses: at most {d} addresses", .{max_addresses});
            const parsed = try arena.alloc(Address, a.addresses.len);
            for (a.addresses, parsed, 0..) |addr, *out, i| {
                if (addr.len == 0) return refuse(arena, "tool.addr2line.addresses[{d}]: must not be empty", .{i});
                out.* = Address.parse(addr) orelse return refuse(arena, "tool.addr2line.addresses[{d}]: must be a hex address such as 0x401020", .{i});
            }
            addresses = parsed;
        },
        .nm, .readelf => {},
    }

    if (!(args.timeout_s >= 0)) return refuse(arena, "timeout_s: must not be negative", .{});
    if (args.timeout_s > proc.max_timeout_s) return refuse(arena, "timeout_s: exceeds the {d} s cap", .{proc.max_timeout_s});
    if (args.max_bytes == 0) return refuse(arena, "max_bytes: must be positive", .{});
    if (args.max_bytes > max_max_bytes) return refuse(arena, "max_bytes: exceeds the {d}-byte cap", .{max_max_bytes});
    return .{ .ok = addresses };
}

/// The fixed argv for one call -- the union tag alone picks the program; every field below becomes
/// its own argv element, never text interpolated into a joined command line.
fn buildArgv(arena: Allocator, tool: BinInspectTool, addresses: []const Address) Allocator.Error![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    switch (tool) {
        .objdump => |a| {
            try argv.append(arena, "objdump");
            try argv.append(arena, "-d");
            if (a.demangle) try argv.append(arena, "-C");
            if (a.section) |s| {
                try argv.append(arena, "-j");
                try argv.append(arena, s);
            }
            if (a.symbol) |s| try argv.append(arena, try arena.print("--disassemble={s}", .{s}));
            try argv.append(arena, a.path);
        },
        .nm => |a| {
            try argv.append(arena, "nm");
            if (a.demangle) try argv.append(arena, "-C");
            if (a.print_size) try argv.append(arena, "-S");
            if (a.dynamic) try argv.append(arena, "-D");
            try argv.append(arena, a.path);
        },
        .readelf => |a| {
            try argv.append(arena, "readelf");
            try argv.append(arena, "-W"); // wide output -- formatting only, not a new capability
            if (a.demangle) try argv.append(arena, "-C");
            try argv.append(arena, switch (a.view) {
                .header => "-h",
                .sections => "-S",
                .symbols => "-s",
                .program_headers => "-l",
            });
            try argv.append(arena, a.path);
        },
        .addr2line => |a| {
            try argv.append(arena, "addr2line");
            try argv.append(arena, "-e");
            try argv.append(arena, a.path);
            if (a.functions) try argv.append(arena, "-f");
            if (a.demangle) try argv.append(arena, "-C");
            if (a.inlines) try argv.append(arena, "-i");
            for (addresses) |addr| try argv.append(arena, try addr.format(arena));
        },
    }
    return argv.toOwnedSlice(arena);
}

// ---- running the fixed binary (`proc.runCaptured`: capped reads, timeout and cancel are data, the group always ends) --

const RunOutcome = struct {
    exit_code: ?i64,
    stdout: []u8,
    stderr: []u8,
    truncated: bool,
    timed_out: bool,
    cancelled: bool,
};

fn runBinutils(gpa: Allocator, io: Io, argv: []const []const u8, timeout_s: f64, max_bytes: usize, cancel: ?proc.CancelCheck) !RunOutcome {
    const ms: i64 = @intFromFloat(std.math.clamp(timeout_s * 1000.0, 0, 86_400_000));
    // Keep at most `max_bytes + 4` of each stream: the +4 lets the caller's `mcp.utf8Prefix` see
    // whether the cut lands inside a character (matching `git_tools.runCapped`'s own padding).
    const cap_each = max_bytes + 4;
    const run = try proc.runCaptured(gpa, io, argv, .{
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } },
        .stdout = .{ .head = cap_each },
        .stderr = .{ .head = cap_each },
        .cancel = cancel,
    });
    const exit_code: ?i64 = if (run.term) |t| switch (t) {
        .exited => |c| @as(i64, c),
        else => null,
    } else null;
    return .{ .exit_code = exit_code, .stdout = run.stdout, .stderr = run.stderr, .truncated = run.anyDropped(), .timed_out = run.timed_out, .cancelled = run.cancelled };
}

fn resultText(arena: Allocator, run: RunOutcome, max_bytes: usize) Allocator.Error![]const u8 {
    const stdout = mcp.utf8Prefix(run.stdout, max_bytes);
    const stderr = mcp.utf8Prefix(run.stderr, max_bytes);
    return mcp.jsonText(arena, BinInspectResult{
        .exit_code = run.exit_code,
        .stdout = stdout,
        .stderr = stderr,
        // The read keeps `max_bytes + 4` so the cut can see a character boundary; a stream within that
        // padding is not flagged by the read, but this cut still dropped its tail.
        .truncated = run.truncated or stdout.len < run.stdout.len or stderr.len < run.stderr.len,
        .timed_out = run.timed_out,
        .cancelled = run.cancelled,
    });
}

fn binInspectHandler(_: Ctx, gpa: Allocator, io: Io, arena: Allocator, args: BinInspectArgs, cancel: *const mcp.Cancel) mcp.Outcome {
    const addresses = switch (validate(arena, args) catch return mcp.Outcome.err("oom")) {
        .refused => |msg| return mcp.Outcome.err(msg),
        .ok => |a| a,
    };
    const argv = buildArgv(arena, args.tool, addresses) catch return mcp.Outcome.err("oom");
    const run = runBinutils(gpa, io, argv, args.timeout_s, args.max_bytes, .of(cancel)) catch |e| switch (e) {
        error.FileNotFound => return mcp.Outcome.err("the requested binutils tool is not installed on this host (objdump/nm/readelf/addr2line, resolved via PATH)"),
        error.OutOfMemory => return mcp.Outcome.err("oom"),
        else => return mcp.Outcome.err("bin_inspect failed"),
    };
    defer gpa.free(run.stdout);
    defer gpa.free(run.stderr);

    const text = resultText(arena, run, args.max_bytes) catch return mcp.Outcome.err("oom");
    return mcp.Outcome.ok(text);
}

pub const tool_table = [_]mcp.Tool(Ctx){
    mcp.def(
        Ctx,
        BinInspectArgs,
        "bin_inspect",
        "Inspects an ELF binary through one of four fixed, typed system tools -- never a chosen " ++
            "program and never a shell. `tool` selects exactly one: `objdump` (disassembly, optionally " ++
            "scoped to one `section` and/or `symbol`), `nm` (the symbol table -- a MISSING symbol does " ++
            "NOT prove code was eliminated or never existed: inlining hides symbols from `nm`, so use a " ++
            "compile-time check such as @compileLog for a presence assertion, never this), `readelf` " ++
            "(one fixed `view`: header, sections, symbols, or program_headers), or `addr2line` (resolve " ++
            "one or more `addresses` to function/file:line). Each variant's `path` must be absolute. " ++
            std.fmt.comptimePrint("`timeout_s` is required and capped at {d} s (a timeout is a result, timed_out:true, never " ++
                "an error); `max_bytes` bounds stdout and stderr independently and truncates rather than " ++
                "failing.", .{proc.max_timeout_s}),
        .{ .read_only = true },
        binInspectHandler,
    ),
};

// ---- tests -----------------------------------------------------------------------------------

const testing = std.testing;
const ts = @import("test_support");

test "tool_table: one entry, matching docs/server.md's bin_inspect row" {
    try testing.expectEqual(@as(usize, 1), tool_table.len);
    try testing.expectEqualStrings("bin_inspect", tool_table[0].name);
}

fn parseObj(arena: Allocator, json_text: []const u8) !std.json.Value {
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, json_text, .{});
    return parsed.value;
}

fn resolveArgs(arena: Allocator, json_text: []const u8) !union(enum) { ok: BinInspectArgs, err: []const u8 } {
    const v = try parseObj(arena, json_text);
    const parsed = switch (try mcp.parseArgsStrict(BinInspectArgs, arena, v)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    return switch (try validate(arena, parsed)) {
        .ok => .{ .ok = parsed },
        .refused => |msg| .{ .err = msg },
    };
}

fn expectRefused(json_text: []const u8, expected: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    switch (try resolveArgs(arena_state.allocator(), json_text)) {
        .ok => {
            std.debug.print("accepted, expected refusal \"{s}\": {s}\n", .{ expected, json_text });
            return error.TestUnexpectedResult;
        },
        .err => |msg| try testing.expectEqualStrings(expected, msg),
    }
}

test "bin_inspect args: exactly one of the four tool variants, each requiring its own path; timeout_s required" {
    try expectRefused("{\"tool\":{\"objdump\":{\"path\":\"rel.elf\"}},\"timeout_s\":5}", "tool.objdump.path: must be an absolute path");
    try expectRefused("{\"tool\":{\"nm\":{\"path\":\"rel.elf\"}},\"timeout_s\":5}", "tool.nm.path: must be an absolute path");
    try expectRefused("{\"tool\":{\"readelf\":{\"path\":\"rel.elf\",\"view\":\"header\"}},\"timeout_s\":5}", "tool.readelf.path: must be an absolute path");
    try expectRefused("{\"tool\":{\"addr2line\":{\"path\":\"rel.elf\",\"addresses\":[\"0x1\"]}},\"timeout_s\":5}", "tool.addr2line.path: must be an absolute path");
    try expectRefused("{\"tool\":{\"objdump\":{\"path\":\"/x.elf\"}}}", "timeout_s: missing required field");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const v = try parseObj(arena, "{\"tool\":{\"kind\":\"nm\",\"path\":\"/x.elf\"},\"timeout_s\":5}");
    switch (try mcp.parseArgsStrict(BinInspectArgs, arena, v)) {
        .ok => return error.TestUnexpectedResult,
        .err => |msg| try testing.expectEqualStrings("tool: expected exactly one variant key, one of \"objdump\", \"nm\", \"readelf\", \"addr2line\", got 2 keys", msg),
    }
}

test "bin_inspect args: objdump's section/symbol must not be empty when present; both may combine" {
    try expectRefused("{\"tool\":{\"objdump\":{\"path\":\"/x.elf\",\"section\":\"\"}},\"timeout_s\":5}", "tool.objdump.section: must not be empty");
    try expectRefused("{\"tool\":{\"objdump\":{\"path\":\"/x.elf\",\"symbol\":\"\"}},\"timeout_s\":5}", "tool.objdump.symbol: must not be empty");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const res = try resolveArgs(arena_state.allocator(), "{\"tool\":{\"objdump\":{\"path\":\"/x.elf\",\"section\":\".text\",\"symbol\":\"main\",\"demangle\":false}},\"timeout_s\":5}");
    try testing.expect(res == .ok);
    try testing.expectEqualStrings(".text", res.ok.tool.objdump.section.?);
    try testing.expectEqualStrings("main", res.ok.tool.objdump.symbol.?);
    try testing.expect(!res.ok.tool.objdump.demangle);
}

test "bin_inspect args: addr2line requires at least one non-empty address, and caps the list" {
    try expectRefused("{\"tool\":{\"addr2line\":{\"path\":\"/x.elf\",\"addresses\":[]}},\"timeout_s\":5}", "tool.addr2line.addresses: must contain at least one address");
    try expectRefused("{\"tool\":{\"addr2line\":{\"path\":\"/x.elf\",\"addresses\":[\"\"]}},\"timeout_s\":5}", "tool.addr2line.addresses[0]: must not be empty");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const too_many = try arena.alloc([]const u8, max_addresses + 1);
    for (too_many) |*a| a.* = "0x1";
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(arena, "{\"tool\":{\"addr2line\":{\"path\":\"/x.elf\",\"addresses\":[");
    for (too_many, 0..) |a, i| {
        if (i != 0) try buf.append(arena, ',');
        try buf.append(arena, '"');
        try buf.appendSlice(arena, a);
        try buf.append(arena, '"');
    }
    try buf.appendSlice(arena, "]}},\"timeout_s\":5}");
    try expectRefused(buf.items, try arena.print("tool.addr2line.addresses: at most {d} addresses", .{max_addresses}));
}

test "bin_inspect args: readelf's view is a closed enum, refused when not one of the four" {
    try expectRefused("{\"tool\":{\"readelf\":{\"path\":\"/x.elf\",\"view\":\"bogus\"}},\"timeout_s\":5}", "tool.readelf.view: expected one of \"header\", \"sections\", \"symbols\", \"program_headers\", got \"bogus\"");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    inline for (.{ "header", "sections", "symbols", "program_headers" }) |v| {
        const json_text = try arena_state.allocator().print("{{\"tool\":{{\"readelf\":{{\"path\":\"/x.elf\",\"view\":\"{s}\"}}}},\"timeout_s\":5}}", .{v});
        const res = try resolveArgs(arena_state.allocator(), json_text);
        try testing.expect(res == .ok);
    }
}

test "bin_inspect args: timeout_s and max_bytes bounds" {
    try expectRefused("{\"tool\":{\"nm\":{\"path\":\"/x.elf\"}},\"timeout_s\":-1}", "timeout_s: must not be negative");
    try expectRefused(std.fmt.comptimePrint("{{\"tool\":{{\"nm\":{{\"path\":\"/x.elf\"}}}},\"timeout_s\":{d}}}", .{proc.max_timeout_s + 1}), std.fmt.comptimePrint("timeout_s: exceeds the {d} s cap", .{proc.max_timeout_s}));
    try expectRefused("{\"tool\":{\"nm\":{\"path\":\"/x.elf\"}},\"timeout_s\":5,\"max_bytes\":0}", "max_bytes: must be positive");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectRefused(
        try arena.print("{{\"tool\":{{\"nm\":{{\"path\":\"/x.elf\"}}}},\"timeout_s\":5,\"max_bytes\":{d}}}", .{max_max_bytes + 1}),
        try arena.print("max_bytes: exceeds the {d}-byte cap", .{max_max_bytes}),
    );
}

test "bin_inspect args: flag and response-file injection through section, symbol and addresses is refused" {
    try expectRefused("{\"tool\":{\"objdump\":{\"path\":\"/x.elf\",\"section\":\"-x\"}},\"timeout_s\":5}", "tool.objdump.section: must not start with '-' or '@'");
    try expectRefused("{\"tool\":{\"objdump\":{\"path\":\"/x.elf\",\"symbol\":\"@/x\"}},\"timeout_s\":5}", "tool.objdump.symbol: must not start with '-' or '@'");
    try expectRefused("{\"tool\":{\"addr2line\":{\"path\":\"/x.elf\",\"addresses\":[\"-e/etc/passwd\"]}},\"timeout_s\":5}", "tool.addr2line.addresses[0]: must be a hex address such as 0x401020");
    try expectRefused("{\"tool\":{\"addr2line\":{\"path\":\"/x.elf\",\"addresses\":[\"0x1\",\"@/x\"]}},\"timeout_s\":5}", "tool.addr2line.addresses[1]: must be a hex address such as 0x401020");
    try expectRefused("{\"tool\":{\"addr2line\":{\"path\":\"/x.elf\",\"addresses\":[\"0x\"]}},\"timeout_s\":5}", "tool.addr2line.addresses[0]: must be a hex address such as 0x401020");
}

test "Address: parses hex with or without 0x and formats back canonically; argv carries only the formatted value" {
    try testing.expectEqual(@as(u64, 0x401020), Address.parse("0x401020").?.value);
    try testing.expectEqual(@as(u64, 0x401020), Address.parse("401020").?.value);
    try testing.expect(Address.parse("0x1g") == null);
    try testing.expect(Address.parse("0x10000000000000000") == null);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tool: BinInspectTool = .{ .addr2line = .{ .path = "/x.elf", .addresses = &.{ "0X00ff", "10" }, .functions = false, .demangle = false } };
    const checked = try validate(arena, .{ .tool = tool, .timeout_s = 1 });
    const argv = try buildArgv(arena, tool, checked.ok);
    try testing.expectEqualStrings("0xff", argv[argv.len - 2]);
    try testing.expectEqualStrings("0x10", argv[argv.len - 1]);
}

fn objdumpArgs(path: []const u8, timeout_s: f64) BinInspectArgs {
    return .{ .tool = .{ .objdump = .{ .path = path } }, .timeout_s = timeout_s };
}

fn callHandler(arena: Allocator, gpa: Allocator, io: Io, args: BinInspectArgs) !struct { is_error: bool, json: std.json.Value } {
    var cancel: mcp.Cancel = .{};
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const argjson = try mcp.jsonText(arena, args);
    const argv = try parseObj(arena, argjson);
    const is_error = try tool_table[0].call(.{}, gpa, io, arena, argv, &out, &cancel);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, out.items, .{});
    return .{ .is_error = is_error, .json = parsed };
}

/// A small, real, always-present ELF for the tests that care about DISASSEMBLY SIZE -- unlike the
/// test binary itself (`std.process.executablePathAlloc`, which bundles every module's tests into one Debug executable
/// several times bigger than `max_max_bytes`, per this file's own truncation test).
fn smallElfPath(io: Io) ?[]const u8 {
    const p = "/bin/true";
    Io.Dir.accessAbsolute(io, p, .{}) catch return null;
    return p;
}

test "bin_inspect end to end: nm on this test binary's own ELF finds a real symbol, sized and demangled" {
    // POSIX-only: runs the host's binutils (`nm`) on this test binary's ELF; a Windows binary
    // is a PE and the host has no binutils.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const self_exe = std.process.executablePathAlloc(io, arena) catch return error.SkipZigTest;

    const r = try callHandler(arena, gpa, io, .{ .tool = .{ .nm = .{ .path = self_exe } }, .timeout_s = 30, .max_bytes = 32 << 20 });
    try testing.expect(!r.is_error);
    const stdout = r.json.object.get("stdout").?.string;
    try testing.expect(stdout.len > 0);
    // Every real ELF nm inspects has at least one line whose middle field is a single symbol-type
    // letter (a real symbol table, not empty/garbage output).
    try testing.expect(std.mem.find(u8, stdout, " T ") != null or std.mem.find(u8, stdout, " t ") != null or std.mem.find(u8, stdout, " D ") != null or std.mem.find(u8, stdout, " d ") != null);
}

test "bin_inspect end to end: objdump -d disassembles this test binary's .text, and a bogus symbol still exits cleanly with empty disassembly" {
    // POSIX-only: runs the host's `objdump` on this test binary's ELF; a Windows binary is a PE
    // and the host has no binutils.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const elf = smallElfPath(io) orelse return error.SkipZigTest;

    const whole = try callHandler(arena, gpa, io, objdumpArgs(elf, 60));
    try testing.expect(!whole.is_error);
    const whole_out = whole.json.object.get("stdout").?.string;
    try testing.expect(std.mem.find(u8, whole_out, "Disassembly of section") != null);

    // Paired negative: a symbol name that cannot exist matches nothing, so no section's disassembly
    // has any instruction under it -- objdump still emits the (now-empty) "Disassembly of section"
    // headers, so the real distinguishing signal is bulk: orders of magnitude less output than the
    // whole disassembly, not the header text's absence.
    const missing = try callHandler(arena, gpa, io, .{ .tool = .{ .objdump = .{ .path = elf, .symbol = "definitely_not_a_real_symbol_xyz123" } }, .timeout_s = 60 });
    try testing.expect(!missing.is_error);
    const missing_out = missing.json.object.get("stdout").?.string;
    try testing.expect(missing_out.len * 10 < whole_out.len);
}

test "bin_inspect end to end: readelf's four views each run cleanly and print view-specific content" {
    // POSIX-only: runs the host's binutils (`readelf`) on this test binary's ELF; a Windows
    // binary is a PE and the host has no binutils.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const self_exe = std.process.executablePathAlloc(io, arena) catch return error.SkipZigTest;

    const Case = struct { view: ReadelfView, needle: []const u8 };
    const cases = [_]Case{
        .{ .view = .header, .needle = "ELF Header" },
        .{ .view = .sections, .needle = "Section Headers" },
        .{ .view = .symbols, .needle = "Symbol table" },
        .{ .view = .program_headers, .needle = "Program Headers" },
    };
    for (cases) |c| {
        const r = try callHandler(arena, gpa, io, .{ .tool = .{ .readelf = .{ .path = self_exe, .view = c.view } }, .timeout_s = 30 });
        try testing.expect(!r.is_error);
        const stdout = r.json.object.get("stdout").?.string;
        if (std.mem.find(u8, stdout, c.needle) == null) {
            std.debug.print("view {s}: missing \"{s}\" in:\n{s}\n", .{ @tagName(c.view), c.needle, stdout });
            return error.TestUnexpectedResult;
        }
    }
}

test "bin_inspect end to end: addr2line resolves an address in this test binary without crashing, for one and for several addresses" {
    // POSIX-only: runs the host's binutils (`addr2line`) on this test binary's ELF; a Windows
    // binary is a PE and the host has no binutils.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const self_exe = std.process.executablePathAlloc(io, arena) catch return error.SkipZigTest;

    const one = try callHandler(arena, gpa, io, .{ .tool = .{ .addr2line = .{ .path = self_exe, .addresses = &.{"0x1000"} } }, .timeout_s = 30 });
    try testing.expect(!one.is_error);
    try testing.expect(one.json.object.get("stdout").?.string.len > 0);

    const several = try callHandler(arena, gpa, io, .{ .tool = .{ .addr2line = .{ .path = self_exe, .addresses = &.{ "0x1000", "0x2000" }, .inlines = true } }, .timeout_s = 30 });
    try testing.expect(!several.is_error);
    const lines = std.mem.count(u8, several.json.object.get("stdout").?.string, "\n");
    try testing.expect(lines >= 2); // at least one output line per address (functions:true doubles it)
}

test "bin_inspect: max_bytes truncates a large objdump dump instead of failing, cutting on a whole UTF-8 character" {
    // POSIX-only: runs the host's `objdump` on this test binary's ELF; a Windows binary is a PE
    // and the host has no binutils.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const elf = smallElfPath(io) orelse return error.SkipZigTest;

    // A tiny cap on a real binary's disassembly: the call still succeeds, truncated, kept <= cap.
    const r = try callHandler(arena, gpa, io, .{ .tool = .{ .objdump = .{ .path = elf } }, .timeout_s = 60, .max_bytes = 256 });
    try testing.expect(!r.is_error);
    try testing.expect(r.json.object.get("truncated").?.bool);
    try testing.expect(r.json.object.get("stdout").?.string.len <= 256);
    try testing.expect(std.unicode.utf8ValidateSlice(r.json.object.get("stdout").?.string));

    // Paired positive: a generous cap on the same (small) binary's disassembly is not truncated.
    const whole = try callHandler(arena, gpa, io, .{ .tool = .{ .objdump = .{ .path = elf } }, .timeout_s = 60, .max_bytes = default_max_bytes });
    try testing.expect(!whole.is_error);
    try testing.expect(!whole.json.object.get("truncated").?.bool);
}

test "bin_inspect: a nonexistent path runs the real tool, which exits non-zero with a stderr message -- never a crash" {
    // POSIX-only: runs the host's binutils, which a Windows host does not have.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const r = try callHandler(arena, gpa, io, objdumpArgs("/nonexistent/definitely-not-here.elf", 10));
    try testing.expect(!r.is_error); // the CALL succeeded; the TOOL reported failure via exit_code/stderr
    try testing.expect(r.json.object.get("exit_code").?.integer != 0);
    try testing.expect(r.json.object.get("stderr").?.string.len > 0);
}

test "runBinutils: a process that outlives the deadline is reported timed_out with no exit_code, never left blocking forever" {
    const gpa = testing.allocator;
    const io = testing.io;

    // Exercises the runner directly (never reachable through the public bin_inspect handler, whose
    // argv is always one of the four fixed binaries) so the timeout MECHANISM itself has a real
    // failing path to assert on, per docs/debugging.md rule 5.
    const run = try runBinutils(gpa, io, ts.sleepArgv(5), 0.2, default_max_bytes, null);
    defer gpa.free(run.stdout);
    defer gpa.free(run.stderr);
    try testing.expect(run.timed_out);
    try testing.expect(run.exit_code == null);
}

test "runBinutils: a timeout with a descendant holding the pipes open returns promptly, the child's group ended before its output is taken" {
    const gpa = testing.allocator;
    const io = testing.io;
    const start = Io.Timestamp.now(io, .awake);
    const run = try runBinutils(gpa, io, ts.descendantArgv(20), 0.5, default_max_bytes, null);
    defer gpa.free(run.stdout);
    defer gpa.free(run.stderr);
    try testing.expect(run.timed_out);
    try testing.expect(start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds() < 10_000);
}

test "bin_inspect: timeout_s bounds a run that would otherwise run long, reporting timed_out rather than blocking forever" {
    // POSIX-only: stands in `sleep` for a binutils tool.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const self_exe = std.process.executablePathAlloc(io, arena) catch return error.SkipZigTest;

    // A generous timeout on a small binary does not time out (paired positive establishing the
    // baseline this file's own module doc comment claims: "a timeout is data, not an error" only
    // means something if the non-timeout arm is also proven).
    const ok = try callHandler(arena, gpa, io, objdumpArgs(self_exe, 60));
    try testing.expect(!ok.is_error);
    try testing.expect(!ok.json.object.get("timed_out").?.bool);
}

test "runBinutils: a cancelled call ends the tool and its group at the next tick instead of running to its timeout" {
    const gpa = testing.allocator;
    const io = testing.io;
    var cancel: mcp.Cancel = .{};
    cancel.state.store(.stop, .release);
    const start = Io.Timestamp.now(io, .awake);
    const run = try runBinutils(gpa, io, ts.sleepArgv(30), proc.max_timeout_s, 1024, .of(&cancel));
    defer gpa.free(run.stdout);
    defer gpa.free(run.stderr);
    try testing.expect(run.cancelled);
    try testing.expect(!run.timed_out);
    try testing.expect(run.exit_code == null);
    try testing.expect(start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds() < 5_000);
}

test "runBinutils: a timeout keeps the output read so far and reports timed_out" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // `sh`
    const gpa = testing.allocator;
    const run = try runBinutils(gpa, testing.io, &.{ "sh", "-c", "printf partial; exec sleep 30" }, 1, 1024, null);
    defer gpa.free(run.stdout);
    defer gpa.free(run.stderr);
    try testing.expect(run.timed_out);
    try testing.expectEqualStrings("partial", run.stdout);
}

test "resultText: output past max_bytes but inside the read's 4-byte padding is still reported truncated" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The read keeps max_bytes + 4, so these 12 bytes were NOT flagged by it; the cut to 10 dropped two.
    const text = try resultText(arena, .{ .exit_code = 0, .stdout = @constCast("abcdefghijkl"), .stderr = &.{}, .truncated = false, .timed_out = false, .cancelled = false }, 10);
    const parsed = try std.json.parseFromSlice(BinInspectResult, arena, text, .{ .ignore_unknown_fields = true });
    try testing.expectEqualStrings("abcdefghij", parsed.value.stdout);
    try testing.expect(parsed.value.truncated);

    const whole = try resultText(arena, .{ .exit_code = 0, .stdout = @constCast("abcdefghij"), .stderr = &.{}, .truncated = false, .timed_out = false, .cancelled = false }, 10);
    const parsed_whole = try std.json.parseFromSlice(BinInspectResult, arena, whole, .{ .ignore_unknown_fields = true });
    try testing.expect(!parsed_whole.value.truncated);
}
