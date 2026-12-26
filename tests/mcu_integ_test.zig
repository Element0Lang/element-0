const std = @import("std");
const elz = @import("elz");
const testing = std.testing;

fn eval(interp: *elz.Interpreter, source: []const u8) !elz.Value {
    var fuel: u64 = 1_000_000;
    return interp.evalString(source, &fuel);
}

test "initInBuffer runs arithmetic, closures, rationals, shift, and GC in 128 KiB" {
    var memory: [128 * 1024 + 2]u8 align(16) = @splat(0xa5);
    const heap_slice = memory[1 .. memory.len - 1];

    var interp = try elz.Interpreter.initInBuffer(heap_slice, .{
        .enable_filesystem = false,
        .enable_process = false,
        .load_stdlib = false,
        .initial_vm_stack = 128,
        .initial_vm_frames = 32,
    });

    try testing.expectEqual(@as(i64, 6), (try eval(&interp, "(+ 1 2 3)")).exact_integer);
    try testing.expectEqual(@as(i64, 42), (try eval(&interp, "((lambda (x) (* x 6)) 7)")).exact_integer);
    try testing.expect((try eval(&interp, "(let ((d (expt 2 70))) (= (denominator (/ (+ d 1) d)) d))")).boolean);
    try testing.expectEqual(@as(i64, 5), (try eval(&interp, "(reset (+ 1 (shift k (+ (k 1) (k 2)))))")).exact_integer);

    const loop_res = try eval(&interp, "(let loop ((n 400)) (if (= n 0) n (begin (cons n n) (loop (- n 1)))))");
    try testing.expectEqual(@as(i64, 0), loop_res.exact_integer);
    try testing.expect(interp.gc_state.collections > 0);
    try testing.expect(interp.gc_state.heap.bytes_used <= heap_slice.len);

    interp.deinit();
    try testing.expectEqual(@as(u8, 0xa5), memory[0]);
    try testing.expectEqual(@as(u8, 0xa5), memory[memory.len - 1]);
}

test "initInBuffer rejects a buffer that is too small" {
    var tiny: [256]u8 align(16) = undefined;
    try testing.expectError(error.OutOfMemory, elz.Interpreter.initInBuffer(&tiny, .{
        .load_stdlib = false,
    }));
}

const FakeHost = struct {
    out: std.ArrayListUnmanaged(u8) = .empty,
    in_buf: []const u8 = "hello\nZ",
    in_pos: usize = 0,
    now_ms: i64 = 10_000,
    tick_ms: i64 = 0,
    slept_ms: u64 = 0,

    fn write(ctx: ?*anyopaque, bytes: []const u8) void {
        const self: *FakeHost = @ptrCast(@alignCast(ctx.?));
        self.out.appendSlice(testing.allocator, bytes) catch {};
    }

    fn readByte(ctx: ?*anyopaque) ?u8 {
        const self: *FakeHost = @ptrCast(@alignCast(ctx.?));
        if (self.in_pos >= self.in_buf.len) return null;
        const b = self.in_buf[self.in_pos];
        self.in_pos += 1;
        return b;
    }

    fn timeMs(ctx: ?*anyopaque) i64 {
        const self: *FakeHost = @ptrCast(@alignCast(ctx.?));
        const t = self.now_ms;
        self.now_ms += self.tick_ms;
        return t;
    }

    fn sleepMs(ctx: ?*anyopaque, ms: u64) void {
        const self: *FakeHost = @ptrCast(@alignCast(ctx.?));
        self.slept_ms += ms;
    }
};

test "host callbacks handle console I/O, clock, sleep, and time limits" {
    var memory: [128 * 1024]u8 align(16) = undefined;
    var host_state: FakeHost = .{};
    defer host_state.out.deinit(testing.allocator);

    var interp = try elz.Interpreter.initInBuffer(&memory, .{
        .enable_filesystem = false,
        .enable_process = false,
        .load_stdlib = false,
        .initial_vm_stack = 128,
        .initial_vm_frames = 32,
        .host = .{
            .context = &host_state,
            .write = FakeHost.write,
            .read_byte = FakeHost.readByte,
            .time_ms = FakeHost.timeMs,
            .sleep_ms = FakeHost.sleepMs,
        },
    });
    defer interp.deinit();

    _ = try eval(&interp, "(begin (display \"hello\") (newline))");
    try testing.expectEqualStrings("hello\n", host_state.out.items);

    const line = try eval(&interp, "(read-line)");
    try testing.expectEqualStrings("hello", line.string.bytes);
    const ch = try eval(&interp, "(read-char)");
    try testing.expectEqual(@as(u32, 'Z'), ch.character);

    try testing.expectEqual(@as(f64, 10_000.0), (try eval(&interp, "(current-time-ms)")).number);
    try testing.expectEqual(@as(f64, 10.0), (try eval(&interp, "(current-time)")).number);

    _ = try eval(&interp, "(sleep-ms 25)");
    try testing.expectEqual(@as(u64, 25), host_state.slept_ms);

    // Advance the fake clock on every query to trigger time_limit_ms.
    host_state.tick_ms = 50;
    interp.flags.time_limit_ms = 10;
    try testing.expectError(error.TimeLimitExceeded, eval(&interp, "(let loop ((n 2000)) (if (= n 0) n (loop (- n 1))))"));
}
