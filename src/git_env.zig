// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The one list of inherited git variables that must be REMOVED before a git child runs. A module of
//! its own, with no imports, because two programs with different module graphs need it:
//! `git_tools.zig` (the server) and `source_commit_main.zig` (the standalone build helper).

/// Each variable relocates the repository, work tree, index, object store or discovery bound away
/// from the validated `root` (the location set Enix's `prove-teeth.py` `_scrubbed_git_env`
/// established, plus `GIT_CEILING_DIRECTORIES`, `GIT_NAMESPACE`, the receive-hook-only
/// `GIT_QUARANTINE_PATH`, and git's internal `GIT_IMPLICIT_WORK_TREE`), or -- `GIT_CONFIG_PARAMETERS`,
/// which only a parent `git -c` sets -- injects that parent's config (a `-c core.hooksPath=/dev/null`
/// would silently skip every hook `git_commit` promises to run). A process launched from inside a git
/// hook or `git rebase --exec` inherits exactly these.
pub const scrubbed_git_env = [_][]const u8{
    "GIT_DIR",                 "GIT_WORK_TREE",         "GIT_INDEX_FILE",
    "GIT_COMMON_DIR",          "GIT_OBJECT_DIRECTORY",  "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_CEILING_DIRECTORIES", "GIT_NAMESPACE",         "GIT_QUARANTINE_PATH",
    "GIT_IMPLICIT_WORK_TREE",  "GIT_CONFIG_PARAMETERS",
};
