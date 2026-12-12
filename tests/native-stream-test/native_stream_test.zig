const std = @import("std");
const zslay = @import("zslay");
const tachyon = @import("tachyon");

const native_stream = tachyon.native_stream;
const support = @import("support");

const Pair = struct {
    listener: std.Io.net.Server,
    client: std.Io.net.Stream,
    server: std.Io.net.Stream,

    fn close(self: *Pair, io: std.Io) void {
        self.client.close(io);
        self.server.close(io);
        self.listener.deinit(io);
    }
};

/// Opens a loopback TCP pair through the caller's `std.Io`.
///
/// The listening socket and both accepted streams are real
/// `std.Io.net.Stream` values, so the tests exercise the same native reader and
/// writer paths used in production. The backlog makes connect complete before
/// accept runs, so no test thread or task is needed.
fn open_pair(io: std.Io) !Pair {
    const bind_address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try bind_address.listen(io, .{});
    errdefer listener.deinit(io);

    const connect_address = try std.Io.net.IpAddress.parse("127.0.0.1", listener.socket.address.getPort());
    const client = try connect_address.connect(io, .{ .mode = .stream });
    errdefer client.close(io);

    const server = try listener.accept(io);
    errdefer server.close(io);

    return .{ .listener = listener, .client = client, .server = server };
}

test "Native stream: rejects empty and overlapping transport buffers" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var pair = try open_pair(io);
    defer pair.close(io);

    var storage: [32]u8 = undefined;

    try std.testing.expectError(error.InvalidLength, native_stream.Transport.init(io, pair.client, .{
        .read_buffer = &.{},
        .write_buffer = storage[16..32],
    }));
    try std.testing.expectError(error.InvalidLength, native_stream.Transport.init(io, pair.client, .{
        .read_buffer = storage[0..20],
        .write_buffer = storage[10..30],
    }));

    var transport = try native_stream.Transport.init(io, pair.client, .{
        .read_buffer = storage[0..16],
        .write_buffer = storage[16..32],
    });
    try std.testing.expectEqual(@as(usize, 16), transport.reader().buffer.len);
    try std.testing.expectEqual(@as(usize, 16), transport.writer().buffer.len);
    try std.testing.expect(!transport.is_bound());
    try std.testing.expect(transport.stream_read_error() == null);
    try std.testing.expect(transport.stream_write_error() == null);
}

test "Native stream: client and server exchange text frames over loopback" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var pair = try open_pair(io);
    defer pair.close(io);

    var client_read_buffer: [64]u8 = undefined;
    var client_write_buffer: [64]u8 = undefined;
    var client_transport = try native_stream.Transport.init(io, pair.client, .{
        .read_buffer = &client_read_buffer,
        .write_buffer = &client_write_buffer,
    });

    var server_read_buffer: [64]u8 = undefined;
    var server_write_buffer: [64]u8 = undefined;
    var server_transport = try native_stream.Transport.init(io, pair.server, .{
        .read_buffer = &server_read_buffer,
        .write_buffer = &server_write_buffer,
    });

    var client_frame_buffer: [64]u8 = undefined;
    var client_write_storage: [64]u8 = undefined;
    var client_close_storage: [16]u8 = undefined;
    var client_nodes: [2]zslay.FrameNode = undefined;
    var client = try native_stream.WebSocket.init(&client_transport, .{
        .frame_buffer = &client_frame_buffer,
        .tx_nodes = &client_nodes,
        .write_buffer = &client_write_storage,
        .close_buffer = &client_close_storage,
    }, .{
        .role = .client,
        .mask_keys = tachyon.MaskKeySource.from_seed(@splat(0x2a)),
    });
    try std.testing.expect(client_transport.is_bound());
    try std.testing.expectError(error.InvalidLength, native_stream.WebSocket.init(&client_transport, .{
        .frame_buffer = &client_frame_buffer,
        .tx_nodes = &client_nodes,
        .write_buffer = &client_write_storage,
        .close_buffer = &client_close_storage,
    }, .{
        .role = .client,
        .mask_keys = tachyon.MaskKeySource.from_seed(@splat(0x2a)),
    }));

    var server_frame_buffer: [64]u8 = undefined;
    var server_write_storage: [64]u8 = undefined;
    var server_close_storage: [16]u8 = undefined;
    var server_nodes: [2]zslay.FrameNode = undefined;
    var server = try native_stream.WebSocket.init(&server_transport, .{
        .frame_buffer = &server_frame_buffer,
        .tx_nodes = &server_nodes,
        .write_buffer = &server_write_storage,
        .close_buffer = &server_close_storage,
    }, .{ .role = .server });

    var hello = [_]u8{ 'h', 'e', 'l', 'l', 'o' };
    try client.write_frame(tachyon.Frame.text(&hello));
    try client.flush();
    try std.testing.expectEqual(@as(usize, 0), client.tx_pending());

    const request = try server.read_frame();
    try std.testing.expectEqual(tachyon.OpCode.text, request.opcode);
    try std.testing.expect(request.fin);
    try std.testing.expectEqual(@as(?tachyon.MaskingKey, null), request.masking_key);
    try std.testing.expectEqualStrings("hello", request.payload);

    var world = [_]u8{ 'w', 'o', 'r', 'l', 'd' };
    try server.write_frame(tachyon.Frame.text(&world));
    try server.flush();

    const response = try client.read_frame();
    try std.testing.expectEqual(tachyon.OpCode.text, response.opcode);
    try std.testing.expectEqual(@as(?tachyon.MaskingKey, null), response.masking_key);
    try std.testing.expectEqualStrings("world", response.payload);

    try std.testing.expect(!client.is_closed());
    try std.testing.expect(!server.is_closed());
    try std.testing.expect(client_transport.stream_read_error() == null);
    try std.testing.expect(server_transport.stream_read_error() == null);
}

test "Native stream: split half answers a ping and exchanges text" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var pair = try open_pair(io);
    defer pair.close(io);

    var client_read_buffer: [64]u8 = undefined;
    var client_write_buffer: [64]u8 = undefined;
    var client_transport = try native_stream.Transport.init(io, pair.client, .{
        .read_buffer = &client_read_buffer,
        .write_buffer = &client_write_buffer,
    });

    var server_read_buffer: [64]u8 = undefined;
    var server_write_buffer: [64]u8 = undefined;
    var server_transport = try native_stream.Transport.init(io, pair.server, .{
        .read_buffer = &server_read_buffer,
        .write_buffer = &server_write_buffer,
    });

    var client_frame_buffer: [64]u8 = undefined;
    var client_write_storage: [64]u8 = undefined;
    var client_close_storage: [16]u8 = undefined;
    var client_nodes: [2]zslay.FrameNode = undefined;
    var client = try native_stream.WebSocket.init(&client_transport, .{
        .frame_buffer = &client_frame_buffer,
        .tx_nodes = &client_nodes,
        .write_buffer = &client_write_storage,
        .close_buffer = &client_close_storage,
    }, .{
        .role = .client,
        .mask_keys = tachyon.MaskKeySource.from_seed(@splat(0x4c)),
    });

    var split_read_frame_buffer: [64]u8 = undefined;
    var split_read_close_buffer: [16]u8 = undefined;
    var split_compose_buffer: [64]u8 = undefined;
    var split_write_storage: [64]u8 = undefined;
    var split_write_close_buffer: [16]u8 = undefined;
    var split_nodes: [2]zslay.FrameNode = undefined;
    var server = try native_stream.Split.init(&server_transport, .{
        .read = .{
            .frame_buffer = &split_read_frame_buffer,
            .close_buffer = &split_read_close_buffer,
            .compose_buffer = &split_compose_buffer,
        },
        .write = .{
            .tx_nodes = &split_nodes,
            .write_buffer = &split_write_storage,
            .close_buffer = &split_write_close_buffer,
        },
    }, .{ .role = .server });
    try std.testing.expect(server_transport.is_bound());

    var other_frame_buffer: [16]u8 = undefined;
    var other_write_buffer: [32]u8 = undefined;
    var other_close_buffer: [8]u8 = undefined;
    try std.testing.expectError(error.InvalidLength, native_stream.WebSocket.init(&server_transport, .{
        .frame_buffer = &other_frame_buffer,
        .tx_nodes = &split_nodes,
        .write_buffer = &other_write_buffer,
        .close_buffer = &other_close_buffer,
    }, .{ .role = .server }));

    var ping_payload = [_]u8{ 'p', 'i', 'n', 'g' };
    try client.write_frame(tachyon.Frame.ping(&ping_payload));
    var text_payload = [_]u8{ 'h', 'i' };
    try client.write_frame(tachyon.Frame.text(&text_payload));
    try client.flush();

    const incoming = try server.read_frame();
    try std.testing.expectEqual(tachyon.OpCode.text, incoming.opcode);
    try std.testing.expectEqualStrings("hi", incoming.payload);
    try std.testing.expectEqual(@as(usize, 0), server.inner.write.tx_pending());

    const pong = try client.read_frame();
    try std.testing.expectEqual(tachyon.OpCode.pong, pong.opcode);
    try std.testing.expect(!pong.rsv1);
    try std.testing.expectEqualStrings("ping", pong.payload);

    var reply = [_]u8{ 'o', 'k' };
    try server.write_frame(tachyon.Frame.text(&reply));
    try server.flush();

    const reply_frame = try client.read_frame();
    try std.testing.expectEqual(tachyon.OpCode.text, reply_frame.opcode);
    try std.testing.expectEqualStrings("ok", reply_frame.payload);
}

test "Native stream: handshake then bind preserves coalesced frame bytes" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var pair = try open_pair(io);
    defer pair.close(io);

    var client_write_buffer: [256]u8 = undefined;
    var client_writer = pair.client.writer(io, &client_write_buffer);
    try client_writer.interface.writeAll(support.handshake_valid_request);

    var payload = [_]u8{ 'h', 'i' };
    var frame = tachyon.Frame.text(&payload);
    frame.mask(.{ 0x01, 0x02, 0x03, 0x04 });
    try frame.writev(&client_writer.interface);
    try client_writer.interface.flush();

    var server_read_buffer: [128]u8 = undefined;
    var server_write_buffer: [128]u8 = undefined;
    var server_transport = try native_stream.Transport.init(io, pair.server, .{
        .read_buffer = &server_read_buffer,
        .write_buffer = &server_write_buffer,
    });

    var head_storage: [1024]u8 = undefined;
    const request = try tachyon.handshake.read_request(server_transport.reader(), &head_storage);
    try tachyon.handshake.write_response(server_transport.writer(), request.key);
    try server_transport.writer().flush();

    var frame_buffer: [64]u8 = undefined;
    var write_storage: [64]u8 = undefined;
    var close_storage: [16]u8 = undefined;
    var nodes: [2]zslay.FrameNode = undefined;
    var server = try native_stream.WebSocket.init(&server_transport, .{
        .frame_buffer = &frame_buffer,
        .tx_nodes = &nodes,
        .write_buffer = &write_storage,
        .close_buffer = &close_storage,
    }, .{ .role = .server });

    const received = try server.read_frame();
    try std.testing.expectEqual(tachyon.OpCode.text, received.opcode);
    try std.testing.expectEqual(@as(?tachyon.MaskingKey, null), received.masking_key);
    try std.testing.expectEqualStrings("hi", received.payload);
}

test "Native stream: rejects connection and split storage aliasing the transport" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var pair = try open_pair(io);
    defer pair.close(io);

    var read_buffer: [64]u8 = undefined;
    var write_buffer: [64]u8 = undefined;
    var transport = try native_stream.Transport.init(io, pair.client, .{
        .read_buffer = &read_buffer,
        .write_buffer = &write_buffer,
    });

    var frame_buffer: [64]u8 = undefined;
    var node_storage: [64]u8 = undefined;
    var read_close_storage: [16]u8 = undefined;
    var write_close_storage: [16]u8 = undefined;
    var nodes: [2]zslay.FrameNode = undefined;
    const split_storage: tachyon.SplitStorage = .{
        .read = .{
            .frame_buffer = &frame_buffer,
            .close_buffer = &read_close_storage,
            .compose_buffer = &node_storage,
        },
        .write = .{
            .tx_nodes = &nodes,
            .write_buffer = &write_buffer,
            .close_buffer = &write_close_storage,
        },
    };

    try std.testing.expectError(error.InvalidLength, native_stream.WebSocket.init(&transport, .{
        .frame_buffer = &read_buffer,
        .tx_nodes = &nodes,
        .write_buffer = &node_storage,
        .close_buffer = &read_close_storage,
    }, .{
        .role = .client,
        .mask_keys = tachyon.MaskKeySource.from_seed(@splat(0x11)),
    }));
    try std.testing.expect(!transport.is_bound());

    try std.testing.expectError(error.InvalidLength, native_stream.Split.init(&transport, split_storage, .{
        .role = .client,
        .mask_keys = tachyon.MaskKeySource.from_seed(@splat(0x11)),
    }));
    try std.testing.expect(!transport.is_bound());
}

test "Native stream: WebSocket delegates watermark batching and flush" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var pair = try open_pair(io);
    defer pair.close(io);

    var read_buffer: [64]u8 = undefined;
    var write_buffer: [64]u8 = undefined;
    var transport = try native_stream.Transport.init(io, pair.client, .{
        .read_buffer = &read_buffer,
        .write_buffer = &write_buffer,
    });

    var frame_buffer: [64]u8 = undefined;
    var write_storage: [64]u8 = undefined;
    var close_storage: [16]u8 = undefined;
    var nodes: [2]zslay.FrameNode = undefined;

    var ws = try native_stream.WebSocket.init(&transport, .{
        .frame_buffer = &frame_buffer,
        .tx_nodes = &nodes,
        .write_buffer = &write_storage,
        .close_buffer = &close_storage,
    }, .{
        .role = .client,
        .mask_keys = tachyon.MaskKeySource.from_seed(@splat(0x5a)),
        .options = .{
            .backpressure = .{
                .high_water_bytes = 8,
                .high_water_frames = 1,
            },
        },
    });

    var first = [_]u8{'a'};
    var second = [_]u8{'b'};
    try ws.enqueue_frame(tachyon.Frame.text(&first));
    try std.testing.expect(ws.is_backpressured());
    try std.testing.expectEqual(@as(usize, 1), ws.queued_frames());
    try std.testing.expectEqual(@as(usize, 1), ws.queued_bytes());
    try std.testing.expectError(error.WouldBlock, ws.enqueue_frame(tachyon.Frame.text(&second)));

    try ws.flush();
    try std.testing.expect(!ws.is_backpressured());
    try std.testing.expectEqual(@as(usize, 0), ws.queued_frames());
    try std.testing.expectEqual(@as(usize, 0), ws.queued_bytes());
}

test "Native stream: WebSocket forwards accessors, setters, and mask keys" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var pair = try open_pair(io);
    defer pair.close(io);

    var read_buffer: [64]u8 = undefined;
    var write_buffer: [64]u8 = undefined;
    var transport = try native_stream.Transport.init(io, pair.client, .{
        .read_buffer = &read_buffer,
        .write_buffer = &write_buffer,
    });

    var frame_buffer: [64]u8 = undefined;
    var write_storage: [64]u8 = undefined;
    var close_storage: [16]u8 = undefined;
    var nodes: [2]zslay.FrameNode = undefined;
    var client = try native_stream.WebSocket.init(&transport, .{
        .frame_buffer = &frame_buffer,
        .tx_nodes = &nodes,
        .write_buffer = &write_storage,
        .close_buffer = &close_storage,
    }, .{
        .role = .client,
        .mask_keys = tachyon.MaskKeySource.from_seed(@splat(0x31)),
    });

    try std.testing.expectEqual(native_stream.Role.client, client.role());
    try std.testing.expectEqual(tachyon.connection.default_max_message_size, client.max_message_size());
    client.set_max_message_size(32);
    try std.testing.expectEqual(@as(usize, 32), client.max_message_size());
    try std.testing.expect(client.is_at_wire_boundary());
    try std.testing.expectEqual(@as(?native_stream.Error, null), client.read_failure());
    try std.testing.expectEqual(@as(?native_stream.Error, null), client.write_failure());

    client.set_writev(false);
    client.set_writev_threshold(16);
    client.set_auto_close(false);
    client.set_auto_pong(false);
    client.set_auto_apply_mask(false);
    try std.testing.expect(!client.inner.options.writev);
    try std.testing.expectEqual(@as(usize, 16), client.inner.options.writev_threshold);
    try std.testing.expect(!client.inner.options.auto_close);
    try std.testing.expect(!client.inner.options.auto_pong);
    try std.testing.expect(!client.inner.options.auto_apply_mask);
    var unmasked_payload = [_]u8{'x'};
    try std.testing.expectError(error.PayloadNotMasked, client.write_frame(tachyon.Frame.text(&unmasked_payload)));

    client.set_auto_apply_mask(true);
    client.reset();
    client.reset_tx();
    try std.testing.expectEqual(@as(?native_stream.Error, null), client.read_failure());
    try std.testing.expectEqual(@as(?native_stream.Error, null), client.write_failure());

    var server_read_buffer: [64]u8 = undefined;
    var server_write_buffer: [64]u8 = undefined;
    var server_transport = try native_stream.Transport.init(io, pair.server, .{
        .read_buffer = &server_read_buffer,
        .write_buffer = &server_write_buffer,
    });

    var first_payload = [_]u8{ 'h', 'i' };
    client.set_mask_keys(tachyon.MaskKeySource.from_seed(@splat(0x77)));
    try client.write_frame(tachyon.Frame.text(&first_payload));
    try client.flush();

    var first_wire: [8]u8 = undefined;
    try server_transport.reader().readSliceAll(&first_wire);
    var index: usize = 0;
    const first_frame = try support.next_wire_frame(&first_wire, &index);
    var first_expected = tachyon.MaskKeySource.from_seed(@splat(0x77));
    try std.testing.expectEqualSlices(u8, &first_expected.next(), &first_frame.header.masking_key.?);

    client.inner.set_mask_keys(tachyon.MaskKeySource.from_seed(@splat(0x78)));
    try client.write_frame(tachyon.Frame.text(&first_payload));
    try client.flush();

    var second_wire: [8]u8 = undefined;
    try server_transport.reader().readSliceAll(&second_wire);
    index = 0;
    const second_frame = try support.next_wire_frame(&second_wire, &index);
    var second_expected = tachyon.MaskKeySource.from_seed(@splat(0x78));
    try std.testing.expectEqualSlices(u8, &second_expected.next(), &second_frame.header.masking_key.?);
}

test "Native stream: auto_pong setter controls automatic replies" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var pair = try open_pair(io);
    defer pair.close(io);

    var client_read_buffer: [64]u8 = undefined;
    var client_write_buffer: [64]u8 = undefined;
    var client_transport = try native_stream.Transport.init(io, pair.client, .{
        .read_buffer = &client_read_buffer,
        .write_buffer = &client_write_buffer,
    });
    var server_read_buffer: [64]u8 = undefined;
    var server_write_buffer: [64]u8 = undefined;
    var server_transport = try native_stream.Transport.init(io, pair.server, .{
        .read_buffer = &server_read_buffer,
        .write_buffer = &server_write_buffer,
    });

    var client_frame_buffer: [64]u8 = undefined;
    var client_write_storage: [64]u8 = undefined;
    var client_close_storage: [16]u8 = undefined;
    var client_nodes: [2]zslay.FrameNode = undefined;
    var client = try native_stream.WebSocket.init(&client_transport, .{
        .frame_buffer = &client_frame_buffer,
        .tx_nodes = &client_nodes,
        .write_buffer = &client_write_storage,
        .close_buffer = &client_close_storage,
    }, .{
        .role = .client,
        .mask_keys = tachyon.MaskKeySource.from_seed(@splat(0x32)),
    });

    var server_frame_buffer: [64]u8 = undefined;
    var server_write_storage: [64]u8 = undefined;
    var server_close_storage: [16]u8 = undefined;
    var server_nodes: [2]zslay.FrameNode = undefined;
    var server = try native_stream.WebSocket.init(&server_transport, .{
        .frame_buffer = &server_frame_buffer,
        .tx_nodes = &server_nodes,
        .write_buffer = &server_write_storage,
        .close_buffer = &server_close_storage,
    }, .{ .role = .server });

    server.set_auto_pong(false);
    var first_ping = [_]u8{'p'};
    try client.write_frame(tachyon.Frame.ping(&first_ping));
    try client.flush();

    const delivered = try server.read_frame();
    try std.testing.expectEqual(tachyon.OpCode.ping, delivered.opcode);
    try std.testing.expectEqualStrings("p", delivered.payload);

    server.set_auto_pong(true);
    var second_ping = [_]u8{'q'};
    var text_payload = [_]u8{ 'o', 'k' };
    try client.write_frame(tachyon.Frame.ping(&second_ping));
    try client.write_frame(tachyon.Frame.text(&text_payload));
    try client.flush();

    const text = try server.read_frame();
    try std.testing.expectEqual(tachyon.OpCode.text, text.opcode);
    try std.testing.expectEqualStrings("ok", text.payload);

    const pong = try client.read_frame();
    try std.testing.expectEqual(tachyon.OpCode.pong, pong.opcode);
    try std.testing.expectEqualStrings("q", pong.payload);
}

test "Native stream: auto_close setter keeps a peer close non-terminal" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var pair = try open_pair(io);
    defer pair.close(io);

    var client_read_buffer: [64]u8 = undefined;
    var client_write_buffer: [64]u8 = undefined;
    var client_transport = try native_stream.Transport.init(io, pair.client, .{
        .read_buffer = &client_read_buffer,
        .write_buffer = &client_write_buffer,
    });
    var server_read_buffer: [64]u8 = undefined;
    var server_write_buffer: [64]u8 = undefined;
    var server_transport = try native_stream.Transport.init(io, pair.server, .{
        .read_buffer = &server_read_buffer,
        .write_buffer = &server_write_buffer,
    });

    var client_frame_buffer: [64]u8 = undefined;
    var client_write_storage: [64]u8 = undefined;
    var client_close_storage: [16]u8 = undefined;
    var client_nodes: [2]zslay.FrameNode = undefined;
    var client = try native_stream.WebSocket.init(&client_transport, .{
        .frame_buffer = &client_frame_buffer,
        .tx_nodes = &client_nodes,
        .write_buffer = &client_write_storage,
        .close_buffer = &client_close_storage,
    }, .{
        .role = .client,
        .mask_keys = tachyon.MaskKeySource.from_seed(@splat(0x33)),
    });

    var server_frame_buffer: [64]u8 = undefined;
    var server_write_storage: [64]u8 = undefined;
    var server_close_storage: [16]u8 = undefined;
    var server_nodes: [2]zslay.FrameNode = undefined;
    var server = try native_stream.WebSocket.init(&server_transport, .{
        .frame_buffer = &server_frame_buffer,
        .tx_nodes = &server_nodes,
        .write_buffer = &server_write_storage,
        .close_buffer = &server_close_storage,
    }, .{ .role = .server });
    server.set_auto_close(false);

    var close_storage: [2]u8 = undefined;
    try client.write_frame(try tachyon.Frame.close(1000, "", &close_storage));
    try client.flush();

    const incoming = try server.read_frame();
    try std.testing.expectEqual(tachyon.OpCode.close, incoming.opcode);
    try std.testing.expect(!server.is_closed());

    var reply = [_]u8{'k'};
    try server.write_frame(tachyon.Frame.text(&reply));
    try server.flush();
}

test "Native stream: read failure and reset reach the connection" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var pair = try open_pair(io);
    defer pair.close(io);

    var client_read_buffer: [64]u8 = undefined;
    var client_write_buffer: [64]u8 = undefined;
    var client_transport = try native_stream.Transport.init(io, pair.client, .{
        .read_buffer = &client_read_buffer,
        .write_buffer = &client_write_buffer,
    });
    var server_read_buffer: [64]u8 = undefined;
    var server_write_buffer: [64]u8 = undefined;
    var server_transport = try native_stream.Transport.init(io, pair.server, .{
        .read_buffer = &server_read_buffer,
        .write_buffer = &server_write_buffer,
    });

    var client_frame_buffer: [64]u8 = undefined;
    var client_write_storage: [64]u8 = undefined;
    var client_close_storage: [16]u8 = undefined;
    var client_nodes: [2]zslay.FrameNode = undefined;
    var client = try native_stream.WebSocket.init(&client_transport, .{
        .frame_buffer = &client_frame_buffer,
        .tx_nodes = &client_nodes,
        .write_buffer = &client_write_storage,
        .close_buffer = &client_close_storage,
    }, .{
        .role = .client,
        .mask_keys = tachyon.MaskKeySource.from_seed(@splat(0x34)),
    });

    var server_frame_buffer: [64]u8 = undefined;
    var server_write_storage: [64]u8 = undefined;
    var server_close_storage: [16]u8 = undefined;
    var server_nodes: [2]zslay.FrameNode = undefined;
    var server = try native_stream.WebSocket.init(&server_transport, .{
        .frame_buffer = &server_frame_buffer,
        .tx_nodes = &server_nodes,
        .write_buffer = &server_write_storage,
        .close_buffer = &server_close_storage,
    }, .{ .role = .server });

    var invalid = [_]u8{0xff};
    try client.write_frame(tachyon.Frame.text(&invalid));
    try client.flush();

    try std.testing.expectError(error.InvalidUTF8, server.read_frame());
    try std.testing.expectEqual(@as(?native_stream.Error, error.InvalidUTF8), server.read_failure());
    try std.testing.expect(server.is_at_wire_boundary());

    server.reset();
    try std.testing.expectEqual(@as(?native_stream.Error, null), server.read_failure());

    var valid = [_]u8{ 'o', 'k' };
    try client.write_frame(tachyon.Frame.text(&valid));
    try client.flush();
    const recovered = try server.read_frame();
    try std.testing.expectEqualStrings("ok", recovered.payload);
}

test "Native stream: write failure and reset_tx reach the connection" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var pair = try open_pair(io);
    defer pair.close(io);

    var read_buffer: [64]u8 = undefined;
    var write_buffer: [64]u8 = undefined;
    var transport = try native_stream.Transport.init(io, pair.client, .{
        .read_buffer = &read_buffer,
        .write_buffer = &write_buffer,
    });

    var frame_buffer: [64]u8 = undefined;
    var write_storage: [64]u8 = undefined;
    var close_storage: [16]u8 = undefined;
    var nodes: [2]zslay.FrameNode = undefined;
    var client = try native_stream.WebSocket.init(&transport, .{
        .frame_buffer = &frame_buffer,
        .tx_nodes = &nodes,
        .write_buffer = &write_storage,
        .close_buffer = &close_storage,
    }, .{
        .role = .client,
        .mask_keys = tachyon.MaskKeySource.from_seed(@splat(0x35)),
    });

    try pair.server.shutdown(io, .both);

    var payload = [_]u8{ 'x', 'y' };
    var failed = false;
    for (0..3) |_| {
        if (client.write_frame(tachyon.Frame.text(&payload))) |_| {
            if (client.flush()) |_| {} else |err| {
                try std.testing.expectEqual(error.IoError, err);
                failed = true;
                break;
            }
        } else |err| {
            try std.testing.expectEqual(error.IoError, err);
            failed = true;
            break;
        }
    }
    try std.testing.expect(failed);
    try std.testing.expectEqual(@as(?native_stream.Error, error.IoError), client.write_failure());

    client.reset_tx();
    try std.testing.expectEqual(@as(?native_stream.Error, null), client.write_failure());
    try std.testing.expect(!client.is_closed());
}

test "Native stream: Split forwards accessors, setters, and read_frame_with" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var pair = try open_pair(io);
    defer pair.close(io);

    var client_read_buffer: [64]u8 = undefined;
    var client_write_buffer: [64]u8 = undefined;
    var client_transport = try native_stream.Transport.init(io, pair.client, .{
        .read_buffer = &client_read_buffer,
        .write_buffer = &client_write_buffer,
    });
    var server_read_buffer: [64]u8 = undefined;
    var server_write_buffer: [64]u8 = undefined;
    var server_transport = try native_stream.Transport.init(io, pair.server, .{
        .read_buffer = &server_read_buffer,
        .write_buffer = &server_write_buffer,
    });

    var client_frame_buffer: [64]u8 = undefined;
    var client_write_storage: [64]u8 = undefined;
    var client_close_storage: [16]u8 = undefined;
    var client_nodes: [2]zslay.FrameNode = undefined;
    var client = try native_stream.WebSocket.init(&client_transport, .{
        .frame_buffer = &client_frame_buffer,
        .tx_nodes = &client_nodes,
        .write_buffer = &client_write_storage,
        .close_buffer = &client_close_storage,
    }, .{
        .role = .client,
        .mask_keys = tachyon.MaskKeySource.from_seed(@splat(0x36)),
    });

    var split_frame_buffer: [64]u8 = undefined;
    var split_read_close_buffer: [16]u8 = undefined;
    var split_compose_buffer: [64]u8 = undefined;
    var split_write_storage: [64]u8 = undefined;
    var split_write_close_buffer: [16]u8 = undefined;
    var split_nodes: [2]zslay.FrameNode = undefined;
    var server = try native_stream.Split.init(&server_transport, .{
        .read = .{
            .frame_buffer = &split_frame_buffer,
            .close_buffer = &split_read_close_buffer,
            .compose_buffer = &split_compose_buffer,
        },
        .write = .{
            .tx_nodes = &split_nodes,
            .write_buffer = &split_write_storage,
            .close_buffer = &split_write_close_buffer,
        },
    }, .{ .role = .server });

    try std.testing.expect(server.is_at_wire_boundary());
    try std.testing.expectEqual(@as(?native_stream.Error, null), server.read_failure());
    try std.testing.expectEqual(@as(?native_stream.Error, null), server.write_failure());

    server.set_writev(false);
    server.set_writev_threshold(16);
    server.set_auto_close(false);
    server.set_auto_pong(false);
    server.set_auto_apply_mask(false);
    server.set_max_message_size(64);
    try std.testing.expect(!server.inner.write.inner.options.writev);
    try std.testing.expectEqual(@as(usize, 16), server.inner.write.inner.options.writev_threshold);
    try std.testing.expectEqual(@as(usize, 16), server.inner.read.inner.options.writev_threshold);
    try std.testing.expect(!server.inner.read.inner.options.auto_close);
    try std.testing.expect(!server.inner.read.inner.options.auto_pong);
    try std.testing.expect(!server.inner.read.inner.options.auto_apply_mask);
    try std.testing.expect(!server.inner.write.inner.options.auto_apply_mask);
    try std.testing.expectEqual(@as(usize, 64), server.inner.read.max_message_size());
    try std.testing.expectEqual(@as(usize, 64), server.inner.write.max_message_size());

    server.set_auto_pong(true);
    server.set_auto_apply_mask(true);
    server.set_writev(true);
    try std.testing.expect(server.inner.read.inner.options.auto_pong);
    try std.testing.expect(server.inner.read.inner.options.auto_apply_mask);
    try std.testing.expect(server.inner.write.inner.options.auto_apply_mask);

    const Sink = struct {
        count: usize = 0,

        pub fn send_obligation(self: *@This(), outgoing: tachyon.Frame) native_stream.Error!void {
            _ = outgoing;
            self.count += 1;
        }

        pub fn is_closed(self: *const @This()) bool {
            _ = self;
            return false;
        }

        pub fn failure(self: *const @This()) ?native_stream.Error {
            _ = self;
            return null;
        }
    };

    var ping_payload = [_]u8{'p'};
    var text_payload = [_]u8{ 'h', 'i' };
    try client.write_frame(tachyon.Frame.ping(&ping_payload));
    try client.write_frame(tachyon.Frame.text(&text_payload));
    try client.flush();

    var sink: Sink = .{};
    const incoming = try server.read_frame_with(&sink);
    try std.testing.expectEqual(tachyon.OpCode.text, incoming.opcode);
    try std.testing.expectEqualStrings("hi", incoming.payload);
    try std.testing.expectEqual(@as(usize, 1), sink.count);

    var invalid = [_]u8{0xff};
    try client.write_frame(tachyon.Frame.text(&invalid));
    try client.flush();
    try std.testing.expectError(error.InvalidUTF8, server.read_frame());
    try std.testing.expectEqual(@as(?native_stream.Error, error.InvalidUTF8), server.read_failure());
    try std.testing.expect(server.is_at_wire_boundary());

    server.reset();
    try std.testing.expectEqual(@as(?native_stream.Error, null), server.read_failure());

    var recovered_payload = [_]u8{ 'o', 'k' };
    try client.write_frame(tachyon.Frame.text(&recovered_payload));
    try client.flush();
    const recovered = try server.read_frame();
    try std.testing.expectEqualStrings("ok", recovered.payload);

    try pair.client.shutdown(io, .both);
    var late = [_]u8{'z'};
    var failed = false;
    for (0..3) |_| {
        if (server.write_frame(tachyon.Frame.text(&late))) |_| {
            if (server.flush()) |_| {} else |err| {
                try std.testing.expectEqual(error.IoError, err);
                failed = true;
                break;
            }
        } else |err| {
            try std.testing.expectEqual(error.IoError, err);
            failed = true;
            break;
        }
    }
    try std.testing.expect(failed);
    try std.testing.expectEqual(@as(?native_stream.Error, error.IoError), server.write_failure());

    server.reset_tx();
    try std.testing.expectEqual(@as(?native_stream.Error, null), server.write_failure());
    try std.testing.expect(!server.is_closed());
}
