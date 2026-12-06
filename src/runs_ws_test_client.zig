// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Scott Lowe
//! A minimal raw-socket WebSocket CLIENT, used only by `runs_shim_test.zig` to exercise
//! `runs_feed.zig` end to end. `std.http.Server.WebSocket` (std's own type) is a SERVER-side reader
//! that requires the mask bit on every frame (client frames must be masked, per RFC 6455) -- reading
//! a server's own (always unmasked) frames needs this instead. The server never reads a message from
//! the client after the handshake, so this client never writes one either.

const std = @import("std");
const Io = std.Io;
const net = std.Io.net;
const record = @import("runs_record.zig");

/// Connects to `ws://127.0.0.1:<port>/runs/<run_id>/feed?after=<after>`, performs the HTTP upgrade
/// handshake, then reads frames until a connection-close frame or the socket ends. Returns every
/// text frame decoded as an `Event`, in arrival order, caller-owned (free with `free`).
pub fn collect(allocator: std.mem.Allocator, io: Io, port: u16, run_id: []const u8, after: u64) ![]record.Event {
    const got = try collectClose(allocator, io, port, run_id, after);
    return got.events;
}

pub const Collected = struct {
    events: []record.Event,
    /// The code of the close frame that ended the feed; null when the socket ended without one.
    close_code: ?u16,
};

/// `collect`, also reporting the close code the server ended the feed with.
pub fn collectClose(allocator: std.mem.Allocator, io: Io, port: u16, run_id: []const u8, after: u64) !Collected {
    var addr = try net.IpAddress.parseIp4("127.0.0.1", port);
    var stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var send_buf: [4096]u8 = undefined;
    var recv_buf: [8192]u8 = undefined;
    var w = stream.writer(io, &send_buf);
    var r = stream.reader(io, &recv_buf);

    const request = try allocator.print(
        "GET /runs/{s}/feed?after={d} HTTP/1.1\r\n" ++
            "Host: 127.0.0.1\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Sec-WebSocket-Version: 13\r\n" ++
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
            "\r\n",
        .{ run_id, after },
    );
    defer allocator.free(request);
    try w.interface.writeAll(request);
    try w.interface.flush();

    // Consume the HTTP response headers up to the blank line. `takeDelimiterInclusive` (unlike
    // `takeDelimiterExclusive`) actually advances PAST the '\n' -- the exclusive form deliberately
    // leaves the delimiter unconsumed for a caller that wants to peek at what follows, which is not
    // what a line-oriented reader wants here.
    while (true) {
        const line = r.interface.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => return .{ .events = &.{}, .close_code = null },
            else => return err,
        };
        if (line.len <= 2) break; // "\r\n" alone: the blank line ending the header block
    }

    var events: std.ArrayList(record.Event) = .empty;
    errdefer events.deinit(allocator);
    var close_code: ?u16 = null;

    while (true) {
        const b0 = r.interface.takeByte() catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        const b1 = try r.interface.takeByte();
        const opcode: u4 = @truncate(b0 & 0x0F);
        const len7: u7 = @truncate(b1 & 0x7F);
        const len: u64 = switch (len7) {
            126 => try r.interface.takeInt(u16, .big),
            127 => try r.interface.takeInt(u64, .big),
            else => len7,
        };
        const payload = if (len == 0) &[_]u8{} else try r.interface.take(@intCast(len));

        if (opcode == 8) { // connection_close
            if (payload.len >= 2) close_code = std.mem.readInt(u16, payload[0..2], .big);
            break;
        }
        if (opcode != 1) continue; // only text frames carry events

        const parsed = try std.json.parseFromSlice(record.Event, allocator, payload, .{});
        defer parsed.deinit();
        try events.append(allocator, parsed.value);
    }
    return .{ .events = try events.toOwnedSlice(allocator), .close_code = close_code };
}

pub fn free(allocator: std.mem.Allocator, events: []record.Event) void {
    allocator.free(events);
}
