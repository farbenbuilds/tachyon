const tachyon = @import("tachyon");

extern fn consumer_is_control(opcode: u8) bool;
extern fn tachyon_abi_version() u32;

pub fn main() !void {
    if (!consumer_is_control(tachyon.opcode_to_u8(.ping))) return error.InvalidOpcode;
    if (tachyon_abi_version() != 1) return error.InvalidAbi;
}
