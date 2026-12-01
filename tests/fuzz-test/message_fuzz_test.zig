const std = @import("std");
const tachyon = @import("tachyon");

const support = @import("support");

const fragment = tachyon.fragment;
const connection = tachyon.connection;
const split = tachyon.split;
const stream = tachyon.stream;
const utf8 = tachyon.utf8;
const OpCode = tachyon.OpCode;
const ConnectionRig = support.ConnectionRig;
const SplitRig = support.SplitRig;
const next_wire_frame = support.next_wire_frame;

const fuzz_max_len = 512;
const max_events = 24;
const max_message_choices = [_]usize{ 1, 2, 8, 64, 256 };

test "Messages: fuzz fragment collection, stream reads, and the split read half" {
    try std.testing.fuzz({}, fuzz_messages, .{
        .corpus = &.{
            support.fuzz_seed(&.{ .{ .slice = &masked_text_hi }, .{ .index = 3 } }),
            support.fuzz_seed(&.{ .{ .slice = &masked_fragmented_text }, .{ .index = 3 } }),
            support.fuzz_seed(&.{ .{ .slice = &unmasked_fragmented_text }, .{ .index = 3 } }),
            support.fuzz_seed(&.{ .{ .slice = &masked_ping_between_fragments }, .{ .index = 3 } }),
            support.fuzz_seed(&.{ .{ .slice = &masked_close_1000 }, .{ .index = 3 } }),
            support.fuzz_seed(&.{ .{ .slice = &masked_invalid_utf8 }, .{ .index = 3 } }),
            support.fuzz_seed(&.{ .{ .slice = &masked_orphan_continuation }, .{ .index = 3 } }),
            support.fuzz_seed(&.{ .{ .slice = &unmasked_text_hi }, .{ .index = 3 } }),
            support.fuzz_seed(&.{ .{ .slice = &truncated_mask_header }, .{ .index = 3 } }),
            support.fuzz_seed(&.{ .{ .slice = "" }, .{ .index = 0 } }),
        },
    });
}

fn fuzz_messages(_: void, smith: *std.testing.Smith) !void {
    var input_buffer: [fuzz_max_len]u8 = undefined;
    const input_len = smith.slice(&input_buffer);
    const input = input_buffer[0..input_len];
    const max_message_size = max_message_choices[smith.index(max_message_choices.len)];

    try run_collector(input, .server, max_message_size);
    try run_collector(input, .client, max_message_size);
    try run_stream_reader(input, .server, max_message_size, null);
    try run_stream_reader(input, .client, max_message_size, tachyon.MaskKeySource.from_seed(@splat(0x33)));
    try run_split(input, .server, max_message_size, null);
    try run_split(input, .client, max_message_size, tachyon.MaskKeySource.from_seed(@splat(0x44)));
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
) !void {
    var rig: ConnectionRig(fuzz_max_len, 4, 64, 32, 32, 8192) = .{};
    var reader = std.Io.Reader.fixed(input);
    try rig.init(&reader, .{
        .role = role,
        .options = .{ .max_message_size = max_message_size },
        .mask_keys = mask_keys,
    });

    var message_reader = stream.MessageReader.init(&rig.ws);
    var assembled: [fuzz_max_len]u8 = undefined;
    var assembled_len: usize = 0;
    var checked_len: usize = 0;

    var events: usize = 0;
    while (events < max_events) : (events += 1) {
        const event = message_reader.next() catch {
            try check_replies(rig.bytes(), &checked_len, role);
            break;
        };
        try check_replies(rig.bytes(), &checked_len, role);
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
) !void {
    var reader = std.Io.Reader.fixed(input);
    var parts: SplitRig(fuzz_max_len, 4, 64, 32, 32, 8192) = .{};
    try parts.init(&reader, .{
        .role = role,
        .options = .{ .max_message_size = max_message_size },
        .mask_keys = mask_keys,
    });

    var checked_len: usize = 0;
    var events: usize = 0;
    while (events < max_events) : (events += 1) {
        const incoming = parts.split.read_frame() catch {
            try check_replies(parts.bytes(), &checked_len, role);
            break;
        };
        try std.testing.expect(incoming.payload.len <= max_message_size);
        if (incoming.opcode == .text and incoming.fin and !incoming.rsv1 and incoming.masking_key == null) {
            try std.testing.expect(utf8.is_valid(incoming.payload));
        }

        try check_replies(parts.bytes(), &checked_len, role);
    }
}

fn check_replies(written: []const u8, checked_len: *usize, role: connection.Role) !void {
    var index = checked_len.*;
    while (index < written.len) {
        const reply = try next_wire_frame(written, &index);
        const opcode = OpCode.from_wire(reply.header.header.opcode) orelse return error.TestUnexpectedResult;
        try std.testing.expect(opcode == .pong or opcode == .close);
        try std.testing.expect(reply.header.header.fin);
        try std.testing.expect(reply.payload.len <= 125);
        try std.testing.expectEqual(role == .client, reply.header.header.mask);
    }
    checked_len.* = index;
}

const masked_text_hi = [_]u8{ 0x81, 0x82, 0x01, 0x02, 0x03, 0x04, 'i', 'k' };
const masked_fragmented_text = [_]u8{
    0x01, 0x82, 0x05, 0x06, 0x07, 0x08, 'm', 'c',
    0x80, 0x83, 0x05, 0x06, 0x07, 0x08, 'i', 'j',
    'h',
};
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
const masked_close_1000 = [_]u8{ 0x88, 0x82, 0x01, 0x02, 0x03, 0x04, 0x02, 0xea };
const masked_invalid_utf8 = [_]u8{ 0x81, 0x82, 0x01, 0x02, 0x03, 0x04, 0xfe, 0x60 };
const masked_orphan_continuation = [_]u8{ 0x80, 0x81, 0x01, 0x02, 0x03, 0x04, 'x' };
const unmasked_text_hi = [_]u8{ 0x81, 0x02, 'h', 'i' };
const truncated_mask_header = [_]u8{ 0x81, 0x83, 0x01, 0x02 };
