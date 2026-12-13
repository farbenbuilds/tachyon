const tachyon = @import("tachyon");

// Force extraction of this Zig consumer even if the executable defines the C ABI.
export fn consumer_is_control(opcode: u8) bool {
    return tachyon.is_control(tachyon.opcode_from_u8(opcode) catch return false);
}
