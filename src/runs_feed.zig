// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! The loopback WebSocket feed: `ws://127.0.0.1:<port>/runs/<run_id>/feed?after=<seq>`. On connect
//! it replays every event with `seq > after` from `events.jsonl`, then polls for new ones the same
//! way `runs_read.wait` does, writing each as its own JSON text frame.
//!
//! **Only a terminal frame (`Event.terminal == true`) means the run is finished.** The socket is
//! then closed with code 1000 by this server. Any OTHER close -- the feed server stopping, a
//! network drop, a client giving up -- carries no such meaning; a caller must never read a close by
//! itself as "the run ended" (the run substrate's whole reason for a `seq`-cursored, file-backed
//! feed instead of a plain pipe is exactly so a reconnect after a lost socket loses nothing: replay
//! from the last `seq` you saw is idempotent, so a too-old cursor costs only duplicate frames, never
//! a missed one).
//!
//! The server never reads a message FROM the client after the handshake -- the cursor travels in
//! the URL, and a feed that only ever writes has nothing a client could tell it.

const std = @import("std");
const Io = std.Io;
const net = std.Io.net;
const http = std.http;
const Allocator = std.mem.Allocator;
const record = @import("runs_record.zig");
const reads = @import("runs_read.zig");

pub const FeedServer = struct {
    allocator: Allocator,
    io: Io,
    root: []const u8,
    repo_key: []const u8,
    tcp: net.Server,
    accept_future: Io.Future(void),
    conns: Io.Group,

    /// Binds an ephemeral port on 127.0.0.1 and starts accepting connections. `root`/`repo_key` are
    /// borrowed for the server's lifetime (the caller must outlive `stop`).
    pub fn start(allocator: Allocator, io: Io, root: []const u8, repo_key: []const u8) !*FeedServer {
        const self = try allocator.create(FeedServer);
        errdefer allocator.destroy(self);
        var addr = try net.IpAddress.parseIp4("127.0.0.1", 0);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .root = root,
            .repo_key = repo_key,
            .tcp = try addr.listen(io, .{ .reuse_address = true, .mode = .stream }),
            .accept_future = undefined,
            .conns = .init,
        };
        self.accept_future = try io.concurrent(acceptLoop, .{self});
        return self;
    }

    pub fn port(self: *FeedServer) u16 {
        return self.tcp.socket.address.getPort();
    }

    /// Builds `ws://127.0.0.1:<port>/runs/<run_id>/feed?after=<seq>`, caller-owned.
    pub fn feedUrl(self: *FeedServer, allocator: Allocator, run_id: []const u8, after: u64) ![]u8 {
        return std.fmt.allocPrint(allocator, "ws://127.0.0.1:{d}/runs/{s}/feed?after={d}", .{ self.port(), run_id, after });
    }

    /// Stops accepting new connections, cancels every open one, and closes the listening socket.
    /// Blocks until every task the server owns has actually stopped -- safe to call right before
    /// process exit with nothing left running.
    pub fn stop(self: *FeedServer) void {
        self.conns.cancel(self.io);
        _ = self.accept_future.cancel(self.io);
        self.tcp.deinit(self.io);
    }

    pub fn destroy(self: *FeedServer) void {
        self.allocator.destroy(self);
    }
};

fn acceptLoop(fs: *FeedServer) void {
    while (true) {
        var stream = fs.tcp.accept(fs.io) catch return;
        fs.conns.concurrent(fs.io, handleConn, .{ fs, stream }) catch {
            stream.close(fs.io);
            continue;
        };
    }
}

const Target = struct {
    run_id: []const u8,
    after: u64,
};

/// Parses `/runs/<run_id>/feed?after=<seq>`. `?after=` defaults to 0 (replay everything).
fn parseTarget(target: []const u8) ?Target {
    var path = target;
    var after: u64 = 0;
    if (std.mem.indexOfScalar(u8, target, '?')) |q| {
        path = target[0..q];
        const query = target[q + 1 ..];
        var it = std.mem.splitScalar(u8, query, '&');
        while (it.next()) |kv| {
            if (std.mem.startsWith(u8, kv, "after=")) {
                after = std.fmt.parseInt(u64, kv["after=".len..], 10) catch 0;
            }
        }
    }
    if (!std.mem.startsWith(u8, path, "/runs/")) return null;
    const rest = path["/runs/".len..];
    const suffix = "/feed";
    if (!std.mem.endsWith(u8, rest, suffix)) return null;
    const run_id = rest[0 .. rest.len - suffix.len];
    if (run_id.len == 0) return null;
    return .{ .run_id = run_id, .after = after };
}

fn handleConn(fs: *FeedServer, stream_in: net.Stream) void {
    var stream = stream_in;
    defer stream.close(fs.io);

    var recv_buf: [8192]u8 = undefined;
    var send_buf: [8192]u8 = undefined;
    var conn_reader = stream.reader(fs.io, &recv_buf);
    var conn_writer = stream.writer(fs.io, &send_buf);
    var server: http.Server = .init(&conn_reader.interface, &conn_writer.interface);

    var request = server.receiveHead() catch return;
    const target = parseTarget(request.head.target) orelse return;

    const upgrade = request.upgradeRequested();
    const key = switch (upgrade) {
        .websocket => |k| k orelse return,
        else => return,
    };
    var ws = request.respondWebSocket(.{ .key = key }) catch return;
    ws.flush() catch return;

    serveEvents(fs, &ws, target) catch {};
}

fn sendClose(ws: *http.Server.WebSocket) void {
    var close_payload: [2]u8 = undefined;
    std.mem.writeInt(u16, &close_payload, 1000, .big);
    ws.writeMessage(&close_payload, .connection_close) catch {};
}

fn serveEvents(fs: *FeedServer, ws: *http.Server.WebSocket, target: Target) !void {
    var cursor = target.after;
    const dir_path = try std.fs.path.join(fs.allocator, &.{ fs.root, fs.repo_key, target.run_id });
    defer fs.allocator.free(dir_path);

    while (true) {
        var dir = try Io.Dir.openDirAbsolute(fs.io, dir_path, .{});
        const events = try reads.readAllEvents(fs.allocator, fs.io, dir);
        dir.close(fs.io);
        defer fs.allocator.free(events);

        var sent_terminal = false;
        for (events) |ev| {
            if (ev.seq <= cursor) continue;
            const line = try std.json.Stringify.valueAlloc(fs.allocator, ev, .{});
            defer fs.allocator.free(line);
            try ws.writeMessage(line, .text);
            cursor = ev.seq;
            if (ev.terminal) {
                sent_terminal = true;
                break;
            }
        }
        if (sent_terminal) {
            sendClose(ws);
            return;
        }
        // Nothing new to send THIS pass. If the run already reached its terminal event at or
        // before our cursor (a reconnect past it, or a connection that started after it), there is
        // nothing this feed could ever deliver -- close now instead of polling forever for a frame
        // that already happened. This is the ONLY case where a close does not need a fresh terminal
        // frame of its own: the cursor already covers one.
        if (events.len != 0 and events[events.len - 1].terminal and events[events.len - 1].seq <= cursor) {
            sendClose(ws);
            return;
        }
        try Io.sleep(fs.io, .fromMilliseconds(50), .awake);
    }
}
