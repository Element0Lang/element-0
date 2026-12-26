const std = @import("std");
const core = @import("../core.zig");
const Value = core.Value;
const ElzError = @import("../errors.zig").ElzError;
const interpreter = @import("../interpreter.zig");
const bigint = @import("../bigint.zig");

// --- Numeric tower helpers ---

fn toF64(v: Value) f64 {
    return switch (v) {
        .number => |n| n,
        .exact_integer => |n| @as(f64, @floatFromInt(n)),
        .bigint => |b| bigint.toF64(b),
        .rational => |r| r.toFloat(),
        .complex => |c| c.real, // lossy; callers should check
        else => unreachable,
    };
}

fn gcdU64(a: u64, b: u64) u64 {
    var x = a;
    var y = b;
    while (y != 0) {
        const t = y;
        y = x % y;
        x = t;
    }
    return x;
}

fn absU64(x: i64) u64 {
    if (x == std.math.minInt(i64)) return @as(u64, 1) << 63;
    return @intCast(if (x < 0) -x else x);
}

/// Normalizes a rational n/d to canonical form.
pub fn normalizeRational(n: i64, d: i64, alloc: std.mem.Allocator) ElzError!Value {
    return core.normalizeRational(n, d, alloc);
}

fn ratParts(v: Value) struct { n: Value, d: Value } {
    return switch (v) {
        .exact_integer, .bigint => .{ .n = v, .d = Value{ .exact_integer = 1 } },
        .rational => |r| .{ .n = r.numerator, .d = r.denominator },
        else => unreachable,
    };
}

fn mulOv(a: i64, b: i64) ElzError!i64 {
    const r = @mulWithOverflow(a, b);
    if (r[1] != 0) return ElzError.Overflow;
    return r[0];
}

fn addOv(a: i64, b: i64) ElzError!i64 {
    const r = @addWithOverflow(a, b);
    if (r[1] != 0) return ElzError.Overflow;
    return r[0];
}

fn subOv(a: i64, b: i64) ElzError!i64 {
    const r = @subWithOverflow(a, b);
    if (r[1] != 0) return ElzError.Overflow;
    return r[0];
}

fn isExactKind(v: Value) bool {
    return v == .exact_integer or v == .bigint or v == .rational;
}

fn isRealKind(v: Value) bool {
    return v == .number or v == .exact_integer or v == .bigint or v == .rational;
}

/// Exact arithmetic on two exact operands. Integer results and rational
/// components that overflow an i64 promote to big integers.
fn exactArith(op: bigint.Op, a: Value, b: Value, alloc: std.mem.Allocator) ElzError!Value {
    if (bigint.isInteger(a) and bigint.isInteger(b)) {
        if (a == .exact_integer and b == .exact_integer) {
            const x = a.exact_integer;
            const y = b.exact_integer;
            const r = switch (op) {
                .add => @addWithOverflow(x, y),
                .sub => @subWithOverflow(x, y),
                .mul => @mulWithOverflow(x, y),
            };
            if (r[1] == 0) return Value{ .exact_integer = r[0] };
        }
        return bigint.arith(alloc, op, a, b);
    }
    const ap = ratParts(a);
    const bp = ratParts(b);
    if (ap.n == .exact_integer and ap.d == .exact_integer and bp.n == .exact_integer and bp.d == .exact_integer) {
        const an = ap.n.exact_integer;
        const ad = ap.d.exact_integer;
        const bn = bp.n.exact_integer;
        const bd = bp.d.exact_integer;
        const fast: ?ElzError!Value = switch (op) {
            .add, .sub => blk: {
                const t1 = mulOv(an, bd) catch break :blk null;
                const t2 = mulOv(bn, ad) catch break :blk null;
                const num = (if (op == .add) addOv(t1, t2) else subOv(t1, t2)) catch break :blk null;
                const den = mulOv(ad, bd) catch break :blk null;
                break :blk normalizeRational(num, den, alloc);
            },
            .mul => blk: {
                const num = mulOv(an, bn) catch break :blk null;
                const den = mulOv(ad, bd) catch break :blk null;
                break :blk normalizeRational(num, den, alloc);
            },
        };
        if (fast) |res| return res;
    }
    const rat_op: bigint.RatOp = switch (op) {
        .add => .add,
        .sub => .sub,
        .mul => .mul,
    };
    return bigint.rationalArith(alloc, rat_op, ap.n, ap.d, bp.n, bp.d);
}

fn numAdd(a: Value, b: Value, alloc: std.mem.Allocator) ElzError!Value {
    if (isExactKind(a) and isExactKind(b)) return exactArith(.add, a, b, alloc);
    if (a == .complex or b == .complex) {
        const ar: f64 = if (a == .complex) a.complex.real else toF64(a);
        const ai: f64 = if (a == .complex) a.complex.imag else 0;
        const br: f64 = if (b == .complex) b.complex.real else toF64(b);
        const bi: f64 = if (b == .complex) b.complex.imag else 0;
        const c = alloc.create(core.Complex) catch return ElzError.OutOfMemory;
        c.* = .{ .real = ar + br, .imag = ai + bi };
        return Value{ .complex = c };
    }
    return Value{ .number = toF64(a) + toF64(b) };
}

fn numSub(a: Value, b: Value, alloc: std.mem.Allocator) ElzError!Value {
    if (isExactKind(a) and isExactKind(b)) return exactArith(.sub, a, b, alloc);
    if (a == .complex or b == .complex) {
        const ar: f64 = if (a == .complex) a.complex.real else toF64(a);
        const ai: f64 = if (a == .complex) a.complex.imag else 0;
        const br: f64 = if (b == .complex) b.complex.real else toF64(b);
        const bi: f64 = if (b == .complex) b.complex.imag else 0;
        const c = alloc.create(core.Complex) catch return ElzError.OutOfMemory;
        c.* = .{ .real = ar - br, .imag = ai - bi };
        return Value{ .complex = c };
    }
    return Value{ .number = toF64(a) - toF64(b) };
}

fn numMul(a: Value, b: Value, alloc: std.mem.Allocator) ElzError!Value {
    if (isExactKind(a) and isExactKind(b)) return exactArith(.mul, a, b, alloc);
    if (a == .complex or b == .complex) {
        const ar: f64 = if (a == .complex) a.complex.real else toF64(a);
        const ai: f64 = if (a == .complex) a.complex.imag else 0;
        const br: f64 = if (b == .complex) b.complex.real else toF64(b);
        const bi: f64 = if (b == .complex) b.complex.imag else 0;
        const c = alloc.create(core.Complex) catch return ElzError.OutOfMemory;
        c.* = .{ .real = ar * br - ai * bi, .imag = ar * bi + ai * br };
        return Value{ .complex = c };
    }
    return Value{ .number = toF64(a) * toF64(b) };
}

fn numDiv(a: Value, b: Value, alloc: std.mem.Allocator) ElzError!Value {
    if (isExactKind(a) and isExactKind(b)) {
        if (a == .exact_integer and b == .exact_integer) {
            return normalizeRational(a.exact_integer, b.exact_integer, alloc);
        }
        const ap = ratParts(a);
        const bp = ratParts(b);
        return bigint.rationalArith(alloc, .div, ap.n, ap.d, bp.n, bp.d);
    }
    if (a == .complex or b == .complex) {
        const ar: f64 = if (a == .complex) a.complex.real else toF64(a);
        const ai: f64 = if (a == .complex) a.complex.imag else 0;
        const br: f64 = if (b == .complex) b.complex.real else toF64(b);
        const bi: f64 = if (b == .complex) b.complex.imag else 0;
        const denom = br * br + bi * bi;
        // An exact zero divisor is an error; an inexact one follows IEEE.
        if (denom == 0 and isExactKind(b)) return ElzError.DivisionByZero;
        const c = alloc.create(core.Complex) catch return ElzError.OutOfMemory;
        c.* = .{ .real = (ar * br + ai * bi) / denom, .imag = (ai * br - ar * bi) / denom };
        return Value{ .complex = c };
    }
    // R7RS: dividing by an exact zero is an error, but an inexact zero
    // divisor yields an infinity or NaN.
    if (isExactKind(b) and toF64(b) == 0) return ElzError.DivisionByZero;
    return Value{ .number = toF64(a) / toF64(b) };
}

fn numNegate(a: Value, alloc: std.mem.Allocator) ElzError!Value {
    return switch (a) {
        .exact_integer => |n| blk: {
            if (n == std.math.minInt(i64)) break :blk try bigint.negate(alloc, a);
            break :blk Value{ .exact_integer = -n };
        },
        .bigint => try bigint.negate(alloc, a),
        .rational => |r| blk: {
            const new_r = alloc.create(core.Rational) catch return ElzError.OutOfMemory;
            new_r.* = .{ .numerator = try bigint.negate(alloc, r.numerator), .denominator = r.denominator };
            break :blk Value{ .rational = new_r };
        },
        .number => |n| Value{ .number = -n },
        .complex => |c| blk: {
            const new_c = alloc.create(core.Complex) catch return ElzError.OutOfMemory;
            new_c.* = .{ .real = -c.real, .imag = -c.imag };
            break :blk Value{ .complex = new_c };
        },
        else => ElzError.InvalidArgument,
    };
}

// --- Primitive procedures ---

pub fn add(interp: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len == 0) return Value{ .exact_integer = 0 };
    var acc = args.items[0];
    if (!acc.isNumeric()) return interp.fail(ElzError.InvalidArgument, "+: expected a number, got {s}", .{core.typeName(acc)});
    for (args.items[1..]) |arg| {
        if (!arg.isNumeric()) return interp.fail(ElzError.InvalidArgument, "+: expected a number, got {s}", .{core.typeName(arg)});
        acc = try numAdd(acc, arg, env.allocator);
    }
    return acc;
}

pub fn sub(interp: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len == 0) return ElzError.WrongArgumentCount;
    if (!args.items[0].isNumeric()) return interp.fail(ElzError.InvalidArgument, "-: expected a number, got {s}", .{core.typeName(args.items[0])});
    if (args.items.len == 1) {
        return numNegate(args.items[0], env.allocator);
    }
    var acc = args.items[0];
    for (args.items[1..]) |arg| {
        if (!arg.isNumeric()) return interp.fail(ElzError.InvalidArgument, "-: expected a number, got {s}", .{core.typeName(arg)});
        acc = try numSub(acc, arg, env.allocator);
    }
    return acc;
}

pub fn mul(interp: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len == 0) return Value{ .exact_integer = 1 };
    var acc = args.items[0];
    if (!acc.isNumeric()) return interp.fail(ElzError.InvalidArgument, "*: expected a number, got {s}", .{core.typeName(acc)});
    for (args.items[1..]) |arg| {
        if (!arg.isNumeric()) return interp.fail(ElzError.InvalidArgument, "*: expected a number, got {s}", .{core.typeName(arg)});
        acc = try numMul(acc, arg, env.allocator);
    }
    return acc;
}

pub fn div(interp: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len < 1) return ElzError.WrongArgumentCount;
    if (!args.items[0].isNumeric()) return interp.fail(ElzError.InvalidArgument, "/: expected a number, got {s}", .{core.typeName(args.items[0])});
    if (args.items.len == 1) {
        // (/ x) = 1/x
        return numDiv(Value{ .exact_integer = 1 }, args.items[0], env.allocator);
    }
    var acc = args.items[0];
    for (args.items[1..]) |arg| {
        if (!arg.isNumeric()) return interp.fail(ElzError.InvalidArgument, "/: expected a number, got {s}", .{core.typeName(arg)});
        acc = try numDiv(acc, arg, env.allocator);
    }
    return acc;
}

fn cmp2(alloc: std.mem.Allocator, a: Value, b: Value) ElzError!std.math.Order {
    if (!a.isNumeric() or !b.isNumeric()) return ElzError.InvalidArgument;
    // Exact-exact comparison without float loss
    if (isExactKind(a) and isExactKind(b)) {
        if (bigint.isInteger(a) and bigint.isInteger(b)) return bigint.order(a, b);
        const ap = ratParts(a);
        const bp = ratParts(b);
        if (ap.n == .exact_integer and ap.d == .exact_integer and bp.n == .exact_integer and bp.d == .exact_integer) {
            // ap.n/ap.d vs bp.n/bp.d -> compare ap.n * bp.d vs bp.n * ap.d (both
            // denominators positive). The products can exceed an i64, so widen.
            const lhs = @as(i128, ap.n.exact_integer) * @as(i128, bp.d.exact_integer);
            const rhs = @as(i128, bp.n.exact_integer) * @as(i128, ap.d.exact_integer);
            return std.math.order(lhs, rhs);
        }
        return bigint.orderRational(alloc, ap.n, ap.d, bp.n, bp.d);
    }
    if (a == .complex or b == .complex) return ElzError.InvalidArgument;
    if (a == .number and b == .number) {
        if (a.number < b.number) return .lt;
        if (a.number > b.number) return .gt;
        if (a.number == b.number) return .eq;
        return ElzError.InvalidArgument; // NaN involved: unordered
    }
    // One exact and one inexact operand: compare exactly instead of rounding
    // the exact side to a float, so `=` stays transitive.
    if (a == .number) return switch (try cmpExactFloat(alloc, b, a.number)) {
        .lt => .gt,
        .gt => .lt,
        .eq => .eq,
    };
    return cmpExactFloat(alloc, a, b.number);
}

/// Compares an exact number with a float without loss of precision.
fn cmpExactFloat(alloc: std.mem.Allocator, exact: Value, f: f64) ElzError!std.math.Order {
    if (std.math.isNan(f)) return ElzError.InvalidArgument;
    if (std.math.isInf(f)) return if (f > 0) .lt else .gt;
    const p = ratParts(exact);
    if (p.n == .exact_integer and p.d == .exact_integer) {
        const pn = p.n.exact_integer;
        const pd = p.d.exact_integer;
        if (f == 0) return std.math.order(pn, 0);
        if (pn <= 0 and f > 0) return .lt;
        if (pn >= 0 and f < 0) return .gt;

        // Both pn and f have the same non-zero sign; compare magnitudes.
        const fr = std.math.frexp(@abs(f));
        const mantissa: u128 = @intFromFloat(fr.significand * 9007199254740992.0); // 2^53
        const exp: i32 = fr.exponent - 53;
        const lhs_mag: u128 = @abs(pn);
        const rhs_base: u128 = @as(u128, @intCast(pd)) * mantissa;

        const mag_order: std.math.Order = if (exp >= 0) blk: {
            if (exp >= 64) break :blk .lt;
            const shift: u7 = @intCast(exp);
            if (shift > 0 and (rhs_base >> @intCast(64 - @as(u8, shift))) > 0) break :blk .lt;
            break :blk std.math.order(lhs_mag, rhs_base << shift);
        } else blk: {
            const neg_exp: u32 = @intCast(-exp);
            if (neg_exp >= 116) break :blk .gt;
            const shift: u7 = @intCast(neg_exp);
            if (shift > 0 and (lhs_mag >> @intCast(116 - @as(u8, shift))) > 0) break :blk .gt;
            break :blk std.math.order(lhs_mag << shift, rhs_base);
        };

        return if (pn > 0) mag_order else switch (mag_order) {
            .lt => .gt,
            .gt => .lt,
            .eq => .eq,
        };
    }
    return bigint.cmpExactFloat(alloc, p.n, p.d, f);
}

/// Chained n-ary comparison: true when every adjacent pair satisfies `ok`.
fn chainCompare(alloc: std.mem.Allocator, args: core.ValueList, comptime ok: fn (std.math.Order) bool) ElzError!Value {
    if (args.items.len < 2) return ElzError.WrongArgumentCount;
    for (args.items[0 .. args.items.len - 1], args.items[1..]) |a, b| {
        // A NaN operand makes every ordering false.
        if ((a == .number and std.math.isNan(a.number)) or (b == .number and std.math.isNan(b.number))) {
            if (!a.isNumeric() or !b.isNumeric()) return ElzError.InvalidArgument;
            return Value{ .boolean = false };
        }
        const o = try cmp2(alloc, a, b);
        if (!ok(o)) return Value{ .boolean = false };
    }
    return Value{ .boolean = true };
}

pub fn le(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    return chainCompare(env.allocator, args, struct {
        fn ok(o: std.math.Order) bool {
            return o != .gt;
        }
    }.ok);
}

pub fn lt(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    return chainCompare(env.allocator, args, struct {
        fn ok(o: std.math.Order) bool {
            return o == .lt;
        }
    }.ok);
}

pub fn ge(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    return chainCompare(env.allocator, args, struct {
        fn ok(o: std.math.Order) bool {
            return o != .lt;
        }
    }.ok);
}

pub fn gt(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    return chainCompare(env.allocator, args, struct {
        fn ok(o: std.math.Order) bool {
            return o == .gt;
        }
    }.ok);
}

pub fn eq_num(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len < 2) return ElzError.WrongArgumentCount;
    for (args.items[0 .. args.items.len - 1], args.items[1..]) |ca, cb| {
        if (!try numEq2(env.allocator, ca, cb)) return Value{ .boolean = false };
    }
    return Value{ .boolean = true };
}

fn numEq2(alloc: std.mem.Allocator, a: Value, b: Value) ElzError!bool {
    if (!a.isNumeric() or !b.isNumeric()) return ElzError.InvalidArgument;
    if (a == .complex or b == .complex) {
        const ar: f64 = if (a == .complex) a.complex.real else toF64(a);
        const ai: f64 = if (a == .complex) a.complex.imag else 0;
        const br: f64 = if (b == .complex) b.complex.real else toF64(b);
        const bi: f64 = if (b == .complex) b.complex.imag else 0;
        return ar == br and ai == bi;
    }
    if ((a == .number and std.math.isNan(a.number)) or (b == .number and std.math.isNan(b.number))) return false;
    const o = try cmp2(alloc, a, b);
    return o == .eq;
}

fn isqrt(n: u64) u64 {
    if (n < 2) return n;
    var x = n;
    var y = (x + 1) / 2;
    while (y < x) {
        x = y;
        y = (x + n / x) / 2;
    }
    return x;
}

pub fn sqrt(interp: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    if (!v.isNumeric()) return interp.fail(ElzError.InvalidArgument, "sqrt: expected a number, got {s}", .{core.typeName(v)});
    if (v == .exact_integer and v.exact_integer >= 0) {
        const n: u64 = @intCast(v.exact_integer);
        const r = isqrt(n);
        if (r * r == n) return Value{ .exact_integer = @intCast(r) };
    }
    if (v == .bigint and v.bigint.positive) {
        const sr = try bigint.sqrtRem(env.allocator, v);
        if (sr.r == .exact_integer and sr.r.exact_integer == 0) return sr.s;
    }
    if (v == .complex) {
        // Principal square root of a complex number, computed from the
        // modulus so that pure imaginary results have an exactly zero real part.
        const c = v.complex;
        const modulus = std.math.hypot(c.real, c.imag);
        const re = std.math.sqrt((modulus + c.real) / 2);
        var im = std.math.sqrt((modulus - c.real) / 2);
        if (c.imag < 0) im = -im;
        const out = env.allocator.create(core.Complex) catch return ElzError.OutOfMemory;
        out.* = .{ .real = re, .imag = im };
        return Value{ .complex = out };
    }
    const f = v.asFloat() orelse return ElzError.InvalidArgument;
    if (f < 0) {
        // The square root of a negative real is imaginary.
        const out = env.allocator.create(core.Complex) catch return ElzError.OutOfMemory;
        out.* = .{ .real = 0, .imag = std.math.sqrt(-f) };
        return Value{ .complex = out };
    }
    return Value{ .number = std.math.sqrt(f) };
}

pub fn sin(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const f = args.items[0].asFloat() orelse return ElzError.InvalidArgument;
    return Value{ .number = std.math.sin(f) };
}

pub fn cos(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const f = args.items[0].asFloat() orelse return ElzError.InvalidArgument;
    return Value{ .number = std.math.cos(f) };
}

pub fn tan(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const f = args.items[0].asFloat() orelse return ElzError.InvalidArgument;
    return Value{ .number = std.math.tan(f) };
}

pub fn asin(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const f = args.items[0].asFloat() orelse return ElzError.InvalidArgument;
    return Value{ .number = std.math.asin(f) };
}

pub fn acos(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const f = args.items[0].asFloat() orelse return ElzError.InvalidArgument;
    return Value{ .number = std.math.acos(f) };
}

pub fn atan(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len == 2) {
        const y = args.items[0].asFloat() orelse return ElzError.InvalidArgument;
        const x = args.items[1].asFloat() orelse return ElzError.InvalidArgument;
        return Value{ .number = std.math.atan2(y, x) };
    }
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const f = args.items[0].asFloat() orelse return ElzError.InvalidArgument;
    return Value{ .number = std.math.atan(f) };
}

pub fn log(interp: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len < 1 or args.items.len > 2) return ElzError.WrongArgumentCount;
    const z = args.items[0];
    if (!z.isNumeric()) return interp.fail(ElzError.InvalidArgument, "log: expected a number, got {s}", .{core.typeName(z)});
    if (args.items.len == 2) {
        const base = args.items[1];
        if (!base.isNumeric()) return interp.fail(ElzError.InvalidArgument, "log: expected a number, got {s}", .{core.typeName(base)});
        if (z == .complex or base == .complex) {
            const num = try complexLog(z, env.allocator);
            const den = try complexLog(base, env.allocator);
            return numDiv(num, den, env.allocator);
        }
        const zf = toF64(z);
        const bf = toF64(base);
        if (zf < 0 or bf < 0) return numDiv(try complexLog(z, env.allocator), try complexLog(base, env.allocator), env.allocator);
        return Value{ .number = @log(zf) / @log(bf) };
    }
    if (z == .complex) return complexLog(z, env.allocator);
    const f = toF64(z);
    if (f < 0) return complexLog(z, env.allocator);
    return Value{ .number = @log(f) };
}

/// Principal complex logarithm; a negative real yields `log|x| + pi i`.
fn complexLog(z: Value, alloc: std.mem.Allocator) ElzError!Value {
    const re: f64 = if (z == .complex) z.complex.real else toF64(z);
    const im: f64 = if (z == .complex) z.complex.imag else 0;
    const c = alloc.create(core.Complex) catch return ElzError.OutOfMemory;
    c.* = .{ .real = @log(std.math.hypot(re, im)), .imag = std.math.atan2(im, re) };
    return Value{ .complex = c };
}

/// Complex exponential.
fn complexExp(z: Value, alloc: std.mem.Allocator) ElzError!Value {
    const re: f64 = if (z == .complex) z.complex.real else toF64(z);
    const im: f64 = if (z == .complex) z.complex.imag else 0;
    const m = @exp(re);
    const c = alloc.create(core.Complex) catch return ElzError.OutOfMemory;
    c.* = .{ .real = m * @cos(im), .imag = m * @sin(im) };
    return Value{ .complex = c };
}

/// R7RS requires the result of `max` and `min` to be inexact when any argument
/// is inexact, even if the extremum itself is exact.
fn contaminate(best: Value, saw_inexact: bool) ElzError!Value {
    if (!saw_inexact or best == .number) return best;
    return Value{ .number = best.asFloat() orelse return ElzError.InvalidArgument };
}

pub fn max(interp: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len == 0) return ElzError.WrongArgumentCount;
    var best = args.items[0];
    if (!best.isNumeric()) return interp.fail(ElzError.InvalidArgument, "max: expected a number, got {s}", .{core.typeName(best)});
    var saw_inexact = best == .number;
    for (args.items[1..]) |arg| {
        if (!arg.isNumeric()) return interp.fail(ElzError.InvalidArgument, "max: expected a number, got {s}", .{core.typeName(arg)});
        if (arg == .number) saw_inexact = true;
        if (isNanValue(arg) or isNanValue(best)) {
            best = Value{ .number = std.math.nan(f64) };
            continue;
        }
        const o = try cmp2(env.allocator, arg, best);
        if (o == .gt) best = arg;
    }
    return contaminate(best, saw_inexact);
}

fn isNanValue(v: Value) bool {
    return v == .number and std.math.isNan(v.number);
}

pub fn min(interp: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len == 0) return ElzError.WrongArgumentCount;
    var best = args.items[0];
    if (!best.isNumeric()) return interp.fail(ElzError.InvalidArgument, "min: expected a number, got {s}", .{core.typeName(best)});
    var saw_inexact = best == .number;
    for (args.items[1..]) |arg| {
        if (!arg.isNumeric()) return interp.fail(ElzError.InvalidArgument, "min: expected a number, got {s}", .{core.typeName(arg)});
        if (arg == .number) saw_inexact = true;
        if (isNanValue(arg) or isNanValue(best)) {
            best = Value{ .number = std.math.nan(f64) };
            continue;
        }
        const o = try cmp2(env.allocator, arg, best);
        if (o == .lt) best = arg;
    }
    return contaminate(best, saw_inexact);
}

pub fn mod(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 2) return ElzError.WrongArgumentCount;
    if (needsBigDiv(args)) return (try bigDiv(env.allocator, .floor, args)).r;
    const a = args.items[0];
    const b = args.items[1];
    if (a == .exact_integer and b == .exact_integer) {
        if (b.exact_integer == 0) return ElzError.DivisionByZero;
        return Value{ .exact_integer = @mod(a.exact_integer, b.exact_integer) };
    }
    const af = a.asFloat() orelse return ElzError.InvalidArgument;
    const bf = b.asFloat() orelse return ElzError.InvalidArgument;
    if (bf == 0) return ElzError.DivisionByZero;
    return Value{ .number = @mod(af, bf) };
}

/// Rounds to the nearest integer, resolving a tie to the even neighbour, as
/// R7RS `round` requires (`@round` breaks ties away from zero instead).
fn roundHalfEven(x: f64) f64 {
    const nearest = @round(x);
    if (@abs(x - @trunc(x)) == 0.5 and @rem(nearest, 2) != 0) {
        return nearest - std.math.sign(x);
    }
    return nearest;
}

/// Rounds the exact rational n/d with the given mode. All four operations keep
/// exactness, so the result is always an exact integer here.
fn roundRational(alloc: std.mem.Allocator, n_val: Value, d_val: Value, comptime mode: enum { floor, ceiling, truncate, round }) ElzError!Value {
    if (n_val == .exact_integer and d_val == .exact_integer) {
        const n = n_val.exact_integer;
        const d = d_val.exact_integer;
        const q = @divFloor(n, d); // d > 0 in canonical form
        const rem: i128 = @as(i128, n) - @as(i128, q) * @as(i128, d);
        const result: i128 = switch (mode) {
            .floor => q,
            .ceiling => if (rem != 0) @as(i128, q) + 1 else q,
            .truncate => @divTrunc(n, d),
            .round => blk: {
                const twice = rem * 2;
                if (twice > d) break :blk @as(i128, q) + 1;
                if (twice < d) break :blk q;
                break :blk if (@rem(q, 2) == 0) @as(i128, q) else @as(i128, q) + 1;
            },
        };
        return bigint.fromI128(alloc, result);
    }
    const div_mode: bigint.DivMode = if (mode == .truncate) .trunc else .floor;
    const qr = try bigint.divide(alloc, div_mode, n_val, d_val);
    return switch (mode) {
        .floor, .truncate => qr.q,
        .ceiling => if (bigint.isZero(qr.r)) qr.q else bigint.arith(alloc, .add, qr.q, Value{ .exact_integer = 1 }),
        .round => blk: {
            const twice = try bigint.arith(alloc, .mul, qr.r, Value{ .exact_integer = 2 });
            const o = bigint.order(twice, d_val);
            if (o == .gt) break :blk try bigint.arith(alloc, .add, qr.q, Value{ .exact_integer = 1 });
            if (o == .lt) break :blk qr.q;
            break :blk if (bigint.isEven(qr.q)) qr.q else try bigint.arith(alloc, .add, qr.q, Value{ .exact_integer = 1 });
        },
    };
}

pub fn floor_fn(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    switch (v) {
        .exact_integer, .bigint => return v,
        .rational => |r| return roundRational(env.allocator, r.numerator, r.denominator, .floor),
        // An inexact argument yields an inexact integer (R7RS 6.2.6).
        .number => |n| return Value{ .number = @floor(n) },
        else => return ElzError.InvalidArgument,
    }
}

pub fn ceiling(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    switch (v) {
        .exact_integer, .bigint => return v,
        .rational => |r| return roundRational(env.allocator, r.numerator, r.denominator, .ceiling),
        .number => |n| return Value{ .number = @ceil(n) },
        else => return ElzError.InvalidArgument,
    }
}

pub fn round_fn(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    switch (v) {
        .exact_integer, .bigint => return v,
        .rational => |r| return roundRational(env.allocator, r.numerator, r.denominator, .round),
        .number => |n| return Value{ .number = roundHalfEven(n) },
        else => return ElzError.InvalidArgument,
    }
}

pub fn truncate(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    switch (v) {
        .exact_integer, .bigint => return v,
        .rational => |r| return roundRational(env.allocator, r.numerator, r.denominator, .truncate),
        .number => |n| return Value{ .number = @trunc(n) },
        else => return ElzError.InvalidArgument,
    }
}

pub fn expt(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 2) return ElzError.WrongArgumentCount;
    const a = args.items[0];
    const b = args.items[1];
    if (!a.isNumeric() or !b.isNumeric()) return ElzError.InvalidArgument;
    // Exact integer base and exact integer exponent: an exact result of any size.
    if (bigint.isInteger(a) and b == .exact_integer) {
        const e = b.exact_integer;
        if (e >= 0) {
            if (e > std.math.maxInt(u32)) {
                // Only bases of magnitude at most one have a representable power.
                if (a == .exact_integer and (a.exact_integer == 0 or a.exact_integer == 1)) return a;
                if (a == .exact_integer and a.exact_integer == -1) return Value{ .exact_integer = if (@rem(e, 2) == 0) 1 else -1 };
                return ElzError.Overflow;
            }
            return bigint.pow(env.allocator, a, @intCast(e));
        }
        // Negative exponent: 1 / base^|e|.
        if (a == .exact_integer and a.exact_integer == 0) return ElzError.DivisionByZero;
        const mag: u64 = if (e == std.math.minInt(i64)) @as(u64, 1) << 63 else @intCast(-e);
        if (mag > std.math.maxInt(u32)) return ElzError.Overflow;
        const denom = try bigint.pow(env.allocator, a, @intCast(mag));
        return core.normalizeRationalBig(Value{ .exact_integer = 1 }, denom, env.allocator);
    }
    if (b == .bigint) {
        if (a == .exact_integer and (a.exact_integer == 0 or a.exact_integer == 1)) return a;
        if (a == .exact_integer and a.exact_integer == -1) return Value{ .exact_integer = if (bigint.isOdd(b.bigint)) -1 else 1 };
        if (isExactKind(a)) return ElzError.Overflow;
    }
    if (a == .rational and b == .exact_integer) {
        const p = ratParts(a);
        const e = b.exact_integer;
        const negative = e < 0;
        if (negative and bigint.isZero(p.n)) return ElzError.DivisionByZero;
        const exp_abs: u64 = if (negative) absU64(e) else @intCast(e);
        if (exp_abs > std.math.maxInt(u32)) return ElzError.Overflow;
        const exp_u32: u32 = @intCast(exp_abs);
        const num = try bigint.pow(env.allocator, p.n, exp_u32);
        const den = try bigint.pow(env.allocator, p.d, exp_u32);
        return if (negative)
            core.normalizeRationalBig(den, num, env.allocator)
        else
            core.normalizeRationalBig(num, den, env.allocator);
    }
    if (a == .complex or b == .complex) {
        // z^w = exp(w * log z), with 0^w = 0 for a nonzero w.
        const ar: f64 = if (a == .complex) a.complex.real else toF64(a);
        const ai: f64 = if (a == .complex) a.complex.imag else 0;
        if (ar == 0 and ai == 0) return Value{ .number = 0.0 };
        const l = try complexLog(a, env.allocator);
        const prod = try numMul(b, l, env.allocator);
        return complexExp(prod, env.allocator);
    }
    const af = toF64(a);
    const bf = toF64(b);
    // A negative base with a non-integer exponent has a complex result.
    if (af < 0 and @floor(bf) != bf) {
        const l = try complexLog(a, env.allocator);
        const prod = try numMul(b, l, env.allocator);
        return complexExp(prod, env.allocator);
    }
    return Value{ .number = std.math.pow(f64, af, bf) };
}

pub fn exp_fn(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const z = args.items[0];
    if (z == .complex) return complexExp(z, env.allocator);
    const f = z.asFloat() orelse return ElzError.InvalidArgument;
    return Value{ .number = std.math.exp(f) };
}

pub fn even_p(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    switch (v) {
        .exact_integer => |i| return Value{ .boolean = @mod(i, 2) == 0 },
        .bigint => |b| return Value{ .boolean = !bigint.isOdd(b) },
        .number => |n| {
            if (@floor(n) != n) return Value{ .boolean = false };
            const max_safe: f64 = @floatFromInt(std.math.maxInt(i64));
            const min_safe: f64 = @floatFromInt(std.math.minInt(i64));
            // max_safe rounds up to 2^63, which itself does not fit.
            if (n >= max_safe or n < min_safe) return ElzError.InvalidArgument;
            const i: i64 = @intFromFloat(n);
            return Value{ .boolean = @mod(i, 2) == 0 };
        },
        else => return ElzError.InvalidArgument,
    }
}

pub fn odd_p(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    switch (v) {
        .exact_integer => |i| return Value{ .boolean = @mod(i, 2) != 0 },
        .bigint => |b| return Value{ .boolean = bigint.isOdd(b) },
        .number => |n| {
            if (@floor(n) != n) return Value{ .boolean = false };
            const max_safe: f64 = @floatFromInt(std.math.maxInt(i64));
            const min_safe: f64 = @floatFromInt(std.math.minInt(i64));
            if (n >= max_safe or n < min_safe) return ElzError.InvalidArgument;
            const i: i64 = @intFromFloat(n);
            return Value{ .boolean = @mod(i, 2) != 0 };
        },
        else => return ElzError.InvalidArgument,
    }
}

pub fn zero_p(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    return Value{ .boolean = switch (v) {
        .exact_integer => |i| i == 0,
        .bigint => false,
        .rational => |r| bigint.isZero(r.numerator),
        .number => |n| n == 0,
        .complex => |c| c.real == 0 and c.imag == 0,
        else => return ElzError.InvalidArgument,
    } };
}

pub fn positive_p(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    return Value{ .boolean = switch (v) {
        .exact_integer => |i| i > 0,
        .bigint => |b| b.positive,
        .rational => |r| bigint.isPositive(r.numerator),
        .number => |n| n > 0,
        else => return ElzError.InvalidArgument,
    } };
}

pub fn negative_p(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    return Value{ .boolean = switch (v) {
        .exact_integer => |i| i < 0,
        .bigint => |b| !b.positive,
        .rational => |r| bigint.isNegative(r.numerator),
        .number => |n| n < 0,
        else => return ElzError.InvalidArgument,
    } };
}

pub fn abs_fn(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    return switch (v) {
        .exact_integer => |i| blk: {
            if (i == std.math.minInt(i64)) break :blk try bigint.abs(env.allocator, v);
            break :blk Value{ .exact_integer = if (i < 0) -i else i };
        },
        .bigint => try bigint.abs(env.allocator, v),
        .rational => |r| blk: {
            if (!bigint.isNegative(r.numerator)) break :blk v;
            const new_r = env.allocator.create(core.Rational) catch return ElzError.OutOfMemory;
            new_r.* = .{ .numerator = try bigint.abs(env.allocator, r.numerator), .denominator = r.denominator };
            break :blk Value{ .rational = new_r };
        },
        .number => |n| Value{ .number = @abs(n) },
        else => ElzError.InvalidArgument,
    };
}

pub fn exact_to_inexact(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    return switch (v) {
        .exact_integer => |i| Value{ .number = @floatFromInt(i) },
        .bigint => |b| Value{ .number = bigint.toF64(b) },
        .rational => |r| Value{ .number = r.toFloat() },
        .number => v,
        .complex => v,
        else => ElzError.InvalidArgument,
    };
}

pub fn inexact_to_exact(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    return switch (v) {
        .exact_integer, .bigint, .rational => v,
        .number => |n| blk: {
            if (std.math.isNan(n) or std.math.isInf(n)) break :blk ElzError.InvalidArgument;
            // Integral floats of any magnitude become exact integers.
            if (@floor(n) == n) break :blk try bigint.fromIntegralFloat(env.allocator, n);
            var r = try bigRatFromFloat(env.allocator, n);
            defer r.deinit();
            break :blk try bigint.normalizeRationalManaged(env.allocator, &r.n, &r.d);
        },
        else => ElzError.InvalidArgument,
    };
}

/// Arguments to the integer division operators: exact integers, or inexact
/// integers (R7RS allows both), never a zero divisor. Results are inexact
/// when either argument is.
const IntDiv = struct { a: i64, b: i64, inexact: bool };

fn integerDivArgs(args: core.ValueList) ElzError!IntDiv {
    if (args.items.len != 2) return ElzError.WrongArgumentCount;
    const a = try integralToI64(args.items[0]);
    const b = try integralToI64(args.items[1]);
    if (b == 0) return ElzError.DivisionByZero;
    return .{ .a = a, .b = b, .inexact = args.items[0] == .number or args.items[1] == .number };
}

fn integralToI64(v: Value) ElzError!i64 {
    return switch (v) {
        .exact_integer => |i| i,
        .number => |n| blk: {
            if (!std.math.isFinite(n) or @floor(n) != n) break :blk ElzError.InvalidArgument;
            if (n >= 9223372036854775808.0 or n < -9223372036854775808.0) break :blk ElzError.InvalidArgument;
            break :blk @intFromFloat(n);
        },
        else => ElzError.InvalidArgument,
    };
}

fn divResult(n: i64, inexact: bool) Value {
    return if (inexact) Value{ .number = @floatFromInt(n) } else Value{ .exact_integer = n };
}

fn isIntegralValue(v: Value) bool {
    return switch (v) {
        .exact_integer, .bigint => true,
        .number => (integralToI64(v) catch null) != null,
        else => false,
    };
}

fn integralToExact(v: Value) ElzError!Value {
    return switch (v) {
        .exact_integer, .bigint => v,
        .number => Value{ .exact_integer = try integralToI64(v) },
        else => ElzError.InvalidArgument,
    };
}

/// True when an integer division needs the big integer path: an operand is
/// a big integer, or the one i64 case whose quotient does not fit.
fn needsBigDiv(args: core.ValueList) bool {
    if (args.items.len != 2) return false;
    const a = args.items[0];
    const b = args.items[1];
    if (!isIntegralValue(a) or !isIntegralValue(b)) return false;
    if (a == .bigint or b == .bigint) return true;
    const ai = integralToI64(a) catch return false;
    const bi = integralToI64(b) catch return false;
    return ai == std.math.minInt(i64) and bi == -1;
}

fn bigDiv(alloc: std.mem.Allocator, mode: bigint.DivMode, args: core.ValueList) ElzError!bigint.DivResult {
    const a = try integralToExact(args.items[0]);
    const b = try integralToExact(args.items[1]);
    var d = try bigint.divide(alloc, mode, a, b);
    if (args.items[0] == .number or args.items[1] == .number) {
        d.q = Value{ .number = toF64(d.q) };
        d.r = Value{ .number = toF64(d.r) };
    }
    return d;
}

pub fn quotient(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (needsBigDiv(args)) return (try bigDiv(env.allocator, .trunc, args)).q;
    const p = try integerDivArgs(args);
    return divResult(@divTrunc(p.a, p.b), p.inexact);
}

pub fn remainder(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (needsBigDiv(args)) return (try bigDiv(env.allocator, .trunc, args)).r;
    const p = try integerDivArgs(args);
    return divResult(@rem(p.a, p.b), p.inexact);
}

pub fn modulo(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (needsBigDiv(args)) return (try bigDiv(env.allocator, .floor, args)).r;
    const p = try integerDivArgs(args);
    return divResult(@mod(p.a, p.b), p.inexact);
}

pub fn gcd_fn(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len == 0) return Value{ .exact_integer = 0 };
    var acc: Value = Value{ .exact_integer = 0 };
    var inexact = false;
    for (args.items) |arg| {
        if (arg == .number) inexact = true;
        const a = try integralToExact(arg);
        acc = try bigint.gcd(env.allocator, acc, a);
    }
    if (inexact) return Value{ .number = toF64(acc) };
    return acc;
}

pub fn lcm_fn(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len == 0) return Value{ .exact_integer = 1 };
    var acc: Value = Value{ .exact_integer = 1 };
    var inexact = false;
    for (args.items) |arg| {
        if (arg == .number) inexact = true;
        const raw = try integralToExact(arg);
        const a = try bigint.abs(env.allocator, raw);
        if (a == .exact_integer and a.exact_integer == 0) return divResult(0, inexact);
        const g = try bigint.gcd(env.allocator, acc, a);
        const reduced = (try bigint.divide(env.allocator, .trunc, a, g)).q;
        acc = try exactArith(.mul, acc, reduced, env.allocator);
    }
    if (inexact) return Value{ .number = toF64(acc) };
    return acc;
}

// --- Rational accessors ---

const BigRat = struct {
    n: bigint.Managed,
    d: bigint.Managed,

    fn deinit(self: *BigRat) void {
        self.n.deinit();
        self.d.deinit();
    }

    fn initSet(alloc: std.mem.Allocator, n: i64, d: i64) ElzError!BigRat {
        var mn = bigint.Managed.initSet(alloc, n) catch return ElzError.OutOfMemory;
        errdefer mn.deinit();
        const md = bigint.Managed.initSet(alloc, d) catch return ElzError.OutOfMemory;
        return .{ .n = mn, .d = md };
    }

    fn clone(self: *const BigRat) ElzError!BigRat {
        var cn = self.n.clone() catch return ElzError.OutOfMemory;
        errdefer cn.deinit();
        const cd = self.d.clone() catch return ElzError.OutOfMemory;
        return .{ .n = cn, .d = cd };
    }
};

fn bigRatNorm(alloc: std.mem.Allocator, num_in: *const bigint.Managed, den_in: *const bigint.Managed) ElzError!BigRat {
    if (den_in.eqlZero()) return ElzError.DivisionByZero;
    if (num_in.eqlZero()) return BigRat.initSet(alloc, 0, 1);

    var n = num_in.clone() catch return ElzError.OutOfMemory;
    errdefer n.deinit();
    var d = den_in.clone() catch return ElzError.OutOfMemory;
    errdefer d.deinit();
    if (!d.isPositive()) {
        n.negate();
        d.negate();
    }
    var abs_n = n.clone() catch return ElzError.OutOfMemory;
    defer abs_n.deinit();
    abs_n.abs();
    var g = bigint.Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer g.deinit();
    g.gcd(&abs_n, &d) catch return ElzError.OutOfMemory;
    if (!(g.fits(i64) and (g.toInt(i64) catch 0) == 1)) {
        var rem = bigint.Managed.init(alloc) catch return ElzError.OutOfMemory;
        defer rem.deinit();
        var rn = bigint.Managed.init(alloc) catch return ElzError.OutOfMemory;
        defer rn.deinit();
        var rd = bigint.Managed.init(alloc) catch return ElzError.OutOfMemory;
        defer rd.deinit();
        rn.divTrunc(&rem, &n, &g) catch return ElzError.OutOfMemory;
        rd.divTrunc(&rem, &d, &g) catch return ElzError.OutOfMemory;
        n.swap(&rn);
        d.swap(&rd);
    }
    return .{ .n = n, .d = d };
}

fn bigRatAdd(alloc: std.mem.Allocator, a: *const BigRat, b: *const BigRat) ElzError!BigRat {
    var t1 = bigint.Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer t1.deinit();
    var t2 = bigint.Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer t2.deinit();
    var n = bigint.Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer n.deinit();
    var d = bigint.Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer d.deinit();
    t1.mul(&a.n, &b.d) catch return ElzError.OutOfMemory;
    t2.mul(&b.n, &a.d) catch return ElzError.OutOfMemory;
    n.add(&t1, &t2) catch return ElzError.OutOfMemory;
    d.mul(&a.d, &b.d) catch return ElzError.OutOfMemory;
    return bigRatNorm(alloc, &n, &d);
}

fn bigRatSub(alloc: std.mem.Allocator, a: *const BigRat, b: *const BigRat) ElzError!BigRat {
    var t1 = bigint.Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer t1.deinit();
    var t2 = bigint.Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer t2.deinit();
    var n = bigint.Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer n.deinit();
    var d = bigint.Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer d.deinit();
    t1.mul(&a.n, &b.d) catch return ElzError.OutOfMemory;
    t2.mul(&b.n, &a.d) catch return ElzError.OutOfMemory;
    n.sub(&t1, &t2) catch return ElzError.OutOfMemory;
    d.mul(&a.d, &b.d) catch return ElzError.OutOfMemory;
    return bigRatNorm(alloc, &n, &d);
}

fn bigRatLt(alloc: std.mem.Allocator, a: *const BigRat, b: *const BigRat) ElzError!bool {
    var lhs = bigint.Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer lhs.deinit();
    var rhs = bigint.Managed.init(alloc) catch return ElzError.OutOfMemory;
    defer rhs.deinit();
    lhs.mul(&a.n, &b.d) catch return ElzError.OutOfMemory;
    rhs.mul(&b.n, &a.d) catch return ElzError.OutOfMemory;
    return lhs.order(rhs) == .lt;
}

/// Converts a finite f64 to its exact reduced rational value with no range limit.
fn bigRatFromFloat(alloc: std.mem.Allocator, x: f64) ElzError!BigRat {
    if (std.math.isNan(x) or std.math.isInf(x)) return ElzError.InvalidArgument;
    if (x == 0) return BigRat.initSet(alloc, 0, 1);
    const fr = std.math.frexp(@abs(x));
    var mantissa: u64 = @intFromFloat(fr.significand * 9007199254740992.0); // 2^53
    var exp: i32 = fr.exponent - 53;
    if (mantissa != 0 and exp < 0) {
        const tz: i32 = @intCast(@ctz(mantissa));
        const trim = @min(tz, -exp);
        mantissa >>= @intCast(trim);
        exp += trim;
    }
    var n = bigint.Managed.initSet(alloc, mantissa) catch return ElzError.OutOfMemory;
    errdefer n.deinit();
    var d = bigint.Managed.initSet(alloc, 1) catch return ElzError.OutOfMemory;
    errdefer d.deinit();
    if (exp >= 0) {
        var shifted = bigint.Managed.init(alloc) catch return ElzError.OutOfMemory;
        defer shifted.deinit();
        shifted.shiftLeft(&n, @intCast(exp)) catch return ElzError.OutOfMemory;
        n.swap(&shifted);
    } else {
        var shifted = bigint.Managed.init(alloc) catch return ElzError.OutOfMemory;
        defer shifted.deinit();
        shifted.shiftLeft(&d, @intCast(-exp)) catch return ElzError.OutOfMemory;
        d.swap(&shifted);
    }
    if (x < 0) n.negate();
    return .{ .n = n, .d = d };
}

fn bigRatFromValue(alloc: std.mem.Allocator, v: Value) ElzError!BigRat {
    return switch (v) {
        .exact_integer, .bigint => blk: {
            var n = try bigint.fromValue(alloc, v);
            errdefer n.deinit();
            const d = bigint.Managed.initSet(alloc, 1) catch return ElzError.OutOfMemory;
            break :blk .{ .n = n, .d = d };
        },
        .rational => |r| blk: {
            var n = try bigint.fromValue(alloc, r.numerator);
            errdefer n.deinit();
            const d = try bigint.fromValue(alloc, r.denominator);
            break :blk .{ .n = n, .d = d };
        },
        .number => |n| bigRatFromFloat(alloc, n),
        else => ElzError.InvalidArgument,
    };
}

fn bigRatToValue(alloc: std.mem.Allocator, r: *const BigRat, inexact: bool) ElzError!Value {
    if (inexact) {
        const nv = try bigint.toValue(alloc, &r.n);
        const dv = try bigint.toValue(alloc, &r.d);
        return Value{ .number = bigint.ratioToF64(nv, dv) };
    }
    return bigint.normalizeRationalManaged(alloc, &r.n, &r.d);
}

pub fn numerator_fn(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    return switch (v) {
        .exact_integer, .bigint => v,
        .rational => |r| r.numerator,
        .number => |n| blk: {
            if (std.math.isNan(n) or std.math.isInf(n)) break :blk ElzError.InvalidArgument;
            if (@floor(n) == n) break :blk Value{ .number = n + 0.0 };
            var r = try bigRatFromFloat(env.allocator, n);
            defer r.deinit();
            const nv = try bigint.toValue(env.allocator, &r.n);
            break :blk Value{ .number = nv.asFloat().? };
        },
        else => ElzError.InvalidArgument,
    };
}

pub fn denominator_fn(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    return switch (v) {
        .exact_integer, .bigint => Value{ .exact_integer = 1 },
        .rational => |r| r.denominator,
        .number => |n| blk: {
            if (std.math.isNan(n) or std.math.isInf(n)) break :blk ElzError.InvalidArgument;
            if (@floor(n) == n) break :blk Value{ .number = 1.0 };
            var r = try bigRatFromFloat(env.allocator, n);
            defer r.deinit();
            const dv = try bigint.toValue(env.allocator, &r.d);
            break :blk Value{ .number = dv.asFloat().? };
        },
        else => ElzError.InvalidArgument,
    };
}

/// Simplest rational in [x_in, y_in], assuming 0 < x_in < y_in.
fn simplestPositive(alloc: std.mem.Allocator, x_in: *const BigRat, y_in: *const BigRat) ElzError!BigRat {
    var x = try x_in.clone();
    defer x.deinit();
    var y = try y_in.clone();
    defer y.deinit();

    var coeffs: std.ArrayListUnmanaged(bigint.Managed) = .empty;
    defer {
        for (coeffs.items) |*c| c.deinit();
        coeffs.deinit(alloc);
    }

    var res: BigRat = undefined;
    while (true) {
        var fx = bigint.Managed.init(alloc) catch return ElzError.OutOfMemory;
        defer fx.deinit();
        var rx = bigint.Managed.init(alloc) catch return ElzError.OutOfMemory;
        defer rx.deinit();
        fx.divFloor(&rx, &x.n, &x.d) catch return ElzError.OutOfMemory;

        var fy = bigint.Managed.init(alloc) catch return ElzError.OutOfMemory;
        defer fy.deinit();
        var ry = bigint.Managed.init(alloc) catch return ElzError.OutOfMemory;
        defer ry.deinit();
        fy.divFloor(&ry, &y.n, &y.d) catch return ElzError.OutOfMemory;

        if (rx.eqlZero()) {
            res = .{
                .n = fx.clone() catch return ElzError.OutOfMemory,
                .d = bigint.Managed.initSet(alloc, 1) catch return ElzError.OutOfMemory,
            };
            break;
        }
        if (fx.order(fy) == .eq) {
            // Next step: (y.d / ry, x.d / rx).
            const c = fx.clone() catch return ElzError.OutOfMemory;
            coeffs.append(alloc, c) catch return ElzError.OutOfMemory;
            const nx = BigRat{
                .n = y.d.clone() catch return ElzError.OutOfMemory,
                .d = ry.clone() catch return ElzError.OutOfMemory,
            };
            const ny = BigRat{
                .n = x.d.clone() catch return ElzError.OutOfMemory,
                .d = rx.clone() catch return ElzError.OutOfMemory,
            };
            x.deinit();
            y.deinit();
            x = nx;
            y = ny;
            continue;
        }
        var one = bigint.Managed.initSet(alloc, 1) catch return ElzError.OutOfMemory;
        defer one.deinit();
        var next_n = bigint.Managed.init(alloc) catch return ElzError.OutOfMemory;
        errdefer next_n.deinit();
        next_n.add(&fx, &one) catch return ElzError.OutOfMemory;
        res = .{
            .n = next_n,
            .d = bigint.Managed.initSet(alloc, 1) catch return ElzError.OutOfMemory,
        };
        break;
    }

    var i = coeffs.items.len;
    while (i > 0) {
        i -= 1;
        // res = coeffs[i] + 1/res = (coeffs[i] * res.n + res.d) / res.n
        var prod = bigint.Managed.init(alloc) catch return ElzError.OutOfMemory;
        defer prod.deinit();
        prod.mul(&coeffs.items[i], &res.n) catch return ElzError.OutOfMemory;
        var new_n = bigint.Managed.init(alloc) catch return ElzError.OutOfMemory;
        errdefer new_n.deinit();
        new_n.add(&prod, &res.d) catch return ElzError.OutOfMemory;
        const new_d = res.n;
        res.d.deinit();
        res = .{ .n = new_n, .d = new_d };
    }
    return bigRatNorm(alloc, &res.n, &res.d);
}

fn simplestRational(alloc: std.mem.Allocator, lo_in: *const BigRat, hi_in: *const BigRat) ElzError!BigRat {
    var lo = try lo_in.clone();
    defer lo.deinit();
    var hi = try hi_in.clone();
    defer hi.deinit();
    if (try bigRatLt(alloc, &hi, &lo)) {
        const tmp = lo;
        lo = hi;
        hi = tmp;
    }
    if (!try bigRatLt(alloc, &lo, &hi)) return lo.clone();
    var zero = try BigRat.initSet(alloc, 0, 1);
    defer zero.deinit();
    if (try bigRatLt(alloc, &zero, &lo)) return simplestPositive(alloc, &lo, &hi);
    if (try bigRatLt(alloc, &hi, &zero)) {
        var n_hi = try hi.clone();
        defer n_hi.deinit();
        n_hi.n.negate();
        var n_lo = try lo.clone();
        defer n_lo.deinit();
        n_lo.n.negate();
        var r = try simplestPositive(alloc, &n_hi, &n_lo);
        r.n.negate();
        return r;
    }
    return BigRat.initSet(alloc, 0, 1);
}

pub fn rationalize_fn(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 2) return ElzError.WrongArgumentCount;
    const alloc = env.allocator;
    var x = try bigRatFromValue(alloc, args.items[0]);
    defer x.deinit();
    var tol = try bigRatFromValue(alloc, args.items[1]);
    defer tol.deinit();
    tol.n.abs();
    var lo = try bigRatSub(alloc, &x, &tol);
    defer lo.deinit();
    var hi = try bigRatAdd(alloc, &x, &tol);
    defer hi.deinit();
    var result = try simplestRational(alloc, &lo, &hi);
    defer result.deinit();
    const inexact = args.items[0] == .number or args.items[1] == .number;
    return bigRatToValue(alloc, &result, inexact);
}

// --- R7RS numeric names and predicates ---

pub fn exact_integer_p(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    return Value{ .boolean = bigint.isInteger(args.items[0]) };
}

pub fn square_fn(interp: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    if (!v.isNumeric()) return interp.fail(ElzError.InvalidArgument, "square: expected a number, got {s}", .{core.typeName(v)});
    return numMul(v, v, env.allocator);
}

pub fn exact_integer_sqrt(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    if (v == .bigint) {
        if (!v.bigint.positive) return ElzError.InvalidArgument;
        const sr = try bigint.sqrtRem(env.allocator, v);
        return twoValues(sr.s, sr.r, env.allocator);
    }
    if (v != .exact_integer or v.exact_integer < 0) return ElzError.InvalidArgument;
    const n: u64 = @intCast(v.exact_integer);
    const s = isqrt(n);
    return twoValues(Value{ .exact_integer = @intCast(s) }, Value{ .exact_integer = @intCast(n - s * s) }, env.allocator);
}

pub fn finite_p(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    return switch (args.items[0]) {
        .exact_integer, .bigint, .rational => Value{ .boolean = true },
        .number => |n| Value{ .boolean = std.math.isFinite(n) },
        .complex => |c| Value{ .boolean = std.math.isFinite(c.real) and std.math.isFinite(c.imag) },
        else => ElzError.InvalidArgument,
    };
}

pub fn infinite_p(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    return switch (args.items[0]) {
        .exact_integer, .bigint, .rational => Value{ .boolean = false },
        .number => |n| Value{ .boolean = std.math.isInf(n) },
        .complex => |c| Value{ .boolean = std.math.isInf(c.real) or std.math.isInf(c.imag) },
        else => ElzError.InvalidArgument,
    };
}

pub fn nan_p(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    return switch (args.items[0]) {
        .exact_integer, .bigint, .rational => Value{ .boolean = false },
        .number => |n| Value{ .boolean = std.math.isNan(n) },
        .complex => |c| Value{ .boolean = std.math.isNan(c.real) or std.math.isNan(c.imag) },
        else => ElzError.InvalidArgument,
    };
}

// --- Floor and truncate division families ---

fn intDivArgs(args: core.ValueList) ElzError!IntDiv {
    const p = try integerDivArgs(args);
    if (p.a == std.math.minInt(i64) and p.b == -1) return ElzError.Overflow;
    return p;
}

fn bigDivValues(alloc: std.mem.Allocator, mode: bigint.DivMode, args: core.ValueList) ElzError!Value {
    const d = try bigDiv(alloc, mode, args);
    return twoValues(d.q, d.r, alloc);
}

fn twoValues(a: Value, b: Value, alloc: std.mem.Allocator) ElzError!Value {
    const items = alloc.alloc(Value, 2) catch return ElzError.OutOfMemory;
    items[0] = a;
    items[1] = b;
    const mv = alloc.create(core.MultiValues) catch return ElzError.OutOfMemory;
    mv.* = .{ .items = items };
    return Value{ .multi_values = mv };
}

pub fn floor_div(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (needsBigDiv(args)) return bigDivValues(env.allocator, .floor, args);
    const p = try intDivArgs(args);
    return twoValues(divResult(@divFloor(p.a, p.b), p.inexact), divResult(@mod(p.a, p.b), p.inexact), env.allocator);
}

pub fn floor_quotient(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (needsBigDiv(args)) return (try bigDiv(env.allocator, .floor, args)).q;
    const p = try intDivArgs(args);
    return divResult(@divFloor(p.a, p.b), p.inexact);
}

pub fn floor_remainder(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (needsBigDiv(args)) return (try bigDiv(env.allocator, .floor, args)).r;
    const p = try intDivArgs(args);
    return divResult(@mod(p.a, p.b), p.inexact);
}

pub fn truncate_div(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (needsBigDiv(args)) return bigDivValues(env.allocator, .trunc, args);
    const p = try intDivArgs(args);
    return twoValues(divResult(@divTrunc(p.a, p.b), p.inexact), divResult(@rem(p.a, p.b), p.inexact), env.allocator);
}

pub fn truncate_quotient(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (needsBigDiv(args)) return (try bigDiv(env.allocator, .trunc, args)).q;
    const p = try intDivArgs(args);
    return divResult(@divTrunc(p.a, p.b), p.inexact);
}

pub fn truncate_remainder(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (needsBigDiv(args)) return (try bigDiv(env.allocator, .trunc, args)).r;
    const p = try intDivArgs(args);
    return divResult(@rem(p.a, p.b), p.inexact);
}

// --- Complex accessors and constructors ---

fn realToF64(v: Value) ElzError!f64 {
    return switch (v) {
        .number, .exact_integer, .bigint, .rational => toF64(v),
        else => ElzError.InvalidArgument,
    };
}

pub fn make_rectangular(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 2) return ElzError.WrongArgumentCount;
    const re = try realToF64(args.items[0]);
    const im = try realToF64(args.items[1]);
    const c = env.allocator.create(core.Complex) catch return ElzError.OutOfMemory;
    c.* = .{ .real = re, .imag = im };
    return Value{ .complex = c };
}

pub fn make_polar(_: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 2) return ElzError.WrongArgumentCount;
    const mag = try realToF64(args.items[0]);
    const ang = try realToF64(args.items[1]);
    const c = env.allocator.create(core.Complex) catch return ElzError.OutOfMemory;
    c.* = .{ .real = mag * std.math.cos(ang), .imag = mag * std.math.sin(ang) };
    return Value{ .complex = c };
}

pub fn real_part(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    return switch (v) {
        .complex => |c| Value{ .number = c.real },
        .number, .exact_integer, .bigint, .rational => v,
        else => ElzError.InvalidArgument,
    };
}

pub fn imag_part(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    return switch (v) {
        .complex => |c| Value{ .number = c.imag },
        .number, .exact_integer, .bigint, .rational => Value{ .exact_integer = 0 },
        else => ElzError.InvalidArgument,
    };
}

pub fn magnitude(interp: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, fuel: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    if (v == .complex) {
        return Value{ .number = std.math.hypot(v.complex.real, v.complex.imag) };
    }
    return abs_fn(interp, env, args, fuel);
}

pub fn angle(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    return switch (v) {
        .complex => |c| Value{ .number = std.math.atan2(c.imag, c.real) },
        .number, .exact_integer, .bigint, .rational => if (toF64(v) < 0)
            Value{ .number = std.math.pi }
        else
            Value{ .exact_integer = 0 },
        else => ElzError.InvalidArgument,
    };
}

test "math primitives" {
    const allocator = std.testing.allocator;
    const testing = std.testing;
    var interp_stub: interpreter.Interpreter = .{
        .gc_state = undefined,
        .allocator = allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
        .root_env = undefined,
    };
    const env_stub = try core.Environment.init(allocator, null);
    defer {
        env_stub.bindings.deinit();
        allocator.destroy(env_stub);
    }
    var fuel: u64 = 1000;

    var args = core.ValueList.init(allocator);
    defer args.deinit();

    // exact + exact -> exact
    try args.append(Value{ .exact_integer = 1 });
    try args.append(Value{ .exact_integer = 2 });
    var result = try add(&interp_stub, env_stub, args, &fuel);
    try testing.expect(result == .exact_integer);
    try testing.expectEqual(@as(i64, 3), result.exact_integer);

    // exact - exact -> exact
    args.clearRetainingCapacity();
    try args.append(Value{ .exact_integer = 5 });
    try args.append(Value{ .exact_integer = 2 });
    result = try sub(&interp_stub, env_stub, args, &fuel);
    try testing.expect(result == .exact_integer);
    try testing.expectEqual(@as(i64, 3), result.exact_integer);

    // 1/3 rational
    args.clearRetainingCapacity();
    try args.append(Value{ .exact_integer = 1 });
    try args.append(Value{ .exact_integer = 3 });
    result = try div(&interp_stub, env_stub, args, &fuel);
    try testing.expect(result == .rational);
    try testing.expectEqual(@as(i64, 1), result.rational.numerator.exact_integer);
    try testing.expectEqual(@as(i64, 3), result.rational.denominator.exact_integer);
    allocator.destroy(result.rational);

    // div by zero
    args.clearRetainingCapacity();
    try args.append(Value{ .exact_integer = 6 });
    try args.append(Value{ .exact_integer = 0 });
    const div_err = div(&interp_stub, env_stub, args, &fuel);
    try testing.expectError(ElzError.DivisionByZero, div_err);

    // mixed exact + inexact -> inexact
    args.clearRetainingCapacity();
    try args.append(Value{ .exact_integer = 1 });
    try args.append(Value{ .number = 1.0 });
    result = try add(&interp_stub, env_stub, args, &fuel);
    try testing.expect(result == .number);
    try testing.expectEqual(@as(f64, 2.0), result.number);
}
