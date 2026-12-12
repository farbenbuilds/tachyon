const std = @import("std");
const tachyon = @import("tachyon");

const support = @import("support");

const Deflater = tachyon.Deflater;
const DeflaterStorage = tachyon.DeflaterStorage;
const Inflater = tachyon.Inflater;
const InflaterStorage = tachyon.InflaterStorage;
const max_compressed_len = tachyon.max_compressed_len;

const fuzz_max_len = 256;
const output_capacity = 512;

test "Deflate: fuzz inflate bounds and sender-receiver roundtrips" {
    try std.testing.fuzz({}, fuzz_deflate, .{
        .corpus = &.{
            support.fuzz_seed(&.{
                .{ .slice = "" },
                .{ .index = 7 },
                .{ .index = 0 },
                .{ .flag = false },
            }),
            support.fuzz_seed(&.{
                .{ .slice = "hello" },
                .{ .index = 7 },
                .{ .index = 5 },
                .{ .flag = false },
            }),
            support.fuzz_seed(&.{
                .{ .slice = "\xf2\x48\xcd\xc9\xc9\x07\x00" },
                .{ .index = 7 },
                .{ .index = 13 },
                .{ .flag = false },
            }),
            support.fuzz_seed(&.{
                .{ .slice = "\x06" },
                .{ .index = 7 },
                .{ .index = 64 },
                .{ .flag = false },
            }),
            support.fuzz_seed(&.{
                .{ .slice = "\x01\x00\x00\xff\xff" },
                .{ .index = 7 },
                .{ .index = 16 },
                .{ .flag = true },
            }),
            support.fuzz_seed(&.{
                .{ .slice = "\x00\x00\xff\xff" },
                .{ .index = 0 },
                .{ .index = 16 },
                .{ .flag = true },
            }),
        },
    });
}

fn fuzz_deflate(_: void, smith: *std.testing.Smith) !void {
    var input_buffer: [fuzz_max_len]u8 = undefined;
    const input_len = smith.slice(&input_buffer);
    const input = input_buffer[0..input_len];
    const window_bits: u4 = @intCast(8 + smith.index(8));
    const output_bound = smith.index(output_capacity + 1);
    const no_context_takeover = smith.boolWeighted(1, 1);
    const config = tachyon.DeflateConfig{
        .window_bits = window_bits,
        .no_context_takeover = no_context_takeover,
    };

    var receiver_storage: InflaterStorage = undefined;
    var receiver = try Inflater.init(&receiver_storage, config);
    var output: [output_capacity]u8 = undefined;
    @memset(&output, 0xaa);
    if (receiver.decompress(input, output[0..output_bound])) |plain| {
        try std.testing.expect(plain.len <= output_bound);
        for (output[plain.len..output_bound]) |byte| try std.testing.expectEqual(@as(u8, 0xaa), byte);
    } else |first| {
        const second = receiver.decompress(input, output[0..output_bound]);
        try std.testing.expectError(first, second);
    }

    var sender_storage: DeflaterStorage = undefined;
    var sender = try Deflater.init(&sender_storage, config);
    var wire: [2048]u8 = undefined;
    const compressed = try sender.compress(input, &wire);
    try std.testing.expect(compressed.len <= try max_compressed_len(input.len));

    var roundtrip_storage: InflaterStorage = undefined;
    var roundtrip = try Inflater.init(&roundtrip_storage, config);
    var roundtrip_output: [output_capacity]u8 = undefined;
    const first = try roundtrip.decompress(compressed, roundtrip_output[0..input.len]);
    try std.testing.expectEqualSlices(u8, input, first);

    const second_message = "context takeover probe";
    var second_wire: [2048]u8 = undefined;
    const second_compressed = try sender.compress(second_message, &second_wire);
    var second_output: [output_capacity]u8 = undefined;
    const second = try roundtrip.decompress(second_compressed, second_output[0..second_message.len]);
    try std.testing.expectEqualSlices(u8, second_message, second);

    try sender.reset();
    try roundtrip.reset();
    var reset_wire: [2048]u8 = undefined;
    const reset_compressed = try sender.compress(input, &reset_wire);
    const reset_plain = try roundtrip.decompress(reset_compressed, roundtrip_output[0..input.len]);
    try std.testing.expectEqualSlices(u8, input, reset_plain);
}
