//! TCP listeners and connections, with a per-operation timeout that
//! `std.Io.net` streams don't have themselves.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const net = std.Io.net;

const buffer_size = 512;

fn parsePort(port: i64) error{InvalidPort}!u16 {
    if (port < 1 or port > 65535) return error.InvalidPort;
    return @intCast(port);
}

/// Milliseconds an operation may take, or null for no limit (`ms == 0`).
pub fn parseTimeout(ms: i64) error{InvalidTimeout}!?u32 {
    if (ms < 0 or ms > std.math.maxInt(u32)) return error.InvalidTimeout;
    return if (ms == 0) null else @intCast(ms);
}

pub const Listener = struct {
    server: net.Server,

    /// `host` must be an IP address; names aren't resolved.
    pub fn listen(io: Io, host: []const u8, port: i64) !Listener {
        const address: net.IpAddress = try .parse(host, try parsePort(port));
        // `std.Io.net` lets two servers share a port: always on Windows, and on
        // POSIX with the option that rebinding a port in TIME_WAIT needs.
        if (hasListener(io, address)) return error.AddressInUse;
        return .{ .server = try address.listen(io, .{ .reuse_address = builtin.os.tag != .windows }) };
    }

    // ponytail: two servers started at the same instant can both pass this;
    // binding a hand-made socket with exact options would close that gap.
    fn hasListener(io: Io, address: net.IpAddress) bool {
        // A wildcard address can't be connected to, but loopback reaches it.
        const target: net.IpAddress = switch (address) {
            .ip4 => |a| if (std.mem.allEqual(u8, &a.bytes, 0)) .{ .ip4 = .loopback(a.port) } else address,
            .ip6 => |a| if (std.mem.allEqual(u8, &a.bytes, 0)) .{ .ip6 = .loopback(a.port) } else address,
        };
        // A local listener answers at once; Windows retries a refusal for
        // seconds, so don't wait for it.
        const found = withTimeout(net.Stream, io, 200, connectAddress, .{ io, target }) catch return false;
        found.close(io);
        return true;
    }

    /// Waits without limit for the next client.
    pub fn accept(self: *Listener, io: Io) !net.Stream {
        return self.server.accept(io);
    }

    pub fn close(self: *Listener, io: Io) void {
        self.server.deinit(io);
    }
};

/// Opens a connection to an IP address or a host name.
pub fn connect(io: Io, host: []const u8, port: i64, timeout_ms: ?u32) !net.Stream {
    return withTimeout(net.Stream, io, timeout_ms, connectBlocking, .{ io, host, try parsePort(port) });
}

fn connectBlocking(io: Io, host: []const u8, port: u16) anyerror!net.Stream {
    if (net.IpAddress.parse(host, port)) |address| {
        return connectAddress(io, address);
    } else |_| {
        const name: net.HostName = try .init(host);
        return name.connect(io, port, connect_options);
    }
}

fn connectAddress(io: Io, address: net.IpAddress) anyerror!net.Stream {
    return address.connect(io, connect_options);
}

const connect_options: net.IpAddress.ConnectOptions = .{ .mode = .stream, .protocol = .tcp };

/// One open connection. `reader` and `writer` borrow this struct's own
/// buffers, so it must be at its final address before `init` and stay there.
pub const Connection = struct {
    io: Io,
    stream: net.Stream,
    timeout_ms: ?u32,
    /// The first failure. Once set, every later read and write fails too.
    err: ?anyerror,
    reader: Io.Reader,
    writer: Io.Writer,
    read_buffer: [buffer_size]u8,
    write_buffer: [buffer_size]u8,

    pub fn init(self: *Connection, io: Io, stream: net.Stream, timeout_ms: ?u32) void {
        self.io = io;
        self.stream = stream;
        self.timeout_ms = timeout_ms;
        self.err = null;
        self.reader = .{
            .vtable = &.{ .stream = streamTo, .readVec = readVec },
            .buffer = &self.read_buffer,
            .seek = 0,
            .end = 0,
        };
        self.writer = .{
            .vtable = &.{ .drain = drain },
            .buffer = &self.write_buffer,
        };
    }

    /// Sends whatever is still buffered, then closes. The socket is closed
    /// even when the send fails, and an already reported failure isn't
    /// reported again.
    pub fn close(self: *Connection) !void {
        defer self.stream.close(self.io);
        if (self.err != null) return;
        self.writer.flush() catch return self.err.?;
    }

    /// Records `err` and empties both buffers, so nothing buffered can make
    /// a later read or write look successful.
    fn fail(self: *Connection, err: anyerror) void {
        self.err = err;
        self.reader.seek = 0;
        self.reader.end = 0;
        self.writer.end = 0;
        self.writer.buffer = &.{};
    }

    fn streamTo(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        var data: [1][]u8 = .{limit.slice(try w.writableSliceGreedy(1))};
        const n = try readVec(r, &data);
        w.advance(n);
        return n;
    }

    /// Sends buffered writes first: the peer may be waiting for them before
    /// it replies.
    fn readVec(r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
        const self: *Connection = @alignCast(@fieldParentPtr("reader", r));
        if (self.err != null) return error.ReadFailed;
        self.writer.flush() catch return error.ReadFailed;

        var vectors: [8][]u8 = undefined;
        const count, const data_size = try r.writableVector(&vectors, data);
        const n = withTimeout(usize, self.io, self.timeout_ms, receive, .{ self, vectors[0..count] }) catch |err| {
            self.fail(err);
            return error.ReadFailed;
        };
        if (n == 0) return error.EndOfStream;
        if (n > data_size) {
            r.end += n - data_size;
            return data_size;
        }
        return n;
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *Connection = @alignCast(@fieldParentPtr("writer", w));
        if (self.err != null) return error.WriteFailed;
        const n = withTimeout(usize, self.io, self.timeout_ms, transmit, .{ self, w.buffered(), data, splat }) catch |err| {
            self.fail(err);
            return error.WriteFailed;
        };
        return w.consume(n);
    }

    fn receive(self: *Connection, into: [][]u8) anyerror!usize {
        return self.io.vtable.netRead(self.io.userdata, self.stream.socket.handle, into);
    }

    fn transmit(self: *Connection, header: []const u8, data: []const []const u8, splat: usize) anyerror!usize {
        return self.io.vtable.netWrite(self.io.userdata, self.stream.socket.handle, header, data, splat);
    }
};

/// Runs `function`, canceling it with `error.Timeout` if it takes longer than
/// `timeout_ms`. A result that arrives during the cancellation is kept, so a
/// socket opened at the last moment is never leaked.
fn withTimeout(comptime T: type, io: Io, timeout_ms: ?u32, function: anytype, args: anytype) anyerror!T {
    const ms = timeout_ms orelse return @call(.auto, function, args);

    const Outcome = union(enum) { result: anyerror!T, expired: Io.Cancelable!void };
    var outcomes: [2]Outcome = undefined;
    var race: Io.Select(Outcome) = .init(io, &outcomes);
    // Started first: if `function` can't start, only a timer needs undoing.
    try race.concurrent(.expired, Io.sleep, .{ io, .fromMilliseconds(ms), .awake });
    race.concurrent(.result, function, args) catch |err| {
        race.cancelDiscard();
        return err;
    };

    var next: ?Outcome = race.await() catch null;
    while (next orelse race.cancel()) |outcome| : (next = null) switch (outcome) {
        .result => |result| {
            race.cancelDiscard();
            return result catch |err| if (err == error.Canceled) error.Timeout else err;
        },
        .expired => {},
    };
    return error.Timeout;
}

// ---- Tests --------------------------------------------------------------

const testing = std.testing;

const TestPair = struct {
    listener: Listener,
    client: Connection,
    server: Connection,

    fn open(self: *TestPair, timeout_ms: ?u32) !void {
        const io = testing.io;
        const any_port: net.IpAddress = .{ .ip4 = .loopback(0) };
        self.listener = .{ .server = try any_port.listen(io, .{}) };
        errdefer self.listener.close(io);
        const port = self.listener.server.socket.address.getPort();
        self.client.init(io, try connect(io, "127.0.0.1", port, timeout_ms), timeout_ms);
        errdefer self.client.close() catch {};
        self.server.init(io, try self.listener.accept(io), timeout_ms);
    }

    fn close(self: *TestPair) void {
        self.client.close() catch {};
        self.server.close() catch {};
        self.listener.close(testing.io);
    }
};

test "bytes cross a connection both ways, with and without a timeout" {
    for ([_]?u32{ null, 5000 }) |timeout_ms| {
        var pair: TestPair = undefined;
        try pair.open(timeout_ms);
        defer pair.close();

        try pair.client.writer.writeAll("ping");
        try pair.client.writer.flush();
        try testing.expectEqualStrings("ping", try pair.server.reader.take(4));

        const large: [3 * buffer_size]u8 = @splat('x');
        try pair.server.writer.writeAll(&large);
        try pair.server.writer.flush();
        var got: [large.len]u8 = undefined;
        try pair.client.reader.readSliceAll(&got);
        try testing.expectEqualSlices(u8, &large, &got);
    }
}

test "a read sends buffered writes before it waits" {
    var pair: TestPair = undefined;
    try pair.open(50);
    defer pair.close();

    try pair.client.writer.writeAll("hello?");
    try testing.expectError(error.ReadFailed, pair.client.reader.takeByte());
    try testing.expectEqualStrings("hello?", try pair.server.reader.take(6));
}

test "a silent peer is a timeout, and the connection stays failed" {
    var pair: TestPair = undefined;
    try pair.open(50);
    defer pair.close();

    try testing.expectError(error.ReadFailed, pair.server.reader.takeByte());
    try testing.expectEqual(error.Timeout, pair.server.err.?);
    try testing.expectError(error.WriteFailed, pair.server.writer.writeAll("late"));
}

test "a peer that never reads makes a write time out" {
    var pair: TestPair = undefined;
    try pair.open(50);
    defer pair.close();

    const chunk: [64 * 1024]u8 = @splat('x');
    var sent: usize = 0;
    while (sent < 256 * 1024 * 1024) : (sent += chunk.len) {
        pair.server.writer.writeAll(&chunk) catch break;
    }
    try testing.expectEqual(error.Timeout, pair.server.err.?);
}

test "closing sends buffered writes, and the peer then reads end of input" {
    var pair: TestPair = undefined;
    try pair.open(5000);
    defer pair.listener.close(testing.io);
    defer pair.server.close() catch {};

    try pair.client.writer.writeAll("bye");
    try pair.client.close();
    try testing.expectEqualStrings("bye", try pair.server.reader.take(3));
    try testing.expectError(error.EndOfStream, pair.server.reader.takeByte());
    try testing.expectEqual(null, pair.server.err);
}

test "a port with a live listener can't be bound again" {
    const io = testing.io;
    const any_port: net.IpAddress = .{ .ip4 = .loopback(0) };
    var first = try any_port.listen(io, .{});
    const port = first.socket.address.getPort();
    try testing.expectError(error.AddressInUse, Listener.listen(io, "127.0.0.1", port));
    try testing.expectError(error.AddressInUse, Listener.listen(io, "0.0.0.0", port));
    first.deinit(io);

    var second = try Listener.listen(io, "127.0.0.1", port);
    defer second.close(io);
    try testing.expectError(error.AddressInUse, Listener.listen(io, "127.0.0.1", port));
}

test "a refused connection says so" {
    // Zig's Windows sockets report a refusal as `error.Unexpected`.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    const any_port: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try any_port.listen(io, .{});
    const port = listener.socket.address.getPort();
    listener.deinit(io);
    try testing.expectError(error.ConnectionRefused, connect(io, "127.0.0.1", port, null));
}

test "bad ports, addresses and timeouts are rejected" {
    const io = testing.io;
    try testing.expectError(error.InvalidPort, Listener.listen(io, "127.0.0.1", 0));
    try testing.expectError(error.InvalidPort, connect(io, "127.0.0.1", 65536, null));
    try testing.expect(std.meta.isError(Listener.listen(io, "localhost", 8080)));
    try testing.expectError(error.InvalidTimeout, parseTimeout(-1));
    try testing.expectEqual(null, try parseTimeout(0));
    try testing.expectEqual(250, (try parseTimeout(250)).?);
}
