const std = @import("std");
const elz = @import("elz");

extern fn interp_report(name: [*]const u8, len: usize, status: c_int) void;
extern fn interp_panic(message: [*]const u8, len: usize) noreturn;
extern fn interp_host_write(ptr: [*]const u8, len: usize) void;
extern fn interp_host_time_ms() i64;
extern fn interp_host_sleep_ms(ms: u64) void;

pub const panic = std.debug.FullPanic(panic_handler);

fn panic_handler(message: []const u8, _: ?usize) noreturn {
    interp_panic(message.ptr, message.len);
}

var memory: [128 * 1024]u8 align(16) = undefined;
var output_buf: [64]u8 = undefined;
var output_len: usize = 0;

fn hostWrite(_: ?*anyopaque, bytes: []const u8) void {
    const space = output_buf.len - output_len;
    const n = @min(space, bytes.len);
    @memcpy(output_buf[output_len .. output_len + n], bytes[0..n]);
    output_len += n;
    interp_host_write(bytes.ptr, bytes.len);
}

fn hostTimeMs(_: ?*anyopaque) i64 {
    return interp_host_time_ms();
}

fn hostSleepMs(_: ?*anyopaque, ms: u64) void {
    interp_host_sleep_ms(ms);
}

fn check(ok: bool) error{CheckFailed}!void {
    if (!ok) return error.CheckFailed;
}

fn initMcu(buf: []u8) !elz.Interpreter {
    return elz.Interpreter.initInBuffer(buf, .{
        .enable_filesystem = false,
        .enable_process = false,
        .load_stdlib = false,
        .initial_vm_stack = 128,
        .initial_vm_frames = 32,
        .host = .{
            .write = hostWrite,
            .time_ms = hostTimeMs,
            .sleep_ms = hostSleepMs,
        },
    });
}

fn eval(interp: *elz.Interpreter, source: []const u8) !elz.Value {
    var fuel: u64 = 1_000_000;
    return interp.evalString(source, &fuel);
}

fn arithmetic() !void {
    var interp = try initMcu(&memory);
    defer interp.deinit();
    const res = try eval(&interp, "(+ 1 2 3 4 5)");
    try check(res == .exact_integer and res.exact_integer == 15);
}

fn closures() !void {
    var interp = try initMcu(&memory);
    defer interp.deinit();
    const res = try eval(&interp, "(let ((make (lambda (n) (lambda (x) (+ n x))))) ((make 40) 2))");
    try check(res == .exact_integer and res.exact_integer == 42);
}

fn big_rationals() !void {
    var interp = try initMcu(&memory);
    defer interp.deinit();
    const res = try eval(&interp, "(let ((d (expt 2 70))) (= (denominator (/ (+ d 1) d)) d))");
    try check(res == .boolean and res.boolean);
}

fn host_io() !void {
    output_len = 0;
    var interp = try initMcu(&memory);
    defer interp.deinit();
    _ = try eval(&interp, "(display \"ok\")");
    try check(std.mem.eql(u8, output_buf[0..output_len], "ok"));
}

fn host_clock() !void {
    var interp = try initMcu(&memory);
    defer interp.deinit();
    const res = try eval(&interp, "(>= (current-time-ms) 0)");
    try check(res == .boolean and res.boolean);
}

fn bounded_gc() !void {
    var interp = try initMcu(&memory);
    defer interp.deinit();
    const res = try eval(&interp, "(let loop ((n 300)) (if (= n 0) n (begin (cons n n) (loop (- n 1)))))");
    try check(res == .exact_integer and res.exact_integer == 0);
    try check(interp.gc_state.collections > 0);
    try check(interp.gc_state.heap.bytes_used <= memory.len);
}

fn bounds() !void {
    @memset(&memory, 0xa5);
    var interp = try initMcu(memory[16 .. memory.len - 16]);
    _ = try eval(&interp, "(let loop ((n 200)) (if (= n 0) n (begin (cons n n) (loop (- n 1)))))");
    interp.deinit();
    for (memory[0..16]) |b| try check(b == 0xa5);
    for (memory[memory.len - 16 ..]) |b| try check(b == 0xa5);
}

export fn interp_run_tests() c_int {
    const Case = struct { name: []const u8, run: *const fn () anyerror!void };
    const cases = [_]Case{
        .{ .name = "arithmetic", .run = arithmetic },
        .{ .name = "closures", .run = closures },
        .{ .name = "big_rationals", .run = big_rationals },
        .{ .name = "host_io", .run = host_io },
        .{ .name = "host_clock", .run = host_clock },
        .{ .name = "bounded_gc", .run = bounded_gc },
        .{ .name = "bounds", .run = bounds },
    };
    var failures: c_int = 0;
    for (cases) |case| {
        interp_report(case.name.ptr, case.name.len, -1);
        case.run() catch |err| {
            failures += 1;
            const name = @errorName(err);
            interp_report(name.ptr, name.len, 1);
            continue;
        };
        interp_report(case.name.ptr, case.name.len, 0);
    }
    return failures;
}
