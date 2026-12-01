const std = @import("std");
const builtin = @import("builtin");
const zslay = @import("zslay");
const tachyon = @import("tachyon");

const frame = tachyon.frame;
const connection = tachyon.connection;
const split = tachyon.split;

pub const Frame = frame.Frame;
pub const MaskingKey = frame.MaskingKey;

/// One value in a hand-written `std.testing.Smith` corpus seed.
///
/// The encoding matches Zig 0.17.1's replay decoder: `slice` writes a
/// little-endian u32 length followed by the bytes, and `index`/`flag` write a
/// little-endian u64. `bytes` appends a fixed-size value with no length prefix.
pub const FuzzSeedPart = union(enum) {
    slice: []const u8,
    index: u64,
    flag: bool,
    bytes: []const u8,
};

/// Encodes Smith calls in the order the fuzz target makes them.
pub fn fuzz_seed(comptime parts: []const FuzzSeedPart) []const u8 {
    const seed = comptime build: {
        var total: usize = 0;
        for (parts) |part| {
            total += switch (part) {
                .slice => |bytes| 4 + bytes.len,
                .index, .flag => 8,
                .bytes => |bytes| bytes.len,
            };
        }

        var encoded: [total]u8 = undefined;
        var offset: usize = 0;
        for (parts) |part| switch (part) {
            .slice => |bytes| {
                std.mem.writeInt(u32, encoded[offset..][0..4], @intCast(bytes.len), .little);
                @memcpy(encoded[offset + 4 ..][0..bytes.len], bytes);
                offset += 4 + bytes.len;
            },
            .index => |value| {
                std.mem.writeInt(u64, encoded[offset..][0..8], value, .little);
                offset += 8;
            },
            .flag => |value| {
                std.mem.writeInt(u64, encoded[offset..][0..8], @intFromBool(value), .little);
                offset += 8;
            },
            .bytes => |bytes| {
                @memcpy(encoded[offset..][0..bytes.len], bytes);
                offset += bytes.len;
            },
        };
        break :build encoded;
    };
    return &seed;
}

/// Connection option fields the connection and message fuzz targets vary.
pub const FuzzOptions = struct {
    allow_rsv1: bool = false,
    auto_pong: bool = true,
    auto_close: bool = true,
    auto_apply_mask: bool = true,
    writev: bool = true,
    writev_threshold: usize = connection.default_writev_threshold,
};

/// Seed values for `fuzz_connection_seed`; the threshold is an index.
pub const SeedOptions = struct {
    allow_rsv1: bool = false,
    auto_pong: bool = true,
    auto_close: bool = true,
    auto_apply_mask: bool = true,
    writev: bool = true,
    writev_threshold_index: u64 = 3,
};

/// Writev thresholds selected by the fuzz targets.
pub const fuzz_writev_thresholds = [_]usize{ 0, 1, 16, 1024 };

/// Reads the option fields in the order `fuzz_connection_seed` encodes them.
pub fn read_fuzz_options(smith: *std.testing.Smith) FuzzOptions {
    return .{
        .allow_rsv1 = smith.boolWeighted(1, 1),
        .auto_pong = smith.boolWeighted(1, 1),
        .auto_close = smith.boolWeighted(1, 1),
        .auto_apply_mask = smith.boolWeighted(1, 1),
        .writev = smith.boolWeighted(1, 1),
        .writev_threshold = fuzz_writev_thresholds[smith.index(fuzz_writev_thresholds.len)],
    };
}

/// Encodes a wire slice, a `max_message_choices` index, and option fields.
pub fn fuzz_connection_seed(
    comptime bytes: []const u8,
    comptime max_message_index: u64,
    comptime options: SeedOptions,
) []const u8 {
    return fuzz_seed(&.{
        .{ .slice = bytes },
        .{ .index = max_message_index },
        .{ .flag = options.allow_rsv1 },
        .{ .flag = options.auto_pong },
        .{ .flag = options.auto_close },
        .{ .flag = options.auto_apply_mask },
        .{ .flag = options.writev },
        .{ .index = options.writev_threshold_index },
    });
}

/// Reports whether `slice` is fully contained in `container` without wrapping.
pub fn is_within(slice: []const u8, container: []const u8) bool {
    if (slice.len == 0) return true;
    const container_start = @intFromPtr(container.ptr);
    const slice_start = @intFromPtr(slice.ptr);
    if (slice_start < container_start) return false;
    const offset = slice_start - container_start;
    if (offset > container.len) return false;
    return slice.len <= container.len - offset;
}

/// Fills `bytes` with a deterministic pseudo-random sequence from `seed`.
pub fn fill_deterministic(bytes: []u8, seed: u64) void {
    var state = seed;
    for (bytes) |*byte| {
        state = state *% 6364136223846793005 +% 1442695040888963407;
        byte.* = @truncate(state >> 33);
    }
}

/// Concurrency tests over a loopback pair must fail instead of hanging when a
/// peer stops making progress. A task that blocks on a socket it can never
/// drain would otherwise hold the whole suite until the harness kills it.
pub const loopback_watchdog_seconds = 3;

/// Socket send and receive deadline in seconds.
///
/// The deadline outlives the watchdog so the watchdog's shutdown wins the race
/// and reports an end of stream instead of a socket timeout.
pub const loopback_socket_timeout_seconds = 5;

/// One loopback TCP pair opened through the caller's `std.Io`.
///
/// The listening backlog lets `connect` complete before `accept`, so a caller
/// can open the pair without a helper thread. Both stream handles carry a send
/// and receive timeout on POSIX targets so a peer that never drains wakes the
/// blocked side.
pub const LoopbackPair = struct {
    listener: std.Io.net.Server,
    client: std.Io.net.Stream,
    server: std.Io.net.Stream,

    pub fn open(io: std.Io) !LoopbackPair {
        const bind_address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var listener = try bind_address.listen(io, .{});
        errdefer listener.deinit(io);

        const connect_address = try std.Io.net.IpAddress.parse("127.0.0.1", listener.socket.address.getPort());
        const client = try connect_address.connect(io, .{ .mode = .stream });
        errdefer client.close(io);
        set_socket_timeouts(client);

        const server = try listener.accept(io);
        errdefer server.close(io);
        set_socket_timeouts(server);

        return .{ .listener = listener, .client = client, .server = server };
    }

    pub fn close(self: *LoopbackPair, io: std.Io) void {
        self.client.close(io);
        self.server.close(io);
        self.listener.deinit(io);
    }
};

fn set_socket_timeouts(stream: std.Io.net.Stream) void {
    if (comptime builtin.os.tag == .linux) {
        const timeout: std.posix.timeval = .{ .sec = loopback_socket_timeout_seconds, .usec = 0 };
        std.posix.setsockopt(
            stream.socket.handle,
            std.posix.SOL.SOCKET,
            std.posix.SO.RCVTIMEO,
            std.mem.asBytes(&timeout),
        ) catch {};
        std.posix.setsockopt(
            stream.socket.handle,
            std.posix.SOL.SOCKET,
            std.posix.SO.SNDTIMEO,
            std.mem.asBytes(&timeout),
        ) catch {};
    }
}

/// Shuts both loopback sockets down once a concurrency test overruns.
///
/// A task blocked on a read cannot observe a peer that already returned an
/// error or a stuck protocol state; shutting the sockets down turns the block
/// into an end of stream so every future settles. The sleep is a cancellation
/// point: the test cancels this future after the work futures settle.
pub const LoopbackWatchdog = struct {
    io: std.Io,
    streams: [2]std.Io.net.Stream,

    pub fn init(io: std.Io, pair: *const LoopbackPair) LoopbackWatchdog {
        return .{ .io = io, .streams = .{ pair.client, pair.server } };
    }

    pub fn run(self: *LoopbackWatchdog) void {
        std.Io.sleep(
            self.io,
            .fromSeconds(loopback_watchdog_seconds),
            .awake,
        ) catch return;
        for (self.streams) |stream| stream.shutdown(self.io, .both) catch {};
    }
};

/// Wakes a peer blocked on this transport after the owning task fails.
pub fn shutdown_transport(transport: *tachyon.native_stream.Transport) void {
    transport.reader_state.stream.shutdown(transport.io, .both) catch {};
}

/// Test-only stream that always fails a read.
pub fn read_failed_stream(
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    limit: std.Io.Limit,
) std.Io.Reader.StreamError!usize {
    _ = reader;
    _ = writer;
    _ = limit;
    return error.ReadFailed;
}

/// Test-only wire encoder that concatenates encoded frames in a fixed buffer.
///
/// Each frame payload must be a separate caller-owned buffer, because
/// `Frame.write` copies the payload and rejects aliasing output.
pub fn EncodedStream(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8 = undefined,
        len: usize = 0,

        const Self = @This();

        pub fn append(self: *Self, f: Frame) !void {
            const encoded = try f.write(self.bytes[self.len..]);
            self.len += encoded.len;
        }

        pub fn reader(self: *const Self) std.Io.Reader {
            return std.Io.Reader.fixed(self.bytes[0..self.len]);
        }
    };
}

/// Copies the first `limit` bytes of `data` (with `splat` repetition) to `out`.
///
/// Drain implementations share this so their offsets stay in wire order and a
/// partial accept is never rewound.
fn copy_wire_bytes(
    out: []u8,
    written: *usize,
    data: []const []const u8,
    splat: usize,
    limit: usize,
) void {
    var remaining = limit;
    for (data[0 .. data.len - 1]) |bytes| {
        if (remaining == 0) return;
        const take = @min(remaining, bytes.len);
        @memcpy(out[written.*..][0..take], bytes[0..take]);
        written.* += take;
        remaining -= take;
    }

    const pattern = data[data.len - 1];
    var copies: usize = 0;
    while (copies < splat and remaining != 0) : (copies += 1) {
        const take = @min(remaining, pattern.len);
        @memcpy(out[written.*..][0..take], pattern[0..take]);
        written.* += take;
        remaining -= take;
    }
}

/// Test-only writer that records wire bytes, drain shape, and failure controls.
///
/// A zero-capacity internal buffer forces every write through `drain`, so
/// `max_iovecs` observes the actual caller slices instead of a copy into the
/// writer buffer. `fail_after` counts accepted bytes; a failed drain still
/// records the bytes it accepted before returning `error.WriteFailed`.
pub const RecordingVecWriter = struct {
    writer: std.Io.Writer,
    out: []u8,
    written: usize = 0,
    drain_calls: usize = 0,
    max_iovecs: usize = 0,
    fail_after: ?usize = null,

    pub fn init(out: []u8) RecordingVecWriter {
        return .{
            .writer = .{
                .vtable = &.{
                    .drain = drain,
                    .flush = std.Io.Writer.noopFlush,
                    .rebase = std.Io.Writer.failingRebase,
                },
                .buffer = &.{},
            },
            .out = out,
        };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *RecordingVecWriter = @alignCast(@fieldParentPtr("writer", w));
        std.debug.assert(w.end == 0);
        std.debug.assert(data.len > 0);
        self.drain_calls += 1;

        var nonempty: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            if (bytes.len != 0) nonempty += 1;
        }
        if (splat != 0 and data[data.len - 1].len != 0) nonempty += 1;
        self.max_iovecs = @max(self.max_iovecs, nonempty);

        const total = std.Io.Writer.countSplat(data, splat);
        var accept = total;
        var partial_failure = false;
        if (self.fail_after) |limit| {
            if (self.written >= limit) return error.WriteFailed;
            const room = limit - self.written;
            if (total > room) {
                accept = room;
                partial_failure = true;
            }
        }

        std.debug.assert(self.written + accept <= self.out.len);
        copy_wire_bytes(self.out, &self.written, data, splat, accept);

        if (partial_failure) return error.WriteFailed;
        return total;
    }
};

/// Test-only buffered writer that fails its flush on demand.
///
/// Small writes stay in `writer.buffer` until `flush`, which is the case the
/// connection's flush latch must cover.
pub const FlushFailWriter = struct {
    writer: std.Io.Writer,
    out: []u8,
    written: usize = 0,
    fail_flush: bool = true,
    flush_calls: usize = 0,

    pub fn init(out: []u8, buffer: []u8) FlushFailWriter {
        return .{
            .writer = .{
                .vtable = &.{
                    .drain = drain,
                    .flush = flush,
                    .rebase = std.Io.Writer.failingRebase,
                },
                .buffer = buffer,
            },
            .out = out,
        };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *FlushFailWriter = @alignCast(@fieldParentPtr("writer", w));
        const total = std.Io.Writer.countSplat(data, splat);

        std.debug.assert(self.written + total <= self.out.len);
        copy_wire_bytes(self.out, &self.written, data, splat, total);
        return total;
    }

    fn flush(w: *std.Io.Writer) std.Io.Writer.Error!void {
        const self: *FlushFailWriter = @alignCast(@fieldParentPtr("writer", w));
        self.flush_calls += 1;
        if (self.fail_flush) return error.WriteFailed;

        const buffered = w.buffer[0..w.end];
        std.debug.assert(self.written + buffered.len <= self.out.len);
        @memcpy(self.out[self.written..][0..buffered.len], buffered);
        self.written += buffered.len;
        w.end = 0;
    }
};

/// One decoded frame from a caller-owned wire buffer.
pub const WireFrame = struct {
    header: zslay.DecodedHeader,
    payload: []const u8,
    consumed: usize,
};

/// Parses the frame starting at `index` and advances past it.
pub fn next_wire_frame(bytes: []const u8, index: *usize) !WireFrame {
    const header = try zslay.decode_header(bytes[index.*..]);
    const payload_start = index.* + header.header_len;
    const payload_len = std.math.cast(usize, header.payload_len) orelse return error.UnexpectedEOF;
    if (payload_len > bytes.len - payload_start) return error.UnexpectedEOF;

    const consumed = header.header_len + payload_len;
    index.* += consumed;
    return .{
        .header = header,
        .payload = bytes[payload_start..][0..payload_len],
        .consumed = consumed,
    };
}

/// Expected automatic replies in one observation window.
pub const ReplyPolicy = struct {
    /// A pong reply is allowed in this window.
    allow_pong: bool = true,
    /// A close reply is allowed in this window.
    allow_close: bool = true,
    /// Replies carry a mask, matching a client with auto mask enabled.
    masked: bool = false,
};

/// True when the connection can emit an automatic reply for this role.
pub fn connection_reply_policy(role: connection.Role, options: FuzzOptions, was_closed: bool) ReplyPolicy {
    const reply_capable = role != .client or options.auto_apply_mask;
    return .{
        .allow_pong = options.auto_pong and reply_capable and !was_closed,
        .allow_close = options.auto_close and reply_capable and !was_closed,
        .masked = role == .client and options.auto_apply_mask,
    };
}

/// Parses the wire bytes written since `checked_len` and checks reply shape.
pub fn check_replies(written: []const u8, checked_len: *usize, policy: ReplyPolicy) !void {
    var index = checked_len.*;
    while (index < written.len) {
        const reply = try next_wire_frame(written, &index);
        const opcode = frame.OpCode.from_wire(reply.header.header.opcode) orelse
            return error.TestUnexpectedResult;
        switch (opcode) {
            .pong => try std.testing.expect(policy.allow_pong),
            .close => try std.testing.expect(policy.allow_close),
            else => return error.TestUnexpectedResult,
        }
        try std.testing.expect(reply.header.header.fin);
        try std.testing.expect(reply.payload.len <= 125);
        try std.testing.expectEqual(policy.masked, reply.header.header.mask);
    }
    checked_len.* = index;
}

/// Seed frames shared by the connection and message fuzz targets.
pub const seed_masked_text_hi = [_]u8{ 0x81, 0x82, 0x01, 0x02, 0x03, 0x04, 'i', 'k' };
pub const seed_masked_fragmented_text = [_]u8{
    0x01, 0x82, 0x05, 0x06, 0x07, 0x08, 'm', 'c',
    0x80, 0x83, 0x05, 0x06, 0x07, 0x08, 'i', 'j',
    'h',
};
pub const seed_masked_close_1000 = [_]u8{ 0x88, 0x82, 0x01, 0x02, 0x03, 0x04, 0x02, 0xea };
pub const seed_masked_invalid_utf8 = [_]u8{ 0x81, 0x82, 0x01, 0x02, 0x03, 0x04, 0xfe, 0x60 };
pub const seed_masked_rsv1_text = [_]u8{ 0xc1, 0x82, 0x01, 0x02, 0x03, 0x04, 'i', 'k' };
pub const seed_masked_rsv1_invalid_utf8 = [_]u8{ 0xc1, 0x82, 0x01, 0x02, 0x03, 0x04, 0xfe, 0x60 };
pub const seed_masked_rsv1_fragmented_text = [_]u8{
    0x41, 0x82, 0x05, 0x06, 0x07, 0x08, 'm', 'c',
    0x80, 0x83, 0x05, 0x06, 0x07, 0x08, 'i', 'j',
    'h',
};
pub const seed_unmasked_text_hi = [_]u8{ 0x81, 0x02, 'h', 'i' };
pub const seed_truncated_mask_header = [_]u8{ 0x81, 0x83, 0x01, 0x02 };

/// Caller-owned connection storage plus a recording writer.
pub fn ConnectionRig(
    comptime frame_capacity: usize,
    comptime node_count: usize,
    comptime write_capacity: usize,
    comptime close_capacity: usize,
    comptime scratch_capacity: usize,
    comptime out_capacity: usize,
) type {
    return struct {
        frame_buffer: [frame_capacity]u8 = undefined,
        tx_nodes: [node_count]zslay.FrameNode = undefined,
        write_buffer: [write_capacity]u8 = undefined,
        close_buffer: [close_capacity]u8 = undefined,
        mask_scratch: [scratch_capacity]u8 = undefined,
        out: [out_capacity]u8 = undefined,
        writer: RecordingVecWriter = undefined,
        ws: connection.WebSocket = undefined,

        const Self = @This();

        pub fn init(self: *Self, reader: *std.Io.Reader, config: connection.Config) !void {
            self.writer = RecordingVecWriter.init(&self.out);
            self.ws = try connection.WebSocket.init(reader, &self.writer.writer, .{
                .frame_buffer = &self.frame_buffer,
                .tx_nodes = &self.tx_nodes,
                .write_buffer = &self.write_buffer,
                .close_buffer = &self.close_buffer,
                .mask_scratch = &self.mask_scratch,
            }, config);
        }

        pub fn bytes(self: *const Self) []const u8 {
            return self.out[0..self.writer.written];
        }
    };
}

/// Caller-owned pub/sub hub storage sized for fixed capacities.
///
/// `index_capacity` must be a power of two and at least
/// `required_index_capacity(topic_capacity)` for `init` to succeed.
pub fn PubSubRig(
    comptime topic_capacity: usize,
    comptime subscription_capacity: usize,
    comptime max_topic_len: usize,
    comptime index_capacity: usize,
) type {
    return struct {
        topics: [topic_capacity]tachyon.pubsub.TopicSlot = undefined,
        subscriptions: [subscription_capacity]tachyon.pubsub.SubscriptionSlot = undefined,
        names: [topic_capacity * max_topic_len]u8 = undefined,
        topic_index: [index_capacity]tachyon.pubsub.TopicIndexSlot = undefined,
        hub: tachyon.pubsub.Hub = undefined,

        const Self = @This();

        pub fn storage(self: *Self) tachyon.pubsub.Storage {
            return .{
                .topics = &self.topics,
                .subscriptions = &self.subscriptions,
                .names = &self.names,
                .topic_index = &self.topic_index,
            };
        }

        pub fn init(self: *Self) tachyon.pubsub.InitError!void {
            self.hub = try tachyon.pubsub.Hub.init(self.storage(), .{
                .max_topic_len = @intCast(max_topic_len),
            });
        }
    };
}

/// Fixed array of write-only test connections with independent storage.
///
/// The connections share no writer or transmit ring, so each one can be
/// inspected for queued frames after a hub fanout.
pub fn PubSubFleet(
    comptime count: usize,
    comptime frame_capacity: usize,
    comptime node_count: usize,
    comptime write_capacity: usize,
    comptime close_capacity: usize,
    comptime scratch_capacity: usize,
    comptime out_capacity: usize,
) type {
    return struct {
        readers: [count]std.Io.Reader = undefined,
        rigs: [count]ConnectionRig(
            frame_capacity,
            node_count,
            write_capacity,
            close_capacity,
            scratch_capacity,
            out_capacity,
        ) = undefined,

        const Self = @This();

        pub fn init(self: *Self, config: connection.Config) !void {
            for (&self.rigs, 0..) |*rig, index| {
                self.readers[index] = std.Io.Reader.fixed("");
                try rig.init(&self.readers[index], config);
            }
        }

        pub fn ws(self: *Self, index: usize) *connection.WebSocket {
            std.debug.assert(index < count);
            return &self.rigs[index].ws;
        }
    };
}

/// Masks `f` with `key` and appends the wire bytes to an `EncodedStream`.
pub fn append_masked(stream: anytype, f: Frame, key: MaskingKey) !void {
    var masked = f;
    masked.mask(key);
    try stream.append(masked);
}

/// Caller-owned split storage plus a recording writer.
///
/// Read and write halves use disjoint regions: a read reply borrows read
/// storage while the write half drains it, so sharing would alias queued
/// payload bytes during composition.
pub fn SplitRig(
    comptime frame_capacity: usize,
    comptime node_count: usize,
    comptime compose_capacity: usize,
    comptime close_capacity: usize,
    comptime scratch_capacity: usize,
    comptime out_capacity: usize,
) type {
    return struct {
        frame_buffer: [frame_capacity]u8 = undefined,
        message_buffer: [frame_capacity]u8 = undefined,
        tx_nodes: [node_count]zslay.FrameNode = undefined,
        read_compose_buffer: [compose_capacity]u8 = undefined,
        write_buffer: [compose_capacity]u8 = undefined,
        read_close_buffer: [close_capacity]u8 = undefined,
        write_close_buffer: [close_capacity]u8 = undefined,
        mask_scratch: [scratch_capacity]u8 = undefined,
        out: [out_capacity]u8 = undefined,
        writer: RecordingVecWriter = undefined,
        split: split.Split = undefined,

        const Self = @This();

        pub fn init(self: *Self, reader: *std.Io.Reader, config: split.Config) !void {
            self.writer = RecordingVecWriter.init(&self.out);
            self.split = try split.after_handshake_split(reader, &self.writer.writer, .{
                .read = .{
                    .frame_buffer = &self.frame_buffer,
                    .close_buffer = &self.read_close_buffer,
                    .compose_buffer = &self.read_compose_buffer,
                },
                .write = .{
                    .tx_nodes = &self.tx_nodes,
                    .write_buffer = &self.write_buffer,
                    .close_buffer = &self.write_close_buffer,
                    .mask_scratch = &self.mask_scratch,
                },
            }, config);
        }

        pub fn bytes(self: *const Self) []const u8 {
            return self.out[0..self.writer.written];
        }
    };
}

pub const handshake_sample_key = "dGhlIHNhbXBsZSBub25jZQ==";
pub const handshake_sample_accept = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=";
pub const handshake_valid_request =
    "GET /chat HTTP/1.1\r\n" ++
    "Host: server.example.com\r\n" ++
    "Upgrade: websocket\r\n" ++
    "Connection: Upgrade\r\n" ++
    "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
    "Sec-WebSocket-Version: 13\r\n" ++
    "\r\n";
pub const handshake_valid_response =
    "HTTP/1.1 101 Switching Protocols\r\n" ++
    "Upgrade: websocket\r\n" ++
    "Connection: Upgrade\r\n" ++
    "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n" ++
    "\r\n";

pub fn build_request_head(
    buffer: []u8,
    method: []const u8,
    connection_value: ?[]const u8,
    upgrade_value: ?[]const u8,
    key: ?[]const u8,
    version: ?[]const u8,
) ![]const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    try writer.print("{s} /chat HTTP/1.1\r\nHost: server.example.com\r\n", .{method});
    if (connection_value) |value| try writer.print("Connection: {s}\r\n", .{value});
    if (upgrade_value) |value| try writer.print("Upgrade: {s}\r\n", .{value});
    if (key) |value| try writer.print("Sec-WebSocket-Key: {s}\r\n", .{value});
    if (version) |value| try writer.print("Sec-WebSocket-Version: {s}\r\n", .{value});
    try writer.writeAll("\r\n");
    return writer.buffered();
}

pub fn build_response_head(
    buffer: []u8,
    status: []const u8,
    upgrade_value: ?[]const u8,
    connection_value: ?[]const u8,
    accept: ?[]const u8,
) ![]const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    try writer.print("{s}\r\n", .{status});
    if (upgrade_value) |value| try writer.print("Upgrade: {s}\r\n", .{value});
    if (connection_value) |value| try writer.print("Connection: {s}\r\n", .{value});
    if (accept) |value| try writer.print("Sec-WebSocket-Accept: {s}\r\n", .{value});
    try writer.writeAll("\r\n");
    return writer.buffered();
}
