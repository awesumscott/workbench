// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The run shim: what a host binary's `run` mode calls. This process IS the run's own parent for
//! its whole life, which is the property that makes the run record trustworthy even if everything
//! else involved -- the server that called `runs_record.start`, that process's own parent -- dies:
//! nobody but this process ever writes `exit.json`, and nobody but this process ever needs to.
//!
//! Liveness is the flock, never a pid: `runMain` acquires an exclusive lock on `<run-dir>/lock`
//! before doing anything else and holds it until the run's command exits and `exit.json` is
//! written. A lock is released by the kernel the instant its holding process dies for ANY reason
//! (`Io.File.lock`'s own doc comment), so "is this run alive" reduces to "can I take this lock right
//! now" with no pid, no `/proc` start-time comparison, and no reuse hazard -- see `runs_read.zig`.
//!
//! There is a small, inherent window between `runs_record.start` spawning this process and this
//! process reaching its own `lock` call, during which the run is neither provably running nor
//! provably crashed (the design this module implements -- `enixdev.md`'s run supervisor section --
//! has the shim self-lock after spawn rather than a pre-locked handle passed down through exec, so
//! the window is native to the design, not introduced here). It is microseconds wide and closes
//! itself; nothing in this module depends on distinguishing "not yet locked" from "crashed before
//! locking" within it.
//!
//! The run's command is spawned with its stdout/stderr redirected directly to `logs/stdout.log` /
//! `logs/stderr.log` by the OS at spawn time (`SpawnOptions.StdIo.file`) -- no manual pipe-and-pump
//! loop, so there is nothing here that can fall behind or drop a line under backpressure.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const record = @import("runs_record.zig");

/// Runs the shim to completion for the run recorded at `run_dir` (an absolute path). Returns once
/// `exit.json` and the terminal event are written and the lock is released; this is the whole
/// lifetime of the run.
pub fn runMain(allocator: Allocator, io: Io, run_dir: []const u8) !void {
    var dir = try Io.Dir.openDirAbsolute(io, run_dir, .{});
    defer dir.close(io);

    var lock_file = try dir.createFile(io, "lock", .{ .read = true, .truncate = false });
    defer lock_file.close(io);
    try lock_file.lock(io, .exclusive);
    defer lock_file.unlock(io);

    const parsed = try record.readRunRecord(allocator, io, dir);
    defer parsed.deinit();
    const rec = parsed.value;

    // events.jsonl is created fresh here (this process is the run's sole writer, from the first
    // event on) and every append computes its offset from the file's own current size -- safe with
    // exactly one writer, which is what holding the lock for the run's whole life guarantees.
    {
        var f = try dir.createFile(io, "events.jsonl", .{});
        f.close(io);
    }
    var next_seq: u64 = 1;
    try appendEvent(allocator, io, dir, &next_seq, .{ .kind = .started });

    var stdout_f = try dir.createFile(io, "logs/stdout.log", .{});
    defer stdout_f.close(io);
    var stderr_f = try dir.createFile(io, "logs/stderr.log", .{});
    defer stderr_f.close(io);

    var child = std.process.spawn(io, .{
        .argv = rec.argv,
        .cwd = if (rec.cwd) |c| .{ .path = c } else .inherit,
        .stdin = .ignore,
        .stdout = .{ .file = stdout_f },
        .stderr = .{ .file = stderr_f },
        .pgid = 0,
    }) catch |err| {
        const finished_ms = nowMs(io);
        try record.writeJsonFileAtomic(allocator, io, dir, "exit.json", record.ExitInfo{
            .kind = .spawn_failed,
            .finished_ms = finished_ms,
        });
        try appendEvent(allocator, io, dir, &next_seq, .{ .kind = .spawn_failed, .terminal = true });
        return err;
    };

    const term = try child.wait(io);
    const finished_ms = nowMs(io);

    const exit_info: record.ExitInfo = switch (term) {
        .exited => |code| .{ .kind = .exited, .exit_code = code, .finished_ms = finished_ms },
        .signal => |sig| .{ .kind = .signalled, .signal = @intFromEnum(sig), .finished_ms = finished_ms },
        .stopped => |sig| .{ .kind = .signalled, .signal = @intFromEnum(sig), .finished_ms = finished_ms },
        .unknown => |code| .{ .kind = .unknown, .exit_code = @truncate(code), .finished_ms = finished_ms },
    };
    try record.writeJsonFileAtomic(allocator, io, dir, "exit.json", exit_info);

    try appendEvent(allocator, io, dir, &next_seq, .{
        .kind = exit_info.kind,
        .terminal = true,
        .exit_code = exit_info.exit_code,
        .signal = exit_info.signal,
    });
}

fn nowMs(io: Io) i64 {
    return Io.Timestamp.now(io, .real).toMilliseconds();
}

const AppendArgs = struct {
    kind: record.Kind,
    terminal: bool = false,
    exit_code: ?u8 = null,
    signal: ?u32 = null,
};

fn appendEvent(allocator: Allocator, io: Io, dir: Io.Dir, next_seq: *u64, args: AppendArgs) !void {
    const seq = next_seq.*;
    next_seq.* += 1;
    const ev: record.Event = .{
        .seq = seq,
        .ts_ms = nowMs(io),
        .kind = args.kind,
        .terminal = args.terminal,
        .exit_code = args.exit_code,
        .signal = args.signal,
    };
    const line = try std.json.Stringify.valueAlloc(allocator, ev, .{});
    defer allocator.free(line);
    const with_nl = try std.fmt.allocPrint(allocator, "{s}\n", .{line});
    defer allocator.free(with_nl);

    var f = try dir.openFile(io, "events.jsonl", .{ .mode = .write_only });
    defer f.close(io);
    const st = try f.stat(io);
    try f.writePositionalAll(io, with_nl, st.size);
}
