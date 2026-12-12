//! C ABI facade over the connection, UTF-8, and handshake layers.
//!
//! Revision 1 of the C ABI is a thin, allocation-free wrapper. The caller
//! reserves the handle storage reported by `tachyon_conn_get_size` at
//! `tachyon_conn_get_align` and supplies every buffer through
//! `tachyon_conn_config`. The handle embeds its own `std.Io.Reader` and
//! `std.Io.Writer` adapters, so the C recv and send callbacks are the only
//! dynamic dispatch; the protocol layers keep static dispatch.
//!
//! No function here allocates, opens a socket, logs, or touches ambient state.
//! One handle is not thread-safe and callbacks run on the calling thread. A
//! callback must not call back into the handle; every handle entry point
//! reports `TACHYON_ERR_REENTRANT` when the per-handle callback guard is set.

const std = @import("std");
const zslay = @import("zslay");
const connection = @import("connection.zig");
const frame = @import("frame.zig");
const handshake = @import("handshake.zig");
const upgrade = @import("upgrade.zig");
const utf8 = @import("utf8.zig");

/// Revision reported by `tachyon_abi_version` and checked on every handle.
pub const AbiVersion: u32 = 1;

/// Version string returned by `tachyon_version_string`.
pub const version_string = "0.1.5";

pub const ResultOk: c_int = 0;
pub const ResultProgress: c_int = 1;
pub const ResultProtocol: c_int = -1;
pub const ResultCallback: c_int = -2;
pub const ResultInvalidArgument: c_int = -3;
pub const ResultQueueFull: c_int = -4;
pub const ResultReentrant: c_int = -5;
pub const ResultInvalidUtf8: c_int = -6;
pub const ResultClosed: c_int = -7;
pub const ResultWouldBlock: c_int = -8;
pub const ResultBufferTooShort: c_int = -9;
pub const ResultHandshake: c_int = -10;

/// Opaque-handle identity. A deinitialized or foreign region has magic zero.
const ConnMagic: u64 = 0x7461_6368_794f_6e21;

/// Receives at most `len` bytes; positive progress, zero only at end of
/// stream, negative on failure.
pub const RecvCallback = *const fn (
    buf: [*]u8,
    len: usize,
    user_data: ?*anyopaque,
) callconv(.c) isize;

/// Sends at most `len` bytes; positive progress, zero or negative on failure.
pub const SendCallback = *const fn (
    buf: [*]const u8,
    len: usize,
    user_data: ?*anyopaque,
) callconv(.c) isize;

/// One inbound frame surfaced to C.
pub const Frame = extern struct {
    fin: u8,
    opcode: u8,
    rsv1: u8,
    masked: u8,
    has_masking_key: u8,
    masking_key: [4]u8,
    payload: ?[*]const u8,
    payload_len: usize,
};

/// Caller-owned construction-time configuration.
pub const ConnConfig = extern struct {
    role: u8,
    auto_apply_mask: u8,
    auto_close: u8,
    auto_pong: u8,
    writev: u8,
    allow_rsv1: u8,
    max_message_size: usize,
    writev_threshold: usize,
    frame_buffer: ?[*]u8,
    frame_len: usize,
    tx_nodes: ?*anyopaque,
    tx_count: usize,
    write_buffer: ?[*]u8,
    write_len: usize,
    close_buffer: ?[*]u8,
    close_len: usize,
    mask_scratch: ?[*]u8,
    mask_scratch_len: usize,
    io_read_buffer: ?[*]u8,
    io_read_len: usize,
    io_write_buffer: ?[*]u8,
    io_write_len: usize,
    mask_seed: ?[*]const u8,
};

const Callbacks = struct {
    user_data: ?*anyopaque,
    recv_fn: RecvCallback,
    send_fn: SendCallback,
};

const CallbackState = enum(u8) {
    none = 0,
    recv = 1,
    send = 2,
};

/// Private handle placed in caller memory.
///
/// `reader` and `writer` must keep their addresses: `web_socket` stores
/// pointers to both, so the handle is initialized in place and never copied.
const Conn = struct {
    magic: u64,
    abi_version: u32,
    callback_state: CallbackState,
    reader: std.Io.Reader,
    writer: std.Io.Writer,
    web_socket: connection.WebSocket,
    callbacks: Callbacks,
};

const reader_vtable: std.Io.Reader.VTable = .{ .stream = reader_stream };
const writer_vtable: std.Io.Writer.VTable = .{ .drain = writer_drain };

/// Casts caller memory to a live handle, rejecting misalignment and stale
/// handles. Reading the magic value is safe only under the caller contract
/// that `mem_len` covers `@sizeOf(Conn)`.
fn as_conn(ptr: ?*anyopaque) ?*Conn {
    const raw = ptr orelse return null;
    if (@intFromPtr(raw) % @alignOf(Conn) != 0) return null;
    const conn: *Conn = @ptrCast(@alignCast(raw));
    if (conn.magic != ConnMagic or conn.abi_version != AbiVersion) return null;
    return conn;
}

fn invalidate(conn: *Conn) void {
    conn.magic = 0;
    conn.abi_version = 0;
}

fn fail(result_out: ?*c_int, code: c_int) ?*anyopaque {
    if (result_out) |out| out.* = code;
    return null;
}

fn empty_slice(comptime T: type) []T {
    return @constCast(&[_]T{});
}

fn u8_slice(ptr: ?[*]u8, len: usize) ?[]u8 {
    if (len == 0) return empty_slice(u8);
    const raw = ptr orelse return null;
    return raw[0..len];
}

/// Half-open range overlap with overflow treated as an overlap.
fn ranges_overlap(a_start: usize, a_len: usize, b_start: usize, b_len: usize) bool {
    if (a_len == 0 or b_len == 0) return false;
    const a_end = std.math.add(usize, a_start, a_len) catch return true;
    const b_end = std.math.add(usize, b_start, b_len) catch return true;
    return a_start < b_end and b_start < a_end;
}

fn call_recv(conn: *Conn, dest: []u8) isize {
    conn.callback_state = .recv;
    defer conn.callback_state = .none;
    return conn.callbacks.recv_fn(dest.ptr, dest.len, conn.callbacks.user_data);
}

fn call_send(conn: *Conn, bytes: []const u8) isize {
    conn.callback_state = .send;
    defer conn.callback_state = .none;
    return conn.callbacks.send_fn(bytes.ptr, bytes.len, conn.callbacks.user_data);
}

fn send_all(conn: *Conn, bytes: []const u8) bool {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const sent = call_send(conn, bytes[offset..]);
        if (sent <= 0) return false;
        const accepted: usize = @intCast(sent);
        if (accepted > bytes.len - offset) return false;
        offset += accepted;
    }
    return true;
}

/// Reader adapter: pull from the C recv callback into the destination writer.
fn reader_stream(
    r: *std.Io.Reader,
    w: *std.Io.Writer,
    limit: std.Io.Limit,
) std.Io.Reader.StreamError!usize {
    const conn: *Conn = @alignCast(@fieldParentPtr("reader", r));
    const capacity = w.writableSliceGreedy(1) catch return error.WriteFailed;
    const dest = limit.slice(capacity);
    if (dest.len == 0) return 0;

    const received = call_recv(conn, dest);
    if (received < 0) return error.ReadFailed;
    if (received == 0) return error.EndOfStream;

    const accepted: usize = @intCast(received);
    if (accepted > dest.len) return error.ReadFailed;
    w.advance(accepted);
    return accepted;
}

/// Writer adapter: drain the writer buffer first, then the provided slices.
///
/// A short send shifts the remaining buffered bytes and retries. A zero or
/// negative send is a hard failure so the std default flush cannot spin.
fn writer_drain(
    w: *std.Io.Writer,
    data: []const []const u8,
    splat: usize,
) std.Io.Writer.Error!usize {
    const conn: *Conn = @alignCast(@fieldParentPtr("writer", w));

    while (w.end != 0) {
        const buffered = w.buffer[0..w.end];
        const sent = call_send(conn, buffered);
        if (sent <= 0) return error.WriteFailed;
        const accepted: usize = @intCast(sent);
        if (accepted > buffered.len) return error.WriteFailed;

        const remaining = buffered.len - accepted;
        if (remaining != 0) {
            std.mem.copyForwards(u8, w.buffer[0..remaining], w.buffer[accepted..w.end]);
        }
        w.end = remaining;
    }

    if (data.len == 0) return 0;

    var total: usize = 0;
    for (data[0 .. data.len - 1]) |slice| {
        if (!send_all(conn, slice)) return error.WriteFailed;
        total += slice.len;
    }

    const pattern = data[data.len - 1];
    var copies: usize = 0;
    while (copies < splat) : (copies += 1) {
        if (!send_all(conn, pattern)) return error.WriteFailed;
        total += pattern.len;
    }
    return total;
}

fn map_error(err: anyerror) c_int {
    return switch (err) {
        error.ConnectionClosed => ResultClosed,
        error.WouldBlock => ResultWouldBlock,
        error.QueueFull => ResultQueueFull,
        error.BufferTooShort => ResultBufferTooShort,
        error.InvalidUTF8, error.InvalidUtf8 => ResultInvalidUtf8,
        error.IoError, error.SendError, error.ReadFailed, error.WriteFailed => ResultCallback,
        error.InvalidStatusCode,
        error.InvalidUpgradeHeader,
        error.InvalidConnectionHeader,
        error.InvalidSecWebsocketVersion,
        error.MissingSecWebSocketKey,
        error.InvalidSecWebSocketAccept,
        error.InvalidHttpRequest,
        error.HTTPError,
        => ResultHandshake,
        else => ResultProtocol,
    };
}

fn map_init_error(err: anyerror) c_int {
    return switch (err) {
        error.InvalidLength,
        error.MaskingKeyRequired,
        error.BufferTooShort,
        error.InvalidOpcode,
        error.ProtocolError,
        error.PayloadMasked,
        error.PayloadNotMasked,
        error.FrameTooLarge,
        error.InvalidUTF8,
        error.InvalidUtf8,
        => ResultInvalidArgument,
        else => map_error(err),
    };
}

pub export fn tachyon_conn_get_size() usize {
    return @sizeOf(Conn);
}

pub export fn tachyon_conn_get_align() usize {
    return @alignOf(Conn);
}

pub export fn tachyon_tx_node_get_size() usize {
    return @sizeOf(zslay.FrameNode);
}

pub export fn tachyon_tx_node_get_align() usize {
    return @alignOf(zslay.FrameNode);
}

pub export fn tachyon_abi_version() u32 {
    return AbiVersion;
}

pub export fn tachyon_version_string() [*:0]const u8 {
    return version_string;
}

pub export fn tachyon_conn_init(
    mem: ?*anyopaque,
    mem_len: usize,
    user_data: ?*anyopaque,
    recv_fn: ?RecvCallback,
    send_fn: ?SendCallback,
    config_ptr: ?*const ConnConfig,
    result_out: ?*c_int,
) ?*anyopaque {
    if (mem_len < @sizeOf(Conn)) return fail(result_out, ResultInvalidArgument);
    const raw_mem = mem orelse return fail(result_out, ResultInvalidArgument);
    if (@intFromPtr(raw_mem) % @alignOf(Conn) != 0) return fail(result_out, ResultInvalidArgument);
    const conn: *Conn = @ptrCast(@alignCast(raw_mem));

    const config = config_ptr orelse return fail(result_out, ResultInvalidArgument);
    const recv = recv_fn orelse return fail(result_out, ResultInvalidArgument);
    const send = send_fn orelse return fail(result_out, ResultInvalidArgument);

    const role = zslay.EndpointRole.from_wire(config.role) orelse
        return fail(result_out, ResultInvalidArgument);

    const frame_buffer = u8_slice(config.frame_buffer, config.frame_len) orelse
        return fail(result_out, ResultInvalidArgument);
    if (frame_buffer.len == 0) return fail(result_out, ResultInvalidArgument);
    const write_buffer = u8_slice(config.write_buffer, config.write_len) orelse
        return fail(result_out, ResultInvalidArgument);
    const close_buffer = u8_slice(config.close_buffer, config.close_len) orelse
        return fail(result_out, ResultInvalidArgument);
    const mask_scratch = u8_slice(config.mask_scratch, config.mask_scratch_len) orelse
        return fail(result_out, ResultInvalidArgument);
    const io_read = u8_slice(config.io_read_buffer, config.io_read_len) orelse
        return fail(result_out, ResultInvalidArgument);
    if (io_read.len == 0) return fail(result_out, ResultInvalidArgument);
    const io_write = u8_slice(config.io_write_buffer, config.io_write_len) orelse
        return fail(result_out, ResultInvalidArgument);

    const tx_nodes: []zslay.FrameNode = if (config.tx_count == 0) empty_slice(zslay.FrameNode) else blk: {
        const tx_mem = config.tx_nodes orelse return fail(result_out, ResultInvalidArgument);
        if (@intFromPtr(tx_mem) % @alignOf(zslay.FrameNode) != 0) {
            return fail(result_out, ResultInvalidArgument);
        }
        const nodes: [*]zslay.FrameNode = @ptrCast(@alignCast(tx_mem));
        break :blk nodes[0..config.tx_count];
    };

    const conn_start = @intFromPtr(conn);
    const conn_len = @sizeOf(Conn);
    const tx_bytes: []const u8 = std.mem.sliceAsBytes(tx_nodes);
    const regions = [_][]const u8{
        frame_buffer,
        tx_bytes,
        write_buffer,
        close_buffer,
        mask_scratch,
        io_read,
        io_write,
    };
    for (regions) |region| {
        if (ranges_overlap(conn_start, conn_len, @intFromPtr(region.ptr), region.len)) {
            return fail(result_out, ResultInvalidArgument);
        }
    }

    const mask_keys: ?connection.MaskKeySource = if (role == .client) blk: {
        const seed_ptr = config.mask_seed orelse return fail(result_out, ResultInvalidArgument);
        var seed: [connection.mask_seed_len]u8 = undefined;
        @memcpy(&seed, seed_ptr[0..connection.mask_seed_len]);
        break :blk connection.MaskKeySource.from_seed(seed);
    } else null;

    const options: connection.Options = .{
        .auto_apply_mask = config.auto_apply_mask != 0,
        .auto_close = config.auto_close != 0,
        .auto_pong = config.auto_pong != 0,
        .writev = config.writev != 0,
        .writev_threshold = config.writev_threshold,
        .max_message_size = config.max_message_size,
        .allow_rsv1 = config.allow_rsv1 != 0,
    };

    const storage: connection.Storage = .{
        .frame_buffer = frame_buffer,
        .tx_nodes = tx_nodes,
        .write_buffer = write_buffer,
        .close_buffer = close_buffer,
        .mask_scratch = mask_scratch,
    };

    conn.* = .{
        .magic = ConnMagic,
        .abi_version = AbiVersion,
        .callback_state = .none,
        .reader = .{
            .vtable = &reader_vtable,
            .buffer = io_read,
            .seek = 0,
            .end = 0,
        },
        .writer = .{
            .vtable = &writer_vtable,
            .buffer = io_write,
            .end = 0,
        },
        .web_socket = undefined,
        .callbacks = .{
            .user_data = user_data,
            .recv_fn = recv,
            .send_fn = send,
        },
    };

    conn.web_socket = connection.WebSocket.init(&conn.reader, &conn.writer, storage, .{
        .role = role,
        .options = options,
        .mask_keys = mask_keys,
    }) catch |err| {
        invalidate(conn);
        if (result_out) |out| out.* = map_init_error(err);
        return null;
    };

    if (result_out) |out| out.* = ResultOk;
    return conn;
}

pub export fn tachyon_conn_deinit(conn_ptr: ?*anyopaque) c_int {
    const conn = as_conn(conn_ptr) orelse return ResultInvalidArgument;
    if (conn.callback_state != .none) return ResultReentrant;

    conn.web_socket.reset();
    conn.web_socket.reset_tx();
    invalidate(conn);
    return ResultOk;
}

pub export fn tachyon_conn_read_frame(conn_ptr: ?*anyopaque, frame_out: ?*Frame) c_int {
    const conn = as_conn(conn_ptr) orelse return ResultInvalidArgument;
    if (conn.callback_state != .none) return ResultReentrant;
    const out = frame_out orelse return ResultInvalidArgument;

    const incoming = conn.web_socket.read_frame() catch |err| return map_error(err);
    out.fin = @intFromBool(incoming.fin);
    out.opcode = @intCast(@backingInt(incoming.opcode));
    out.rsv1 = @intFromBool(incoming.rsv1);
    if (incoming.masking_key) |key| {
        out.masked = 1;
        out.has_masking_key = 1;
        out.masking_key = key;
    } else {
        out.masked = 0;
        out.has_masking_key = 0;
        out.masking_key = @splat(0);
    }
    if (incoming.payload.len == 0) {
        out.payload = null;
        out.payload_len = 0;
    } else {
        out.payload = incoming.payload.ptr;
        out.payload_len = incoming.payload.len;
    }
    return ResultOk;
}

pub export fn tachyon_conn_write_frame(
    conn_ptr: ?*anyopaque,
    fin: u8,
    opcode: u8,
    payload: ?[*]const u8,
    payload_len: usize,
) c_int {
    const conn = as_conn(conn_ptr) orelse return ResultInvalidArgument;
    if (conn.callback_state != .none) return ResultReentrant;
    if (fin > 1) return ResultInvalidArgument;

    const op = frame.OpCode.from_wire(opcode) orelse return ResultInvalidArgument;
    const payload_slice: []u8 = if (payload_len == 0) empty_slice(u8) else blk: {
        const raw = payload orelse return ResultInvalidArgument;
        break :blk @constCast(raw[0..payload_len]);
    };

    conn.web_socket.write_frame(frame.Frame.init(fin == 1, op, null, payload_slice)) catch |err| {
        return map_error(err);
    };
    return ResultOk;
}

pub export fn tachyon_conn_flush(conn_ptr: ?*anyopaque) c_int {
    const conn = as_conn(conn_ptr) orelse return ResultInvalidArgument;
    if (conn.callback_state != .none) return ResultReentrant;

    conn.web_socket.flush() catch |err| return map_error(err);
    return ResultOk;
}

pub export fn tachyon_conn_reset(conn_ptr: ?*anyopaque) c_int {
    const conn = as_conn(conn_ptr) orelse return ResultInvalidArgument;
    if (conn.callback_state != .none) return ResultReentrant;

    conn.web_socket.reset();
    return ResultOk;
}

pub export fn tachyon_conn_reset_tx(conn_ptr: ?*anyopaque) c_int {
    const conn = as_conn(conn_ptr) orelse return ResultInvalidArgument;
    if (conn.callback_state != .none) return ResultReentrant;

    conn.web_socket.reset_tx();
    return ResultOk;
}

pub export fn tachyon_conn_is_closed(conn_ptr: ?*anyopaque) c_int {
    const conn = as_conn(conn_ptr) orelse return ResultInvalidArgument;
    if (conn.callback_state != .none) return ResultReentrant;
    return if (conn.web_socket.is_closed()) 1 else 0;
}

pub export fn tachyon_conn_is_at_wire_boundary(conn_ptr: ?*anyopaque) c_int {
    const conn = as_conn(conn_ptr) orelse return ResultInvalidArgument;
    if (conn.callback_state != .none) return ResultReentrant;
    return if (conn.web_socket.is_at_wire_boundary()) 1 else 0;
}

pub export fn tachyon_conn_tx_pending(conn_ptr: ?*anyopaque, pending: ?*usize) c_int {
    const conn = as_conn(conn_ptr) orelse return ResultInvalidArgument;
    if (conn.callback_state != .none) return ResultReentrant;
    const out = pending orelse return ResultInvalidArgument;

    out.* = conn.web_socket.tx_pending();
    return ResultOk;
}

pub export fn tachyon_conn_set_auto_close(conn_ptr: ?*anyopaque, enabled: u8) c_int {
    const conn = as_conn(conn_ptr) orelse return ResultInvalidArgument;
    if (conn.callback_state != .none) return ResultReentrant;
    conn.web_socket.set_auto_close(enabled != 0);
    return ResultOk;
}

pub export fn tachyon_conn_set_auto_pong(conn_ptr: ?*anyopaque, enabled: u8) c_int {
    const conn = as_conn(conn_ptr) orelse return ResultInvalidArgument;
    if (conn.callback_state != .none) return ResultReentrant;
    conn.web_socket.set_auto_pong(enabled != 0);
    return ResultOk;
}

pub export fn tachyon_conn_set_auto_apply_mask(conn_ptr: ?*anyopaque, enabled: u8) c_int {
    const conn = as_conn(conn_ptr) orelse return ResultInvalidArgument;
    if (conn.callback_state != .none) return ResultReentrant;
    conn.web_socket.set_auto_apply_mask(enabled != 0);
    return ResultOk;
}

pub export fn tachyon_conn_set_writev(conn_ptr: ?*anyopaque, enabled: u8) c_int {
    const conn = as_conn(conn_ptr) orelse return ResultInvalidArgument;
    if (conn.callback_state != .none) return ResultReentrant;
    conn.web_socket.set_writev(enabled != 0);
    return ResultOk;
}

pub export fn tachyon_conn_set_writev_threshold(conn_ptr: ?*anyopaque, threshold: usize) c_int {
    const conn = as_conn(conn_ptr) orelse return ResultInvalidArgument;
    if (conn.callback_state != .none) return ResultReentrant;
    conn.web_socket.set_writev_threshold(threshold);
    return ResultOk;
}

pub export fn tachyon_conn_set_max_message_size(conn_ptr: ?*anyopaque, max_message_size: usize) c_int {
    const conn = as_conn(conn_ptr) orelse return ResultInvalidArgument;
    if (conn.callback_state != .none) return ResultReentrant;
    conn.web_socket.set_max_message_size(max_message_size);
    return ResultOk;
}

pub export fn tachyon_utf8_validate(data: ?[*]const u8, len: usize) c_int {
    if (len == 0) return ResultOk;
    const raw = data orelse return ResultInvalidArgument;
    return if (utf8.is_valid(raw[0..len])) ResultOk else ResultInvalidUtf8;
}

pub export fn tachyon_handshake_encode_key(key: ?[*]const u8, out: ?[*]u8) c_int {
    const key_ptr = key orelse return ResultInvalidArgument;
    const out_ptr = out orelse return ResultInvalidArgument;

    var key_bytes: [handshake.key_len]u8 = undefined;
    @memcpy(&key_bytes, key_ptr[0..handshake.key_len]);

    var buffer: handshake.KeyBuffer = undefined;
    const encoded = handshake.encode_key(key_bytes, &buffer);
    @memcpy(out_ptr[0..encoded.len], encoded);
    return ResultOk;
}

pub export fn tachyon_handshake_accept_token(
    key: ?[*]const u8,
    key_len: usize,
    out: ?[*]u8,
) c_int {
    const out_ptr = out orelse return ResultInvalidArgument;
    if (key_len == 0) return ResultInvalidArgument;
    const key_ptr = key orelse return ResultInvalidArgument;
    const key_slice = key_ptr[0..key_len];
    if (!handshake.valid_client_key(key_slice)) return ResultProtocol;

    var buffer: upgrade.AcceptTokenBuffer = undefined;
    const token = upgrade.compute_accept_token(key_slice, &buffer);
    @memcpy(out_ptr[0..token.len], token);
    return ResultOk;
}

pub export fn tachyon_handshake_valid_client_key(key: ?[*]const u8, key_len: usize) c_int {
    if (key_len == 0) return ResultInvalidArgument;
    const key_ptr = key orelse return ResultInvalidArgument;

    return if (handshake.valid_client_key(key_ptr[0..key_len])) ResultOk else ResultProtocol;
}
