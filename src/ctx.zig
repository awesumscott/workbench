// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The per-process settings the workbench server's tools read, passed to every handler through
//! `mcp.Server(Ctx)` instead of living in module-level variables (which tests had to save, set and
//! restore, and which two concurrent servers in one process could not hold apart). `workbench_main`
//! resolves it once at startup; a test builds the value it needs and hands it to the handler or the
//! server directly, so no test ever resolves against the real `$HOME`.

/// Null fields are an environment that names no absolute home: each tool that needs one refuses by
/// name (`platform.no_home_detail`), never guessing a cwd-relative path.
pub const Ctx = struct {
    /// The caller's home directory (`platform.homeDir`), absolute. Locates the host config
    /// (`~/.config/workbench/config.json`) that holds the scratch roots and the `exe_run` allowlist.
    home: ?[]const u8 = null,
    /// `<home>/.local/share/workbench`: where `server_install` installs and `server_info` looks for
    /// the installed copy.
    install_prefix: ?[]const u8 = null,
};
