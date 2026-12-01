const std = @import("std");
const tachyon = @import("tachyon");

const support = @import("support");

const connection = tachyon.connection;
const utf8 = tachyon.utf8;
const OpCode = tachyon.OpCode;
const ConnectionRig = support.ConnectionRig;
const next_wire_frame = support.next_wire_frame;

const fuzz_max_len = 512;
const max_events = 24;
const max_message_choices = [_]usize{ 1, 2, 8, 64, 256 };

test "Connection: fuzz raw wire reads across server and client roles" {
    try std.testing.fuzz({}, fuzz_connection, .{
        .corpus = &.{
            support.fuzz_seed(&.{ .{ .slice = &masked_text_hi }, .{ .index = 3 } }),
            support.fuzz_seed(&.{ .{ .slice = &masked_ping }, .{ .index = 3 } }),
            support.fuzz_seed(&.{ .{ .slice = &masked_fragmented_text }, .{ .index = 3 } }),
            support.fuzz_seed(&.{ .{ .slice = &masked_close_1000 }, .{ .index = 3 } }),
            support.fuzz_seed(&.{ .{ .slice = &masked_invalid_utf8 }, .{ .index = 3 } }),
            support.fuzz_seed(&.{ .{ .slice = &unmasked_text_hi }, .{ .index = 3 } }),
            support.fuzz_seed(&.{ .{ .slice = &unmasked_ping }, .{ .index = 3 } }),
            support.fuzz_seed(&.{ .{ .slice = &reserved_bits_text }, .{ .index = 3 } }),
            support.fuzz_seed(&.{ .{ .slice = &truncated_mask_header }, .{ .index = 3 } }),
            support.fuzz_seed(&.{ .{ .slice = "" }, .{ .index = 0 } }),
        },
    });
}

fn fuzz_connection(_: void, smith: *std.testing.Smith) !void {
    var input_buffer: [fuzz_max_len]u8 = undefined;
    const input_len = smith.slice(&input_buffer);
    const input = input_buffer[0..input_len];
    const max_message_size = max_message_choices[smith.index(max_message_choices.len)];

    try run_role(input, .server, max_message_size, null);
    try run_role(input, .client, max_message_size, tachyon.MaskKeySource.from_seed(@splat(0x2a)));
}

fn run_role(
    input: []const u8,
    role: connection.Role,
    max_message_size: usize,
    mask_keys: ?tachyon.MaskKeySource,
) !void {
    var rig: ConnectionRig(256, 4, 64, 32, 32, 8192) = .{};
    var reader = std.Io.Reader.fixed(input);
    try rig.init(&reader, .{
        .role = role,
        .options = .{ .max_message_size = max_message_size },
        .mask_keys = mask_keys,
    });

    var checked_len: usize = 0;
    var events: usize = 0;
    while (events < max_events) : (events += 1) {
        const was_closed = rig.ws.is_closed();
        const incoming = rig.ws.read_frame() catch {
            try check_replies(rig.bytes(), &checked_len, role);
            break;
        };

        if (was_closed and incoming.opcode != .close) return error.TestUnexpectedResult;
        try std.testing.expect(incoming.payload.len <= max_message_size);
        if (incoming.opcode == .text and incoming.fin and !incoming.rsv1 and incoming.masking_key == null) {
            try std.testing.expect(utf8.is_valid(incoming.payload));
        }

        try check_replies(rig.bytes(), &checked_len, role);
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
        const masked = reply.header.header.mask;
        try std.testing.expectEqual(role == .client, masked);
    }
    checked_len.* = index;
}

const masked_text_hi = [_]u8{ 0x81, 0x82, 0x01, 0x02, 0x03, 0x04, 'i', 'k' };
const masked_ping = [_]u8{ 0x89, 0x81, 0x01, 0x02, 0x03, 0x04, 'q' };
const masked_fragmented_text = [_]u8{
    0x01, 0x82, 0x05, 0x06, 0x07, 0x08, 'm', 'c',
    0x80, 0x83, 0x05, 0x06, 0x07, 0x08, 'i', 'j',
    'h',
};
const masked_close_1000 = [_]u8{ 0x88, 0x82, 0x01, 0x02, 0x03, 0x04, 0x02, 0xea };
const masked_invalid_utf8 = [_]u8{ 0x81, 0x82, 0x01, 0x02, 0x03, 0x04, 0xfe, 0x60 };
const unmasked_text_hi = [_]u8{ 0x81, 0x02, 'h', 'i' };
const unmasked_ping = [_]u8{ 0x89, 0x01, 'p' };
const reserved_bits_text = [_]u8{ 0xc1, 0x02, 'h', 'i' };
const truncated_mask_header = [_]u8{ 0x81, 0x83, 0x01, 0x02 };
