const std = @import("std");
const tachyon = @import("tachyon");

const support = @import("support");

const handshake = tachyon.handshake;

fn client_negotiated(offer: handshake.Extensions, response_extensions: handshake.Extensions) !handshake.Extensions {
    var response_buffer: [512]u8 = undefined;
    var response_writer = std.Io.Writer.fixed(&response_buffer);
    try handshake.write_response_with_extensions(
        &response_writer,
        support.handshake_sample_key,
        response_extensions,
    );

    var request_buffer: [512]u8 = undefined;
    var request_writer = std.Io.Writer.fixed(&request_buffer);
    var reader = std.Io.Reader.fixed(response_writer.buffered());
    var head_storage: [512]u8 = undefined;
    var status: u16 = 0;
    const response = try handshake.client_with_key(
        &reader,
        &request_writer,
        .{
            .host = "server.example.com",
            .target = "/chat",
            .key = support.handshake_sample_key,
            .extensions = offer,
        },
        &head_storage,
        &status,
    );
    return response.extensions;
}

test "Handshake: parses permessage-deflate offers and selects supported parameters" {
    const offer = try handshake.parse_extensions(
        "permessage-deflate; server_no_context_takeover; client_no_context_takeover; " ++
            "server_max_window_bits=10; client_max_window_bits=11",
    );
    const pmd = offer.permessage_deflate.?;
    try std.testing.expect(pmd.server_no_context_takeover);
    try std.testing.expect(pmd.client_no_context_takeover);
    try std.testing.expectEqual(@as(u4, 10), pmd.server_max_window_bits);
    try std.testing.expectEqual(@as(u4, 11), pmd.client_max_window_bits);
    try std.testing.expectEqual(@as(u4, 10), pmd.effective_server_window_bits());
    try std.testing.expectEqual(@as(u4, 11), pmd.effective_client_window_bits());

    const valueless = try handshake.parse_extensions("permessage-deflate; client_max_window_bits");
    try std.testing.expectEqual(@as(u4, 15), valueless.permessage_deflate.?.client_max_window_bits);

    const selected = try handshake.select_permessage_deflate(offer, .{});
    try std.testing.expectEqual(@as(u4, 10), selected.permessage_deflate.?.server_max_window_bits);
    try std.testing.expectEqual(@as(u4, 11), selected.permessage_deflate.?.client_max_window_bits);

    const unknown = try handshake.parse_extensions("x-unknown; a=b, permessage-deflate; server_max_window_bits=9");
    try std.testing.expectEqual(@as(u4, 9), unknown.permessage_deflate.?.server_max_window_bits);
}

test "Handshake: selects only offered parameters and declines unsupported windows" {
    const bare = try handshake.parse_extensions("permessage-deflate");
    try std.testing.expectEqual(@as(u4, 0), bare.permessage_deflate.?.server_max_window_bits);
    try std.testing.expectEqual(@as(u4, 0), bare.permessage_deflate.?.client_max_window_bits);
    try std.testing.expectEqual(@as(u4, 15), bare.permessage_deflate.?.effective_server_window_bits());

    const selected_bare = try handshake.select_permessage_deflate(bare, .{});
    try std.testing.expectEqual(@as(u4, 0), selected_bare.permessage_deflate.?.server_max_window_bits);
    try std.testing.expectEqual(@as(u4, 0), selected_bare.permessage_deflate.?.client_max_window_bits);

    var header_buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&header_buffer);
    try handshake.write_extensions(&writer, selected_bare);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "client_max_window_bits") == null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "server_max_window_bits") == null);

    const declined_bare = try handshake.select_permessage_deflate(bare, .{
        .server_max_window_bits = 10,
        .client_max_window_bits = 10,
    });
    try std.testing.expectEqual(@as(?handshake.PerMessageDeflate, null), declined_bare.permessage_deflate);

    const too_large = try handshake.parse_extensions("permessage-deflate; server_max_window_bits=10");
    const declined = try handshake.select_permessage_deflate(too_large, .{
        .server_max_window_bits = 9,
    });
    try std.testing.expectEqual(@as(?handshake.PerMessageDeflate, null), declined.permessage_deflate);

    const within = try handshake.select_permessage_deflate(too_large, .{
        .server_max_window_bits = 10,
    });
    try std.testing.expectEqual(@as(u4, 10), within.permessage_deflate.?.server_max_window_bits);
}

test "Handshake: selects the first supported offer from a multi-offer request" {
    const offers = try handshake.parse_extension_offers(
        "permessage-deflate; server_max_window_bits=10, " ++
            "permessage-deflate; server_max_window_bits=9, " ++
            "permessage-deflate",
    );
    try std.testing.expectEqual(@as(usize, 3), offers.count);

    const selected = try handshake.select_permessage_deflate_offers(offers, .{
        .server_max_window_bits = 9,
    });
    try std.testing.expectEqual(@as(u4, 9), selected.permessage_deflate.?.server_max_window_bits);
    try std.testing.expectEqual(@as(u4, 0), selected.permessage_deflate.?.client_max_window_bits);

    const head =
        "GET /chat HTTP/1.1\r\n" ++
        "Host: server.example.com\r\n" ++
        "Upgrade: websocket\r\n" ++
        "Connection: Upgrade\r\n" ++
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "Sec-WebSocket-Version: 13\r\n" ++
        "Sec-WebSocket-Extensions: permessage-deflate; server_max_window_bits=10\r\n" ++
        "Sec-WebSocket-Extensions: permessage-deflate; server_max_window_bits=9\r\n\r\n";
    const request = try handshake.validate_request(head);
    try std.testing.expectEqual(@as(usize, 2), request.offers.count);
    try std.testing.expectEqual(@as(u4, 10), request.extensions.permessage_deflate.?.server_max_window_bits);
}

test "Handshake: rejects malformed offer and response parameters" {
    const malformed_offers = [_][]const u8{
        "permessage-deflate; server_max_window_bits",
        "permessage-deflate; server_max_window_bits=7",
        "permessage-deflate; server_max_window_bits=16",
        "permessage-deflate; client_max_window_bits=0",
        "permessage-deflate; server_no_context_takeover=1",
        "permessage-deflate; unknown_parameter",
        "permessage-deflate; server_max_window_bits=10; server_max_window_bits=11",
        "permessage-deflate; ; server_max_window_bits=10",
    };
    for (malformed_offers) |value| {
        try std.testing.expectError(error.InvalidHttpRequest, handshake.parse_extensions(value));
    }

    const malformed_responses = [_][]const u8{
        "permessage-deflate; client_max_window_bits",
        "permessage-deflate; server_max_window_bits=\"8x",
        "permessage-deflate; server_max_window_bits=10, permessage-deflate",
        "x-unknown",
        "permessage-deflate; server_no_context_takeover=1",
    };
    for (malformed_responses) |value| {
        try std.testing.expectError(error.InvalidHttpRequest, handshake.parse_response_extensions(value));
    }
}

test "Handshake: strict verify rejects unsolicited extensions" {
    var response_buffer: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&response_buffer);
    const selected = handshake.Extensions{ .permessage_deflate = .{} };
    try handshake.write_response_with_extensions(&writer, support.handshake_sample_key, selected);

    var status: u16 = 0;
    try std.testing.expectError(
        error.InvalidHttpRequest,
        handshake.verify(writer.buffered(), support.handshake_sample_accept, &status),
    );
    const verified = try handshake.verify_with_extensions(
        writer.buffered(),
        support.handshake_sample_accept,
        selected,
        &status,
    );
    try std.testing.expect(verified.extensions.permessage_deflate != null);
}

test "Handshake: client accepts declined and subset extension responses" {
    const offer = handshake.Extensions{ .permessage_deflate = .{
        .server_no_context_takeover = true,
        .client_no_context_takeover = true,
        .server_max_window_bits = 10,
        .client_max_window_bits = 11,
    } };

    const declined = try client_negotiated(offer, .{});
    try std.testing.expectEqual(@as(?handshake.PerMessageDeflate, null), declined.permessage_deflate);

    const subset = try client_negotiated(offer, .{ .permessage_deflate = .{
        .server_no_context_takeover = true,
        .server_max_window_bits = 9,
        .client_max_window_bits = 10,
    } });
    try std.testing.expectEqual(@as(u4, 9), subset.permessage_deflate.?.server_max_window_bits);
    try std.testing.expectEqual(@as(u4, 10), subset.permessage_deflate.?.client_max_window_bits);
    try std.testing.expect(!subset.permessage_deflate.?.client_no_context_takeover);

    try std.testing.expectError(
        error.InvalidHttpRequest,
        client_negotiated(offer, .{ .permessage_deflate = .{
            .server_max_window_bits = 12,
        } }),
    );
    const no_flags_offer = handshake.Extensions{ .permessage_deflate = .{
        .server_max_window_bits = 10,
    } };
    // RFC 7692 7.1.1.2: client_no_context_takeover may be included even when
    // the offer omitted it; the requested server window still must be echoed.
    const unsolicited_client_flag = try client_negotiated(no_flags_offer, .{ .permessage_deflate = .{
        .server_max_window_bits = 10,
        .client_no_context_takeover = true,
    } });
    try std.testing.expect(unsolicited_client_flag.permessage_deflate.?.client_no_context_takeover);

    // RFC 7692 7.1.1.1 and 7.1.2.1: unsolicited no-context and server window
    // parameters are allowed on a bare offer.
    const bare_offer = handshake.Extensions{ .permessage_deflate = .{} };
    const unsolicited = try client_negotiated(bare_offer, .{ .permessage_deflate = .{
        .server_no_context_takeover = true,
        .client_no_context_takeover = true,
        .server_max_window_bits = 9,
    } });
    try std.testing.expect(unsolicited.permessage_deflate.?.server_no_context_takeover);
    try std.testing.expect(unsolicited.permessage_deflate.?.client_no_context_takeover);
    try std.testing.expectEqual(@as(u4, 9), unsolicited.permessage_deflate.?.server_max_window_bits);

    // RFC 7692 7.1.1.1 and 7.1.2.1: a requested server flag or window cannot
    // be silently dropped by the response.
    try std.testing.expectError(
        error.InvalidHttpRequest,
        client_negotiated(
            .{ .permessage_deflate = .{ .server_no_context_takeover = true } },
            .{ .permessage_deflate = .{} },
        ),
    );
    try std.testing.expectError(
        error.InvalidHttpRequest,
        client_negotiated(
            .{ .permessage_deflate = .{ .server_max_window_bits = 10 } },
            .{ .permessage_deflate = .{} },
        ),
    );
}

fn build_response_head(buffer: []u8, extension_lines: []const u8) ![]const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    try writer.writeAll(
        "HTTP/1.1 101 Switching Protocols\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n",
    );
    try writer.writeAll(extension_lines);
    try writer.writeAll("\r\n");
    return writer.buffered();
}

test "Handshake: parses boundary window bits and quoted values" {
    const low = try handshake.parse_extensions(
        "permessage-deflate; server_max_window_bits=8; client_max_window_bits=8",
    );
    try std.testing.expectEqual(@as(u4, 8), low.permessage_deflate.?.server_max_window_bits);
    try std.testing.expectEqual(@as(u4, 8), low.permessage_deflate.?.client_max_window_bits);

    const high = try handshake.parse_extensions(
        "permessage-deflate; server_max_window_bits=15; client_max_window_bits=15",
    );
    try std.testing.expectEqual(@as(u4, 15), high.permessage_deflate.?.server_max_window_bits);
    try std.testing.expectEqual(@as(u4, 15), high.permessage_deflate.?.client_max_window_bits);

    const quoted = try handshake.parse_extensions(
        "permessage-deflate; server_max_window_bits=\"12\"; client_max_window_bits=\"9\"",
    );
    try std.testing.expectEqual(@as(u4, 12), quoted.permessage_deflate.?.server_max_window_bits);
    try std.testing.expectEqual(@as(u4, 9), quoted.permessage_deflate.?.client_max_window_bits);

    const out_of_range = [_][]const u8{
        "permessage-deflate; server_max_window_bits=7",
        "permessage-deflate; server_max_window_bits=16",
        "permessage-deflate; client_max_window_bits=7",
        "permessage-deflate; client_max_window_bits=16",
        "permessage-deflate; server_max_window_bits=\"\"",
        "permessage-deflate; server_max_window_bits=\"16\"",
    };
    for (out_of_range) |value| {
        try std.testing.expectError(error.InvalidHttpRequest, handshake.parse_extensions(value));
    }
}

test "Handshake: no-context flags default off and survive selection limits" {
    const bare = try handshake.parse_extensions("permessage-deflate");
    try std.testing.expect(!bare.permessage_deflate.?.server_no_context_takeover);
    try std.testing.expect(!bare.permessage_deflate.?.client_no_context_takeover);

    // Default limits allow every flag, but selection returns only flags the
    // client offered.
    const selected_bare = try handshake.select_permessage_deflate(bare, .{});
    try std.testing.expect(!selected_bare.permessage_deflate.?.server_no_context_takeover);
    try std.testing.expect(!selected_bare.permessage_deflate.?.client_no_context_takeover);

    const flagged = try handshake.parse_extensions(
        "permessage-deflate; server_no_context_takeover; client_no_context_takeover",
    );
    const selected_flagged = try handshake.select_permessage_deflate(flagged, .{});
    try std.testing.expect(selected_flagged.permessage_deflate.?.server_no_context_takeover);
    try std.testing.expect(selected_flagged.permessage_deflate.?.client_no_context_takeover);

    const declined = try handshake.select_permessage_deflate(flagged, .{
        .server_no_context_takeover = false,
        .client_no_context_takeover = false,
    });
    try std.testing.expect(!declined.permessage_deflate.?.server_no_context_takeover);
    try std.testing.expect(!declined.permessage_deflate.?.client_no_context_takeover);
}

test "Handshake: rejects duplicate no-context and window parameters" {
    const malformed = [_][]const u8{
        "permessage-deflate; server_no_context_takeover; server_no_context_takeover",
        "permessage-deflate; client_no_context_takeover; client_no_context_takeover",
        "permessage-deflate; client_no_context_takeover=1",
        "permessage-deflate; client_max_window_bits=10; client_max_window_bits=11",
        "permessage-deflate; server_max_window_bits=10; server_max_window_bits=10",
    };
    for (malformed) |value| {
        try std.testing.expectError(error.InvalidHttpRequest, handshake.parse_extensions(value));
    }
}

test "Handshake: write_extensions validates constructed window bits" {
    var buffer: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try handshake.write_extensions(&writer, .{ .permessage_deflate = .{
        .server_max_window_bits = 8,
        .client_max_window_bits = 8,
    } });
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "server_max_window_bits=8") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "client_max_window_bits=8") != null);

    var high_buffer: [128]u8 = undefined;
    var high_writer = std.Io.Writer.fixed(&high_buffer);
    try handshake.write_extensions(&high_writer, .{ .permessage_deflate = .{
        .server_max_window_bits = 15,
        .client_max_window_bits = 15,
    } });

    const invalid = [_]handshake.PerMessageDeflate{
        .{ .server_max_window_bits = 7 },
        .{ .client_max_window_bits = 7 },
    };
    for (invalid) |pmd| {
        var small_buffer: [128]u8 = undefined;
        var small_writer = std.Io.Writer.fixed(&small_buffer);
        try std.testing.expectError(
            error.InvalidHttpRequest,
            handshake.write_extensions(&small_writer, .{ .permessage_deflate = pmd }),
        );
    }
}

test "Handshake: extension limits validate at eight and fifteen" {
    const offer = try handshake.parse_extensions(
        "permessage-deflate; server_max_window_bits=8; client_max_window_bits=8",
    );
    const selected = try handshake.select_permessage_deflate(offer, .{
        .server_max_window_bits = 8,
        .client_max_window_bits = 8,
    });
    try std.testing.expectEqual(@as(u4, 8), selected.permessage_deflate.?.server_max_window_bits);
    try std.testing.expectEqual(@as(u4, 8), selected.permessage_deflate.?.client_max_window_bits);

    const wide = try handshake.parse_extensions(
        "permessage-deflate; server_max_window_bits=15; client_max_window_bits=15",
    );
    const selected_wide = try handshake.select_permessage_deflate(wide, .{
        .server_max_window_bits = 15,
        .client_max_window_bits = 15,
    });
    try std.testing.expectEqual(@as(u4, 15), selected_wide.permessage_deflate.?.server_max_window_bits);

    try std.testing.expectError(error.InvalidHttpRequest, handshake.select_permessage_deflate(offer, .{
        .server_max_window_bits = 7,
    }));
    try std.testing.expectError(error.InvalidHttpRequest, handshake.select_permessage_deflate(offer, .{
        .client_max_window_bits = 7,
    }));
}

test "Handshake: accepts equal response windows and unoffered server parameters" {
    const offer_both = handshake.Extensions{ .permessage_deflate = .{
        .server_max_window_bits = 10,
        .client_max_window_bits = 10,
        .server_no_context_takeover = true,
    } };
    const equal = try client_negotiated(offer_both, .{ .permessage_deflate = .{
        .server_max_window_bits = 10,
        .client_max_window_bits = 10,
        .server_no_context_takeover = true,
    } });
    try std.testing.expectEqual(@as(u4, 10), equal.permessage_deflate.?.server_max_window_bits);
    try std.testing.expectEqual(@as(u4, 10), equal.permessage_deflate.?.client_max_window_bits);
    try std.testing.expect(equal.permessage_deflate.?.server_no_context_takeover);

    const bare = handshake.Extensions{ .permessage_deflate = .{} };
    const no_context = try client_negotiated(bare, .{ .permessage_deflate = .{
        .server_no_context_takeover = true,
        .client_no_context_takeover = true,
    } });
    try std.testing.expect(no_context.permessage_deflate.?.server_no_context_takeover);
    try std.testing.expect(no_context.permessage_deflate.?.client_no_context_takeover);

    // RFC 7692 7.1.2.1: the server may add a window even when not offered.
    const only_client = handshake.Extensions{ .permessage_deflate = .{ .client_max_window_bits = 10 } };
    const unsolicited_server_window = try client_negotiated(only_client, .{ .permessage_deflate = .{
        .server_max_window_bits = 9,
    } });
    try std.testing.expectEqual(@as(u4, 9), unsolicited_server_window.permessage_deflate.?.server_max_window_bits);

    // RFC 7692 7.1.2.2: client_max_window_bits must not appear unless offered.
    const only_server = handshake.Extensions{ .permessage_deflate = .{ .server_max_window_bits = 10 } };
    try std.testing.expectError(
        error.InvalidHttpRequest,
        client_negotiated(only_server, .{ .permessage_deflate = .{ .client_max_window_bits = 9 } }),
    );

    try std.testing.expectError(
        error.InvalidHttpRequest,
        client_negotiated(offer_both, .{ .permessage_deflate = .{ .server_max_window_bits = 11 } }),
    );
    try std.testing.expectError(
        error.InvalidHttpRequest,
        client_negotiated(offer_both, .{ .permessage_deflate = .{ .client_max_window_bits = 11 } }),
    );
}

test "Handshake: accepts exactly four extension offers and rejects five" {
    const four = try handshake.parse_extension_offers(
        "permessage-deflate, permessage-deflate, permessage-deflate, permessage-deflate",
    );
    try std.testing.expectEqual(@as(usize, 4), four.count);
    try std.testing.expectError(
        error.InvalidHttpRequest,
        handshake.parse_extension_offers(
            "permessage-deflate, permessage-deflate, permessage-deflate, permessage-deflate, permessage-deflate",
        ),
    );

    var buffer: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writer.writeAll(
        "GET /chat HTTP/1.1\r\n" ++
            "Host: server.example.com\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
            "Sec-WebSocket-Version: 13\r\n",
    );
    for (0..handshake.max_permessage_deflate_offers) |_| {
        try writer.writeAll("Sec-WebSocket-Extensions: permessage-deflate\r\n");
    }
    try writer.writeAll("\r\n");
    const request = try handshake.validate_request(writer.buffered());
    try std.testing.expectEqual(@as(usize, 4), request.offers.count);
}

test "Handshake: validate_request rejects a fifth offer and malformed offers" {
    var buffer: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writer.writeAll(
        "GET /chat HTTP/1.1\r\n" ++
            "Host: server.example.com\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
            "Sec-WebSocket-Version: 13\r\n",
    );
    for (0..handshake.max_permessage_deflate_offers + 1) |_| {
        try writer.writeAll("Sec-WebSocket-Extensions: permessage-deflate\r\n");
    }
    try writer.writeAll("\r\n");
    try std.testing.expectError(error.InvalidHttpRequest, handshake.validate_request(writer.buffered()));

    var malformed_buffer: [1024]u8 = undefined;
    var malformed_writer = std.Io.Writer.fixed(&malformed_buffer);
    try malformed_writer.writeAll(
        "GET /chat HTTP/1.1\r\n" ++
            "Host: server.example.com\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
            "Sec-WebSocket-Version: 13\r\n" ++
            "Sec-WebSocket-Extensions: permessage-deflate; server_max_window_bits=7\r\n\r\n",
    );
    try std.testing.expectError(
        error.InvalidHttpRequest,
        handshake.validate_request(malformed_writer.buffered()),
    );
}

test "Handshake: verify rejects malformed and duplicate response extension headers" {
    const offer = handshake.Extensions{ .permessage_deflate = .{} };
    var status: u16 = 0;

    var malformed_buffer: [512]u8 = undefined;
    const malformed = try build_response_head(
        &malformed_buffer,
        "Sec-WebSocket-Extensions: x-unknown\r\n",
    );
    try std.testing.expectError(
        error.InvalidHttpRequest,
        handshake.verify_with_extensions(malformed, support.handshake_sample_accept, offer, &status),
    );

    var duplicate_buffer: [512]u8 = undefined;
    const duplicate = try build_response_head(
        &duplicate_buffer,
        "Sec-WebSocket-Extensions: permessage-deflate\r\n" ++
            "Sec-WebSocket-Extensions: permessage-deflate\r\n",
    );
    try std.testing.expectError(
        error.InvalidHttpRequest,
        handshake.verify_with_extensions(duplicate, support.handshake_sample_accept, offer, &status),
    );
}
