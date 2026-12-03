// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! `server_info` and `server_install` (`docs/server.md` "Server", "Registration, install and
//! updates"): the two tools that manage the running workbench binary itself.
//!
//! **Every build id is a SHA-256** (the `install` module's doc comment). The running server hashes
//! `/proc/self/exe`; the INSTALLED and PREVIOUS binaries are hashed on disk, and may be different
//! builds from the one answering the call (skew is expected: "the hook runs the installed binary on
//! every call", `docs/server.md` "Registration, install and updates"). Each binary's source comes
//! from the `.build.json` sidecar `install` writes beside it, reported only when the sidecar names
//! that binary's hash. `source_commit` is compiled in (the make-phase `source_commit` module
//! `build.zig` generates: `git rev-parse HEAD` in the checkout being built, "unknown" outside one)
//! and describes THIS running binary.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mcp = @import("mcp");
const roots = @import("roots");
const build_options = @import("build_options");
const source_commit = @import("source_commit").value;
const install = @import("install");
const platform = @import("platform");
const selftest = @import("selftest.zig");
const config = @import("config");
const git_tools = @import("git_tools");

// ---- the per-root config-files-read record (docs/server.md "Server": server_info reports "the
// config files the last call on a given root read") ------------------------------------------------
//
// The record itself, and the ONE seam that writes it (`config.loadProjectConfigForRoot`), now live
// in `config.zig` -- not here, where the record was first written for the `edt_*` family alone.
// Reason: `git_tools.zig` is its OWN separate build module (`build.zig`'s `git_tools =
// b.createModule(...)`), so a relative `@import("server_tools.zig")` from it would compile a SECOND,
// independent copy of this file -- and of the record's module-level state -- rather than share the
// one this file's own `serverInfoHandler` reads from. `config` is the one module every
// project-config reader already imports (`edt_tools.zig`, `git_tools.zig`, `scope.zig`, and this
// file), so the record moved there. These three just forward, so `edt_tools.zig`'s existing call
// site (`loadExcludesOrRefuse`) keeps compiling and behaving exactly as before -- and `git_tools.zig`'s
// own config reads (`git.push.remotes`/`retry`, `git.commit.refuse_trailers`) now route through
// `config.loadProjectConfigForRoot` too, so `server_info(root)` reports them as well.

pub fn recordConfigFilesRead(io: Io, root_real: []const u8, files: []const []const u8) void {
    config.recordConfigFilesRead(io, root_real, files);
}

fn configFilesFor(io: Io, arena: Allocator, root_real: []const u8) Allocator.Error![]const []const u8 {
    return config.configFilesFor(io, arena, root_real);
}

/// `mcp.Server.root_hint` for the workbench server (docs/server.md "Paths": a refusal of `"main"` or
/// a relative root names "the enclosing work tree of the server's cwd"). Null when the cwd cannot be
/// resolved or lies in no work tree -- the refusal then carries no suggestion.
pub fn cwdWorkTreeTop(arena: Allocator, io: Io) ?[]const u8 {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    // `realPathFile(".")`, not `cwd().realPath`: the latter reads /proc/self/fd/AT_FDCWD, which
    // never exists (eceac4c).
    const n = Io.Dir.cwd().realPathFile(io, ".", &buf) catch return null;
    const cwd_real = arena.dupe(u8, buf[0..n]) catch return null;
    return config.findWorkTreeTop(io, arena, cwd_real) catch null;
}

/// Test-only: clears the record so one test's writes cannot leak into another's assertions. Never
/// called outside a test.
fn resetConfigFilesRecordForTest(io: Io) void {
    config.resetConfigFilesRecordForTest(io);
}

// Paths (the running executable's, a config file's) are the filesystem's bytes, and a failed build's
// or self-test's text is a child's output, so results go through `mcp.jsonText`.
const jsonOk = mcp.jsonOk;

/// Overridable in tests (`Prefix` seam) so `server_info`/`server_install` never resolve against the
/// real `~/.local/share/workbench`.
/// Null when the environment names no absolute home directory: nothing is then installed anywhere
/// this process can name, `server_info` says so and `server_install` refuses.
pub var install_prefix: ?[]const u8 = null;

/// The installed file's name: `workbench.exe` on Windows, where a program is found by its suffix.
pub const binary_name = "workbench" ++ (if (builtin.os.tag == .windows) ".exe" else "");

/// What `server_info`/`server_install` say when `install_prefix` is null.
pub const no_install_prefix_detail = "the install prefix ~/.local/share/workbench cannot be located: " ++ platform.no_home_detail;

/// The install build, run in the source checkout; `install` appends the stage prefix.
pub const build_argv = [_][]const u8{ "zig", "build", "-Doptimize=safe", "--prefix" };

fn installTarget() ?install.Target {
    return .{ .prefix = install_prefix orelse return null, .binary_name = binary_name };
}

/// `install`'s self-test hook: this build's `selftest` against the candidate binary.
fn selftestCandidate(_: ?*const anyopaque, gpa: Allocator, io: Io, binary_path: []const u8) anyerror!install.SelftestResult {
    const r = try selftest.run(gpa, io, binary_path);
    return .{ .ok = r.ok, .detail = r.detail };
}

pub const InstallCall = union(enum) {
    done: install.Outcome,
    /// `source` is neither an absolute checkout path nor "prev".
    bad_source,
    /// `install_prefix` is null: there is nowhere to install to.
    no_install_prefix,
};

pub const bad_source_detail = "server_install: source must be an absolute checkout path, or \"prev\"";

/// What `server_install` and the `install` mode both run: build `source` (an absolute checkout path)
/// and promote it, or swap back to `.prev`. `arena` owns everything the outcome names.
pub fn installFromSource(arena: Allocator, io: Io, source: []const u8) !InstallCall {
    const request: install.Request = if (std.mem.eql(u8, source, "prev"))
        .prev
    else if (Io.Dir.path.isAbsolute(source))
        .{ .build = .{ .argv = &build_argv, .cwd = source } }
    else
        return .bad_source;
    const target = installTarget() orelse return .no_install_prefix;
    return .{ .done = try install.installOrSwap(arena, io, target, request, .{ .run = selftestCandidate }) };
}

pub const ServerInfoArgs = struct {
    /// Optional; absolute when given (a relative root is refused). `config_files_read` then reports
    /// the config file(s) the LAST call against this (resolved) root actually read (`edt_*`'s
    /// exclude load and `git_commit`/`git_push`'s config reads write this record). Omitted, or a
    /// root nothing has touched yet, or one that fails to resolve -> empty -- never fabricated.
    root: ?[]const u8 = null,
};

pub const ServerInfoResult = struct {
    /// This process's executable and its SHA-256.
    running: install.RunningInfo,
    /// The commit this running binary was compiled from.
    source_commit: []const u8,
    /// Null, with `install_unavailable` saying why, when no install prefix can be located.
    installed: ?install.BinaryInfo,
    prev: ?install.BinaryInfo,
    install_unavailable: ?[]const u8 = null,
    running_is_installed: bool,
    running_is_prev: bool,
    /// Config files the last call against `args.root` read (empty when `root` is omitted, unknown,
    /// or unresolvable) -- see `recordConfigFilesRead` above for who writes this.
    config_files_read: []const []const u8 = &.{},
    /// A path in this result (the running executable's, an installed binary's, a config file's) was
    /// not valid UTF-8 and has U+FFFD in place of each invalid sequence.
    lossy: bool = false,
};

fn serverInfoHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: ServerInfoArgs, _: *const mcp.Cancel) mcp.Outcome {
    _ = gpa;
    const config_files_read: []const []const u8 = if (args.root) |r| blk: {
        // `roots.resolveRoot` asserts an absolute path. The protocol loop already refuses a
        // relative root for every tool; this handler refuses one itself too, since it is also
        // called directly.
        if (!Io.Dir.path.isAbsolute(r)) return mcp.Outcome.err("server_info: root must be an absolute path");
        const resolved = roots.resolveRoot(io, arena, r) catch break :blk &[_][]const u8{};
        break :blk configFilesFor(io, arena, resolved) catch return mcp.Outcome.err("oom");
    } else &.{};

    const self_exe: ?[]const u8 = std.process.executablePathAlloc(io, arena) catch null;
    // The path the running image is read through: `/proc/self/exe` on Linux, which reads the running
    // build even after the file it started from has been replaced; the executable path elsewhere.
    const running_path = platform.selfExePath(arena, io) catch return mcp.Outcome.err("oom");
    const target = installTarget() orelse {
        const running = install.runningInfo(arena, io, self_exe, running_path) catch return mcp.Outcome.err("oom");
        return jsonOk(arena, ServerInfoResult{
            .running = running,
            .source_commit = source_commit,
            .installed = null,
            .prev = null,
            .install_unavailable = no_install_prefix_detail,
            .running_is_installed = false,
            .running_is_prev = false,
            .config_files_read = config_files_read,
        });
    };
    const bins = install.binaries(arena, io, target, self_exe, running_path) catch return mcp.Outcome.err("oom");
    return jsonOk(arena, ServerInfoResult{
        .running = bins.running,
        .source_commit = source_commit,
        .installed = bins.installed,
        .prev = bins.prev,
        .running_is_installed = bins.running_is_installed,
        .running_is_prev = bins.running_is_prev,
        .config_files_read = config_files_read,
    });
}

pub const ServerInstallArgs = struct {
    /// An absolute path to a source checkout to build from, or the literal string "prev" to swap
    /// the current and previously-installed binaries back without building anything.
    source: []const u8,
};

fn serverInstallHandler(_: void, gpa: Allocator, io: Io, arena: Allocator, args: ServerInstallArgs, _: *const mcp.Cancel) mcp.Outcome {
    // `arena`, not `gpa`: every string the install returns is used only to build this call's JSON
    // text; `gpa` (the server's persistent allocator) would otherwise leak per call.
    _ = gpa;
    const call = installFromSource(arena, io, args.source) catch |err|
        return mcp.Outcome.err(arena.print("server_install: {s}", .{@errorName(err)}) catch "server_install: error");
    const outcome = switch (call) {
        .bad_source => return mcp.Outcome.err(bad_source_detail),
        .no_install_prefix => return mcp.Outcome.err("server_install: " ++ no_install_prefix_detail),
        .done => |o| o,
    };
    const text = installText(arena, outcome) catch return mcp.Outcome.err("oom");
    return .{ .text = text, .is_error = !outcome.succeeded() };
}

/// A failure's text on the wire, which can quote a candidate binary's own output.
pub const InstallFailure = struct {
    detail: []const u8,
    /// `detail` was not valid UTF-8 and has U+FFFD in place of each invalid sequence.
    lossy: bool = false,
};

/// `install.Outcome` on the wire: the same tags and payloads, except that the two bare-text failures
/// are `{detail, lossy}` so their text can say it was replaced (`install.BuildFailure`, `Installed`
/// and `Swapped` carry their own `lossy`). The `inline else` in `from` is exhaustive over
/// `install.Outcome`, so a tag added there fails to compile here until it is carried.
pub const InstallResult = union(enum) {
    installed: install.Installed,
    swapped: install.Swapped,
    build_failed: install.BuildFailure,
    stage_failed: InstallFailure,
    selftest_failed: InstallFailure,
    no_prev,
    exchange_unsupported,
    install_in_progress,

    pub fn from(outcome: install.Outcome) InstallResult {
        return switch (outcome) {
            .stage_failed => |d| .{ .stage_failed = .{ .detail = d } },
            .selftest_failed => |d| .{ .selftest_failed = .{ .detail = d } },
            inline else => |payload, tag| @unionInit(InstallResult, @tagName(tag), payload),
        };
    }
};

/// `server_install`'s JSON text (also what `workbench install` prints).
pub fn installText(arena: Allocator, outcome: install.Outcome) Allocator.Error![]const u8 {
    return mcp.jsonText(arena, InstallResult.from(outcome));
}

test "01M2JST7B: a failed install's non-UTF-8 text is a lossy JSON string under its own flag; a UTF-8 one is not" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Parse = struct {
        fn run(a: Allocator, o: install.Outcome) !std.json.Value {
            return std.json.parseFromSliceLeaky(std.json.Value, a, try installText(a, o), .{});
        }
    };

    const selftest_latin = try Parse.run(arena, .{ .selftest_failed = "initialize response missing serverInfo: caf\xe9" });
    const st = selftest_latin.object.get("selftest_failed").?;
    try testing.expectEqualStrings("initialize response missing serverInfo: caf\u{FFFD}", st.object.get("detail").?.string);
    try testing.expect(st.object.get("lossy").?.bool);

    const build_latin = try Parse.run(arena, .{ .build_failed = .{ .timed_out = false, .exit_code = 1, .stderr_tail = "error: caf\xe9", .stderr_dropped = 0 } });
    try testing.expect(build_latin.object.get("build_failed").?.object.get("lossy").?.bool);

    const stage_utf8 = try Parse.run(arena, .{ .stage_failed = "the build exited 0 but /p/caf\xc3\xa9 could not be staged: FileNotFound" });
    try testing.expect(!stage_utf8.object.get("stage_failed").?.object.get("lossy").?.bool);

    const no_prev = try Parse.run(arena, .no_prev);
    try testing.expect(no_prev.object.get("no_prev") != null);
}

pub const tool_table = [_]mcp.Tool(void){
    mcp.def(void, ServerInfoArgs, "server_info", "Reports this running server's build id (its SHA-256) and source commit, the installed and previous binaries' build ids and verified sources, whether the running server is either, and config files read.", .{ .read_only = true }, serverInfoHandler),
    mcp.def(void, ServerInstallArgs, "server_install", "Builds workbench from a named source checkout (or swaps back with source: \"prev\"), self-tests it, then promotes it -- never touching a running server's own file.", .{ .destructive = true }, serverInstallHandler),
};

// ── tests ──────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;
const ts = @import("test_support");

test "server_tools: server_info reports the running binary's SHA-256 and compiled-in commit, nothing installed under an empty prefix, and an installed binary's hash once one is there" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);

    const saved = install_prefix;
    install_prefix = buf[0..n];
    defer install_prefix = saved;
    const prefix = buf[0..n];

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const self_exe = try platform.selfExePath(arena, io);
    const self_id = try install.hashFile(io, self_exe);

    const out = serverInfoHandler({}, gpa, io, arena, .{}, undefined);
    try testing.expect(!out.is_error);
    const empty = try std.json.parseFromSliceLeaky(ServerInfoResult, arena, out.text, .{});
    try testing.expectEqualStrings(&self_id, empty.running.build_id.?);
    try testing.expectEqualStrings(source_commit, empty.source_commit);
    try testing.expect(!empty.installed.?.present and empty.installed.?.build_id == null);
    try testing.expect(!empty.running_is_installed);

    // This very test binary, installed: server_info says the running server IS the installed build.
    const bin_dir = try Io.Dir.path.join(arena, &.{ prefix, "bin" });
    try Io.Dir.cwd().createDirPath(io, bin_dir);
    try Io.Dir.copyFileAbsolute(self_exe, try Io.Dir.path.join(arena, &.{ bin_dir, binary_name }), io, .{});
    const after = try std.json.parseFromSliceLeaky(ServerInfoResult, arena, serverInfoHandler({}, gpa, io, arena, .{}, undefined).text, .{});
    try testing.expectEqualStrings(&self_id, after.installed.?.build_id.?);
    try testing.expect(after.running_is_installed);
    try testing.expect(!after.running_is_prev);
}

test "server_tools: server_install refuses a relative source and a prev with nothing installed (isError), and swaps a prev that passes the real selftest back (not isError)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);

    const saved = install_prefix;
    install_prefix = buf[0..n];
    defer install_prefix = saved;
    const prefix = buf[0..n];

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The install lock (`tryLock`) hits NOT_IMPLEMENTED on a `\\wsl.localhost` share (passes on a drive letter).
    try ts.skipIfUnc(io, tmp.dir);
    const relative = serverInstallHandler({}, gpa, io, arena, .{ .source = "src" }, undefined);
    try testing.expect(relative.is_error);
    try testing.expectEqualStrings(bad_source_detail, relative.text);

    const none = serverInstallHandler({}, gpa, io, arena, .{ .source = "prev" }, undefined);
    try testing.expect(none.is_error);
    try testing.expect(std.mem.find(u8, none.text, "no_prev") != null);

    // The freshly built workbench as prev, a stand-in as current: the real selftest passes prev.
    if (build_options.workbench_test_bin_path.len == 0) return error.SkipZigTest;
    // The build hands the path relative to the build root, the test's cwd.
    const real_bin = try Io.Dir.cwd().realPathFileAlloc(io, build_options.workbench_test_bin_path, arena);
    const bin_dir = try Io.Dir.path.join(arena, &.{ prefix, "bin" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try Io.Dir.path.join(arena, &.{ bin_dir, binary_name }), .data = "BROKEN" });
    try Io.Dir.copyFileAbsolute(real_bin, try Io.Dir.path.join(arena, &.{ bin_dir, binary_name ++ ".prev" }), io, .{});
    const swapped = serverInstallHandler({}, gpa, io, arena, .{ .source = "prev" }, undefined);
    if (ts.is_windows) {
        // Windows has no atomic exchange of two paths, so the swap is refused as `exchange_unsupported`
        // after the prev passed its selftest (docs/server.md "Platforms"); the refusals above hold on both.
        try testing.expect(swapped.is_error);
        try testing.expect(std.mem.find(u8, swapped.text, "exchange_unsupported") != null);
        return;
    }
    if (swapped.is_error) std.debug.print("server_install prev: {s}\n", .{swapped.text});
    try testing.expect(!swapped.is_error);
    try testing.expect(std.mem.find(u8, swapped.text, "\"swapped\"") != null);

    // Now current is the real build and prev the stand-in, which fails its selftest: refused.
    const refused = serverInstallHandler({}, gpa, io, arena, .{ .source = "prev" }, undefined);
    try testing.expect(refused.is_error);
    try testing.expect(std.mem.find(u8, refused.text, "selftest_failed") != null);
}

test "server_tools: server_info(root) lists the config file(s) the last call against that root recorded, and empty for an untouched root" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];

    defer resetConfigFilesRecordForTest(io);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Untouched root: empty.
    const before = serverInfoHandler({}, gpa, io, arena, .{ .root = root }, undefined);
    try testing.expect(!before.is_error);
    try testing.expect(std.mem.find(u8, before.text, "\"config_files_read\":[]") != null);

    // Record a read (as `edt_tools.zig`'s loader would after using a real `.workbench.json`), then
    // confirm server_info reports it for that root -- and ONLY that root.
    const cfg_path = try Io.Dir.path.join(gpa, &.{ root, ".workbench.json" });
    defer gpa.free(cfg_path);
    recordConfigFilesRead(io, root, &.{cfg_path});

    const after = serverInfoHandler({}, gpa, io, arena, .{ .root = root }, undefined);
    try testing.expect(!after.is_error);
    try testing.expect(std.mem.find(u8, after.text, ".workbench.json") != null);

    // A different root, never recorded, still reports empty.
    try tmp.dir.createDir(io, "other", .default_dir);
    const other = try Io.Dir.path.join(gpa, &.{ root, "other" });
    defer gpa.free(other);
    const other_info = serverInfoHandler({}, gpa, io, arena, .{ .root = other }, undefined);
    try testing.expect(std.mem.find(u8, other_info.text, "\"config_files_read\":[]") != null);
}

test "server_tools: server_info refuses a relative or empty root (isError) instead of asserting in the resolver; an absolute root answers (review A2)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "src", "", "main" }) |r| {
        const out = serverInfoHandler({}, gpa, io, arena, .{ .root = r }, undefined);
        try testing.expect(out.is_error);
        try testing.expect(std.mem.find(u8, out.text, "absolute") != null);
    }
    const ok = serverInfoHandler({}, gpa, io, arena, .{ .root = "/" }, undefined);
    try testing.expect(!ok.is_error);
}

test "server_tools: cwdWorkTreeTop names the work tree enclosing the process cwd (this test runs inside the workbench checkout)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const top = cwdWorkTreeTop(arena_state.allocator(), testing.io) orelse return error.TestUnexpectedResult;
    try testing.expect(Io.Dir.path.isAbsolute(top));
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const build_zig = try std.mem.print(&buf, "{s}/build.zig", .{top});
    _ = try Io.Dir.cwd().statFile(testing.io, build_zig, .{});
}

fn runGitForTest(dir: Io.Dir, io: Io, argv: []const []const u8) !void {
    try ts.skipIfUnc(io, dir); // Git for Windows cannot run inside a \\wsl.localhost checkout
    const r = try std.process.run(testing.allocator, io, .{ .argv = argv, .cwd = .{ .dir = dir } });
    defer testing.allocator.free(r.stdout);
    defer testing.allocator.free(r.stderr);
    const ok = switch (r.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) {
        std.debug.print("git command failed (argv len {d}): {s}\n", .{ argv.len, r.stderr });
        return error.GitCommandFailed;
    }
}

test "server_tools + git_tools: server_info(root) lists the .workbench.json a git_commit call itself read against that root, and a root with no config lists none" {
    // This is the seam this task built: `git_tools.zig`'s `git_commit` (a SEPARATE build module
    // from `server_tools.zig`'s own) now routes its config read through `config.zig`'s shared
    // `loadProjectConfigForRoot`/record rather than `server_tools.zig`'s own (module-local) state,
    // so a `git_commit` call's config read shows up in `server_info(root)` exactly as an `edt_*`
    // call's already does.
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try runGitForTest(tmp.dir, io, &.{ "git", "init", "-q", "-b", "main" });
    try runGitForTest(tmp.dir, io, &.{ "git", "config", "user.email", "server-tools-test@example.com" });
    try runGitForTest(tmp.dir, io, &.{ "git", "config", "user.name", "server tools test" });
    try tmp.dir.writeFile(io, .{ .sub_path = "README", .data = "hello\n" });
    try runGitForTest(tmp.dir, io, &.{ "git", "add", "README" });
    try runGitForTest(tmp.dir, io, &.{ "git", "commit", "-q", "-m", "base" });

    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = try gpa.dupe(u8, buf[0..n]);
    defer gpa.free(root);

    defer resetConfigFilesRecordForTest(io);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // No `.workbench.json` yet: server_info(root) reports none.
    const before = serverInfoHandler({}, gpa, io, arena, .{ .root = root }, undefined);
    try testing.expect(!before.is_error);
    try testing.expect(std.mem.find(u8, before.text, "\"config_files_read\":[]") != null);

    // Add and commit a `.workbench.json` through `git_tools.gitCommit` itself.
    try tmp.dir.writeFile(io, .{ .sub_path = config.project_config_filename, .data = "{}" });
    const commit = try git_tools.gitCommit(gpa, io, arena, .{
        .root = root,
        .message = "add .workbench.json",
        .paths = &.{config.project_config_filename},
    });
    try testing.expect(commit == .ok);

    const after = serverInfoHandler({}, gpa, io, arena, .{ .root = root }, undefined);
    try testing.expect(!after.is_error);
    try testing.expect(std.mem.find(u8, after.text, config.project_config_filename) != null);
}
