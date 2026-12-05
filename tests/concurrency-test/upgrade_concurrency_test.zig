const std = @import("std");
const zslay = @import("zslay");
const tachyon = @import("tachyon");

const support = @import("support");

const native_stream = tachyon.native_stream;
const handshake = tachyon.handshake;
const upgrade = tachyon.upgrade;
const Frame = tachyon.Frame;
const LoopbackPair = support.LoopbackPair;

const greeting = "after upgrade";

const UpgradeServer = struct {
    io: std.Io,
    transport: *native_stream.Transport,
    head_storage: [1024]u8 = undefined,
    frame_buffer: [64]u8 = undefined,
    compose_buffer: [64]u8 = undefined,
    read_close_buffer: [16]u8 = undefined,
    write_buffer: [64]u8 = undefined,
    write_close_buffer: [16]u8 = undefined,
    mask_scratch: [16]u8 = undefined,
    nodes: [4]zslay.FrameNode = undefined,
    received_len: usize = 0,

    fn run(self: *UpgradeServer) !void {
        self.serve() catch |err| {
            support.shutdown_transport(self.transport);
            return err;
        };
    }

    fn serve(self: *UpgradeServer) !void {
        var future = upgrade.upgrade_async(
            self.io,
            self.transport.reader(),
            self.transport.writer(),
            &self.head_storage,
            .{
                .read = .{
                    .frame_buffer = &self.frame_buffer,
                    .close_buffer = &self.read_close_buffer,
                    .compose_buffer = &self.compose_buffer,
                },
                .write = .{
                    .tx_nodes = &self.nodes,
                    .write_buffer = &self.write_buffer,
                    .close_buffer = &self.write_close_buffer,
                    .mask_scratch = &self.mask_scratch,
                },
            },
            .{ .role = .server },
        );

        var upgraded = try future.await(self.io);
        const incoming = try upgraded.websocket.read_frame();
        if (incoming.opcode != .text) return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(greeting, incoming.payload);
        self.received_len = incoming.payload.len;

        var reply = [_]u8{ 'o', 'k' };
        try upgraded.websocket.write_frame(Frame.text(&reply));
        try upgraded.websocket.flush();
    }
};

const UpgradeClient = struct {
    transport: *native_stream.Transport,
    head_storage: [1024]u8 = undefined,
    frame_buffer: [64]u8 = undefined,
    write_buffer: [64]u8 = undefined,
    close_buffer: [16]u8 = undefined,
    nodes: [4]zslay.FrameNode = undefined,
    status: u16 = 0,

    fn run(self: *UpgradeClient) !void {
        self.connect() catch |err| {
            support.shutdown_transport(self.transport);
            return err;
        };
    }

    fn connect(self: *UpgradeClient) !void {
        const response = try handshake.client_with_key(
            self.transport.reader(),
            self.transport.writer(),
            .{ .host = "127.0.0.1", .key = support.handshake_sample_key },
            &self.head_storage,
            &self.status,
        );
        try std.testing.expectEqual(@as(u16, 101), response.status);

        var ws = try native_stream.WebSocket.init(self.transport, .{
            .frame_buffer = &self.frame_buffer,
            .tx_nodes = &self.nodes,
            .write_buffer = &self.write_buffer,
            .close_buffer = &self.close_buffer,
        }, .{
            .role = .client,
            .mask_keys = tachyon.MaskKeySource.from_seed(@splat(0x73)),
        });

        var payload: [greeting.len]u8 = undefined;
        @memcpy(&payload, greeting);
        try ws.write_frame(Frame.text(&payload));
        try ws.flush();

        const echo = try ws.read_frame();
        try std.testing.expectEqual(tachyon.OpCode.text, echo.opcode);
        try std.testing.expectEqualStrings("ok", echo.payload);
    }
};

test "Concurrency: async upgrade runs beside the client handshake" {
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

    var client_read_buffer: [256]u8 = undefined;
    var client_write_buffer: [256]u8 = undefined;
    var client_transport = try native_stream.Transport.init(io, pair.client, .{
        .read_buffer = &client_read_buffer,
        .write_buffer = &client_write_buffer,
    });

    var server_task = UpgradeServer{ .io = io, .transport = &server_transport };
    var client_task = UpgradeClient{ .transport = &client_transport };

    var watchdog = support.LoopbackWatchdog.init(io, &pair);
    var watchdog_future = try std.Io.concurrent(io, support.LoopbackWatchdog.run, .{&watchdog});
    errdefer _ = watchdog_future.cancel(io);

    var server_future = try std.Io.concurrent(io, UpgradeServer.run, .{&server_task});
    errdefer _ = server_future.cancel(io) catch {};
    var client_future = try std.Io.concurrent(io, UpgradeClient.run, .{&client_task});
    errdefer _ = client_future.cancel(io) catch {};

    const server_result = server_future.await(io);
    const client_result = client_future.await(io);
    _ = watchdog_future.cancel(io);
    try server_result;
    try client_result;

    try std.testing.expectEqual(@as(u16, 101), client_task.status);
    try std.testing.expectEqual(greeting.len, server_task.received_len);
}
