const std = @import("std");
const zslay = @import("zslay");
const tachyon = @import("tachyon");

const support = @import("support");

const native_stream = tachyon.native_stream;
const stream = tachyon.stream;
const Frame = tachyon.Frame;
const LoopbackPair = support.LoopbackPair;

const message_count = 64;
const message_capacity = 64;

const EchoServer = struct {
    ws: *native_stream.WebSocket,
    messages: usize = 0,

    fn run(self: *EchoServer) !void {
        self.serve() catch |err| {
            support.shutdown_transport(self.ws.transport);
            return err;
        };
    }

    fn serve(self: *EchoServer) !void {
        var reader = stream.MessageReader.init(&self.ws.inner);
        var assembled: [message_capacity]u8 = undefined;

        while (self.messages < message_count) : (self.messages += 1) {
            var len: usize = 0;
            var kind: stream.MessageKind = .binary;
            while (true) {
                const event = try reader.next();
                switch (event) {
                    .chunk => |chunk| {
                        if (len == 0) kind = chunk.kind;
                        if (chunk.payload.len > assembled.len - len) return error.TestUnexpectedResult;
                        @memcpy(assembled[len..][0..chunk.payload.len], chunk.payload);
                        len += chunk.payload.len;
                        if (chunk.fin) break;
                    },
                    else => return error.TestUnexpectedResult,
                }
            }

            const opcode: tachyon.OpCode = if (kind == .text) .text else .binary;
            try self.ws.write_frame(Frame.init(true, opcode, null, assembled[0..len]));
            try self.ws.flush();
        }
    }
};

const EchoClient = struct {
    ws: *native_stream.WebSocket,
    messages: usize = 0,

    fn run(self: *EchoClient) !void {
        self.exchange() catch |err| {
            support.shutdown_transport(self.ws.transport);
            return err;
        };
    }

    fn exchange(self: *EchoClient) !void {
        var reader = stream.MessageReader.init(&self.ws.inner);
        var echo: [message_capacity]u8 = undefined;
        var message: [message_capacity]u8 = undefined;

        while (self.messages < message_count) : (self.messages += 1) {
            const text = try std.fmt.bufPrint(&message, "client message {d}", .{self.messages});
            if (self.messages % 2 == 0) {
                try self.ws.write_frame(Frame.text(text));
            } else {
                const split_at = text.len / 2;
                try self.ws.write_frame(Frame.init(false, .text, null, text[0..split_at]));
                try self.ws.write_frame(Frame.init(true, .continuation, null, text[split_at..]));
            }
            try self.ws.flush();

            var len: usize = 0;
            while (true) {
                const event = try reader.next();
                switch (event) {
                    .chunk => |chunk| {
                        if (chunk.payload.len > echo.len - len) return error.TestUnexpectedResult;
                        @memcpy(echo[len..][0..chunk.payload.len], chunk.payload);
                        len += chunk.payload.len;
                        if (chunk.fin) break;
                    },
                    else => return error.TestUnexpectedResult,
                }
            }
            if (!std.mem.eql(u8, text, echo[0..len])) return error.TestUnexpectedResult;
        }
    }
};

test "Concurrency: native echo server and client exchange fragmented messages" {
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

    var server_frame_buffer: [128]u8 = undefined;
    var server_write_storage: [128]u8 = undefined;
    var server_close_storage: [16]u8 = undefined;
    var server_nodes: [4]zslay.FrameNode = undefined;
    var server = try native_stream.WebSocket.init(&server_transport, .{
        .frame_buffer = &server_frame_buffer,
        .tx_nodes = &server_nodes,
        .write_buffer = &server_write_storage,
        .close_buffer = &server_close_storage,
    }, .{ .role = .server });

    var client_read_buffer: [256]u8 = undefined;
    var client_write_buffer: [256]u8 = undefined;
    var client_transport = try native_stream.Transport.init(io, pair.client, .{
        .read_buffer = &client_read_buffer,
        .write_buffer = &client_write_buffer,
    });

    var client_frame_buffer: [128]u8 = undefined;
    var client_write_storage: [128]u8 = undefined;
    var client_close_storage: [16]u8 = undefined;
    var client_nodes: [4]zslay.FrameNode = undefined;
    var client = try native_stream.WebSocket.init(&client_transport, .{
        .frame_buffer = &client_frame_buffer,
        .tx_nodes = &client_nodes,
        .write_buffer = &client_write_storage,
        .close_buffer = &client_close_storage,
    }, .{
        .role = .client,
        .mask_keys = tachyon.MaskKeySource.from_seed(@splat(0x62)),
    });

    var echo_server = EchoServer{ .ws = &server };
    var echo_client = EchoClient{ .ws = &client };

    var watchdog = support.LoopbackWatchdog.init(io, &pair);
    var watchdog_future = try std.Io.concurrent(io, support.LoopbackWatchdog.run, .{&watchdog});
    errdefer _ = watchdog_future.cancel(io);

    var server_future = try std.Io.concurrent(io, EchoServer.run, .{&echo_server});
    errdefer _ = server_future.cancel(io) catch {};
    var client_future = try std.Io.concurrent(io, EchoClient.run, .{&echo_client});
    errdefer _ = client_future.cancel(io) catch {};

    const server_result = server_future.await(io);
    const client_result = client_future.await(io);
    _ = watchdog_future.cancel(io);
    try server_result;
    try client_result;

    try std.testing.expectEqual(message_count, echo_server.messages);
    try std.testing.expectEqual(message_count, echo_client.messages);
}
