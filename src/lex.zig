// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Fifrok
//
// Lexer helpers derived from fast_obj Version 1.3, MIT License,
// Copyright (c) 2018-2021 Richard Knight (full text in root.zig).
//
//! Character predicates, skip functions and int/float parsers.

const std = @import("std");
const builtin = @import("builtin");

/// Maximum supported power when parsing a float (MAX_POWER in fast_obj).
const maxPower = 20;

/// 10^0 .. 10^19, matching fast_obj's POWER_10_POS.
/// Generated at comptime. Repeated multiplication is exact for every
/// entry because 10^n = 2^n * 5^n and 5^n < 2^53 for n <= 19.
const power10Pos: [maxPower]f64 = blk: {
    var table: [maxPower]f64 = undefined;
    table[0] = 1.0;
    for (1..maxPower) |i| table[i] = table[i - 1] * 10.0;
    break :blk table;
};

/// 10^0 .. 10^-19, matching fast_obj's POWER_10_NEG.
/// Each entry is one division of an exact power, with a single rounding
/// of the real value.
const power10Neg: [maxPower]f64 = blk: {
    var table: [maxPower]f64 = undefined;
    for (0..maxPower) |i| table[i] = 1.0 / power10Pos[i];
    break :blk table;
};

pub inline fn isWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r';
}

pub inline fn isNewline(c: u8) bool {
    return c == '\n';
}

inline fn isDigit(c: u8) bool {
    return std.ascii.isDigit(c);
}

inline fn isExponent(c: u8) bool {
    return c == 'e' or c == 'E';
}

/// Scans to the end of the current line, then trims trailing whitespace.
pub inline fn skipName(ptr: [*]const u8) [*]const u8 {
    var p = ptr;

    while (!isNewline(p[0])) p += 1;

    const len: usize = @intFromPtr(p) - @intFromPtr(ptr);
    var i = len;
    while (i > 0 and isWhitespace(ptr[i - 1])) i -= 1;

    return ptr + i;
}

pub inline fn skipWhitespace(ptr: [*]const u8) [*]const u8 {
    var p = ptr;

    while (isWhitespace(p[0])) p += 1;

    return p;
}

/// Returns a pointer one past the next newline (fast_obj's skip_line
/// increments the pointer while testing, which consumes a pointer sitting
/// on the newline too). Input must end in a newline.
pub inline fn skipLine(ptr: [*]const u8) [*]const u8 {
    var p = ptr;

    while (!isNewline(p[0])) p += 1;

    return p + 1;
}

/// Bytes that end in `\n`, owned only when the input needed padding.
pub const Terminated = struct {
    buf: []const u8,

    /// Set when `buf` is the padded copy made by `terminated`.
    owned: ?[]u8 = null,

    /// Frees the padded copy, if any.
    pub fn deinit(self: *Terminated, gpa: std.mem.Allocator) void {
        if (self.owned) |bytes| gpa.free(bytes);
        self.* = .{ .buf = &.{} };
    }
};

/// Treats `bytes` as ending in a newline. The scanners rely on the
/// terminator. Returns a copy with `\n` appended when it's missing
/// (fast_obj allocates `n + 1` and does the same). Borrows the input as is
/// when it already ends in `\n`.
pub fn terminated(gpa: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error!Terminated {
    if (std.mem.endsWith(u8, bytes, "\n")) return .{ .buf = bytes };

    const padded = try gpa.alloc(u8, bytes.len + 1);
    @memcpy(padded[0..bytes.len], bytes);
    padded[bytes.len] = '\n';

    return .{ .buf = padded, .owned = padded };
}

/// Exact port of fast_obj's parse_int. Handles no leading '+', skips no
/// whitespace, and has no overflow guard. Reads digits only. Arithmetic
/// wraps like the C loop would on typical compilers, instead of
/// triggering Zig's safety checks (C signed overflow is UB).
pub inline fn parseInt(ptr: [*]const u8, val: *i32) [*]const u8 {
    var p = ptr;

    var sign: i32 = 1;
    if (p[0] == '-') {
        sign = -1;
        p += 1;
    }

    var num: i32 = 0;
    while (isDigit(p[0])) : (p += 1) {
        const digit: i32 = @intCast(p[0] - '0');
        num = num *% 10 +% digit;
    }

    val.* = sign *% num;

    return p;
}

/// Exact port of fast_obj's parse_float. Accumulates up to 15 integer
/// and fraction digits in u64, where both stay exact in f64, and defers
/// to `parseFloatSlow` for longer runs. The exponent and narrowing cast
/// match fast_obj. Never fails. Garbage input yields 0.0.
///
/// An exponent >= maxPower multiplies by 0.0 for both signs.
inline fn parseFloatFast(ptr: [*]const u8, val: *f32) [*]const u8 {
    var p = skipWhitespace(ptr);

    var sign: f64 = 1.0;
    if (p[0] == '-') {
        sign = -1.0;
        p += 1;
    } else if (p[0] == '+') {
        p += 1;
    }

    var int_value: u64 = 0;
    var int_digits: usize = 0;
    while (int_digits < 15 and isDigit(p[0])) : (p += 1) {
        int_value = int_value * 10 + @as(u64, @intCast(p[0] - '0'));
        int_digits += 1;
    }
    if (isDigit(p[0])) return @call(.never_inline, parseFloatSlow, .{ ptr, val });

    if (p[0] == '.') p += 1;

    var frac_value: u64 = 0;
    var frac_digits: usize = 0;
    while (frac_digits < 15 and isDigit(p[0])) : (p += 1) {
        frac_value = frac_value * 10 + @as(u64, @intCast(p[0] - '0'));
        frac_digits += 1;
    }
    if (isDigit(p[0])) return @call(.never_inline, parseFloatSlow, .{ ptr, val });

    var num: f64 = @floatFromInt(int_value);
    const fra: f64 = @floatFromInt(frac_value);
    num += fra / power10Pos[frac_digits];

    if (isExponent(p[0])) {
        p += 1;

        var powers: *const [maxPower]f64 = &power10Pos;
        if (p[0] == '+') {
            p += 1;
        } else if (p[0] == '-') {
            p += 1;
            powers = &power10Neg;
        }

        // C accumulates into unsigned int, which makes wraparound on
        // absurdly long exponent digit runs defined behavior there and here.
        var eval: u32 = 0;
        while (isDigit(p[0])) : (p += 1) {
            const digit: u32 = @intCast(p[0] - '0');
            eval = eval *% 10 +% digit;
        }

        num *= if (eval >= maxPower) 0.0 else powers[eval];
    }

    val.* = @floatCast(sign * num);

    return p;
}

/// Slow path for long digit runs outside the exact-integer fast path.
fn parseFloatSlow(ptr: [*]const u8, val: *f32) [*]const u8 {
    var p = skipWhitespace(ptr);

    var sign: f64 = 1.0;
    if (p[0] == '-') {
        sign = -1.0;
        p += 1;
    } else if (p[0] == '+') {
        p += 1;
    }

    var num: f64 = 0.0;
    while (isDigit(p[0])) : (p += 1) {
        const digit: f64 = @floatFromInt(p[0] - '0');
        num = 10.0 * num + digit;
    }

    if (p[0] == '.') p += 1;

    var fra: f64 = 0.0;
    var div: f64 = 1.0;
    while (isDigit(p[0])) : (p += 1) {
        const digit: f64 = @floatFromInt(p[0] - '0');
        fra = 10.0 * fra + digit;
        div *= 10.0;
    }

    num += fra / div;

    if (isExponent(p[0])) {
        p += 1;

        var powers: *const [maxPower]f64 = &power10Pos;
        if (p[0] == '+') {
            p += 1;
        } else if (p[0] == '-') {
            p += 1;
            powers = &power10Neg;
        }

        // C accumulates into unsigned int, which makes wraparound on
        // absurdly long exponent digit runs defined behavior there and here.
        var eval: u32 = 0;
        while (isDigit(p[0])) : (p += 1) {
            const digit: u32 = @intCast(p[0] - '0');
            eval = eval *% 10 +% digit;
        }

        num *= if (eval >= maxPower) 0.0 else powers[eval];
    }

    val.* = @floatCast(sign * num);

    return p;
}

pub inline fn parseFloat(ptr: [*]const u8, val: *f32) [*]const u8 {
    return parseFloatFast(ptr, val);
}

/// Out-of-line MTL entry point. Keeps the float fast path from being
/// copied into every MTL opcode branch.
pub fn parseFloatMtl(ptr: [*]const u8, val: *f32) [*]const u8 {
    return parseFloatFast(ptr, val);
}

/// Copies half open range [s, e) into a fresh slice owned by the
/// allocator (fast_obj's string_copy). C returns NULL on allocation
/// failure and carries on with a null name. Here the error propagates
/// instead.
pub fn stringCopy(gpa: std.mem.Allocator, s: [*]const u8, e: [*]const u8) std.mem.Allocator.Error![]const u8 {
    const len: usize = @intFromPtr(e) - @intFromPtr(s);
    if (len == 0) return "";
    const copy = try gpa.alloc(u8, len);
    @memcpy(copy, s[0..len]);
    return copy;
}

/// True when the owned string `a` matches the byte range [s, e)
/// (fast_obj's string_equal).
pub fn stringEqual(a: []const u8, s: [*]const u8, e: [*]const u8) bool {
    const len: usize = @intFromPtr(e) - @intFromPtr(s);
    if (a.len != len) return false;
    return std.mem.eql(u8, a, s[0..len]);
}

/// Platform path separators, mirroring fast_obj's FAST_OBJ_SEPARATOR /
/// FAST_OBJ_OTHER_SEP pair (native first, the alternate to rewrite second).
pub const separator: u8 = if (builtin.os.tag == .windows) '\\' else '/';
const other_separator: u8 = if (builtin.os.tag == .windows) '/' else '\\';

/// Joins the optional base path with byte range [s, e)
/// (fast_obj's string_concat, where a null base means only the range).
pub fn stringConcat(
    gpa: std.mem.Allocator,
    base: ?[]const u8,
    s: [*]const u8,
    e: [*]const u8,
) std.mem.Allocator.Error![]u8 {
    const base_len: usize = if (base) |b| b.len else 0;
    const len: usize = @intFromPtr(e) - @intFromPtr(s);

    const joined = try gpa.alloc(u8, base_len + len);
    if (base) |b| @memcpy(joined[0..base_len], b);
    @memcpy(joined[base_len..], s[0..len]);

    return joined;
}

/// Rewrites the alternate path separator to the native one in place
/// (fast_obj's string_fix_separators).
pub fn stringFixSeparators(s: []u8) void {
    for (s) |*c| {
        if (c.* == other_separator) c.* = separator;
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "power tables match fast_obj's literal values" {
    const pos = [_]f64{
        1.0e0,  1.0e1,  1.0e2,  1.0e3,  1.0e4,  1.0e5,  1.0e6,  1.0e7,  1.0e8,  1.0e9,
        1.0e10, 1.0e11, 1.0e12, 1.0e13, 1.0e14, 1.0e15, 1.0e16, 1.0e17, 1.0e18, 1.0e19,
    };
    const neg = [_]f64{
        1.0e0,   1.0e-1,  1.0e-2,  1.0e-3,  1.0e-4,  1.0e-5,  1.0e-6,  1.0e-7,  1.0e-8,  1.0e-9,
        1.0e-10, 1.0e-11, 1.0e-12, 1.0e-13, 1.0e-14, 1.0e-15, 1.0e-16, 1.0e-17, 1.0e-18, 1.0e-19,
    };

    for (&pos, 0..) |expected, i| {
        try std.testing.expectEqual(expected, power10Pos[i]);
    }
    for (&neg, 0..) |expected, i| {
        try std.testing.expectEqual(expected, power10Neg[i]);
    }
}

test "character predicates" {
    try std.testing.expect(isWhitespace(' '));
    try std.testing.expect(isWhitespace('\t'));
    try std.testing.expect(isWhitespace('\r'));
    try std.testing.expect(!isWhitespace('\n'));
    try std.testing.expect(isNewline('\n'));
    try std.testing.expect(isDigit('0'));
    try std.testing.expect(isDigit('9'));
    try std.testing.expect(!isDigit('/'));
    try std.testing.expect(isExponent('e'));
    try std.testing.expect(isExponent('E'));
    try std.testing.expect(!isExponent('f'));
}

test "skip helpers mirror fast_obj" {
    const ws = "\t\r x";
    try std.testing.expectEqual(
        @as(usize, 3),
        @intFromPtr(skipWhitespace(ws.ptr)) - @intFromPtr(ws.ptr),
    );

    // Trims trailing whitespace, not leading whitespace
    // (callers skip it explicitly, like C's parse_object does).
    const name = "hello world  \nnext";
    try std.testing.expectEqual(
        @as(usize, 11),
        @intFromPtr(skipName(name.ptr)) - @intFromPtr(name.ptr),
    );

    const line = "abc\nnext";
    try std.testing.expectEqual(
        @as(usize, 4),
        @intFromPtr(skipLine(line.ptr)) - @intFromPtr(line.ptr),
    );
}

test "terminated borrows newline-terminated input and pads the rest" {
    const gpa = std.testing.allocator;

    // Borrows input that already ends in `\n`. Pads a missing newline
    // with one allocation that deinit frees.
    var borrowed = try terminated(gpa, "v 1 2 3\n");
    defer borrowed.deinit(gpa);
    try std.testing.expect(borrowed.owned == null);
    try std.testing.expectEqualStrings("v 1 2 3\n", borrowed.buf);

    var padded = try terminated(gpa, "v 1 2 3");
    defer padded.deinit(gpa);
    try std.testing.expect(padded.owned != null);
    try std.testing.expectEqualStrings("v 1 2 3\n", padded.buf);
    try std.testing.expectEqual(@as(usize, 8), padded.buf.len);

    // Empty input gets only the terminator.
    var empty = try terminated(gpa, "");
    defer empty.deinit(gpa);
    try std.testing.expectEqualStrings("\n", empty.buf);
}

test "string helpers mirror fast_obj" {
    const gpa = std.testing.allocator;

    const range = "hero\n";

    const copy = try stringCopy(gpa, range.ptr, range.ptr + 4);
    defer gpa.free(copy);
    try std.testing.expectEqualStrings("hero", copy);

    try std.testing.expect(stringEqual(copy, range.ptr, range.ptr + 4));
    try std.testing.expect(!stringEqual(copy, range.ptr, range.ptr + 3));
    try std.testing.expect(!stringEqual("heroo", range.ptr, range.ptr + 4));

    // empty range copies to a static empty string, which is the "absent"
    // sentinel for names
    const empty = try stringCopy(gpa, range.ptr, range.ptr);
    defer gpa.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    try std.testing.expect(stringEqual(empty, range.ptr, range.ptr));
}

test "string concat and separator fixups mirror fast_obj" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // separator direction differs

    const gpa = std.testing.allocator;

    const range = "tex\\a.png"; // tex\a.png (9 bytes)
    const joined = try stringConcat(gpa, "base/", range.ptr, range.ptr + 9);
    defer gpa.free(joined);
    try std.testing.expectEqualStrings("base/tex\\a.png", joined);

    stringFixSeparators(joined);
    try std.testing.expectEqualStrings("base/tex/a.png", joined);

    // a null base concatenates only the range, like C's string_concat
    const solo = try stringConcat(gpa, null, range.ptr, range.ptr + 9);
    defer gpa.free(solo);
    try std.testing.expectEqualStrings("tex\\a.png", solo);
}

fn parseIntBuf(buf: [:0]const u8) struct { value: i32, consumed: usize } {
    var value: i32 = undefined;
    const end = parseInt(buf.ptr, &value);
    return .{ .value = value, .consumed = @intFromPtr(end) - @intFromPtr(buf.ptr) };
}

test "parseInt mirrors fast_obj's parse_int" {
    const eq = std.testing.expectEqual;

    try eq(@as(i32, 42), parseIntBuf("42,").value);
    try eq(@as(usize, 2), parseIntBuf("42,").consumed);

    try eq(@as(i32, -17), parseIntBuf("-17 ").value);
    try eq(@as(usize, 3), parseIntBuf("-17 ").consumed);

    try eq(@as(i32, 0), parseIntBuf("0").value);

    // fast_obj quirk, '+' isn't handled
    try eq(@as(i32, 0), parseIntBuf("+5").value);
    try eq(@as(usize, 0), parseIntBuf("+5").consumed);

    // No digits after '-' returns -0 == 0
    try eq(@as(i32, 0), parseIntBuf("-").value);
    try eq(@as(usize, 1), parseIntBuf("-").consumed);
}

fn parseFloatBuf(buf: [:0]const u8) struct { value: f32, consumed: usize } {
    var value: f32 = undefined;
    const end = parseFloat(buf.ptr, &value);
    return .{ .value = value, .consumed = @intFromPtr(end) - @intFromPtr(buf.ptr) };
}

test "parseFloat mirrors fast_obj's parse_float" {
    const eq = std.testing.expectEqual;
    const approx = std.testing.expectApproxEqAbs;

    // Exactly representable inputs.
    try eq(@as(f32, 1.5), parseFloatBuf("1.5\n").value);
    try eq(@as(usize, 3), parseFloatBuf("1.5\n").consumed);
    try eq(@as(f32, 42.0), parseFloatBuf("42\n").value);
    try eq(@as(f32, 0.5), parseFloatBuf(".5\n").value);
    try eq(@as(f32, 1.0), parseFloatBuf("1.\n").value);
    try eq(@as(f32, 0.75), parseFloatBuf("+0.75\n").value);
    try eq(@as(f32, -2500.0), parseFloatBuf("-2.5e3\n").value);
    try eq(@as(f32, -17.0), parseFloatBuf("  -17\n").value);

    // Garbage and empty input give 0.0
    try eq(@as(f32, 0.0), parseFloatBuf("abc\n").value);
    try eq(@as(usize, 0), parseFloatBuf("abc\n").consumed);
    try eq(@as(f32, 0.0), parseFloatBuf("\n").value);

    // Exponents with and without an explicit sign.
    try eq(@as(f32, 100.0), parseFloatBuf("1e2\n").value);
    try eq(@as(f32, 10.0), parseFloatBuf("1E+1\n").value);
    try approx(@as(f32, 1.0e-2), parseFloatBuf("1e-2\n").value, 1e-9);
    try approx(@as(f32, 1.0e-5), parseFloatBuf("0.00001\n").value, 1e-9);

    // fast_obj quirk, 'e' with no digits leaves the value at 1.0
    // (exponent 0 -> powers[0] == 1.0).
    try eq(@as(f32, 1.0), parseFloatBuf("1e\n").value);

    // fast_obj quirk, exponent >= MAX_POWER multiplies by 0.0 for
    // both signs, tiny values like 1e-99 become 0.0
    try eq(@as(f32, 0.0), parseFloatBuf("1e20\n").value);
    try eq(@as(f32, 0.0), parseFloatBuf("1e99\n").value);
    try eq(@as(f32, 0.0), parseFloatBuf("1e-99\n").value);
    try eq(@as(f32, -0.0), parseFloatBuf("-1e20\n").value);
}
