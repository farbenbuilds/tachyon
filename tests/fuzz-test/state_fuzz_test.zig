const std = @import("std");
const tachyon = @import("tachyon");

const support = @import("support");

const fragment = tachyon.fragment;
const stream = tachyon.stream;
const Frame = tachyon.Frame;
const OpCode = tachyon.OpCode;

const max_frames = 8;
const max_payload = 64;
const message_capacity = 256;
const model_function_count = 6;

const FuzzFrame = struct {
    opcode: OpCode,
    fin: bool,
    rsv1: bool,
    payload: []u8,
};

test "Fragments: fuzz ordering against a reference model" {
    try std.testing.fuzz({}, fuzz_fragments, .{
        .corpus = &.{
            support.fuzz_seed(&.{
                .{ .index = 1 },
                .{ .index = 0 },
                .{ .flag = true },
                .{ .flag = false },
                .{ .slice = "hello" },
            }),
            support.fuzz_seed(&.{
                .{ .index = 2 },
                .{ .index = 0 },
                .{ .flag = false },
                .{ .flag = false },
                .{ .slice = "he" },
                .{ .index = 2 },
                .{ .flag = true },
                .{ .flag = false },
                .{ .slice = "llo" },
            }),
            support.fuzz_seed(&.{
                .{ .index = 1 },
                .{ .index = 2 },
                .{ .flag = true },
                .{ .flag = false },
                .{ .slice = "x" },
            }),
            support.fuzz_seed(&.{
                .{ .index = 2 },
                .{ .index = 0 },
                .{ .flag = false },
                .{ .flag = false },
                .{ .slice = "ab" },
                .{ .index = 0 },
                .{ .flag = true },
                .{ .flag = false },
                .{ .slice = "cd" },
            }),
            support.fuzz_seed(&.{
                .{ .index = 2 },
                .{ .index = 0 },
                .{ .flag = false },
                .{ .flag = false },
                .{ .slice = "ab" },
                .{ .index = 2 },
                .{ .flag = true },
                .{ .flag = true },
                .{ .slice = "cd" },
            }),
            support.fuzz_seed(&.{
                .{ .index = 3 },
                .{ .index = 0 },
                .{ .flag = false },
                .{ .flag = false },
                .{ .slice = "he" },
                .{ .index = 3 },
                .{ .flag = true },
                .{ .flag = false },
                .{ .slice = "!" },
                .{ .index = 2 },
                .{ .flag = true },
                .{ .flag = false },
                .{ .slice = "llo" },
            }),
            support.fuzz_seed(&.{
                .{ .index = 1 },
                .{ .index = 5 },
                .{ .flag = true },
                .{ .flag = false },
                .{ .slice = "" },
            }),
            support.fuzz_seed(&.{
                .{ .index = 8 },
                .{ .index = 0 },
                .{ .flag = false },
                .{ .flag = false },
                .{ .slice = "aa" },
                .{ .index = 2 },
                .{ .flag = false },
                .{ .flag = false },
                .{ .slice = "b" },
                .{ .index = 2 },
                .{ .flag = false },
                .{ .flag = false },
                .{ .slice = "c" },
                .{ .index = 2 },
                .{ .flag = false },
                .{ .flag = false },
                .{ .slice = "d" },
                .{ .index = 2 },
                .{ .flag = false },
                .{ .flag = false },
                .{ .slice = "e" },
                .{ .index = 2 },
                .{ .flag = false },
                .{ .flag = false },
                .{ .slice = "f" },
                .{ .index = 2 },
                .{ .flag = false },
                .{ .flag = false },
                .{ .slice = "g" },
                .{ .index = 2 },
                .{ .flag = true },
                .{ .flag = false },
                .{ .slice = "h" },
            }),
            support.fuzz_seed(&.{
                .{ .index = 4 },
                .{ .index = 0 },
                .{ .flag = false },
                .{ .flag = false },
                .{ .slice = "he" },
                .{ .index = 3 },
                .{ .flag = true },
                .{ .flag = false },
                .{ .slice = "p" },
                .{ .index = 4 },
                .{ .flag = true },
                .{ .flag = false },
                .{ .slice = "q" },
                .{ .index = 2 },
                .{ .flag = true },
                .{ .flag = false },
                .{ .slice = "llo" },
            }),
            support.fuzz_seed(&.{
                .{ .index = 2 },
                .{ .index = 0 },
                .{ .flag = false },
                .{ .flag = true },
                .{ .slice = "x" },
                .{ .index = 2 },
                .{ .flag = true },
                .{ .flag = true },
                .{ .slice = "y" },
            }),
            support.fuzz_seed(&.{
                .{ .index = 2 },
                .{ .index = 0 },
                .{ .flag = false },
                .{ .flag = true },
                .{ .slice = "x" },
                .{ .index = 2 },
                .{ .flag = true },
                .{ .flag = false },
                .{ .slice = "y" },
            }),
            support.fuzz_seed(&.{
                .{ .index = 1 },
                .{ .index = 0 },
                .{ .flag = true },
                .{ .flag = true },
                .{ .slice = "abc" },
            }),
            support.fuzz_seed(&.{
                .{ .index = 3 },
                .{ .index = 0 },
                .{ .flag = false },
                .{ .flag = false },
                .{ .slice = "" },
                .{ .index = 2 },
                .{ .flag = false },
                .{ .flag = false },
                .{ .slice = "" },
                .{ .index = 2 },
                .{ .flag = true },
                .{ .flag = false },
                .{ .slice = "" },
            }),
            support.fuzz_seed(&.{
                .{ .index = 3 },
                .{ .index = 0 },
                .{ .flag = false },
                .{ .flag = true },
                .{ .slice = "he" },
                .{ .index = 3 },
                .{ .flag = true },
                .{ .flag = false },
                .{ .slice = "p" },
                .{ .index = 2 },
                .{ .flag = true },
                .{ .flag = false },
                .{ .slice = "llo" },
            }),
            support.fuzz_seed(&.{.{ .index = 0 }}),
        },
    });
}

fn fuzz_fragments(_: void, smith: *std.testing.Smith) !void {
    var frames: [max_frames]FuzzFrame = undefined;
    var payload_storage: [max_frames][max_payload]u8 = undefined;
    const frame_count = smith.index(max_frames + 1);

    for (frames[0..frame_count], 0..) |*frame, index| {
        const opcode = opcode_from_index(smith.index(model_function_count)) orelse return error.TestUnexpectedResult;
        const fin = smith.boolWeighted(1, 1);
        const rsv1 = smith.boolWeighted(1, 1);
        const payload_len = smith.slice(&payload_storage[index]);
        const payload = payload_storage[index][0..payload_len];
        for (payload) |*byte| byte.* = 'a' + byte.* % 26;
        frame.* = .{ .opcode = opcode, .fin = fin, .rsv1 = rsv1, .payload = payload };
    }

    try check_accumulator(frames[0..frame_count]);
    try check_reader_state(frames[0..frame_count]);
}

fn opcode_from_index(index: usize) ?OpCode {
    return switch (index) {
        0 => .text,
        1 => .binary,
        2 => .continuation,
        3 => .ping,
        4 => .pong,
        5 => .close,
        else => null,
    };
}

const Expected = struct {
    opcode: OpCode,
    rsv1: bool,
    payload: []const u8,
};

const Model = struct {
    buffer: [message_capacity]u8 = undefined,
    opcode: ?OpCode = null,
    compressed: bool = false,
    len: usize = 0,

    fn reset(self: *Model) void {
        self.opcode = null;
        self.compressed = false;
        self.len = 0;
    }
};

fn check_accumulator(frames: []const FuzzFrame) !void {
    var buffer: [message_capacity]u8 = undefined;
    var accumulator = fragment.Fragments.init(&buffer);
    var model: Model = .{};

    for (frames) |fuzz_frame| {
        const incoming = Frame.init_rsv1(fuzz_frame.fin, fuzz_frame.opcode, fuzz_frame.rsv1, null, fuzz_frame.payload);
        const expected = model_accumulate(&model, incoming);
        const actual = accumulator.accumulate(incoming);

        if (expected) |value| {
            const delivered = actual catch |err| {
                std.debug.print("unexpected accumulator error {s}\n", .{@errorName(err)});
                return err;
            };
            if (value) |want| {
                const completed = delivered orelse return error.TestUnexpectedResult;
                try std.testing.expectEqual(want.opcode, completed.opcode);
                try std.testing.expectEqual(want.rsv1, completed.rsv1);
                try std.testing.expectEqual(want.payload.len, completed.payload.len);
                try std.testing.expectEqualSlices(u8, want.payload, completed.payload);
            } else {
                try std.testing.expect(delivered == null);
            }
        } else |want_error| {
            try std.testing.expectError(want_error, actual);
        }
    }
}

fn model_accumulate(model: *Model, incoming: Frame) !?Expected {
    switch (incoming.opcode) {
        .text, .binary => {
            if (model.opcode != null) return error.InvalidFragment;
            if (incoming.fin) {
                return Expected{ .opcode = incoming.opcode, .rsv1 = incoming.rsv1, .payload = incoming.payload };
            }
            if (incoming.payload.len > model.buffer.len) return error.BufferTooShort;
            @memcpy(model.buffer[0..incoming.payload.len], incoming.payload);
            model.opcode = incoming.opcode;
            model.compressed = incoming.rsv1;
            model.len = incoming.payload.len;
            return null;
        },
        .continuation => {
            const opcode = model.opcode orelse return error.InvalidContinuationFrame;
            if (incoming.rsv1) return error.ProtocolError;
            const new_len = std.math.add(usize, model.len, incoming.payload.len) catch return error.FrameTooLarge;
            if (new_len > model.buffer.len) return error.BufferTooShort;
            @memcpy(model.buffer[model.len..new_len], incoming.payload);
            model.len = new_len;
            if (!incoming.fin) return null;

            const completed = Expected{
                .opcode = opcode,
                .rsv1 = model.compressed,
                .payload = model.buffer[0..new_len],
            };
            model.reset();
            return completed;
        },
        else => return Expected{ .opcode = incoming.opcode, .rsv1 = incoming.rsv1, .payload = incoming.payload },
    }
}

fn check_reader_state(frames: []const FuzzFrame) !void {
    var state = stream.ReaderState.init();
    var model: Model = .{};

    for (frames) |fuzz_frame| {
        const incoming = Frame.init_rsv1(fuzz_frame.fin, fuzz_frame.opcode, fuzz_frame.rsv1, null, fuzz_frame.payload);
        const expected = model_accept(&model, incoming);
        const actual = state.accept(incoming);

        if (expected) |want| {
            const chunk = actual catch |err| {
                std.debug.print("unexpected reader state error {s}\n", .{@errorName(err)});
                return err;
            };
            try std.testing.expectEqual(want.kind, chunk.kind);
            try std.testing.expectEqual(want.fin, chunk.fin);
            try std.testing.expectEqual(want.rsv1, chunk.rsv1);
            try std.testing.expectEqualSlices(u8, want.payload, chunk.payload);
        } else |want_error| {
            try std.testing.expectError(want_error, actual);
        }
    }
}

const ExpectedChunk = struct {
    kind: stream.MessageKind,
    fin: bool,
    rsv1: bool,
    payload: []const u8,
};

fn model_accept(model: *Model, incoming: Frame) !ExpectedChunk {
    if (incoming.opcode == .continuation and incoming.rsv1) return error.ProtocolError;

    const kind: stream.MessageKind = switch (incoming.opcode) {
        .text, .binary => started: {
            if (model.opcode != null) return error.InvalidFragment;
            break :started if (incoming.opcode == .text) .text else .binary;
        },
        .continuation => switch (model.opcode orelse return error.InvalidContinuationFrame) {
            .text => .text,
            else => .binary,
        },
        else => return error.InvalidFragment,
    };

    const compressed = switch (incoming.opcode) {
        .text, .binary => incoming.rsv1,
        else => model.compressed,
    };
    if (incoming.fin) model.reset() else {
        model.opcode = if (kind == .text) .text else .binary;
        model.compressed = compressed;
    }
    return ExpectedChunk{
        .kind = kind,
        .fin = incoming.fin,
        .rsv1 = incoming.rsv1,
        .payload = incoming.payload,
    };
}
