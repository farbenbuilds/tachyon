const std = @import("std");
const zslay = @import("zslay");
const tachyon = @import("tachyon");

const support = @import("support");

const native_stream = tachyon.native_stream;
const split = tachyon.split;
const Frame = tachyon.Frame;
const LoopbackPair = support.LoopbackPair;

const frame_count = 10;

/// Serializes every write-half access between the two tasks.
///
/// The split surfaces keep RX and TX state separate, but a read half forwards
/// automatic pong and close obligations into this write half. The caller owns
/// that handoff, so the guard is the only shared object locked by both tasks.
const WriteGuard = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    write: *split.WebSocketWrite,

    pub fn lock(self: *WriteGuard) void {
        self.mutex.lockUncancelable(self.io);
    }

    pub fn unlock(self: *WriteGuard) void {
        self.mutex.unlock(self.io);
    }

    pub fn send_obligation(self: *WriteGuard, outgoing: Frame) split.Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.write.send_obligation(outgoing);
    }

    pub fn is_closed(self: *WriteGuard) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.write.is_closed();
    }

    pub fn failure(self: *WriteGuard) ?split.Error {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.write.failure();
    }
};

const ReaderTask = struct {
    read: *split.WebSocketRead,
    guard: *WriteGuard,
    transport: *native_stream.Transport,
    texts: usize = 0,
    closed: bool = false,

    fn run(self: *ReaderTask) !void {
        self.consume() catch |err| {
            support.shutdown_transport(self.transport);
            return err;
        };
    }

    fn consume(self: *ReaderTask) !void {
        var events: usize = 0;
        while (events < 16) : (events += 1) {
            const incoming = self.read.read_frame(self.guard) catch |err| {
                if (err == error.ConnectionClosed) break;
                return err;
            };
            switch (incoming.opcode) {
                .text => self.texts += 1,
                .close => {
                    self.closed = true;
                    break;
                },
                else => return error.TestUnexpectedResult,
            }
        }
        if (!self.closed) return error.TestUnexpectedResult;
    }
};

const WriterTask = struct {
    guard: *WriteGuard,
    transport: *native_stream.Transport,
    sent: usize = 0,

    fn run(self: *WriterTask) !void {
        self.produce() catch |err| {
            support.shutdown_transport(self.transport);
            return err;
        };
    }

    fn produce(self: *WriterTask) !void {
        var index: usize = 0;
        while (index < frame_count) : (index += 1) {
            var storage: [32]u8 = undefined;
            const text = try std.fmt.bufPrint(&storage, "server-{d}", .{index});

            self.guard.lock();
            if (self.guard.write.is_closed()) {
                self.guard.unlock();
                return;
            }
            self.guard.write.write_frame(Frame.text(text)) catch |err| {
                self.guard.unlock();
                if (err == error.ConnectionClosed) return;
                return err;
            };
            self.guard.write.flush() catch |err| {
                self.guard.unlock();
                return err;
            };
            self.sent += 1;
            self.guard.unlock();
        }
    }
};

const ClientTask = struct {
    ws: *native_stream.WebSocket,
    pongs: usize = 0,
    texts: usize = 0,
    closed: bool = false,

    fn run(self: *ClientTask) !void {
        self.exchange() catch |err| {
            support.shutdown_transport(self.ws.transport);
            return err;
        };
    }

    fn exchange(self: *ClientTask) !void {
        for (0..5) |index| {
            var storage: [16]u8 = undefined;
            const payload = try std.fmt.bufPrint(&storage, "ping-{d}", .{index});
            try self.ws.write_frame(Frame.ping(payload));
        }
        for (0..5) |index| {
            var storage: [16]u8 = undefined;
            const payload = try std.fmt.bufPrint(&storage, "client-{d}", .{index});
            try self.ws.write_frame(Frame.text(payload));
        }
        try self.ws.flush();

        var events: usize = 0;
        while (events < 32 and (self.pongs < 5 or self.texts < frame_count)) : (events += 1) {
            const incoming = try self.ws.read_frame();
            switch (incoming.opcode) {
                .pong => self.pongs += 1,
                .text => self.texts += 1,
                else => return error.TestUnexpectedResult,
            }
        }
        if (self.pongs != 5 or self.texts != frame_count) return error.TestUnexpectedResult;

        var close_storage: [2]u8 = undefined;
        try self.ws.write_frame(try Frame.close(1000, "", &close_storage));
        try self.ws.flush();

        events = 0;
        while (events < 8) : (events += 1) {
            const incoming = try self.ws.read_frame();
            if (incoming.opcode != .close) return error.TestUnexpectedResult;
            self.closed = true;
            break;
        }
        if (!self.closed) return error.TestUnexpectedResult;
    }
};

test "Concurrency: split halves answer pings and a close from separate tasks" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var pair = try LoopbackPair.open(io);
    defer pair.close(io);

    var server_read_buffer: [256]u8 = undefined;
    var server_write_buffer: [256]u8 = undefined;
    var server_transport = try native_stream.Transport.init(io, pair.server, .{
        .read_buffer = &server_read_buffer,
        .write_buffer = &server_write_buffer,
    });

    var read_frame_buffer: [64]u8 = undefined;
    var read_compose_buffer: [64]u8 = undefined;
    var read_close_buffer: [16]u8 = undefined;
    var write_buffer: [64]u8 = undefined;
    var write_close_buffer: [16]u8 = undefined;
    var mask_scratch: [16]u8 = undefined;
    var nodes: [4]zslay.FrameNode = undefined;

    var server_split = try native_stream.Split.init(&server_transport, .{
        .read = .{
            .frame_buffer = &read_frame_buffer,
            .close_buffer = &read_close_buffer,
            .compose_buffer = &read_compose_buffer,
        },
        .write = .{
            .tx_nodes = &nodes,
            .write_buffer = &write_buffer,
            .close_buffer = &write_close_buffer,
            .mask_scratch = &mask_scratch,
        },
    }, .{ .role = .server });

    var client_read_buffer: [256]u8 = undefined;
    var client_write_buffer: [256]u8 = undefined;
    var client_transport = try native_stream.Transport.init(io, pair.client, .{
        .read_buffer = &client_read_buffer,
        .write_buffer = &client_write_buffer,
    });

    var client_frame_buffer: [64]u8 = undefined;
    var client_write_storage: [64]u8 = undefined;
    var client_close_storage: [16]u8 = undefined;
    var client_nodes: [4]zslay.FrameNode = undefined;
    var client = try native_stream.WebSocket.init(&client_transport, .{
        .frame_buffer = &client_frame_buffer,
        .tx_nodes = &client_nodes,
        .write_buffer = &client_write_storage,
        .close_buffer = &client_close_storage,
    }, .{
        .role = .client,
        .mask_keys = tachyon.MaskKeySource.from_seed(@splat(0x51)),
    });

    var guard = WriteGuard{ .io = io, .write = &server_split.inner.write };
    var reader_task = ReaderTask{
        .read = &server_split.inner.read,
        .guard = &guard,
        .transport = &server_transport,
    };
    var writer_task = WriterTask{ .guard = &guard, .transport = &server_transport };
    var client_task = ClientTask{ .ws = &client };

    var watchdog = support.LoopbackWatchdog.init(io, &pair);
    var watchdog_future = try std.Io.concurrent(io, support.LoopbackWatchdog.run, .{&watchdog});
    errdefer _ = watchdog_future.cancel(io);

    var reader_future = try std.Io.concurrent(io, ReaderTask.run, .{&reader_task});
    errdefer _ = reader_future.cancel(io) catch {};
    var writer_future = try std.Io.concurrent(io, WriterTask.run, .{&writer_task});
    errdefer _ = writer_future.cancel(io) catch {};
    var client_future = try std.Io.concurrent(io, ClientTask.run, .{&client_task});
    errdefer _ = client_future.cancel(io) catch {};

    const reader_result = reader_future.await(io);
    const writer_result = writer_future.await(io);
    const client_result = client_future.await(io);
    _ = watchdog_future.cancel(io);
    if (reader_result) |_| {} else |err| std.debug.print("reader error: {s}\n", .{@errorName(err)});
    if (writer_result) |_| {} else |err| std.debug.print("writer error: {s}\n", .{@errorName(err)});
    if (client_result) |_| {} else |err| std.debug.print("client error: {s}\n", .{@errorName(err)});
    try reader_result;
    try writer_result;
    try client_result;

    try std.testing.expectEqual(@as(usize, 5), reader_task.texts);
    try std.testing.expect(reader_task.closed);
    try std.testing.expect(writer_task.sent <= frame_count);
    try std.testing.expect(client_task.closed);
    try std.testing.expectEqual(@as(usize, 5), client_task.pongs);
    try std.testing.expect(client_task.texts <= frame_count);
}
