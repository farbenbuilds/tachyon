const std = @import("std");
const tachyon = @import("tachyon");

const c_api = tachyon.c_api;

const Harness = struct {
    input: []const u8 = &.{},
    read_offset: usize = 0,
    output: [1024]u8 = undefined,
    written: usize = 0,
    recv_calls: usize = 0,
    send_calls: usize = 0,
    handle: ?*anyopaque = null,
    trigger_reentrant: bool = false,
    reentrant_result: c_int = 0,

    fn recv(buf: [*]u8, len: usize, user_data: ?*anyopaque) callconv(.c) isize {
        const self: *Harness = @ptrCast(@alignCast(user_data.?));
        self.recv_calls += 1;
        if (self.trigger_reentrant) {
            self.reentrant_result = c_api.tachyon_conn_is_closed(self.handle);
        }

        const remaining = self.input.len - self.read_offset;
        const n = @min(len, remaining);
        @memcpy(buf[0..n], self.input[self.read_offset..][0..n]);
        self.read_offset += n;
        return @intCast(n);
    }

    fn send(buf: [*]const u8, len: usize, user_data: ?*anyopaque) callconv(.c) isize {
        const self: *Harness = @ptrCast(@alignCast(user_data.?));
        self.send_calls += 1;
        std.debug.assert(self.written + len <= self.output.len);

        @memcpy(self.output[self.written..][0..len], buf[0..len]);
        self.written += len;
        return @intCast(len);
    }

    fn bytes(self: *const Harness) []const u8 {
        return self.output[0..self.written];
    }
};

const Buffers = struct {
    frame: [256]u8 = undefined,
    tx: [2048]u8 align(16) = undefined,
    write: [128]u8 = undefined,
    close: [64]u8 = undefined,
    scratch: [64]u8 = undefined,
    io_read: [256]u8 = undefined,
    io_write: [256]u8 = undefined,
    conn: [65536]u8 align(64) = undefined,

    fn config(self: *Buffers, role: u8, seed: ?[*]const u8) c_api.ConnConfig {
        return .{
            .role = role,
            .auto_apply_mask = 1,
            .auto_close = 1,
            .auto_pong = 1,
            .writev = 1,
            .allow_rsv1 = 0,
            .max_message_size = 64 << 20,
            .writev_threshold = 1024,
            .frame_buffer = &self.frame,
            .frame_len = self.frame.len,
            .tx_nodes = &self.tx,
            .tx_count = 4,
            .write_buffer = &self.write,
            .write_len = self.write.len,
            .close_buffer = &self.close,
            .close_len = self.close.len,
            .mask_scratch = &self.scratch,
            .mask_scratch_len = self.scratch.len,
            .io_read_buffer = &self.io_read,
            .io_read_len = self.io_read.len,
            .io_write_buffer = &self.io_write,
            .io_write_len = self.io_write.len,
            .mask_seed = seed,
        };
    }
};

fn init_handle(
    buffers: *Buffers,
    harness: *Harness,
    config: *const c_api.ConnConfig,
) !*anyopaque {
    var result: c_int = std.math.minInt(c_int);
    const handle = c_api.tachyon_conn_init(
        &buffers.conn,
        buffers.conn.len,
        harness,
        Harness.recv,
        Harness.send,
        config,
        &result,
    );
    try std.testing.expectEqual(c_api.ResultOk, result);
    return handle orelse error.TestUnexpectedResult;
}

fn expect_init_failure(
    mem: ?*anyopaque,
    mem_len: usize,
    recv: ?c_api.RecvCallback,
    send: ?c_api.SendCallback,
    config: *const c_api.ConnConfig,
    result: *c_int,
) !void {
    const handle = c_api.tachyon_conn_init(mem, mem_len, null, recv, send, config, result);
    try std.testing.expect(handle == null);
    try std.testing.expectEqual(c_api.ResultInvalidArgument, result.*);
}

/// Encodes one frame into `out` with a fixed mask key and returns the slice.
fn encode_masked(
    comptime fin: bool,
    comptime opcode: tachyon.OpCode,
    payload: []const u8,
    key: tachyon.MaskingKey,
    out: []u8,
) []const u8 {
    var copy: [256]u8 = undefined;
    std.debug.assert(payload.len <= copy.len);
    @memcpy(copy[0..payload.len], payload);

    var f = tachyon.Frame.init(fin, opcode, null, copy[0..payload.len]);
    f.mask(key);
    return f.write(out) catch unreachable;
}

test "C API: reports ABI version and version string" {
    try std.testing.expectEqual(@as(u32, 1), c_api.tachyon_abi_version());
    try std.testing.expectEqualStrings("0.1.5", std.mem.span(c_api.tachyon_version_string()));
}

test "C API: reports handle and node size and alignment" {
    try std.testing.expect(c_api.tachyon_conn_get_size() > 0);
    try std.testing.expect(std.math.isPowerOfTwo(c_api.tachyon_conn_get_align()));
    try std.testing.expect(c_api.tachyon_tx_node_get_size() > 0);
    try std.testing.expect(std.math.isPowerOfTwo(c_api.tachyon_tx_node_get_align()));
}

test "C API: rejects invalid init arguments" {
    var buffers: Buffers = .{};
    const config = buffers.config(1, null);
    var result: c_int = 0;

    try expect_init_failure(null, c_api.tachyon_conn_get_size(), Harness.recv, Harness.send, &config, &result);

    try expect_init_failure(&buffers.conn, 1, Harness.recv, Harness.send, &config, &result);

    try expect_init_failure(&buffers.conn, buffers.conn.len, null, Harness.send, &config, &result);

    try expect_init_failure(&buffers.conn, buffers.conn.len, Harness.recv, null, &config, &result);

    var bad_role = config;
    bad_role.role = 2;
    try expect_init_failure(&buffers.conn, buffers.conn.len, Harness.recv, Harness.send, &bad_role, &result);

    var client_without_seed = config;
    client_without_seed.role = 0;
    try expect_init_failure(&buffers.conn, buffers.conn.len, Harness.recv, Harness.send, &client_without_seed, &result);

    var no_read_buffer = config;
    no_read_buffer.io_read_len = 0;
    try expect_init_failure(&buffers.conn, buffers.conn.len, Harness.recv, Harness.send, &no_read_buffer, &result);

    var empty_frame = config;
    empty_frame.frame_buffer = null;
    empty_frame.frame_len = 0;
    try expect_init_failure(&buffers.conn, buffers.conn.len, Harness.recv, Harness.send, &empty_frame, &result);

    var handle_write_overlap = config;
    handle_write_overlap.write_buffer = &buffers.conn;
    handle_write_overlap.write_len = 64;
    try expect_init_failure(&buffers.conn, buffers.conn.len, Harness.recv, Harness.send, &handle_write_overlap, &result);

    var handle_read_overlap = config;
    handle_read_overlap.io_read_buffer = &buffers.conn;
    handle_read_overlap.io_read_len = 64;
    try expect_init_failure(&buffers.conn, buffers.conn.len, Harness.recv, Harness.send, &handle_read_overlap, &result);

    var overlapping = config;
    overlapping.write_buffer = &buffers.frame;
    try expect_init_failure(&buffers.conn, buffers.conn.len, Harness.recv, Harness.send, &overlapping, &result);
}

test "C API: validates UTF-8" {
    const valid = "h\xc3\xa9llo";
    try std.testing.expectEqual(c_api.ResultOk, c_api.tachyon_utf8_validate(valid.ptr, valid.len));

    const invalid = [_]u8{ 0xfe, 0x60 };
    try std.testing.expectEqual(c_api.ResultInvalidUtf8, c_api.tachyon_utf8_validate(&invalid, invalid.len));

    try std.testing.expectEqual(c_api.ResultOk, c_api.tachyon_utf8_validate(null, 0));
    try std.testing.expectEqual(c_api.ResultInvalidArgument, c_api.tachyon_utf8_validate(null, 1));
}

test "C API: encodes handshake key and accept token" {
    const raw_key = "the sample nonce";
    var encoded: [24]u8 = undefined;
    try std.testing.expectEqual(
        c_api.ResultOk,
        c_api.tachyon_handshake_encode_key(raw_key.ptr, &encoded),
    );
    try std.testing.expectEqualStrings("dGhlIHNhbXBsZSBub25jZQ==", &encoded);

    const sample_key = "dGhlIHNhbXBsZSBub25jZQ==";
    var token: [28]u8 = undefined;
    try std.testing.expectEqual(
        c_api.ResultOk,
        c_api.tachyon_handshake_accept_token(sample_key.ptr, sample_key.len, &token),
    );
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &token);

    var rejected_token: [28]u8 = undefined;
    try std.testing.expectEqual(
        c_api.ResultProtocol,
        c_api.tachyon_handshake_accept_token("short", 5, &rejected_token),
    );
    try std.testing.expectEqual(
        c_api.ResultInvalidArgument,
        c_api.tachyon_handshake_accept_token(null, 0, &rejected_token),
    );
    try std.testing.expectEqual(
        c_api.ResultInvalidArgument,
        c_api.tachyon_handshake_accept_token(sample_key.ptr, sample_key.len, null),
    );

    try std.testing.expectEqual(
        c_api.ResultOk,
        c_api.tachyon_handshake_valid_client_key(sample_key.ptr, sample_key.len),
    );
    try std.testing.expectEqual(
        c_api.ResultProtocol,
        c_api.tachyon_handshake_valid_client_key("short", 5),
    );
    try std.testing.expectEqual(
        c_api.ResultInvalidArgument,
        c_api.tachyon_handshake_valid_client_key(null, 0),
    );
}

test "C API: server reads masked text and auto-pongs" {
    var buffers: Buffers = .{};
    var harness: Harness = .{};

    var ping_wire: [64]u8 = undefined;
    const ping = encode_masked(true, .ping, "hi", .{ 1, 2, 3, 4 }, &ping_wire);

    var text_wire: [64]u8 = undefined;
    const text = encode_masked(true, .text, "hello", .{ 5, 6, 7, 8 }, &text_wire);

    var input: [128]u8 = undefined;
    @memcpy(input[0..ping.len], ping);
    @memcpy(input[ping.len..][0..text.len], text);
    harness.input = input[0 .. ping.len + text.len];

    const config = buffers.config(1, null);
    const handle = try init_handle(&buffers, &harness, &config);
    defer _ = c_api.tachyon_conn_deinit(handle);
    harness.handle = handle;

    var out: c_api.Frame = undefined;
    try std.testing.expectEqual(c_api.ResultOk, c_api.tachyon_conn_read_frame(handle, &out));
    try std.testing.expectEqual(@as(u8, 1), out.fin);
    try std.testing.expectEqual(@as(u8, 0x1), out.opcode);
    try std.testing.expectEqual(@as(u8, 0), out.masked);
    try std.testing.expectEqualStrings("hello", out.payload.?[0..out.payload_len]);

    // The automatic pong is flushed before the text frame is returned.
    try std.testing.expectEqual(@as(usize, 4), harness.bytes().len);
    try std.testing.expectEqual(@as(u8, 0x8a), harness.bytes()[0]);
    try std.testing.expectEqual(@as(u8, 0x02), harness.bytes()[1]);
    try std.testing.expectEqualStrings("hi", harness.bytes()[2..4]);
}

test "C API: client writes a masked frame" {
    var buffers: Buffers = .{};
    var harness: Harness = .{};
    var seed: [32]u8 = undefined;
    for (&seed, 0..) |*byte, index| byte.* = @intCast(index + 1);

    const config = buffers.config(0, &seed);
    const handle = try init_handle(&buffers, &harness, &config);
    defer _ = c_api.tachyon_conn_deinit(handle);

    const payload = "hi";
    try std.testing.expectEqual(
        c_api.ResultOk,
        c_api.tachyon_conn_write_frame(handle, 1, 0x1, payload.ptr, payload.len),
    );
    try std.testing.expectEqual(c_api.ResultOk, c_api.tachyon_conn_flush(handle));

    const wire = harness.bytes();
    try std.testing.expectEqual(@as(usize, 8), wire.len);
    try std.testing.expectEqual(@as(u8, 0x81), wire[0]);
    try std.testing.expectEqual(@as(u8, 0x82), wire[1]);
    const key = wire[2..6];
    try std.testing.expectEqual(@as(u8, 'h'), wire[6] ^ key[0]);
    try std.testing.expectEqual(@as(u8, 'i'), wire[7] ^ key[1]);
}

test "C API: close is echoed and becomes terminal" {
    var buffers: Buffers = .{};
    var harness: Harness = .{};

    var close_wire: [64]u8 = undefined;
    const close_payload = [_]u8{ 0x03, 0xe8, 'b', 'y', 'e' };
    const encoded = encode_masked(true, .close, &close_payload, .{ 9, 8, 7, 6 }, &close_wire);
    harness.input = encoded;

    const config = buffers.config(1, null);
    const handle = try init_handle(&buffers, &harness, &config);
    defer _ = c_api.tachyon_conn_deinit(handle);

    var out: c_api.Frame = undefined;
    try std.testing.expectEqual(c_api.ResultOk, c_api.tachyon_conn_read_frame(handle, &out));
    try std.testing.expectEqual(@as(u8, 0x8), out.opcode);
    try std.testing.expectEqual(@as(c_int, 1), c_api.tachyon_conn_is_closed(handle));

    const wire = harness.bytes();
    try std.testing.expectEqual(@as(usize, 7), wire.len);
    try std.testing.expectEqual(@as(u8, 0x88), wire[0]);
    try std.testing.expectEqual(@as(u8, 0x05), wire[1]);
    try std.testing.expectEqualSlices(u8, &close_payload, wire[2..7]);

    const payload = "x";
    try std.testing.expectEqual(
        c_api.ResultClosed,
        c_api.tachyon_conn_write_frame(handle, 1, 0x1, payload.ptr, payload.len),
    );
}

test "C API: disabling auto-close delivers a close without an echo" {
    var buffers: Buffers = .{};
    var harness: Harness = .{};

    var close_wire: [64]u8 = undefined;
    const close_payload = [_]u8{ 0x03, 0xe8 };
    const encoded = encode_masked(true, .close, &close_payload, .{ 1, 2, 3, 4 }, &close_wire);
    harness.input = encoded;

    var config = buffers.config(1, null);
    config.auto_close = 0;
    const handle = try init_handle(&buffers, &harness, &config);
    defer _ = c_api.tachyon_conn_deinit(handle);

    var out: c_api.Frame = undefined;
    try std.testing.expectEqual(c_api.ResultOk, c_api.tachyon_conn_read_frame(handle, &out));
    try std.testing.expectEqual(@as(u8, 0x8), out.opcode);
    try std.testing.expectEqual(@as(c_int, 0), c_api.tachyon_conn_is_closed(handle));
    try std.testing.expectEqual(@as(usize, 0), harness.bytes().len);
}

test "C API: callback reentrancy is rejected" {
    var buffers: Buffers = .{};
    var harness: Harness = .{};

    var text_wire: [64]u8 = undefined;
    const text = encode_masked(true, .text, "x", .{ 1, 2, 3, 4 }, &text_wire);
    harness.input = text;
    harness.trigger_reentrant = true;

    const config = buffers.config(1, null);
    const handle = try init_handle(&buffers, &harness, &config);
    defer _ = c_api.tachyon_conn_deinit(handle);
    harness.handle = handle;

    var out: c_api.Frame = undefined;
    try std.testing.expectEqual(c_api.ResultOk, c_api.tachyon_conn_read_frame(handle, &out));
    try std.testing.expectEqual(c_api.ResultReentrant, harness.reentrant_result);
}

test "C API: setters work and deinit invalidates the handle" {
    var buffers: Buffers = .{};
    var harness: Harness = .{};

    const config = buffers.config(1, null);
    const handle = try init_handle(&buffers, &harness, &config);

    try std.testing.expectEqual(c_api.ResultOk, c_api.tachyon_conn_set_auto_close(handle, 1));
    try std.testing.expectEqual(c_api.ResultOk, c_api.tachyon_conn_set_auto_pong(handle, 0));
    try std.testing.expectEqual(c_api.ResultOk, c_api.tachyon_conn_set_auto_apply_mask(handle, 1));
    try std.testing.expectEqual(c_api.ResultOk, c_api.tachyon_conn_set_writev(handle, 0));
    try std.testing.expectEqual(c_api.ResultOk, c_api.tachyon_conn_set_writev_threshold(handle, 32));
    try std.testing.expectEqual(c_api.ResultOk, c_api.tachyon_conn_set_max_message_size(handle, 1024));

    var pending: usize = 0;
    try std.testing.expectEqual(c_api.ResultOk, c_api.tachyon_conn_tx_pending(handle, &pending));
    try std.testing.expectEqual(@as(usize, 0), pending);
    try std.testing.expectEqual(@as(c_int, 0), c_api.tachyon_conn_is_closed(handle));
    try std.testing.expectEqual(@as(c_int, 1), c_api.tachyon_conn_is_at_wire_boundary(handle));

    try std.testing.expectEqual(c_api.ResultOk, c_api.tachyon_conn_deinit(handle));
    try std.testing.expectEqual(c_api.ResultInvalidArgument, c_api.tachyon_conn_deinit(handle));
    try std.testing.expectEqual(c_api.ResultInvalidArgument, c_api.tachyon_conn_is_closed(handle));
    try std.testing.expectEqual(c_api.ResultInvalidArgument, c_api.tachyon_conn_set_auto_pong(handle, 1));
}
