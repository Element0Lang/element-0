//! Arbitrary-precision exact integers.
//!
//! Exact integers that fit in an i64 are `Value.exact_integer`; anything
//! larger is `Value.bigint`, an immutable heap object. Every operation here
//! returns values in that normalized form, so the rest of the interpreter
//! only needs to handle `.bigint` where an i64 result can overflow.
const std = @import("std");
const core = @import("core.zig");
const Value = core.Value;
const ElzError = core.ElzError;

pub const Managed = std.math.big.int.Managed;
pub const Const = std.math.big.int.Const;
pub const Limb = std.math.big.Limb;

/// True for both exact integer representations.
pub fn isInteger(v: Value) bool {
    return v == .exact_integer or v == .bigint;
}

pub fn constOf(b: *const core.BigInt) Const {
    return .{ .limbs = b.limbs, .positive = b.positive };
}

/// Loads an exact integer value into a fresh big integer.
pub fn fromValue(alloc: std.mem.Allocator, v: Value) ElzError!Managed {
    switch (v) {
        .exact_integer => |i| return Managed.initSet(alloc, i) catch return ElzError.OutOfMemory,
        .bigint => |b| return constOf(b).toManaged(alloc) catch return ElzError.OutOfMemory,
        else => return ElzError.InvalidArgument,
    }
}

/// Converts a big integer to a value, as an `exact_integer` when it fits.
pub fn toValue(alloc: std.mem.Allocator, m: *const Managed) ElzError!Value {
    if (m.fits(i64)) return Value{ .exact_integer = m.toInt(i64) catch unreachable };
    const c = m.toConst();
    const limbs = alloc.dupe(Limb, c.limbs) catch return ElzError.OutOfMemory;
    const b = alloc.create(core.BigInt) catch return ElzError.OutOfMemory;
    b.* = .{ .limbs = limbs, .positive = c.positive };
    return Value{ .bigint = b };
}

pub const Op = enum { add, sub, mul };

/// Exact integer arithmetic on any mix of `exact_integer` and `bigint`.
pub fn arith(alloc: std.mem.Allocator, op: Op, a: Value, b: Value) ElzError!Value {
    var x = try fromValue(alloc, a);
    defer x.deinit();
    var y = try fromValue(alloc, b);
    defer y.deinit();
    var r = Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer r.deinit();
    switch (op) {
        .add => r.add(&x, &y) catch return ElzError.OutOfMemory,
        .sub => r.sub(&x, &y) catch return ElzError.OutOfMemory,
        .mul => r.mul(&x, &y) catch return ElzError.OutOfMemory,
    }
    return toValue(alloc, &r);
}

pub const DivMode = enum { trunc, floor };
pub const DivResult = struct { q: Value, r: Value };

/// Integer division; `b` must not be zero. Returns quotient and remainder.
pub fn divide(alloc: std.mem.Allocator, mode: DivMode, a: Value, b: Value) ElzError!DivResult {
    var x = try fromValue(alloc, a);
    defer x.deinit();
    var y = try fromValue(alloc, b);
    defer y.deinit();
    if (y.eqlZero()) return ElzError.DivisionByZero;
    var q = Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer q.deinit();
    var r = Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer r.deinit();
    switch (mode) {
        .trunc => q.divTrunc(&r, &x, &y) catch return ElzError.OutOfMemory,
        .floor => q.divFloor(&r, &x, &y) catch return ElzError.OutOfMemory,
    }
    return .{ .q = try toValue(alloc, &q), .r = try toValue(alloc, &r) };
}

pub fn negate(alloc: std.mem.Allocator, a: Value) ElzError!Value {
    var x = try fromValue(alloc, a);
    defer x.deinit();
    x.negate();
    return toValue(alloc, &x);
}

pub fn abs(alloc: std.mem.Allocator, a: Value) ElzError!Value {
    var x = try fromValue(alloc, a);
    defer x.deinit();
    x.abs();
    return toValue(alloc, &x);
}

pub fn gcd(alloc: std.mem.Allocator, a: Value, b: Value) ElzError!Value {
    var x = try fromValue(alloc, a);
    defer x.deinit();
    var y = try fromValue(alloc, b);
    defer y.deinit();
    x.abs();
    y.abs();
    if (x.eqlZero()) return toValue(alloc, &y);
    if (y.eqlZero()) return toValue(alloc, &x);
    var r = Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer r.deinit();
    r.gcd(&x, &y) catch return ElzError.OutOfMemory;
    return toValue(alloc, &r);
}

/// `base` to a non-negative integer power.
pub fn pow(alloc: std.mem.Allocator, base: Value, exponent: u32) ElzError!Value {
    var x = try fromValue(alloc, base);
    defer x.deinit();
    var r = Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer r.deinit();
    r.pow(&x, exponent) catch return ElzError.OutOfMemory;
    return toValue(alloc, &r);
}

/// Floor of the square root of a non-negative integer, and the remainder.
pub fn sqrtRem(alloc: std.mem.Allocator, a: Value) ElzError!struct { s: Value, r: Value } {
    var x = try fromValue(alloc, a);
    defer x.deinit();
    if (!x.isPositive() and !x.eqlZero()) return ElzError.InvalidArgument;
    var s = Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer s.deinit();
    s.sqrt(&x) catch return ElzError.OutOfMemory;
    var sq = Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer sq.deinit();
    sq.mul(&s, &s) catch return ElzError.OutOfMemory;
    var rem = Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer rem.deinit();
    rem.sub(&x, &sq) catch return ElzError.OutOfMemory;
    return .{ .s = try toValue(alloc, &s), .r = try toValue(alloc, &rem) };
}

pub fn order(a: Value, b: Value) std.math.Order {
    var abuf: [limbs_per_u64]Limb = undefined;
    var bbuf: [limbs_per_u64]Limb = undefined;
    return constFor(a, &abuf).order(constFor(b, &bbuf));
}

/// Limbs needed to hold an i64 magnitude: one on 64-bit targets, two on
/// 32-bit targets such as wasm32.
const limbs_per_u64 = @sizeOf(u64) / @sizeOf(Limb);

fn constFor(v: Value, buf: *[limbs_per_u64]Limb) Const {
    switch (v) {
        .bigint => |b| return constOf(b),
        .exact_integer => |i| {
            const mag: u64 = if (i < 0) @as(u64, @intCast(-@as(i128, i))) else @intCast(i);
            if (limbs_per_u64 == 1) {
                buf[0] = @intCast(mag);
                return .{ .limbs = buf[0..1], .positive = i >= 0 };
            }
            buf[0] = @truncate(mag);
            buf[1] = @truncate(mag >> 32);
            // `Const` expects no leading zero limb.
            const len: usize = if (buf[1] == 0) 1 else 2;
            return .{ .limbs = buf[0..len], .positive = i >= 0 };
        },
        else => unreachable,
    }
}

pub fn toF64(b: *const core.BigInt) f64 {
    return constOf(b).toFloat(f64, .nearest_even)[0];
}

pub fn isOdd(b: *const core.BigInt) bool {
    return constOf(b).isOdd();
}

pub fn toI128(b: *const core.BigInt) ?i128 {
    return constOf(b).toInt(i128) catch null;
}

pub fn fromI128(alloc: std.mem.Allocator, n: i128) ElzError!Value {
    if (n >= std.math.minInt(i64) and n <= std.math.maxInt(i64)) {
        return Value{ .exact_integer = @intCast(n) };
    }
    var m = Managed.initSet(alloc, n) catch return ElzError.OutOfMemory;
    defer m.deinit();
    return toValue(alloc, &m);
}

/// Converts a finite integral float to an exact integer value.
pub fn fromIntegralFloat(alloc: std.mem.Allocator, f: f64) ElzError!Value {
    if (!std.math.isFinite(f) or @floor(f) != f) return ElzError.InvalidArgument;
    if (@abs(f) < 9.2e18) return Value{ .exact_integer = @intFromFloat(f) };
    // f = mantissa * 2^exponent with an integral 53-bit mantissa.
    const fr = std.math.frexp(@abs(f));
    const mantissa: u64 = @intFromFloat(fr.significand * 9007199254740992.0); // 2^53
    const exponent: i32 = fr.exponent - 53;
    var m = Managed.initSet(alloc, mantissa) catch return ElzError.OutOfMemory;
    defer m.deinit();
    var shifted = Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer shifted.deinit();
    if (exponent >= 0) {
        shifted.shiftLeft(&m, @intCast(exponent)) catch return ElzError.OutOfMemory;
    } else {
        shifted.shiftRight(&m, @intCast(-exponent)) catch return ElzError.OutOfMemory;
    }
    if (f < 0) shifted.negate();
    return toValue(alloc, &shifted);
}

/// Parses digits in `base` (with an optional sign) into an exact integer.
pub fn parse(alloc: std.mem.Allocator, text: []const u8, base: u8) ElzError!Value {
    var m = Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer m.deinit();
    m.setString(base, text) catch return ElzError.InvalidArgument;
    return toValue(alloc, &m);
}

pub fn toString(alloc: std.mem.Allocator, b: *const core.BigInt, base: u8) ElzError![]u8 {
    return constOf(b).toStringAlloc(alloc, base, .lower) catch return ElzError.OutOfMemory;
}

/// Sign of an exact integer: -1, 0, or 1.
pub fn sign(v: Value) i2 {
    return switch (v) {
        .exact_integer => |i| if (i > 0) 1 else if (i < 0) -1 else 0,
        .bigint => |b| if (b.positive) 1 else -1,
        else => unreachable,
    };
}

pub fn isZero(v: Value) bool {
    return switch (v) {
        .exact_integer => |i| i == 0,
        .bigint => false,
        else => unreachable,
    };
}

pub fn isPositive(v: Value) bool {
    return switch (v) {
        .exact_integer => |i| i > 0,
        .bigint => |b| b.positive,
        else => unreachable,
    };
}

pub fn isNegative(v: Value) bool {
    return switch (v) {
        .exact_integer => |i| i < 0,
        .bigint => |b| !b.positive,
        else => unreachable,
    };
}

pub fn isEven(v: Value) bool {
    return switch (v) {
        .exact_integer => |i| @mod(i, 2) == 0,
        .bigint => |b| !isOdd(b),
        else => unreachable,
    };
}

const Top64 = struct {
    bits: u64,
    /// Bit position of the LSB of `bits` relative to the integer's value:
    /// value ~= bits * 2^shift.
    shift: i64,
    positive: bool,
};

fn top64(c: Const) Top64 {
    const limb_bits: usize = @bitSizeOf(Limb);
    var idx = c.limbs.len;
    while (idx > 0 and c.limbs[idx - 1] == 0) idx -= 1;
    if (idx == 0) return .{ .bits = 0, .shift = 0, .positive = true };

    const top_limb = c.limbs[idx - 1];
    const top_len: usize = limb_bits - @clz(top_limb);
    const total_bits: usize = (idx - 1) * limb_bits + top_len;

    if (total_bits <= 64) {
        var acc: u64 = 0;
        var k = idx;
        while (k > 0) {
            k -= 1;
            if (limb_bits < 64) acc <<= @intCast(limb_bits);
            acc |= @as(u64, c.limbs[k]);
        }
        return .{ .bits = acc, .shift = 0, .positive = c.positive };
    }

    // More than 64 bits: take the top 64 bits starting from the top limb.
    var acc: u64 = 0;
    var bits_needed: usize = 64;
    var k = idx;
    var first = true;
    while (k > 0 and bits_needed > 0) {
        k -= 1;
        const limb: u64 = @intCast(c.limbs[k]);
        if (first) {
            first = false;
            if (top_len >= bits_needed) {
                const drop = top_len - bits_needed;
                acc = limb >> @intCast(drop);
                bits_needed = 0;
            } else {
                acc = limb;
                bits_needed -= top_len;
            }
        } else if (limb_bits <= bits_needed) {
            if (comptime limb_bits < 64) {
                acc = (acc << @intCast(limb_bits)) | limb;
            } else {
                unreachable;
            }
            bits_needed -= limb_bits;
        } else {
            const drop = limb_bits - bits_needed;
            acc = (acc << @intCast(bits_needed)) | (limb >> @intCast(drop));
            bits_needed = 0;
        }
    }
    return .{ .bits = acc, .shift = @intCast(total_bits - 64), .positive = c.positive };
}

/// Converts the exact ratio `num / den` (with `den > 0`) to `f64` without
/// overflowing to NaN when both components exceed the float range.
pub fn ratioToF64(num: Value, den: Value) f64 {
    if (num == .exact_integer and den == .exact_integer) {
        return @as(f64, @floatFromInt(num.exact_integer)) / @as(f64, @floatFromInt(den.exact_integer));
    }
    var nbuf: [limbs_per_u64]Limb = undefined;
    var dbuf: [limbs_per_u64]Limb = undefined;
    const nt = top64(constFor(num, &nbuf));
    const dt = top64(constFor(den, &dbuf));
    if (nt.bits == 0) return 0.0;
    const exp_diff: i64 = nt.shift - dt.shift;
    if (exp_diff > 2048) return if (nt.positive == dt.positive) std.math.inf(f64) else -std.math.inf(f64);
    if (exp_diff < -2048) return if (nt.positive == dt.positive) 0.0 else -0.0;
    const mag = @as(f64, @floatFromInt(nt.bits)) / @as(f64, @floatFromInt(dt.bits));
    const scaled = std.math.ldexp(mag, @intCast(exp_diff));
    return if (nt.positive == dt.positive) scaled else -scaled;
}

/// Normalizes managed integers `num_in / den_in` into a canonical exact
/// integer or heap-allocated `Rational` with a positive denominator.
pub fn normalizeRationalManaged(alloc: std.mem.Allocator, num_in: *const Managed, den_in: *const Managed) ElzError!Value {
    if (den_in.eqlZero()) return ElzError.DivisionByZero;
    if (num_in.eqlZero()) return Value{ .exact_integer = 0 };

    var num = num_in.clone() catch return ElzError.OutOfMemory;
    defer num.deinit();
    var den = den_in.clone() catch return ElzError.OutOfMemory;
    defer den.deinit();

    if (!den.isPositive()) {
        num.negate();
        den.negate();
    }

    var abs_num = num.clone() catch return ElzError.OutOfMemory;
    defer abs_num.deinit();
    abs_num.abs();

    var g = Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer g.deinit();
    g.gcd(&abs_num, &den) catch return ElzError.OutOfMemory;

    const g_is_one = g.fits(i64) and (g.toInt(i64) catch 0) == 1;
    if (!g_is_one) {
        var rem = Managed.init(alloc) catch return ElzError.OutOfMemory;
        defer rem.deinit();
        var rn = Managed.init(alloc) catch return ElzError.OutOfMemory;
        defer rn.deinit();
        var rd = Managed.init(alloc) catch return ElzError.OutOfMemory;
        defer rd.deinit();
        rn.divTrunc(&rem, &num, &g) catch return ElzError.OutOfMemory;
        rd.divTrunc(&rem, &den, &g) catch return ElzError.OutOfMemory;
        num.swap(&rn);
        den.swap(&rd);
    }

    const num_val = try toValue(alloc, &num);
    if (den.fits(i64) and (den.toInt(i64) catch 0) == 1) return num_val;
    const den_val = try toValue(alloc, &den);
    const r = alloc.create(core.Rational) catch return ElzError.OutOfMemory;
    r.* = .{ .numerator = num_val, .denominator = den_val };
    return Value{ .rational = r };
}

/// Normalizes exact integer `Value`s `n / d`.
pub fn normalizeRational(alloc: std.mem.Allocator, n: Value, d: Value) ElzError!Value {
    var num = try fromValue(alloc, n);
    defer num.deinit();
    var den = try fromValue(alloc, d);
    defer den.deinit();
    return normalizeRationalManaged(alloc, &num, &den);
}

pub const RatOp = enum { add, sub, mul, div };

/// Exact rational arithmetic on any mix of `exact_integer` and `bigint` parts.
pub fn rationalArith(alloc: std.mem.Allocator, op: RatOp, an: Value, ad: Value, bn: Value, bd: Value) ElzError!Value {
    if (op == .div and isZero(bn)) return ElzError.DivisionByZero;
    var x_n = try fromValue(alloc, an);
    defer x_n.deinit();
    var x_d = try fromValue(alloc, ad);
    defer x_d.deinit();
    var y_n = try fromValue(alloc, bn);
    defer y_n.deinit();
    var y_d = try fromValue(alloc, bd);
    defer y_d.deinit();

    var num = Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer num.deinit();
    var den = Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer den.deinit();

    switch (op) {
        .add, .sub => {
            var t1 = Managed.init(alloc) catch return ElzError.OutOfMemory;
            defer t1.deinit();
            var t2 = Managed.init(alloc) catch return ElzError.OutOfMemory;
            defer t2.deinit();
            t1.mul(&x_n, &y_d) catch return ElzError.OutOfMemory;
            t2.mul(&y_n, &x_d) catch return ElzError.OutOfMemory;
            if (op == .add) {
                num.add(&t1, &t2) catch return ElzError.OutOfMemory;
            } else {
                num.sub(&t1, &t2) catch return ElzError.OutOfMemory;
            }
            den.mul(&x_d, &y_d) catch return ElzError.OutOfMemory;
        },
        .mul => {
            num.mul(&x_n, &y_n) catch return ElzError.OutOfMemory;
            den.mul(&x_d, &y_d) catch return ElzError.OutOfMemory;
        },
        .div => {
            num.mul(&x_n, &y_d) catch return ElzError.OutOfMemory;
            den.mul(&x_d, &y_n) catch return ElzError.OutOfMemory;
        },
    }
    return normalizeRationalManaged(alloc, &num, &den);
}

/// Exact comparison of two rationals `an / ad` and `bn / bd` (positive denominators).
pub fn orderRational(alloc: std.mem.Allocator, an: Value, ad: Value, bn: Value, bd: Value) ElzError!std.math.Order {
    const sa = sign(an);
    const sb = sign(bn);
    if (sa != sb) return std.math.order(sa, sb);
    if (sa == 0) return .eq;

    var x_n = try fromValue(alloc, an);
    defer x_n.deinit();
    var x_d = try fromValue(alloc, ad);
    defer x_d.deinit();
    var y_n = try fromValue(alloc, bn);
    defer y_n.deinit();
    var y_d = try fromValue(alloc, bd);
    defer y_d.deinit();

    var lhs = Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer lhs.deinit();
    var rhs = Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer rhs.deinit();
    lhs.mul(&x_n, &y_d) catch return ElzError.OutOfMemory;
    rhs.mul(&y_n, &x_d) catch return ElzError.OutOfMemory;
    return lhs.order(rhs);
}

/// Exact comparison of `num / den` (with `den > 0`) against a finite `f64`.
pub fn cmpExactFloat(alloc: std.mem.Allocator, num: Value, den: Value, f: f64) ElzError!std.math.Order {
    const sn = sign(num);
    if (f == 0) return std.math.order(sn, 0);
    if (sn <= 0 and f > 0) return .lt;
    if (sn >= 0 and f < 0) return .gt;

    const fr = std.math.frexp(@abs(f));
    const mantissa: u64 = @intFromFloat(fr.significand * 9007199254740992.0); // 2^53
    const exp: i32 = fr.exponent - 53;

    var lhs = try fromValue(alloc, num);
    defer lhs.deinit();
    lhs.abs();

    var d = try fromValue(alloc, den);
    defer d.deinit();
    var m = Managed.initSet(alloc, mantissa) catch return ElzError.OutOfMemory;
    defer m.deinit();
    var rhs = Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer rhs.deinit();
    rhs.mul(&d, &m) catch return ElzError.OutOfMemory;

    if (exp >= 0) {
        var shifted = Managed.init(alloc) catch return ElzError.OutOfMemory;
        defer shifted.deinit();
        shifted.shiftLeft(&rhs, @intCast(exp)) catch return ElzError.OutOfMemory;
        rhs.swap(&shifted);
    } else {
        var shifted = Managed.init(alloc) catch return ElzError.OutOfMemory;
        defer shifted.deinit();
        shifted.shiftLeft(&lhs, @intCast(-exp)) catch return ElzError.OutOfMemory;
        lhs.swap(&shifted);
    }

    const mag_order = lhs.order(rhs);
    return if (sn > 0) mag_order else switch (mag_order) {
        .lt => .gt,
        .gt => .lt,
        .eq => .eq,
    };
}

/// Decimal text of an exact integer of either representation.
pub fn format(alloc: std.mem.Allocator, v: Value) ElzError![]u8 {
    return switch (v) {
        .exact_integer => |i| std.fmt.allocPrint(alloc, "{d}", .{i}) catch return ElzError.OutOfMemory,
        .bigint => |b| toString(alloc, b, 10),
        else => ElzError.InvalidArgument,
    };
}

test "bigint normalizes and prints" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const big = try pow(a, Value{ .exact_integer = 2 }, 70);
    try std.testing.expect(big == .bigint);
    const text = try format(a, big);
    try std.testing.expectEqualStrings("1180591620717411303424", text);
    const back = try divide(a, .trunc, big, Value{ .exact_integer = 4 });
    try std.testing.expect(back.q == .bigint); // 2^68 still exceeds i64
    const small = try divide(a, .trunc, big, big);
    try std.testing.expect(small.q == .exact_integer and small.q.exact_integer == 1);
    try std.testing.expectEqual(std.math.Order.gt, order(big, Value{ .exact_integer = -5 }));
    const f = try fromIntegralFloat(a, 1e20);
    try std.testing.expectEqualStrings("100000000000000000000", try format(a, f));
}

test "bigint rational helpers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const p2000 = try pow(a, Value{ .exact_integer = 2 }, 2000);
    const p2000_p1 = try arith(a, .add, p2000, Value{ .exact_integer = 1 });
    try std.testing.expectEqual(@as(f64, 1.0), ratioToF64(p2000, p2000_p1));
    try std.testing.expectEqual(@as(f64, -1.0), ratioToF64(try negate(a, p2000), p2000_p1));

    const r = try normalizeRational(a, p2000, p2000_p1);
    try std.testing.expect(r == .rational);
    try std.testing.expect(r.rational.numerator == .bigint);
    try std.testing.expect(r.rational.denominator == .bigint);

    const sum = try rationalArith(a, .add, Value{ .exact_integer = 1 }, p2000, Value{ .exact_integer = 1 }, p2000);
    try std.testing.expect(sum == .rational);
    try std.testing.expectEqual(std.math.Order.lt, try orderRational(a, p2000, p2000_p1, Value{ .exact_integer = 1 }, Value{ .exact_integer = 1 }));
    try std.testing.expectEqual(std.math.Order.lt, try cmpExactFloat(a, p2000, p2000_p1, 1.0));
    try std.testing.expectEqual(std.math.Order.gt, try cmpExactFloat(a, p2000_p1, p2000, 1.0));
}
