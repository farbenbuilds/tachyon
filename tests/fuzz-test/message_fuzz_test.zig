const std = @import("std");
const tachyon = @import("tachyon");

const support = @import("support");

const fragment = tachyon.fragment;
const connection = tachyon.connection;
const stream = tachyon.stream;
const utf8 = tachyon.utf8;
const ConnectionRig = support.ConnectionRig;
const SplitRig = support.SplitRig;
const FuzzOptions = support.FuzzOptions;
const Frame = tachyon.Frame;
const Inflater = tachyon.Inflater;
const InflaterStorage = tachyon.InflaterStorage;

const fuzz_max_len = 512;
const max_events = 24;
const max_message_choices = [_]usize{ 1, 2, 8, 64, 256 };
const wire_capacity = 2048;
const wire_mask_key: tachyon.MaskingKey = .{ 0x11, 0x22, 0x33, 0x44 };

const default_seed: support.SeedOptions = .{};
const rsv1_seed: support.SeedOptions = .{ .allow_rsv1 = true };
const no_pong_seed: support.SeedOptions = .{ .auto_pong = false };
const no_close_seed: support.SeedOptions = .{ .auto_close = false };
const no_mask_seed: support.SeedOptions = .{ .auto_apply_mask = false };
const copied_write_seed: support.SeedOptions = .{ .writev = false };
const vectored_zero_seed: support.SeedOptions = .{ .writev_threshold_index = 0 };

test "Messages: fuzz fragment collection, stream reads, and the split read half" {
    try std.testing.fuzz({}, fuzz_messages, .{
        .corpus = &.{
            support.fuzz_connection_seed(&support.seed_masked_text_hi, 3, default_seed),
            support.fuzz_connection_seed(&support.seed_masked_fragmented_text, 3, default_seed),
            support.fuzz_connection_seed(&unmasked_fragmented_text, 3, default_seed),
            support.fuzz_connection_seed(&masked_ping_between_fragments, 3, default_seed),
            support.fuzz_connection_seed(&support.seed_masked_close_1000, 3, default_seed),
            support.fuzz_connection_seed(&support.seed_masked_invalid_utf8, 3, default_seed),
            support.fuzz_connection_seed(&masked_orphan_continuation, 3, default_seed),
            support.fuzz_connection_seed(&support.seed_unmasked_text_hi, 3, default_seed),
            support.fuzz_connection_seed(&support.seed_truncated_mask_header, 3, default_seed),
            support.fuzz_connection_seed("", 0, default_seed),
            support.fuzz_connection_seed(&support.seed_masked_rsv1_text, 3, rsv1_seed),
            support.fuzz_connection_seed(&support.seed_masked_rsv1_invalid_utf8, 3, rsv1_seed),
            support.fuzz_connection_seed(&support.seed_masked_rsv1_fragmented_text, 3, rsv1_seed),
            support.fuzz_connection_seed(&support.seed_masked_text_hi, 3, no_pong_seed),
            support.fuzz_connection_seed(&masked_ping_between_fragments, 3, no_pong_seed),
            support.fuzz_connection_seed(&support.seed_masked_close_1000, 3, no_close_seed),
            support.fuzz_connection_seed(&support.seed_masked_text_hi, 3, no_mask_seed),
            support.fuzz_connection_seed(&support.seed_masked_invalid_utf8, 3, no_mask_seed),
            support.fuzz_connection_seed(&support.seed_masked_text_hi, 3, copied_write_seed),
            support.fuzz_connection_seed(&masked_ping_between_fragments, 3, copied_write_seed),
            support.fuzz_connection_seed(&masked_ping_between_fragments, 3, vectored_zero_seed),
            support.fuzz_connection_seed(&compressed_hi, 3, rsv1_seed),
        },
    });
}

fn fuzz_messages(_: void, smith: *std.testing.Smith) !void {
    var input_buffer: [fuzz_max_len]u8 = undefined;
    const input_len = smith.slice(&input_buffer);
    const input = input_buffer[0..input_len];
    const max_message_size = max_message_choices[smith.index(max_message_choices.len)];
    const options = support.read_fuzz_options(smith);

    try run_collector(input, .server, max_message_size);
    try run_collector(input, .client, max_message_size);
    try run_stream_reader(input, .server, max_message_size, null, options);
    try run_stream_reader(input, .client, max_message_size, tachyon.MaskKeySource.from_seed(@splat(0x33)), options);
    try run_split(input, .server, max_message_size, null, options);
    try run_split(input, .client, max_message_size, tachyon.MaskKeySource.from_seed(@splat(0x44)), options);
    try run_compressed_message(input, .server, max_message_size, null);
    try run_compressed_message(input, .client, max_message_size, tachyon.MaskKeySource.from_seed(@splat(0x55)));
    try run_compressed_limit(.server, max_message_size, null, input_seed_byte(input));
    try run_compressed_limit(
        .client,
        max_message_size,
        tachyon.MaskKeySource.from_seed(@splat(0x66)),
        input_seed_byte(input),
    );
}

fn input_seed_byte(input: []const u8) u8 {
    if (input.len == 0) return 0x61;
    return input[0];
}

fn run_collector(input: []const u8, role: connection.Role, max_message_size: usize) !void {
    var reader = std.Io.Reader.fixed(input);
    var frame_buffer: [fuzz_max_len]u8 = undefined;
    var message_buffer: [fuzz_max_len]u8 = undefined;
    var collector = try fragment.FragmentCollector.init(
        &reader,
        &frame_buffer,
        &message_buffer,
        role,
        max_message_size,
    );

    var events: usize = 0;
    while (events < max_events) : (events += 1) {
        const incoming = collector.read_frame() catch break;
        try std.testing.expect(incoming.payload.len <= max_message_size);
        if (incoming.opcode == .text and incoming.fin and !incoming.rsv1) {
            try std.testing.expect(utf8.is_valid(incoming.payload));
        }
    }
}

fn run_stream_reader(
    input: []const u8,
    role: connection.Role,
    max_message_size: usize,
    mask_keys: ?tachyon.MaskKeySource,
    options: FuzzOptions,
) !void {
    var rig: ConnectionRig(fuzz_max_len, 4, 64, 32, 32, 8192) = .{};
    var reader = std.Io.Reader.fixed(input);
    try rig.init(&reader, .{
        .role = role,
        .options = fuzz_options(max_message_size, options),
        .mask_keys = mask_keys,
    });

    var message_reader = stream.MessageReader.init(&rig.ws);
    var assembled: [fuzz_max_len]u8 = undefined;
    var assembled_len: usize = 0;
    var checked_len: usize = 0;

    var events: usize = 0;
    while (events < max_events) : (events += 1) {
        const was_closed = rig.ws.is_closed();
        const policy = support.connection_reply_policy(role, options, was_closed);
        const event = message_reader.next() catch {
            try support.check_replies(rig.bytes(), &checked_len, policy);
            break;
        };
        try support.check_replies(rig.bytes(), &checked_len, policy);
        switch (event) {
            .chunk => |chunk| {
                try std.testing.expect(chunk.payload.len <= max_message_size);
                try std.testing.expect(assembled_len + chunk.payload.len <= max_message_size);
                @memcpy(assembled[assembled_len..][0..chunk.payload.len], chunk.payload);
                assembled_len += chunk.payload.len;
                if (chunk.fin) {
                    if (chunk.kind == .text and !chunk.rsv1) {
                        try std.testing.expect(utf8.is_valid(assembled[0..assembled_len]));
                    }
                    assembled_len = 0;
                }
            },
            .control => |control| try std.testing.expect(control.payload.len <= max_message_size),
            .close => |close| {
                try std.testing.expect(close.payload.len <= max_message_size);
                break;
            },
        }
    }
}

fn run_split(
    input: []const u8,
    role: connection.Role,
    max_message_size: usize,
    mask_keys: ?tachyon.MaskKeySource,
    options: FuzzOptions,
) !void {
    var reader = std.Io.Reader.fixed(input);
    var parts: SplitRig(fuzz_max_len, 4, 64, 32, 32, 8192) = .{};
    try parts.init(&reader, .{
        .role = role,
        .options = fuzz_options(max_message_size, options),
        .mask_keys = mask_keys,
    });

    var checked_len: usize = 0;
    var events: usize = 0;
    while (events < max_events) : (events += 1) {
        const was_closed = parts.split.is_closed();
        const policy = support.connection_reply_policy(role, options, was_closed);
        const incoming = parts.split.read_frame() catch {
            try support.check_replies(parts.bytes(), &checked_len, policy);
            break;
        };
        try std.testing.expect(incoming.payload.len <= max_message_size);
        if (incoming.opcode == .text and incoming.fin and !incoming.rsv1 and incoming.masking_key == null) {
            try std.testing.expect(utf8.is_valid(incoming.payload));
        }

        try support.check_replies(parts.bytes(), &checked_len, policy);
    }
}

fn fuzz_options(max_message_size: usize, options: FuzzOptions) connection.Options {
    return .{
        .max_message_size = max_message_size,
        .allow_rsv1 = options.allow_rsv1,
        .auto_pong = options.auto_pong,
        .auto_close = options.auto_close,
        .auto_apply_mask = options.auto_apply_mask,
        .writev = options.writev,
        .writev_threshold = options.writev_threshold,
    };
}

/// One assembled compressed message read from constructed wire frames.
const Collected = struct {
    payload: [fuzz_max_len]u8 = undefined,
    len: usize = 0,
    rsv1: bool = false,
};

/// Reads one permessage-deflate message through the connection and message reader.
fn collect_compressed(
    encoded: []const u8,
    role: connection.Role,
    mask_keys: ?tachyon.MaskKeySource,
) !Collected {
    var reader = std.Io.Reader.fixed(encoded);
    var rig: ConnectionRig(fuzz_max_len, 4, 64, 32, 32, 8192) = .{};
    try rig.init(&reader, .{
        .role = role,
        .options = .{ .max_message_size = fuzz_max_len + 1, .allow_rsv1 = true },
        .mask_keys = mask_keys,
    });

    var message_reader = stream.MessageReader.init(&rig.ws);
    var collected: Collected = .{};

    var events: usize = 0;
    while (events < max_events) : (events += 1) {
        const event = message_reader.next() catch |err| {
            try std.testing.expect(err != error.InvalidUTF8);
            try std.testing.expectEqual(@as(usize, 0), rig.bytes().len);
            return err;
        };
        switch (event) {
            .chunk => |chunk| {
                collected.rsv1 = collected.rsv1 or chunk.rsv1;
                try std.testing.expect(collected.len + chunk.payload.len <= collected.payload.len);
                @memcpy(collected.payload[collected.len..][0..chunk.payload.len], chunk.payload);
                collected.len += chunk.payload.len;
                if (chunk.fin) {
                    try std.testing.expect(collected.rsv1);
                    try std.testing.expectEqual(@as(usize, 0), rig.bytes().len);
                    return collected;
                }
            },
            .control => |control| try std.testing.expect(control.payload.len <= fuzz_max_len + 1),
            .close => return error.TestUnexpectedResult,
        }
    }
    return error.TestUnexpectedResult;
}

/// Frames a compressed payload with RSV1 on the first frame and optional masking.
fn build_compressed_wire(
    wire: []u8,
    payload: []u8,
    role: connection.Role,
    fragment_count: usize,
    text: bool,
) ![]const u8 {
    const count = @max(fragment_count, 1);
    var offset: usize = 0;
    var wire_len: usize = 0;
    var index: usize = 0;
    while (index < count) : (index += 1) {
        const remaining = payload.len - offset;
        const chunks_left = count - index;
        const chunk_len = if (chunks_left == 1) remaining else remaining / chunks_left;
        const fin = chunks_left == 1;
        const opcode: tachyon.OpCode = if (index == 0) (if (text) .text else .binary) else .continuation;
        var outgoing = Frame.init_rsv1(fin, opcode, index == 0, null, payload[offset..][0..chunk_len]);
        if (role == .server) outgoing.mask(wire_mask_key);
        const encoded = try outgoing.write(wire[wire_len..]);
        wire_len += encoded.len;
        offset += chunk_len;
    }
    return wire[0..wire_len];
}

/// Feeds arbitrary bytes as a compressed message through reader and Inflater.
fn run_compressed_message(
    input: []const u8,
    role: connection.Role,
    limit: usize,
    mask_keys: ?tachyon.MaskKeySource,
) !void {
    var payload_copy: [fuzz_max_len]u8 = undefined;
    @memcpy(payload_copy[0..input.len], input);
    const text = (input.len & 1) == 0;
    const fragment_count = 1 + input.len % 4;
    var wire: [wire_capacity]u8 = undefined;
    const encoded = try build_compressed_wire(&wire, payload_copy[0..input.len], role, fragment_count, text);

    const collected = try collect_compressed(encoded, role, mask_keys);
    try std.testing.expectEqual(@as(usize, input.len), collected.len);
    try check_inflated_message(collected.payload[0..collected.len], limit, text);
}

/// Compressed bytes for a complete stored block over `plain`.
///
/// The trailing `0x00` is the sender sync-flush header byte; the receiver
/// supplies the empty block's LEN/NLEN tail.
fn stored_block(plain: []const u8, output: []u8) []const u8 {
    std.debug.assert(plain.len <= std.math.maxInt(u16));
    output[0] = 0x00;
    output[1] = @intCast(plain.len & 0xff);
    output[2] = @intCast(plain.len >> 8);
    output[3] = ~output[1];
    output[4] = ~output[2];
    @memcpy(output[5..][0..plain.len], plain);
    output[5 + plain.len] = 0x00;
    return output[0 .. 6 + plain.len];
}

/// Checks the post-inflate message limit and text validation at the edge.
fn run_compressed_limit(
    role: connection.Role,
    limit: usize,
    mask_keys: ?tachyon.MaskKeySource,
    byte: u8,
) !void {
    std.debug.assert(limit != 0);
    const plain_len = @min(limit, fuzz_max_len - 8);
    var plain: [fuzz_max_len]u8 = undefined;
    @memset(plain[0..plain_len], byte);

    var compressed_buffer: [fuzz_max_len + 8]u8 = undefined;
    const compressed = stored_block(plain[0..plain_len], &compressed_buffer);

    var payload_copy: [fuzz_max_len]u8 = undefined;
    @memcpy(payload_copy[0..compressed.len], compressed);
    var wire: [wire_capacity]u8 = undefined;
    const encoded = try build_compressed_wire(&wire, payload_copy[0..compressed.len], role, 1, true);

    const collected = try collect_compressed(encoded, role, mask_keys);
    try std.testing.expectEqual(compressed.len, collected.len);
    try std.testing.expectEqualSlices(u8, compressed, collected.payload[0..collected.len]);

    // The exclusive message limit maps to a `limit - 1` inflate bound, so a
    // message of exactly `limit` bytes is rejected after inflate.
    var bounded_storage: InflaterStorage = undefined;
    var bounded = try Inflater.init(&bounded_storage, .{});
    var bounded_output: [fuzz_max_len]u8 = undefined;
    try std.testing.expectError(
        error.MessageTooLarge,
        bounded.decompress(collected.payload[0..collected.len], bounded_output[0 .. limit - 1]),
    );

    var full_storage: InflaterStorage = undefined;
    var full = try Inflater.init(&full_storage, .{});
    var full_output: [fuzz_max_len]u8 = undefined;
    const plain_out = try full.decompress(collected.payload[0..collected.len], full_output[0..plain_len]);
    try std.testing.expectEqualSlices(u8, plain[0..plain_len], plain_out);
    try std.testing.expectEqual(std.unicode.utf8ValidateSlice(plain_out), utf8.is_valid(plain_out));
}

/// Compares a full-capacity inflate with the per-message limit bound.
fn check_inflated_message(compressed: []const u8, limit: usize, text: bool) !void {
    std.debug.assert(limit != 0);

    var full_storage: InflaterStorage = undefined;
    var full_inflater = try Inflater.init(&full_storage, .{});
    var full_output: [fuzz_max_len]u8 = undefined;
    const full_result = full_inflater.decompress(compressed, &full_output);
    // The exclusive message limit maps to a `limit - 1` inflate bound.
    const bound = @min(limit - 1, full_output.len);

    var bounded_storage: InflaterStorage = undefined;
    var bounded = try Inflater.init(&bounded_storage, .{});
    var bounded_output: [fuzz_max_len]u8 = undefined;

    const full = full_result catch {
        if (bounded.decompress(compressed, bounded_output[0..bound])) |_| {
            return error.TestUnexpectedResult;
        } else |_| {}
        return;
    };

    if (full.len >= limit) {
        try std.testing.expectError(error.MessageTooLarge, bounded.decompress(compressed, bounded_output[0..bound]));
        return;
    }

    const plain = try bounded.decompress(compressed, bounded_output[0..bound]);
    try std.testing.expectEqualSlices(u8, full, plain);
    try std.testing.expect(plain.len < limit);
    if (text) {
        try std.testing.expectEqual(std.unicode.utf8ValidateSlice(plain), utf8.is_valid(plain));
    }
}

const unmasked_fragmented_text = [_]u8{
    0x01, 0x02, 'h', 'e',
    0x80, 0x03, 'l', 'l',
    'o',
};
const masked_ping_between_fragments = [_]u8{
    0x01, 0x82, 0x05, 0x06, 0x07, 0x08, 'm', 'c',
    0x89, 0x81, 0x01, 0x02, 0x03, 0x04, 'q', 0x80,
    0x83, 0x05, 0x06, 0x07, 0x08, 'i',  'j', 'h',
};
const masked_orphan_continuation = [_]u8{ 0x80, 0x81, 0x01, 0x02, 0x03, 0x04, 'x' };

/// A stored-block DEFLATE payload for "hi", followed by the sender flush byte.
const compressed_hi = [_]u8{ 0x00, 0x02, 0x00, 0xfd, 0xff, 'h', 'i', 0x00 };
