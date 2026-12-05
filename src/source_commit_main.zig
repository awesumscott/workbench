// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! Build-time helper, run by `build.zig` on every `zig build` with the build root as its cwd: prints
//! the Zig source of the `source_commit` module, `pub const value = "<git HEAD>";`, or `"unknown"`
//! when the build root is not a git checkout (a tarball, a dependency's package cache directory).
//!
//! It runs in the MAKE phase on purpose. Zig 0.17 caches the configure phase's output, and a
//! configure-time `git rev-parse` is invisible to that cache (`b.runFallible` does not poison it), so
//! the commit would stay at whatever HEAD was when the configuration was last computed. Poisoning the
//! configure cache instead would reconfigure on every invocation, and would poison the whole
//! configuration of any project that depends on this package. Here only this step reruns; a
//! commit that did not change leaves the generated file, and so every compile importing it, cached.

const std = @import("std");

/// The variables `git_tools.scrubbed_git_env` removes before a git child runs: each relocates the
/// repository, work tree or index away from cwd. A build launched from a git hook (or `git rebase
/// --exec`) inherits them, and `rev-parse HEAD` would then name that other repository's commit while
/// the `.git` check above looked at this one. Duplicated, not imported: this helper is a standalone
/// build executable with no module graph, and `git_tools.zig` needs `mcp`, `roots` and the rest.
const scrubbed_git_env = [_][]const u8{
    "GIT_DIR",                 "GIT_WORK_TREE",         "GIT_INDEX_FILE",
    "GIT_COMMON_DIR",          "GIT_OBJECT_DIRECTORY",  "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_CEILING_DIRECTORIES", "GIT_NAMESPACE",         "GIT_QUARANTINE_PATH",
    "GIT_IMPLICIT_WORK_TREE",  "GIT_CONFIG_PARAMETERS",
};

pub fn main(init: std.process.Init) !void {
    var out_buf: [128]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &out_buf);
    try out.interface.print("pub const value = \"{s}\";\n", .{headCommit(init) orelse "unknown"});
    try out.interface.flush();
}

/// HEAD of the git checkout rooted at cwd, or null. Only a checkout ROOTED here counts (a `.git`
/// directory, or the `.git` file a linked worktree has): `git rev-parse` alone walks up, and would
/// report an enclosing repository's commit for a package unpacked inside one.
fn headCommit(init: std.process.Init) ?[]const u8 {
    std.Io.Dir.cwd().access(init.io, ".git", .{}) catch return null;
    for (scrubbed_git_env) |key| _ = init.environ_map.swapRemove(key);
    const result = std.process.run(init.arena.allocator(), init.io, .{
        .argv = &.{ "git", "rev-parse", "HEAD" },
        .environ_map = init.environ_map,
    }) catch return null;
    switch (result.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }
    const commit = std.mem.trim(u8, result.stdout, " \t\r\n");
    if (commit.len != 40 and commit.len != 64) return null;
    for (commit) |c| if (!std.ascii.isHex(c)) return null;
    return commit;
}
