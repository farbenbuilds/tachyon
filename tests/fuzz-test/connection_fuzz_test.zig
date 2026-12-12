const std = @import("std");
const tachyon = @import("tachyon");

const support = @import("support");

const connection = tachyon.connection;
const utf8 = tachyon.utf8;
const ConnectionRig = support.ConnectionRig;
const FuzzOptions = support.FuzzOptions;

const fuzz_max_len = 512;
const max_events = 24;
const max_message_choices = [_]usize{ 1, 2, 8, 64, 256 };

const default_seed: support.SeedOptions = .{};
const rsv1_seed: support.SeedOptions = .{ .allow_rsv1 = true };
const no_pong_seed: support.SeedOptions = .{ .auto_pong = false };
const no_close_seed: support.SeedOptions = .{ .auto_close = false };
const no_mask_seed: support.SeedOptions = .{ .auto_apply_mask = false };
const copied_write_seed: support.SeedOptions = .{ .writev = false };
const vectored_zero_seed: support.SeedOptions = .{ .writev_threshold_index = 0 };

test "Connection: fuzz raw wire reads across server and client roles" {
    try std.testing.fuzz({}, fuzz_connection, .{
        .corpus = &.{
            support.fuzz_connection_seed(&support.seed_masked_text_hi, 3, default_seed),
            support.fuzz_connection_seed(&masked_ping, 3, default_seed),
            support.fuzz_connection_seed(&support.seed_masked_fragmented_text, 3, default_seed),
            support.fuzz_connection_seed(&support.seed_masked_close_1000, 3, default_seed),
            support.fuzz_connection_seed(&support.seed_masked_invalid_utf8, 3, default_seed),
            support.fuzz_connection_seed(&support.seed_unmasked_text_hi, 3, default_seed),
            support.fuzz_connection_seed(&unmasked_ping, 3, default_seed),
            support.fuzz_connection_seed(&reserved_bits_text, 3, default_seed),
            support.fuzz_connection_seed(&reserved_bits_text, 3, rsv1_seed),
            support.fuzz_connection_seed(&support.seed_masked_rsv1_text, 3, rsv1_seed),
            support.fuzz_connection_seed(&support.seed_masked_rsv1_fragmented_text, 3, rsv1_seed),
            support.fuzz_connection_seed(&support.seed_truncated_mask_header, 3, default_seed),
            support.fuzz_connection_seed("", 0, default_seed),
            support.fuzz_connection_seed(&support.seed_masked_text_hi, 3, no_pong_seed),
            support.fuzz_connection_seed(&masked_ping, 3, no_pong_seed),
            support.fuzz_connection_seed(&support.seed_masked_close_1000, 3, no_close_seed),
            support.fuzz_connection_seed(&support.seed_masked_close_1000, 3, no_mask_seed),
            support.fuzz_connection_seed(&masked_ping, 3, no_mask_seed),
            support.fuzz_connection_seed(&support.seed_masked_invalid_utf8, 3, no_mask_seed),
            support.fuzz_connection_seed(&support.seed_masked_rsv1_invalid_utf8, 3, rsv1_seed),
            support.fuzz_connection_seed(&masked_ping, 3, copied_write_seed),
            support.fuzz_connection_seed(&masked_ping, 3, vectored_zero_seed),
            support.fuzz_connection_seed(&support.seed_masked_close_1000, 3, vectored_zero_seed),
        },
    });
}

fn fuzz_connection(_: void, smith: *std.testing.Smith) !void {
    var input_buffer: [fuzz_max_len]u8 = undefined;
    const input_len = smith.slice(&input_buffer);
    const input = input_buffer[0..input_len];
    const max_message_size = max_message_choices[smith.index(max_message_choices.len)];
    const options = support.read_fuzz_options(smith);

    try run_role(input, .server, max_message_size, null, options);
    try run_role(input, .client, max_message_size, tachyon.MaskKeySource.from_seed(@splat(0x2a)), options);
}

fn run_role(
    input: []const u8,
    role: connection.Role,
    max_message_size: usize,
    mask_keys: ?tachyon.MaskKeySource,
    options: FuzzOptions,
) !void {
    var rig: ConnectionRig(256, 4, 64, 32, 32, 8192) = .{};
    var reader = std.Io.Reader.fixed(input);
    try rig.init(&reader, .{
        .role = role,
        .options = .{
            .max_message_size = max_message_size,
            .allow_rsv1 = options.allow_rsv1,
            .auto_pong = options.auto_pong,
            .auto_close = options.auto_close,
            .auto_apply_mask = options.auto_apply_mask,
            .writev = options.writev,
            .writev_threshold = options.writev_threshold,
        },
        .mask_keys = mask_keys,
    });

    var checked_len: usize = 0;
    var events: usize = 0;
    while (events < max_events) : (events += 1) {
        const was_closed = rig.ws.is_closed();
        const policy = support.connection_reply_policy(role, options, was_closed);
        const incoming = rig.ws.read_frame() catch {
            try support.check_replies(rig.bytes(), &checked_len, policy);
            break;
        };

        if (was_closed and incoming.opcode != .close) return error.TestUnexpectedResult;
        try std.testing.expect(incoming.payload.len <= max_message_size);
        if (incoming.masking_key != null) {
            try std.testing.expect(role == .server and !options.auto_apply_mask);
        }
        if (incoming.opcode == .text and incoming.fin and !incoming.rsv1 and incoming.masking_key == null) {
            try std.testing.expect(utf8.is_valid(incoming.payload));
        }

        try support.check_replies(rig.bytes(), &checked_len, policy);
    }
}

const masked_ping = [_]u8{ 0x89, 0x81, 0x01, 0x02, 0x03, 0x04, 'q' };
const unmasked_ping = [_]u8{ 0x89, 0x01, 'p' };
const reserved_bits_text = [_]u8{ 0xc1, 0x02, 'h', 'i' };
