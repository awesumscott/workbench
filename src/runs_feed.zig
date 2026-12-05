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
//! A run whose shim died without recording an exit can never produce a terminal frame: once a pass
//! finds nothing new for a run in that state, the socket is closed with code 1011 (server error) --
//! not 1000, which means the run finished.
//!
//! The server never interprets a message FROM the client after the handshake -- the cursor travels
//! in the URL, and a feed that only ever writes has nothing a client could tell it. It does wait on
//! the socket between passes, so that anything arriving (a close frame) or the peer going away ends
//! the connection instead of leaving a task polling for nobody.

const std = @import("std");
const Io = std.Io;
const net = std.Io.net;
const http = std.http;
const Allocator = std.mem.Allocator;
const record = @import("runs_record.zig");
const reads = @import("runs_read.zig");
const platform = @import("platform");

pub const FeedServer = struct {
    allocator: Allocator,
    io: Io,
    /// Owned copies: the server outlives whatever buffers its caller started it from.
    root: []const u8,
    repo_key: []const u8,
    tcp: net.Server,
    accept_future: Io.Future(void),
    conns: Io.Group,
    /// Connections whose handler has not returned yet.
    open_conns: std.atomic.Value(u32) = .init(0),

    /// Binds an ephemeral port on 127.0.0.1 and starts accepting connections. Free with `deinit`.
    pub fn start(allocator: Allocator, io: Io, root: []const u8, repo_key: []const u8) !*FeedServer {
        const self = try allocator.create(FeedServer);
        errdefer allocator.destroy(self);
        const root_copy = try allocator.dupe(u8, root);
        errdefer allocator.free(root_copy);
        const key_copy = try allocator.dupe(u8, repo_key);
        errdefer allocator.free(key_copy);
        var addr = try net.IpAddress.parseIp4("127.0.0.1", 0);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .root = root_copy,
            .repo_key = key_copy,
            .tcp = try addr.listen(io, .{ .reuse_address = true, .mode = .stream }),
            .accept_future = undefined,
            .conns = .init,
        };
        errdefer self.tcp.deinit(io);
        self.accept_future = try io.concurrent(acceptLoop, .{self});
        return self;
    }

    pub fn port(self: *FeedServer) u16 {
        return self.tcp.socket.address.getPort();
    }

    /// How many connections are being served right now.
    pub fn openConnections(self: *FeedServer) u32 {
        return self.open_conns.load(.acquire);
    }

    /// Builds `ws://127.0.0.1:<port>/runs/<run_id>/feed?after=<seq>`, caller-owned.
    pub fn feedUrl(self: *FeedServer, allocator: Allocator, run_id: []const u8, after: u64) ![]u8 {
        return allocator.print("ws://127.0.0.1:{d}/runs/{s}/feed?after={d}", .{ self.port(), run_id, after });
    }

    /// Stops accepting, cancels every open connection, closes the listening socket and frees the
    /// server. Blocks until every task the server owns has actually stopped -- safe to call right
    /// before process exit with nothing left running.
    pub fn deinit(self: *FeedServer) void {
        // The accept loop first: it is what adds to `conns`, so once it has stopped nothing can be
        // accepted between the group's cancel and the free below.
        _ = self.accept_future.cancel(self.io);
        self.conns.cancel(self.io);
        self.tcp.deinit(self.io);
        self.allocator.free(self.root);
        self.allocator.free(self.repo_key);
        self.allocator.destroy(self);
    }
};

fn acceptLoop(fs: *FeedServer) void {
    while (true) {
        var stream = fs.tcp.accept(fs.io) catch return;
        _ = fs.open_conns.fetchAdd(1, .acq_rel);
        fs.conns.concurrent(fs.io, handleConn, .{ fs, stream }) catch {
            _ = fs.open_conns.fetchSub(1, .acq_rel);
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
    if (std.mem.findScalar(u8, target, '?')) |q| {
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
    if (!record.validRunId(run_id)) return null;
    return .{ .run_id = run_id, .after = after };
}

fn handleConn(fs: *FeedServer, stream_in: net.Stream) void {
    var stream = stream_in;
    defer _ = fs.open_conns.fetchSub(1, .acq_rel);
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

    serveEvents(fs, &ws, &stream.socket, target) catch {};
}

/// Close codes (RFC 6455 s7.4.1): 1000 is the run finishing, 1011 is the server giving up on it.
const close_finished: u16 = 1000;
const close_server_error: u16 = 1011;

fn sendClose(ws: *http.Server.WebSocket, code: u16) void {
    var close_payload: [2]u8 = undefined;
    std.mem.writeInt(u16, &close_payload, code, .big);
    ws.writeMessage(&close_payload, .connection_close) catch {};
}

const poll_ms = 50;

/// Waits up to `poll_ms` for the client to say anything. True when it did, or went away: the
/// connection is over either way, since a client of this feed has nothing to send but a close.
///
/// `platform.socketReadTimeout` is the bounded read that works on both platforms (std's timed
/// `net_read` answers `ConcurrencyUnavailable` on Windows). It reports a timeout, a closed peer and
/// a failed read alike as null, and tells them apart here by how long it took: a timeout waits the
/// whole bound, a closed or reset peer is readable at once. A closed peer that is slow to be seen
/// (a loaded host) reads as a timeout once and is seen on the next pass. Nothing here swallows an
/// `Io` cancellation, which is one-shot: the next `Io` call of `serveEvents` reports it.
fn clientDone(fs: *FeedServer, socket: *const net.Socket) bool {
    var sink: [64]u8 = undefined;
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(poll_ms), .clock = .awake } };
    const t0 = Io.Timestamp.now(fs.io, .awake);
    if (platform.socketReadTimeout(fs.io, socket, &sink, timeout) != null) return true;
    return t0.durationTo(Io.Timestamp.now(fs.io, .awake)).toMilliseconds() < poll_ms / 2;
}

fn serveEvents(fs: *FeedServer, ws: *http.Server.WebSocket, socket: *const net.Socket, target: Target) !void {
    var cursor = target.after;
    var ended_seen = false;
    const dir_path = try record.runDirPath(fs.allocator, fs.root, fs.repo_key, target.run_id);
    defer fs.allocator.free(dir_path);

    while (true) {
        var dir = try Io.Dir.openDirAbsolute(fs.io, dir_path, .{});
        defer dir.close(fs.io);
        const events = try reads.readAllEvents(fs.allocator, fs.io, dir);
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
            sendClose(ws, close_finished);
            return;
        }
        // Nothing new to send THIS pass. If the run already reached its terminal event at or
        // before our cursor (a reconnect past it, or a connection that started after it), there is
        // nothing this feed could ever deliver -- close now instead of polling forever for a frame
        // that already happened. This is the ONLY case where a close does not need a fresh terminal
        // frame of its own: the cursor already covers one.
        if (events.len != 0 and events[events.len - 1].terminal and events[events.len - 1].seq <= cursor) {
            sendClose(ws, close_finished);
            return;
        }
        switch (try reads.deriveState(fs.allocator, fs.io, dir)) {
            // A run whose shim is gone and which recorded no exit will never append another event.
            .crashed => {
                sendClose(ws, close_server_error);
                return;
            },
            // The shim appends the terminal event BEFORE it writes `exit.json`, so everything it
            // will ever write is on disk once `exit.json` is: the pass after the one that first saw
            // it is complete, and if that finds no terminal event there never will be one (the log
            // is marked `events_incomplete`, or its last append failed).
            .exited, .cancelled => {
                if (ended_seen) {
                    sendClose(ws, close_server_error);
                    return;
                }
                ended_seen = true;
                continue;
            },
            .starting, .running => {},
        }
        if (clientDone(fs, socket)) return;
    }
}
