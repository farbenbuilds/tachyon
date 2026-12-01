const std = @import("std");
const tachyon = @import("tachyon");

const support = @import("support");

const handshake = tachyon.handshake;
const upgrade = tachyon.upgrade;
const handshake_sample_key = support.handshake_sample_key;
const handshake_valid_request = support.handshake_valid_request;
const handshake_valid_response = support.handshake_valid_response;

const fuzz_max_len = 512;

test "Handshake: fuzz HTTP upgrade request, response, and extension parsing" {
    try std.testing.fuzz({}, fuzz_handshake, .{
        .corpus = &.{
            support.fuzz_seed(&.{.{ .slice = handshake_valid_request }}),
            support.fuzz_seed(&.{.{ .slice = handshake_valid_response }}),
            support.fuzz_seed(&.{.{ .slice = malformed_request_duplicate_key }}),
            support.fuzz_seed(&.{.{ .slice = malformed_request_bare_lf }}),
            support.fuzz_seed(&.{.{ .slice = extension_offer_value }}),
            support.fuzz_seed(&.{.{ .slice = extension_response_value }}),
            support.fuzz_seed(&.{.{ .slice = "permessage-deflate; server_max_window_bits=99" }}),
            support.fuzz_seed(&.{.{ .slice = "permessage-deflate; client_max_window_bits" }}),
            support.fuzz_seed(&.{.{ .slice = "\r\n\r\n" }}),
            support.fuzz_seed(&.{.{ .slice = "\x00\xff\xfeGET / HTTP/1.1\r\n" }}),
            support.fuzz_seed(&.{.{ .slice = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n" }}),
        },
    });
}

fn fuzz_handshake(_: void, smith: *std.testing.Smith) !void {
    var input_buffer: [fuzz_max_len]u8 = undefined;
    const input_len = smith.slice(&input_buffer);
    const input = input_buffer[0..input_len];

    var accept_buffer: handshake.AcceptTokenBuffer = undefined;
    const expected_accept = handshake.compute_accept_token(handshake_sample_key, &accept_buffer);

    if (handshake.validate_request(input)) |request| {
        try std.testing.expect(support.is_within(request.head, input));
        try std.testing.expect(support.is_within(request.key, input));
        try std.testing.expect(handshake.valid_client_key(request.key));
        for (request.offers.slice()) |offer| try expect_offer_roundtrip(offer);
    } else |_| {}

    var head_storage: [fuzz_max_len + 8]u8 = undefined;
    {
        var reader = std.Io.Reader.fixed(input);
        if (handshake.read_head(&reader, &head_storage)) |head| {
            try std.testing.expect(support.is_within(head, &head_storage));
            try std.testing.expect(head.len <= input.len);
            try std.testing.expect(head.len >= 4);
            try std.testing.expectEqualStrings("\r\n\r\n", head[head.len - 4 ..]);
        } else |_| {}
    }

    {
        var reader = std.Io.Reader.fixed(input);
        if (handshake.read_request(&reader, &head_storage)) |request| {
            try std.testing.expect(support.is_within(request.head, &head_storage));
            try std.testing.expect(support.is_within(request.key, &head_storage));
        } else |_| {}
    }

    {
        var reader = std.Io.Reader.fixed(input);
        if (upgrade.incoming(&reader, &head_storage)) |incoming| {
            try std.testing.expect(support.is_within(incoming.request.head, &head_storage));
        } else |_| {}
    }

    if (handshake.parse_extension_offers(input)) |offers| {
        try std.testing.expect(offers.count <= handshake.max_permessage_deflate_offers);
        for (offers.slice()) |offer| try expect_offer_roundtrip(offer);
        if (handshake.select_permessage_deflate_offers(offers, .{})) |selected| {
            if (selected.permessage_deflate) |chosen| try expect_offer_roundtrip(chosen);
        } else |_| {}
    } else |_| {}

    if (handshake.parse_extensions(input)) |extensions| {
        if (extensions.permessage_deflate) |pmd| try expect_offer_roundtrip(pmd);
    } else |_| {}

    if (handshake.parse_response_extensions(input)) |extensions| {
        if (extensions.permessage_deflate) |pmd| try expect_offer_roundtrip(pmd);
    } else |_| {}

    {
        var reader = std.Io.Reader.fixed(input);
        var status: u16 = 0;
        if (handshake.read_response(&reader, &head_storage, expected_accept, &status)) |response| {
            try std.testing.expect(support.is_within(response.head, &head_storage));
            try std.testing.expect(support.is_within(response.accept, &head_storage));
        } else |_| {}
    }

    {
        var status: u16 = 0;
        if (handshake.verify_with_extensions(input, expected_accept, .{}, &status)) |response| {
            try std.testing.expect(support.is_within(response.head, input));
            try std.testing.expect(support.is_within(response.accept, input));
            try std.testing.expectEqual(@as(u16, 101), response.status);
            try std.testing.expectEqual(status, response.status);
        } else |_| {}
    }

    _ = handshake.has_token(input, input[0..@min(input.len, 12)]);
    _ = handshake.valid_client_key(input);
    _ = handshake.is_request(input);
}

fn expect_offer_roundtrip(pmd: handshake.PerMessageDeflate) !void {
    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try handshake.write_extensions(&writer, .{ .permessage_deflate = pmd });
    const line = writer.buffered();

    const prefix = "Sec-WebSocket-Extensions: ";
    try std.testing.expect(line.len >= prefix.len + 2);
    try std.testing.expectEqualStrings(prefix, line[0..prefix.len]);
    try std.testing.expectEqualStrings("\r\n", line[line.len - 2 ..]);
    const value = line[prefix.len .. line.len - 2];

    const reparsed = try handshake.parse_response_extensions(value);
    const roundtripped = reparsed.permessage_deflate orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(pmd.server_no_context_takeover, roundtripped.server_no_context_takeover);
    try std.testing.expectEqual(pmd.client_no_context_takeover, roundtripped.client_no_context_takeover);
    try std.testing.expectEqual(pmd.server_max_window_bits, roundtripped.server_max_window_bits);
    try std.testing.expectEqual(pmd.client_max_window_bits, roundtripped.client_max_window_bits);
}

const malformed_request_duplicate_key =
    "GET /chat HTTP/1.1\r\n" ++
    "Host: server.example.com\r\n" ++
    "Upgrade: websocket\r\n" ++
    "Connection: Upgrade\r\n" ++
    "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
    "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
    "Sec-WebSocket-Version: 13\r\n" ++
    "\r\n";

const malformed_request_bare_lf =
    "GET /chat HTTP/1.1\n" ++
    "Host: server.example.com\n" ++
    "\n";

const extension_offer_value =
    "permessage-deflate; server_no_context_takeover; client_no_context_takeover; " ++
    "server_max_window_bits=10; client_max_window_bits=12";

const extension_response_value =
    "permessage-deflate; server_no_context_takeover; server_max_window_bits=9";
