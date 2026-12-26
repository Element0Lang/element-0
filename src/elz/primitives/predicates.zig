const std = @import("std");
const core = @import("../core.zig");
const Value = core.Value;
const ElzError = @import("../errors.zig").ElzError;
const interpreter = @import("../interpreter.zig");

/// Checks if a value is a proper list (i.e., it ends with `nil`).
/// Uses Floyd's tortoise-and-hare algorithm to detect cycles.
pub fn isProperList(v: Value) bool {
    var slow = v;
    var fast = v;
    while (true) {
        if (fast != .pair) return fast == .nil;
        fast = fast.pair.cdr;
        if (fast != .pair) return fast == .nil;
        fast = fast.pair.cdr;
        slow = slow.pair.cdr;
        if (slow == .pair and fast == .pair and slow.pair == fast.pair) return false;
    }
}

/// Identity of a compound value, for cycle detection.
fn compoundPtr(v: Value) ?usize {
    return switch (v) {
        .pair => |p| @intFromPtr(p),
        .vector => |vec| @intFromPtr(vec),
        else => null,
    };
}

/// After this many comparisons, `equal?` starts recording the node pairs it has
/// visited so that circular structures terminate. The threshold keeps the common
/// case (finite data) free of the bookkeeping cost.
const cycle_check_after: usize = 10_000;

/// An iterative implementation of `equal?` that is not vulnerable to stack
/// overflow attacks and terminates on circular structures.
fn equal_values(allocator: std.mem.Allocator, val1: Value, val2: Value) !bool {
    var stack = std.ArrayListUnmanaged(struct { a: Value, b: Value }).empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, .{ .a = val1, .b = val2 });

    const NodePair = struct { a: usize, b: usize };
    var seen: std.AutoHashMapUnmanaged(NodePair, void) = .empty;
    defer seen.deinit(allocator);
    var steps: usize = 0;

    while (stack.pop()) |pair| {
        const a = pair.a;
        const b = pair.b;

        steps += 1;
        if (steps > cycle_check_after) {
            if (compoundPtr(a)) |pa| {
                if (compoundPtr(b)) |pb| {
                    // A node pair seen before is either equal or part of a cycle
                    // already being compared; either way, stop descending it.
                    const entry = try seen.getOrPut(allocator, .{ .a = pa, .b = pb });
                    if (entry.found_existing) continue;
                }
            }
        }

        // If two values are pointer-equivalent or identical immediate values,
        // they are equal. This is a fast path.
        if (is_eqv_internal(a, b)) {
            continue;
        }

        // If they are not eqv?, their types must be the same to be equal?.
        if (!std.mem.eql(u8, @tagName(a), @tagName(b))) {
            return false;
        }

        // Perform structural comparison based on type.
        switch (a) {
            .string => |s1| {
                if (!std.mem.eql(u8, s1.bytes, b.string.bytes)) return false;
            },
            .symbol => |s1| {
                if (!std.mem.eql(u8, s1, b.symbol)) return false;
            },
            .pair => |p1| {
                const p2 = b.pair;
                // Push cdr then car, so the stack (LIFO) processes car first.
                try stack.append(allocator, .{ .a = p1.cdr, .b = p2.cdr });
                try stack.append(allocator, .{ .a = p1.car, .b = p2.car });
            },
            .cell => |c1| {
                const c2 = b.cell;
                try stack.append(allocator, .{ .a = c1.content, .b = c2.content });
            },
            .vector => |v1| {
                const v2 = b.vector;
                if (v1.items.len != v2.items.len) return false;
                var k = v1.items.len;
                while (k > 0) {
                    k -= 1;
                    try stack.append(allocator, .{ .a = v1.items[k], .b = v2.items[k] });
                }
            },
            .bytevector => |bv1| {
                if (!std.mem.eql(u8, bv1.items, b.bytevector.items)) return false;
            },
            else => {
                // For all other types, if they have the same type but are not
                // `eqv?`, they are not `equal?`. This handles numbers, booleans,
                // characters, closures, etc.
                return false;
            },
        }
    }

    // The stack is empty and we never found a difference, so they are equal.
    return true;
}

/// Internal implementation of `eqv?`.
pub fn is_eqv_internal(a: Value, b: Value) bool {
    return switch (a) {
        .nil => b == .nil,
        .boolean => |av| switch (b) {
            .boolean => |bv| av == bv,
            else => false,
        },
        .number => |av| switch (b) {
            // 0.0 and -0.0 are numerically equal but not eqv? (R7RS 6.1).
            .number => |bv| av == bv and std.math.signbit(av) == std.math.signbit(bv),
            else => false,
        },
        .exact_integer => |av| switch (b) {
            .exact_integer => |bv| av == bv,
            else => false,
        },
        .bigint => switch (b) {
            .bigint => @import("../bigint.zig").order(a, b) == .eq,
            else => false,
        },
        .rational => |av| switch (b) {
            .rational => |bv| blk: {
                const bigint = @import("../bigint.zig");
                break :blk bigint.order(av.numerator, bv.numerator) == .eq and bigint.order(av.denominator, bv.denominator) == .eq;
            },
            else => false,
        },
        .complex => |av| switch (b) {
            .complex => |bv| av.real == bv.real and av.imag == bv.imag,
            else => false,
        },
        .character => |av| switch (b) {
            .character => |bv| av == bv,
            else => false,
        },
        .string => |av| switch (b) {
            .string => |bv| av == bv,
            else => false,
        },
        .pair => |av| switch (b) {
            .pair => |bv| av == bv,
            else => false,
        },
        .vm_closure => |av| switch (b) {
            .vm_closure => |bv| av == bv,
            else => false,
        },
        .procedure => |av| switch (b) {
            .procedure => |bv| av == bv,
            else => false,
        },
        .macro => |av| switch (b) {
            .macro => |bv| av == bv,
            else => false,
        },
        .foreign_procedure => |av| switch (b) {
            .foreign_procedure => |bv| av == bv,
            else => false,
        },
        .opaque_pointer => |av| switch (b) {
            .opaque_pointer => |bv| av == bv,
            else => false,
        },
        .symbol => |av| switch (b) {
            .symbol => |bv| std.mem.eql(u8, av, bv),
            else => false,
        },
        .cell => |av| switch (b) {
            .cell => |bv| av == bv,
            else => false,
        },
        .module => |av| switch (b) {
            .module => |bv| av == bv,
            else => false,
        },
        .vector => |av| switch (b) {
            .vector => |bv| av == bv,
            else => false,
        },
        .hash_map => |av| switch (b) {
            .hash_map => |bv| av == bv,
            else => false,
        },
        .port => |av| switch (b) {
            .port => |bv| av == bv,
            else => false,
        },
        .promise => |av| switch (b) {
            .promise => |bv| av == bv,
            else => false,
        },
        .multi_values => |av| switch (b) {
            .multi_values => |bv| av == bv,
            else => false,
        },
        .syntax_rules => |av| switch (b) {
            .syntax_rules => |bv| av == bv,
            else => false,
        },
        .bytevector => |av| switch (b) {
            .bytevector => |bv| av == bv,
            else => false,
        },
        .continuation => |av| switch (b) {
            .continuation => |bv| av == bv,
            else => false,
        },
        .escape => |av| switch (b) {
            .escape => |bv| av == bv,
            else => false,
        },
        .record_type => |av| switch (b) {
            .record_type => |bv| av == bv,
            else => false,
        },
        .record => |av| switch (b) {
            .record => |bv| av == bv,
            else => false,
        },
        .unspecified => b == .unspecified,
        .eof => b == .eof,
    };
}

/// `is_null` checks if a value is the empty list `()`.
///
/// Parameters:
/// - `args`: A `ValueList` containing a single value.
pub fn is_null(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    return Value{ .boolean = args.items[0] == .nil };
}

/// `is_boolean` checks if a value is a boolean (`#t` or `#f`).
///
/// Parameters:
/// - `args`: A `ValueList` containing a single value.
pub fn is_boolean(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    return Value{ .boolean = args.items[0] == .boolean };
}

/// `is_symbol` checks if a value is a symbol.
///
/// Parameters:
/// - `args`: A `ValueList` containing a single value.
pub fn is_symbol(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    return Value{ .boolean = args.items[0] == .symbol };
}

/// `is_number` checks if a value is a number.
///
/// Parameters:
/// - `args`: A `ValueList` containing a single value.
pub fn is_number(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    return Value{ .boolean = args.items[0].isNumeric() };
}

/// `exact_p` returns #t for exact numeric types.
pub fn exact_p(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    return Value{ .boolean = v == .exact_integer or v == .bigint or v == .rational };
}

/// `inexact_p` returns #t for inexact numeric types.
pub fn inexact_p(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    return Value{ .boolean = v == .number or v == .complex };
}

/// `rational_p` returns #t for exact integer/rational and finite reals.
pub fn rational_p(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    return Value{ .boolean = switch (v) {
        .exact_integer, .bigint, .rational => true,
        .number => |n| std.math.isFinite(n),
        else => false,
    } };
}

/// `real_p` returns #t for any real numeric type.
pub fn real_p(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    return Value{ .boolean = v == .number or v == .exact_integer or v == .bigint or v == .rational };
}

/// `complex_p` returns #t for any numeric type.
pub fn complex_p(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    return Value{ .boolean = args.items[0].isNumeric() };
}

/// `is_string` checks if a value is a string.
///
/// Parameters:
/// - `args`: A `ValueList` containing a single value.
pub fn is_string(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    return Value{ .boolean = args.items[0] == .string };
}

/// `is_list` checks if a value is a proper list.
///
/// Parameters:
/// - `args`: A `ValueList` containing a single value.
pub fn is_list(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    return Value{ .boolean = isProperList(args.items[0]) };
}

/// `is_pair` checks if a value is a pair.
///
/// Parameters:
/// - `args`: A `ValueList` containing a single value.
pub fn is_pair(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    return Value{ .boolean = args.items[0] == .pair };
}

/// `is_procedure` checks if a value is a procedure (primitive, closure, or foreign).
///
/// Parameters:
/// - `args`: A `ValueList` containing a single value.
pub fn is_procedure(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    // exhaustive switch to ensure we cover every Value variant
    return Value{ .boolean = switch (v) {
        .procedure, .vm_closure, .foreign_procedure, .continuation, .escape => true,
        else => false,
    } };
}

/// `is_char` checks if a value is a character.
pub fn is_char(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    return Value{ .boolean = args.items[0] == .character };
}

/// `is_integer` checks if a value is an integer (number with no fractional part).
pub fn is_integer(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    return Value{ .boolean = switch (v) {
        .exact_integer, .bigint => true,
        .number => |n| std.math.isFinite(n) and @floor(n) == n,
        else => false,
    } };
}

/// `logical_not` returns #t if the argument is #f, and #f otherwise.
pub fn logical_not(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    const v = args.items[0];
    // In Scheme, only #f is false; everything else is true
    const is_false = (v == .boolean and v.boolean == false);
    return Value{ .boolean = is_false };
}

/// `is_eqv` checks if two values are equivalent. `eqv?` is a finer-grained
/// equivalence relation than `equal?`. It returns `#t` if its arguments are `eq?`,
/// or if they are numbers or characters that are equal.
///
/// Parameters:
/// - `args`: A `ValueList` containing two values.
pub fn is_eqv(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 2) return ElzError.WrongArgumentCount;
    return Value{ .boolean = is_eqv_internal(args.items[0], args.items[1]) };
}

/// `is_eq` checks if two values are pointer-equivalent. For immediate values
/// like numbers and booleans, this is the same as `eqv?`. For heap-allocated
/// values like pairs and strings, it checks if they are the same object in memory.
///
/// Parameters:
/// - `args`: A `ValueList` containing two values.
pub fn is_eq(interp: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, fuel: *u64) ElzError!Value {
    return is_eqv(interp, env, args, fuel);
}

/// `is_equal` recursively compares two values for structural equality.
/// It returns `#t` if the values are `eqv?` or if they are pairs, strings, or
/// symbols with the same structure and content.
///
/// Parameters:
/// - `args`: A `ValueList` containing two values.
pub fn is_equal(interp: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 2) return ElzError.WrongArgumentCount;
    const eql = equal_values(interp.allocator, args.items[0], args.items[1]) catch |err| switch (err) {
        error.OutOfMemory => return ElzError.OutOfMemory,
    };
    return Value{ .boolean = eql };
}

test "predicate primitives" {
    const testing = std.testing;
    var interp = interpreter.Interpreter.init(.{}) catch unreachable;
    defer interp.deinit();
    var fuel: u64 = 1000;

    // Test is_null
    var args = core.ValueList.init(interp.allocator);
    try args.append(Value.nil);
    var result = try is_null(&interp, interp.root_env, args, &fuel);
    try testing.expect(result == .boolean and result.boolean == true);

    args.clearRetainingCapacity();
    try args.append(Value{ .number = 0 });
    result = try is_null(&interp, interp.root_env, args, &fuel);
    try testing.expect(result == .boolean and result.boolean == false);

    // Test is_boolean
    args.clearRetainingCapacity();
    try args.append(Value{ .boolean = true });
    result = try is_boolean(&interp, interp.root_env, args, &fuel);
    try testing.expect(result == .boolean and result.boolean == true);

    // Test is_eq
    args.clearRetainingCapacity();
    try args.append(Value{ .number = 1 });
    try args.append(Value{ .number = 1 });
    result = try is_eq(&interp, interp.root_env, args, &fuel);
    try testing.expect(result == .boolean and result.boolean == true);

    args.clearRetainingCapacity();
    try args.append(Value{ .number = 1 });
    try args.append(Value{ .number = 2 });
    result = try is_eq(&interp, interp.root_env, args, &fuel);
    try testing.expect(result == .boolean and result.boolean == false);

    // Test is_equal
    args.clearRetainingCapacity();
    const p1 = try interp.allocator.create(core.Pair);
    p1.* = .{ .car = core.Value{ .number = 1 }, .cdr = .nil };
    const list1 = core.Value{ .pair = p1 };

    const p2 = try interp.allocator.create(core.Pair);
    p2.* = .{ .car = core.Value{ .number = 1 }, .cdr = .nil };
    const list2 = core.Value{ .pair = p2 };

    try args.append(list1);
    try args.append(list2);
    result = try is_equal(&interp, interp.root_env, args, &fuel);
    try testing.expect(result == .boolean and result.boolean == true);
}

/// `promise_p` checks if a value is a promise.
/// Syntax: (promise? obj)
pub fn promise_p(_: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;
    return Value{ .boolean = args.items[0] == .promise };
}
