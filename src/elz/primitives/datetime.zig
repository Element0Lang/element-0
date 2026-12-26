const std = @import("std");
const builtin = @import("builtin");
const core = @import("../core.zig");
const ElzError = @import("../errors.zig").ElzError;
const interpreter = @import("../interpreter.zig");

// 100-nanosecond intervals from 1601-01-01 (Windows FILETIME epoch) to 1970-01-01 (Unix epoch).
const filetime_unix_offset: i64 = 116444736000000000;

fn currentTimeMs() i64 {
    if (comptime builtin.os.tag == .freestanding) {
        return 0;
    } else if (comptime builtin.os.tag == .windows) {
        const filetime = std.os.windows.ntdll.RtlGetSystemTimePrecise();
        return @divFloor(filetime - filetime_unix_offset, 10_000);
    } else {
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.REALTIME, &ts);
        return @as(i64, ts.sec) * 1000 + @divFloor(@as(i64, ts.nsec), 1_000_000);
    }
}

fn sleepNs(ns: u64) void {
    if (comptime builtin.os.tag == .freestanding) {
        return;
    } else if (comptime builtin.os.tag == .windows) {
        // NtDelayExecution uses 100-ns intervals; negative value means relative delay.
        const delay: std.os.windows.LARGE_INTEGER = -@as(i64, @intCast((ns + 99) / 100));
        _ = std.os.windows.ntdll.NtDelayExecution(.FALSE, &delay);
    } else {
        const req: std.c.timespec = .{
            .sec = @intCast(ns / 1_000_000_000),
            .nsec = @intCast(ns % 1_000_000_000),
        };
        _ = std.c.nanosleep(&req, null);
    }
}

/// `current_time` returns the current Unix timestamp in seconds.
/// Syntax: (current-time)
/// Returns the number of seconds since the Unix epoch (1970-01-01 00:00:00 UTC).
pub fn current_time(interp: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!core.Value {
    if (args.items.len != 0) return ElzError.WrongArgumentCount;

    return core.Value{ .number = @floatFromInt(@divFloor(interp.nowMs(), 1000)) };
}

/// `current_time_ms` returns the current time in milliseconds since epoch.
/// Syntax: (current-time-ms)
/// Returns the number of milliseconds since the Unix epoch.
pub fn current_time_ms(interp: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!core.Value {
    if (args.items.len != 0) return ElzError.WrongArgumentCount;

    return core.Value{ .number = @floatFromInt(interp.nowMs()) };
}

/// `time_to_components` converts a Unix timestamp to date/time components.
/// Syntax: (time->components timestamp)
/// Returns a list: (year month day hour minute second)
/// Month is 1-12, day is 1-31.
pub fn time_to_components(interp: *interpreter.Interpreter, env: *core.Environment, args: core.ValueList, _: *u64) ElzError!core.Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;

    const ts_val = args.items[0];
    const secs_f = ts_val.asFloat() orelse return interp.fail(ElzError.InvalidArgument, "time->components: expected a number, got {s}", .{core.typeName(ts_val)});
    // Reject values that do not fit the epoch representation before casting;
    // `@intFromFloat` on an out-of-range value is illegal behavior.
    if (!std.math.isFinite(secs_f) or secs_f < 0 or secs_f >= 1e17) return ElzError.InvalidArgument;
    const timestamp: u64 = @intFromFloat(secs_f);

    // Convert timestamp to epoch seconds
    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = timestamp };
    const epoch_day = epoch_seconds.getEpochDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();

    const year = year_day.year;
    const month = @as(u8, @backingInt(month_day.month)); // 1-12
    const day = month_day.day_index + 1; // 1-31
    const hour = day_seconds.getHoursIntoDay();
    const minute = day_seconds.getMinutesIntoHour();
    const second = day_seconds.getSecondsIntoMinute();

    // Build list: (year month day hour minute second)
    // We build it in reverse order
    const pair6 = env.allocator.create(core.Pair) catch return ElzError.OutOfMemory;
    pair6.* = .{ .car = core.Value{ .number = @floatFromInt(second) }, .cdr = .nil };

    const pair5 = env.allocator.create(core.Pair) catch return ElzError.OutOfMemory;
    pair5.* = .{ .car = core.Value{ .number = @floatFromInt(minute) }, .cdr = core.Value{ .pair = pair6 } };

    const pair4 = env.allocator.create(core.Pair) catch return ElzError.OutOfMemory;
    pair4.* = .{ .car = core.Value{ .number = @floatFromInt(hour) }, .cdr = core.Value{ .pair = pair5 } };

    const pair3 = env.allocator.create(core.Pair) catch return ElzError.OutOfMemory;
    pair3.* = .{ .car = core.Value{ .number = @floatFromInt(day) }, .cdr = core.Value{ .pair = pair4 } };

    const pair2 = env.allocator.create(core.Pair) catch return ElzError.OutOfMemory;
    pair2.* = .{ .car = core.Value{ .number = @floatFromInt(month) }, .cdr = core.Value{ .pair = pair3 } };

    const pair1 = env.allocator.create(core.Pair) catch return ElzError.OutOfMemory;
    pair1.* = .{ .car = core.Value{ .number = @floatFromInt(year) }, .cdr = core.Value{ .pair = pair2 } };

    return core.Value{ .pair = pair1 };
}

/// `sleep_ms` pauses execution for the specified number of milliseconds.
/// Syntax: (sleep-ms milliseconds)
/// Returns unspecified.
pub fn sleep_ms(interp: *interpreter.Interpreter, _: *core.Environment, args: core.ValueList, _: *u64) ElzError!core.Value {
    if (args.items.len != 1) return ElzError.WrongArgumentCount;

    const ms_val = args.items[0];
    const ms = ms_val.asFloat() orelse return interp.fail(ElzError.InvalidArgument, "sleep-ms: expected a number, got {s}", .{core.typeName(ms_val)});
    if (!std.math.isFinite(ms) or ms < 0 or @floor(ms) != ms) return ElzError.InvalidArgument;
    // Cap at about 292 years so the nanosecond count fits in u64.
    if (ms > 9.2e12) return ElzError.InvalidArgument;

    if (interp.flags.host.sleep_ms) |f| {
        f(interp.flags.host.context, @intFromFloat(ms));
        return core.Value.unspecified;
    }

    const ns: u64 = @intFromFloat(ms * 1_000_000);
    sleepNs(ns);

    return core.Value.unspecified;
}

test "current_time returns number" {
    const testing = std.testing;
    var interp = interpreter.Interpreter.init(.{}) catch unreachable;
    defer interp.deinit();

    const args = core.ValueList.init(interp.allocator);
    const result = try current_time(&interp, interp.root_env, args, undefined);

    try testing.expect(result == .number);
    // Should be a reasonable Unix timestamp (after year 2020)
    try testing.expect(result.number > 1577836800); // 2020-01-01
}

test "current_time_ms returns number" {
    const testing = std.testing;
    var interp = interpreter.Interpreter.init(.{}) catch unreachable;
    defer interp.deinit();

    const args = core.ValueList.init(interp.allocator);
    const result = try current_time_ms(&interp, interp.root_env, args, undefined);

    try testing.expect(result == .number);
    // Should be a reasonable timestamp in milliseconds
    try testing.expect(result.number > 1577836800000); // 2020-01-01 in ms
}

test "sleep_ms accepts zero" {
    var interp = interpreter.Interpreter.init(.{}) catch unreachable;
    defer interp.deinit();

    var args = core.ValueList.init(interp.allocator);
    try args.append(core.Value{ .number = 0 });

    const result = try sleep_ms(&interp, interp.root_env, args, undefined);
    try std.testing.expect(result == .unspecified);
}

test "sleep_ms rejects negative milliseconds" {
    var interp = interpreter.Interpreter.init(.{}) catch unreachable;
    defer interp.deinit();

    var args = core.ValueList.init(interp.allocator);
    try args.append(core.Value{ .number = -1 });

    try std.testing.expectError(ElzError.InvalidArgument, sleep_ms(&interp, interp.root_env, args, undefined));
}

test "sleep_ms rejects fractional milliseconds" {
    var interp = interpreter.Interpreter.init(.{}) catch unreachable;
    defer interp.deinit();

    var args = core.ValueList.init(interp.allocator);
    try args.append(core.Value{ .number = 1.5 });

    try std.testing.expectError(ElzError.InvalidArgument, sleep_ms(&interp, interp.root_env, args, undefined));
}

test "time_to_components returns list" {
    const testing = std.testing;
    var interp = interpreter.Interpreter.init(.{}) catch unreachable;
    defer interp.deinit();

    // Test with a known timestamp: 2024-01-15 12:30:45 UTC
    // Unix timestamp for this is approximately 1705321845
    var args = core.ValueList.init(interp.allocator);
    try args.append(core.Value{ .number = 1705321845 });

    const result = try time_to_components(&interp, interp.root_env, args, undefined);

    try testing.expect(result == .pair);

    // First element should be the year (2024)
    const year = result.pair.car;
    try testing.expect(year == .number);
    try testing.expect(year.number == 2024);
}
