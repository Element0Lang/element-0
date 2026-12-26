/// Elz bytecode virtual machine.
///
/// Executes FuncProto bytecode produced by compiler.zig. The VM is
/// stack-based with explicit call frames and upvalue support.
///
/// Primitives (`.procedure`, `.foreign_procedure`) are invoked by building
/// a ValueList from the stack and calling the native function directly.
const std = @import("std");
const core = @import("core.zig");
const gc = @import("gc.zig");
const chunk = @import("chunk.zig");
const Value = core.Value;
const ElzError = core.ElzError;
const FuncProto = chunk.FuncProto;
const OpCode = chunk.OpCode;

// Upvalue, VmClosure, and CallFrame are defined in core.zig so that the Value
// union can reference VmClosure without importing the execution engine.
const Upvalue = core.Upvalue;
const VmClosure = core.VmClosure;
const CallFrame = core.CallFrame;

// ---------------------------------------------------------------------------
// VM
// ---------------------------------------------------------------------------

/// Upper bounds for the value stack and the call stack. Both start small and
/// grow on demand, so a VM borrowed for a primitive callback costs little.
const STACK_SIZE = 65536;
const FRAMES_SIZE = 65536;
const INITIAL_STACK_SIZE = 1024;
const INITIAL_FRAMES_SIZE = 128;

pub const VM = struct {
    interp: *@import("interpreter.zig").Interpreter,
    stack: []Value,
    stack_top: usize,
    frames: []CallFrame,
    frame_count: usize,
    /// Linked list of open upvalues (sorted by stack slot, innermost first).
    open_upvalues: ?*Upvalue,
    /// Optional fuel counter: decremented each instruction; returns ExecutionBudgetExceeded when 0.
    fuel: ?*u64 = null,
    /// Highest stack height reached, so a pooled VM only has to clear the part
    /// of the stack it actually used.
    high_water: usize = 0,
    /// Active reset prompts, innermost last. Per-VM, so a shift cannot see a
    /// prompt across a native (nested VM) boundary.
    prompts: std.ArrayListUnmanaged(Prompt) = .empty,
    /// Identity of the run in progress on this machine (see `runGuarded`).
    run_id: u64 = 0,

    pub const Prompt = core.Prompt;

    pub fn init(interp: *@import("interpreter.zig").Interpreter) !VM {
        const alloc = interp.allocator;
        const stack_cap = @max(@as(usize, 16), @min(STACK_SIZE, interp.flags.initial_vm_stack));
        const frames_cap = @max(@as(usize, 8), @min(FRAMES_SIZE, interp.flags.initial_vm_frames));
        const stack = try alloc.alloc(Value, stack_cap);
        const frames = try alloc.alloc(CallFrame, frames_cap);
        return .{
            .interp = interp,
            .stack = stack,
            .stack_top = 0,
            .frames = frames,
            .frame_count = 0,
            .open_upvalues = null,
        };
    }

    /// Clears the execution state so the instance can be reused. The used part
    /// of the value stack is cleared as well, so stale values do not keep
    /// objects reachable for the collector.
    pub fn reset(self: *VM) void {
        // An error may have unwound the run with upvalues still open on this
        // stack; closing them first copies the values into their cells so the
        // closure keeps working after the stack is cleared and reused.
        self.closeUpvaluesAbove(0);
        @memset(self.stack[0..@max(self.high_water, self.stack_top)], Value.unspecified);
        self.high_water = 0;
        self.stack_top = 0;
        self.frame_count = 0;
        self.open_upvalues = null;
        self.fuel = null;
        self.prompts.clearRetainingCapacity();
    }

    pub fn deinit(self: *VM) void {
        self.interp.allocator.free(self.stack);
        self.interp.allocator.free(self.frames);
        self.prompts.deinit(self.interp.allocator);
    }

    // -----------------------------------------------------------------------
    // Stack helpers
    // -----------------------------------------------------------------------

    pub fn push(self: *VM, val: Value) ElzError!void {
        if (self.stack_top >= self.stack.len) try self.ensureStack(self.stack_top + 1);
        self.stack[self.stack_top] = val;
        self.stack_top += 1;
        if (self.stack_top > self.high_water) self.high_water = self.stack_top;
    }

    /// Grows the value stack so that `needed` slots are addressable. Open
    /// upvalues point directly into the stack, so they are rebased onto the
    /// new buffer.
    fn ensureStack(self: *VM, needed: usize) ElzError!void {
        if (needed <= self.stack.len) return;
        if (needed > STACK_SIZE) return ElzError.StackOverflow;
        var new_len = self.stack.len * 2;
        while (new_len < needed) new_len *= 2;
        if (new_len > STACK_SIZE) new_len = STACK_SIZE;
        const new_stack = self.interp.allocator.alloc(Value, new_len) catch return ElzError.OutOfMemory;
        @memcpy(new_stack[0..self.stack.len], self.stack);
        @memset(new_stack[self.stack.len..], Value.unspecified);
        const old_base = @intFromPtr(self.stack.ptr);
        var cur = self.open_upvalues;
        while (cur) |u| : (cur = u.next) {
            switch (u.state) {
                .open => |ptr| {
                    const idx = (@intFromPtr(ptr) - old_base) / @sizeOf(Value);
                    u.state = .{ .open = &new_stack[idx] };
                },
                .closed => {},
            }
        }
        self.interp.allocator.free(self.stack);
        self.stack = new_stack;
    }

    /// Grows the call stack so that `needed` frames fit.
    fn ensureFrames(self: *VM, needed: usize) ElzError!void {
        if (needed <= self.frames.len) return;
        if (needed > FRAMES_SIZE) return ElzError.StackOverflow;
        var new_len = self.frames.len * 2;
        while (new_len < needed) new_len *= 2;
        if (new_len > FRAMES_SIZE) new_len = FRAMES_SIZE;
        const new_frames = self.interp.allocator.alloc(CallFrame, new_len) catch return ElzError.OutOfMemory;
        @memcpy(new_frames[0..self.frame_count], self.frames[0..self.frame_count]);
        self.interp.allocator.free(self.frames);
        self.frames = new_frames;
    }

    fn pop(self: *VM) Value {
        self.stack_top -= 1;
        return self.stack[self.stack_top];
    }

    fn peek(self: *VM, offset: usize) Value {
        return self.stack[self.stack_top - 1 - offset];
    }

    fn peekPtr(self: *VM, offset: usize) *Value {
        return &self.stack[self.stack_top - 1 - offset];
    }

    // -----------------------------------------------------------------------
    // Upvalue management
    // -----------------------------------------------------------------------

    fn captureUpvalue(self: *VM, slot: usize) !*Upvalue {
        // Walk the sorted list to find or insert at the right position.
        // List is sorted descending by pointer address (via slot index) so innermost
        // (highest) slots come first.
        const ptr = &self.stack[slot];
        var prev: ?*Upvalue = null;
        var cur = self.open_upvalues;
        while (cur) |u| {
            switch (u.state) {
                .open => |p| {
                    if (p == ptr) return u; // already captured
                    // Compare pointers to maintain sorted order (higher addresses first).
                    if (@intFromPtr(p) < @intFromPtr(ptr)) break;
                    prev = u;
                    cur = u.next;
                },
                .closed => {
                    prev = u;
                    cur = u.next;
                },
            }
        }
        const new_uv = try self.interp.allocator.create(Upvalue);
        new_uv.* = .{ .state = .{ .open = ptr }, .next = cur };
        if (prev) |p| {
            p.next = new_uv;
        } else {
            self.open_upvalues = new_uv;
        }
        return new_uv;
    }

    /// Points `uv` at `slot` of this stack and places it in the open list,
    /// removing any earlier entry for it first.
    fn reopenUpvalue(self: *VM, uv: *Upvalue, slot: usize) void {
        var prev: ?*Upvalue = null;
        var cur = self.open_upvalues;
        while (cur) |u| {
            if (u == uv) {
                if (prev) |p| p.next = u.next else self.open_upvalues = u.next;
                break;
            }
            prev = u;
            cur = u.next;
        }
        const ptr = &self.stack[slot];
        uv.state = .{ .open = ptr };
        prev = null;
        cur = self.open_upvalues;
        while (cur) |u| {
            switch (u.state) {
                .open => |p| {
                    if (@intFromPtr(p) < @intFromPtr(ptr)) break;
                },
                .closed => {},
            }
            prev = u;
            cur = u.next;
        }
        uv.next = cur;
        if (prev) |p| p.next = uv else self.open_upvalues = uv;
    }

    fn closeUpvaluesAbove(self: *VM, slot: usize) void {
        // Walk the full list and close all open upvalues that point to stack slots >= threshold.
        // `slot` may equal the buffer length, so compute the address instead of indexing.
        const threshold: usize = @intFromPtr(self.stack.ptr) + slot * @sizeOf(Value);
        var prev: ?*Upvalue = null;
        var cur = self.open_upvalues;
        while (cur) |u| {
            const next = u.next;
            switch (u.state) {
                .open => |ptr| if (@intFromPtr(ptr) >= threshold) {
                    u.close();
                    // Remove from list.
                    if (prev) |p| {
                        p.next = next;
                    } else {
                        self.open_upvalues = next;
                    }
                    cur = next;
                    continue;
                },
                else => {},
            }
            prev = u;
            cur = next;
        }
    }

    // -----------------------------------------------------------------------
    // Calling a value
    // -----------------------------------------------------------------------

    fn callValue(self: *VM, callee: Value, argc: u8, tail: bool) ElzError!void {
        switch (callee) {
            .vm_closure => |cl| {
                try self.callVmClosure(cl, argc, tail);
            },
            .procedure => |prim| {
                if (self.interp.runtime.callcc_fn) |callcc| {
                    if (prim == callcc) return self.captureFull(argc, tail);
                }
                var args = try self.buildArgList(argc); // pops args + callee
                defer args.deinit();
                var args_root: gc.Root = .{};
                self.interp.protect(&args_root, &args);
                defer args_root.deinit();
                self.interp.gc_state.paused += 1;
                defer self.interp.gc_state.paused -= 1;
                // A primitive that calls back into Elz (map, apply, ...) runs
                // the callee under the same fuel budget as this VM.
                var unlimited: u64 = std.math.maxInt(u64);
                const fuel_ptr: *u64 = self.fuel orelse &unlimited;
                const result = prim(self.interp, self.interp.root_env, args, fuel_ptr) catch |err|
                    return self.interp.describePrimitiveFailure(err, prim, args.items.len);
                try self.push(result);
            },
            .foreign_procedure => |ff| {
                var args = try self.buildArgList(argc);
                defer args.deinit();
                self.interp.gc_state.paused += 1;
                defer self.interp.gc_state.paused -= 1;
                const ffi_mod = @import("ffi.zig");
                const prev = ffi_mod.active_interp;
                const prev_fuel = ffi_mod.active_fuel;
                ffi_mod.active_interp = self.interp;
                ffi_mod.active_fuel = self.fuel;
                defer ffi_mod.active_interp = prev;
                defer ffi_mod.active_fuel = prev_fuel;
                const result = ff(self.interp.root_env, args) catch |err| switch (err) {
                    ElzError.ExecutionBudgetExceeded, ElzError.TimeLimitExceeded => return @errorCast(err),
                    else => return self.interp.failWith(ElzError.ForeignFunctionError, @errorName(err)),
                };
                try self.push(result);
            },
            .continuation => |cont| {
                if (argc != 1) return ElzError.WrongArgumentCount;
                const v = self.pop();
                _ = self.pop(); // the continuation value itself
                if (cont.full) |full| {
                    if (full.run_id == self.run_id) return self.reinstateFull(cont, v);
                    // Aimed at another run. An active ancestor run reinstates
                    // it when the error reaches it (`runGuarded`); a run that
                    // has already returned cannot be resumed, because the
                    // native frames between were never captured.
                    if (!self.interp.isActiveRun(full.run_id)) {
                        return self.interp.failWith(ElzError.InvalidArgument, "continuation invoked outside its VM run (continuations do not cross native frames)");
                    }
                    self.interp.runtime.cps.pending_cont = cont;
                    self.interp.runtime.cps.pending_value = v;
                    return ElzError.EscapeContinuationInvoked;
                }
                const caller_winders = self.interp.runtime.cps.winders;
                if (cont.winders.len > 0) {
                    var cont_root: gc.Root = .{};
                    self.interp.protect(&cont_root, &cont);
                    defer cont_root.deinit();
                    var val_root: gc.Root = .{};
                    self.interp.protect(&val_root, &v);
                    defer val_root.deinit();
                    var winders_root: gc.Root = .{};
                    self.interp.protect(&winders_root, &caller_winders);
                    defer winders_root.deinit();
                    try enterSegmentWinders(self.interp, cont.winders, self.fuel);
                }
                const base = self.stack_top;
                try self.ensureStack(base + cont.stack.len + 1);
                try self.ensureFrames(self.frame_count + cont.frames.len);
                // Reinstating the segment installs a fresh prompt around it.
                self.prompts.append(self.interp.allocator, .{
                    .stack_base = base,
                    .boundary_frames = self.frame_count,
                    .winders = caller_winders,
                }) catch return ElzError.OutOfMemory;
                @memcpy(self.stack[base .. base + cont.stack.len], cont.stack);
                self.stack_top = base + cont.stack.len;
                if (self.stack_top > self.high_water) self.high_water = self.stack_top;
                for (cont.frames) |fr| {
                    var nf = fr;
                    nf.stack_base += base;
                    self.frames[self.frame_count] = nf;
                    self.frame_count += 1;
                }
                // Closures created inside the segment hold the cells that were
                // closed at capture time. Re-open them onto the new copy so the
                // resumed frames and those closures share one location again;
                // the cell carries the latest value across invocations.
                for (cont.upvals) |cu| {
                    const slot = base + cu.offset;
                    self.stack[slot] = cu.upvalue.get();
                    self.reopenUpvalue(cu.upvalue, slot);
                }
                // The resume value becomes the value of the original shift.
                try self.push(v);
            },
            .escape => |esc| {
                if (argc != 1) return ElzError.WrongArgumentCount;
                const v = self.pop();
                _ = self.pop(); // the escape procedure itself
                if (!esc.active) {
                    return self.interp.failWith(ElzError.InvalidArgument, "escape continuation invoked outside its dynamic extent");
                }
                self.interp.runtime.cps.escape_value = v;
                self.interp.runtime.cps.escape_id = esc.id;
                return ElzError.EscapeContinuationInvoked;
            },
            .syntax_rules, .macro => {
                // Macros should have been expanded at compile time.
                return ElzError.NotAFunction;
            },
            else => {
                return self.interp.failWith(ElzError.NotAFunction, "attempt to call a non-procedure");
            },
        }
    }

    /// `(call/cc proc)` reached through the VM: captures the whole state of
    /// this run as a full continuation and calls `proc` with it. The frames
    /// stay live, so open upvalues are recorded but not closed; reinstating
    /// re-opens them onto the restored copy.
    fn captureFull(self: *VM, argc: u8, tail: bool) ElzError!void {
        if (argc != 1) return ElzError.WrongArgumentCount;
        const proc = self.pop();
        _ = self.pop(); // call/cc itself
        switch (proc) {
            .vm_closure, .procedure, .foreign_procedure, .continuation, .escape => {},
            else => return self.interp.fail(ElzError.InvalidArgument, "call/cc: expected a procedure, got {s}", .{core.typeName(proc)}),
        }
        const alloc = self.interp.allocator;
        var captured: std.ArrayListUnmanaged(core.Continuation.CapturedUpvalue) = .empty;
        var cur = self.open_upvalues;
        while (cur) |u| : (cur = u.next) {
            switch (u.state) {
                .open => |ptr| {
                    const offset = (@intFromPtr(ptr) - @intFromPtr(self.stack.ptr)) / @sizeOf(Value);
                    captured.append(alloc, .{ .upvalue = u, .offset = offset }) catch return ElzError.OutOfMemory;
                },
                .closed => {},
            }
        }
        const cont = alloc.create(core.Continuation) catch return ElzError.OutOfMemory;
        cont.* = .{
            .stack = alloc.dupe(Value, self.stack[0..self.stack_top]) catch return ElzError.OutOfMemory,
            .frames = alloc.dupe(CallFrame, self.frames[0..self.frame_count]) catch return ElzError.OutOfMemory,
            .upvals = captured.toOwnedSlice(alloc) catch return ElzError.OutOfMemory,
            .full = .{
                .prompts = alloc.dupe(Prompt, self.prompts.items) catch return ElzError.OutOfMemory,
                .winders = self.interp.runtime.cps.winders,
                .run_id = self.run_id,
            },
        };
        try self.push(proc);
        try self.push(Value{ .continuation = cont });
        try self.callValue(proc, 1, tail);
    }

    /// Replaces this run's state with a full continuation and delivers `v` as
    /// the value of the `call/cc` expression that captured it. Dynamic-wind
    /// frames are left and re-entered first.
    fn reinstateFull(self: *VM, cont: *core.Continuation, v: Value) ElzError!void {
        const full = cont.full.?;
        try rewind(self.interp, full.winders);
        // Every closure keeps its current values; the restored copy below is
        // then re-linked to the ones that were open at capture.
        self.closeUpvaluesAbove(0);
        try self.ensureStack(cont.stack.len + 1);
        try self.ensureFrames(cont.frames.len);
        @memcpy(self.stack[0..cont.stack.len], cont.stack);
        self.stack_top = cont.stack.len;
        if (self.stack_top > self.high_water) self.high_water = self.stack_top;
        @memcpy(self.frames[0..cont.frames.len], cont.frames);
        self.frame_count = cont.frames.len;
        self.prompts.clearRetainingCapacity();
        try self.prompts.appendSlice(self.interp.allocator, full.prompts);
        for (cont.upvals) |cu| {
            self.stack[cu.offset] = cu.upvalue.get();
            self.reopenUpvalue(cu.upvalue, cu.offset);
        }
        try self.push(v);
    }

    /// Runs the machine until the run's outermost frame returns. A full
    /// continuation aimed at this run is reinstated and the run continues; any
    /// other failure first pops the dynamic-wind frames pushed during the run
    /// and calls their `after` thunks, then propagates.
    pub fn runGuarded(self: *VM) ElzError!Value {
        const interp = self.interp;
        var machine_root: gc.Root = .{};
        interp.protect(&machine_root, self);
        defer machine_root.deinit();
        interp.runtime.run_counter += 1;
        self.run_id = interp.runtime.run_counter;
        interp.runtime.active_runs.append(interp.allocator, self.run_id) catch return ElzError.OutOfMemory;
        defer _ = interp.runtime.active_runs.pop();
        const entry_winders = interp.runtime.cps.winders;
        var winders_root: gc.Root = .{};
        interp.protect(&winders_root, &entry_winders);
        defer winders_root.deinit();
        while (true) {
            const result = self.run() catch |err| {
                if (err == ElzError.EscapeContinuationInvoked) {
                    if (interp.runtime.cps.pending_cont) |cont| {
                        if (cont.full.?.run_id == self.run_id) {
                            interp.runtime.cps.pending_cont = null;
                            const v = interp.runtime.cps.pending_value;
                            interp.runtime.cps.pending_value = .unspecified;
                            try self.reinstateFull(cont, v);
                            continue;
                        }
                    }
                }
                unwindWinders(interp, entry_winders);
                return err;
            };
            return result;
        }
    }

    pub fn callVmClosure(self: *VM, cl: *VmClosure, argc: u8, tail: bool) ElzError!void {
        const proto = cl.proto;
        const expected = proto.arity;
        const variadic = proto.variadic;

        if (!variadic and argc != expected) {
            return self.interp.fail(ElzError.WrongArgumentCount, "{s}: expected {d} argument{s}, got {d}", .{ proto.name, expected, if (expected == 1) "" else "s", argc });
        }
        if (variadic and argc < expected) {
            return self.interp.fail(ElzError.WrongArgumentCount, "{s}: expected at least {d} argument{s}, got {d}", .{ proto.name, expected, if (expected == 1) "" else "s", argc });
        }

        if (tail and self.frame_count > 0) {
            // Tail call: reuse current frame.
            const frame = &self.frames[self.frame_count - 1];
            // Close upvalues for the current frame before reuse.
            self.closeUpvaluesAbove(frame.stack_base);
            // Slide args down to the ORIGINAL frame base, not callee_pos.
            // This ensures return_val restores stack_top to the correct position
            // for the outer caller, regardless of how deep in the frame the callee
            // was found (e.g. a letrec-bound variable at slot N).
            const callee_pos = self.stack_top - argc - 1;
            const new_base = frame.stack_base;
            for (0..argc) |i| {
                self.stack[new_base + i] = self.stack[callee_pos + 1 + i];
            }
            self.stack_top = new_base + argc;
            // Handle variadic rest argument.
            if (variadic) {
                try self.buildRestArg(expected, argc, new_base);
            }
            // Pad only to arity (parameters); body code initialises any extra locals.
            while (self.stack_top < new_base + expected) {
                try self.push(.unspecified);
            }
            frame.closure = cl;
            frame.ip = 0;
            frame.stack_base = new_base;
        } else {
            try self.ensureFrames(self.frame_count + 1);
            // Non-tail call: push new frame.
            const callee_pos = self.stack_top - argc - 1;
            const stack_base = callee_pos;
            // Slide args to replace callee slot.
            for (0..argc) |i| {
                self.stack[callee_pos + i] = self.stack[callee_pos + 1 + i];
            }
            self.stack_top = callee_pos + argc;
            // Handle variadic rest argument.
            if (variadic) {
                try self.buildRestArg(expected, argc, callee_pos);
            }
            // Pad only to arity (parameters); body code initialises any extra locals.
            while (self.stack_top < stack_base + expected) {
                try self.push(.unspecified);
            }
            self.frames[self.frame_count] = .{
                .closure = cl,
                .ip = 0,
                .stack_base = stack_base,
            };
            self.frame_count += 1;
        }
    }

    fn buildRestArg(self: *VM, arity: u8, argc: u8, base: usize) !void {
        // Build a list from args[arity..argc] and store at stack[base + arity].
        var rest: Value = .nil;
        var i = argc;
        while (i > arity) {
            i -= 1;
            const pair = try self.interp.allocator.create(core.Pair);
            pair.* = .{ .car = self.stack[base + i], .cdr = rest };
            rest = Value{ .pair = pair };
        }
        try self.ensureStack(base + arity + 1);
        self.stack_top = base + arity + 1;
        if (self.stack_top > self.high_water) self.high_water = self.stack_top;
        self.stack[base + arity] = rest;
    }

    fn buildArgList(self: *VM, argc: u8) !core.ValueList {
        var args = core.ValueList.init(self.interp.allocator);
        const start = self.stack_top - argc;
        for (start..self.stack_top) |i| {
            try args.append(self.stack[i]);
        }
        // Pop args and callee from stack.
        self.stack_top -= @as(usize, argc) + 1;
        return args;
    }

    // -----------------------------------------------------------------------
    // Main execution loop
    // -----------------------------------------------------------------------

    pub fn run(self: *VM) ElzError!Value {
        while (true) {
            self.interp.gc_state.checkpoint(self.interp);
            if (self.frame_count == 0) return self.pop();
            const frame = &self.frames[self.frame_count - 1];
            const proto = frame.closure.proto;

            if (frame.ip >= proto.instructions.items.len) {
                return ElzError.InvalidArgument; // Should not happen with return_val
            }

            const instr = proto.instructions.items[frame.ip];
            frame.ip += 1;

            // Time budget check — delegates to the shared implementation on Interpreter.
            try self.interp.checkTimeBudget();

            // Step-count fuel check.
            if (self.fuel) |f| {
                if (f.* == 0) return ElzError.ExecutionBudgetExceeded;
                f.* -= 1;
            }

            switch (instr.op) {
                // --- Constants ---
                .load_nil => try self.push(.nil),
                .load_true => try self.push(.{ .boolean = true }),
                .load_false => try self.push(.{ .boolean = false }),
                .load_unspecified => try self.push(.unspecified),
                .load_const => {
                    const val = proto.constants.items[instr.bx];
                    try self.push(val);
                },

                // --- Variables ---
                .load_local => {
                    try self.push(self.stack[frame.stack_base + instr.a]);
                },
                .store_local => {
                    self.stack[frame.stack_base + instr.a] = self.peek(0);
                },
                .load_upval => {
                    const uv = frame.closure.upvals[instr.a].?;
                    try self.push(uv.get());
                },
                .store_upval => {
                    const uv = frame.closure.upvals[instr.a].?;
                    uv.set(self.peek(0));
                },
                .load_global => {
                    const name_val = proto.constants.items[instr.bx];
                    if (name_val != .symbol) return ElzError.InvalidArgument;
                    const env = proto.env orelse self.interp.root_env;
                    const val = env.lookup(name_val.symbol) orelse blk: {
                        // A hygiene-renamed identifier may resolve in the macro's
                        // defining library environment, or fall back to its base
                        // name in the current environment.
                        var name = name_val.symbol;
                        while (self.interp.compiler.hygiene_aliases.get(name)) |alias| {
                            if (alias.def_env) |def_env| {
                                if (def_env.lookup(alias.base)) |v| break :blk v;
                            }
                            name = alias.base;
                            if (env.lookup(name)) |v| break :blk v;
                        }
                        name = name_val.symbol;
                        while (@import("macros.zig").hygieneBase(name)) |base| {
                            name = base;
                            if (env.lookup(name)) |v| break :blk v;
                        }
                        return self.interp.fail(ElzError.SymbolNotFound, "Symbol '{s}' not found.", .{name_val.symbol});
                    };
                    try self.push(val);
                },
                .store_global => {
                    const name_val = proto.constants.items[instr.bx];
                    if (name_val != .symbol) return ElzError.InvalidArgument;
                    const env = proto.env orelse self.interp.root_env;
                    const val = self.peek(0);
                    // `set!` requires an existing binding. Inside a library,
                    // inherited built-in bindings cannot be mutated.
                    var updated = try env.updateLocal(name_val.symbol, val);
                    var target = name_val.symbol;
                    if (!updated) {
                        var name = name_val.symbol;
                        while (self.interp.compiler.hygiene_aliases.get(name)) |alias| {
                            if (alias.def_env) |def_env| {
                                if (try def_env.updateLocal(alias.base, val)) {
                                    updated = true;
                                    break;
                                }
                            }
                            name = alias.base;
                            target = name;
                            if (try env.updateLocal(name, val)) {
                                updated = true;
                                break;
                            }
                        }
                    }
                    if (!updated) {
                        var name = name_val.symbol;
                        while (@import("macros.zig").hygieneBase(name)) |base| {
                            name = base;
                            target = name;
                            if (try env.updateLocal(name, val)) {
                                updated = true;
                                break;
                            }
                        }
                    }
                    if (!updated) {
                        if (env.contains(target)) {
                            if (env == self.interp.root_env) {
                                try env.set(target, val);
                            } else {
                                return self.interp.fail(ElzError.InvalidArgument, "Cannot set! imported binding '{s}'.", .{target});
                            }
                        } else {
                            return self.interp.fail(ElzError.SymbolNotFound, "Cannot set! unbound symbol '{s}'.", .{name_val.symbol});
                        }
                    }
                },
                .define_global => {
                    const name_val = proto.constants.items[instr.bx];
                    if (name_val != .symbol) return ElzError.InvalidArgument;
                    const env = proto.env orelse self.interp.root_env;
                    const val = self.pop();
                    try env.set(name_val.symbol, val);
                    try self.push(.unspecified);
                },

                // --- Control flow ---
                .jump => {
                    frame.ip = @intCast(@as(i64, @intCast(frame.ip)) + instr.offset);
                },
                .jump_if_false => {
                    const cond = self.pop();
                    if (!isTruthy(cond)) {
                        frame.ip = @intCast(@as(i64, @intCast(frame.ip)) + instr.offset);
                    }
                },

                // --- Calls ---
                .call => {
                    const argc = instr.a;
                    const callee = self.peek(argc);
                    try self.callValue(callee, argc, false);
                },
                .tail_call => {
                    const argc = instr.a;
                    const callee = self.peek(argc);
                    switch (callee) {
                        .vm_closure => |cl| try self.callVmClosure(cl, argc, true),
                        else => try self.callValue(callee, argc, false),
                    }
                },
                .return_val => {
                    const result = self.pop();
                    // Close upvalues for this frame.
                    self.closeUpvaluesAbove(frame.stack_base);
                    // Pop frame.
                    self.frame_count -= 1;
                    // Restore stack to just before this frame's callee slot.
                    self.stack_top = frame.stack_base;
                    if (self.frame_count == 0) {
                        return result;
                    }
                    try self.push(result);
                    // Returning into the frame that pushed a prompt ends its extent.
                    while (self.prompts.items.len > 0 and
                        self.prompts.items[self.prompts.items.len - 1].boundary_frames >= self.frame_count)
                    {
                        _ = self.prompts.pop();
                    }
                },

                .reset_prompt => {
                    const thunk = self.pop();
                    try self.prompts.append(self.interp.allocator, .{
                        .stack_base = self.stack_top,
                        .boundary_frames = self.frame_count,
                        .winders = self.interp.runtime.cps.winders,
                    });
                    try self.push(thunk);
                    try self.callValue(thunk, 0, false);
                },

                .shift_capture => {
                    const handler = self.pop();
                    if (self.prompts.items.len == 0) {
                        return self.interp.failWith(ElzError.InvalidArgument, "shift: no enclosing reset in this extent (prompts do not cross native frames)");
                    }
                    const p = self.prompts.items[self.prompts.items.len - 1];
                    const alloc = self.interp.allocator;
                    const target_winders = commonWinder(self.interp.runtime.cps.winders, p.winders);
                    var captured_winders: std.ArrayListUnmanaged(core.Continuation.SavedWinder) = .empty;
                    {
                        var cur_w = self.interp.runtime.cps.winders;
                        while (cur_w != target_winders) : (cur_w = cur_w.?.next) {
                            const w = cur_w.?;
                            captured_winders.append(alloc, .{ .before = w.before, .after = w.after }) catch return ElzError.OutOfMemory;
                        }
                        std.mem.reverse(core.Continuation.SavedWinder, captured_winders.items);
                    }
                    // Remember which upvalues are open into the captured region,
                    // then close them so closures keep working while the
                    // segment is not on the stack. Reinstating re-opens them.
                    var captured: std.ArrayListUnmanaged(core.Continuation.CapturedUpvalue) = .empty;
                    {
                        const threshold: usize = @intFromPtr(self.stack.ptr) + p.stack_base * @sizeOf(Value);
                        var cur = self.open_upvalues;
                        while (cur) |u| : (cur = u.next) {
                            switch (u.state) {
                                .open => |ptr| if (@intFromPtr(ptr) >= threshold) {
                                    const offset = (@intFromPtr(ptr) - threshold) / @sizeOf(Value);
                                    captured.append(alloc, .{ .upvalue = u, .offset = offset }) catch return ElzError.OutOfMemory;
                                },
                                .closed => {},
                            }
                        }
                    }
                    self.closeUpvaluesAbove(p.stack_base);
                    const seg_stack = alloc.dupe(Value, self.stack[p.stack_base..self.stack_top]) catch return ElzError.OutOfMemory;
                    const seg_frames = alloc.dupe(CallFrame, self.frames[p.boundary_frames..self.frame_count]) catch return ElzError.OutOfMemory;
                    for (seg_frames) |*fr| fr.stack_base -= p.stack_base;
                    const cont = alloc.create(core.Continuation) catch return ElzError.OutOfMemory;
                    cont.* = .{
                        .stack = seg_stack,
                        .frames = seg_frames,
                        .upvals = captured.toOwnedSlice(alloc) catch return ElzError.OutOfMemory,
                        .winders = captured_winders.toOwnedSlice(alloc) catch return ElzError.OutOfMemory,
                    };
                    // Unwind to the prompt; the prompt stays for the handler body.
                    self.stack_top = p.stack_base;
                    self.frame_count = p.boundary_frames;
                    if (self.interp.runtime.cps.winders != target_winders) {
                        var handler_root: gc.Root = .{};
                        self.interp.protect(&handler_root, &handler);
                        defer handler_root.deinit();
                        var cont_root: gc.Root = .{};
                        self.interp.protect(&cont_root, &cont);
                        defer cont_root.deinit();
                        var target_root: gc.Root = .{};
                        self.interp.protect(&target_root, &target_winders);
                        defer target_root.deinit();
                        try leaveWinders(self.interp, target_winders, self.fuel);
                    }
                    try self.push(handler);
                    try self.push(Value{ .continuation = cont });
                    try self.callValue(handler, 1, false);
                },

                // --- Stack ---
                .pop => _ = self.pop(),
                .dup => try self.push(self.peek(0)),
                .swap => {
                    const a = self.pop();
                    const b = self.pop();
                    try self.push(a);
                    try self.push(b);
                },

                // --- Pairs ---
                .cons => {
                    const cdr = self.pop();
                    const car = self.pop();
                    const pair = try self.interp.allocator.create(core.Pair);
                    pair.* = .{ .car = car, .cdr = cdr };
                    try self.push(Value{ .pair = pair });
                },
                .car_op => {
                    const v = self.pop();
                    if (v != .pair) return ElzError.InvalidArgument;
                    try self.push(v.pair.car);
                },
                .cdr_op => {
                    const v = self.pop();
                    if (v != .pair) return ElzError.InvalidArgument;
                    try self.push(v.pair.cdr);
                },

                // --- Closures ---
                .make_closure => {
                    const sub_proto = proto.sub_protos.items[instr.bx];
                    const upval_count = sub_proto.upval_descs.items.len;
                    const cl = try self.interp.allocator.create(VmClosure);
                    const upvals = try self.interp.allocator.alloc(?*Upvalue, upval_count);
                    @memset(upvals, null);
                    cl.* = .{ .proto = sub_proto, .upvals = upvals };
                    try self.push(Value{ .vm_closure = cl });
                },
                .capture_local => {
                    // Follows make_closure: a=local_slot, b=upvalue_fill_index.
                    const cl = self.peek(0).vm_closure;
                    const slot = frame.stack_base + instr.a;
                    const uv = try self.captureUpvalue(slot);
                    cl.upvals[instr.b] = uv;
                },
                .capture_upval => {
                    // Follows make_closure: a=parent_upval_index, b=upvalue_fill_index.
                    const cl = self.peek(0).vm_closure;
                    const parent_uv = frame.closure.upvals[instr.a].?;
                    cl.upvals[instr.b] = parent_uv;
                },
                .close_upval => {
                    self.closeUpvaluesAbove(frame.stack_base + instr.a);
                },

                // --- Aggregate constructors ---
                .make_list => {
                    var result: Value = .nil;
                    var i = instr.a;
                    while (i > 0) {
                        i -= 1;
                        const item = self.stack[self.stack_top - instr.a + i];
                        const pair = try self.interp.allocator.create(core.Pair);
                        pair.* = .{ .car = item, .cdr = result };
                        result = Value{ .pair = pair };
                    }
                    self.stack_top -= instr.a;
                    try self.push(result);
                },
                .make_vector => {
                    const count = instr.a;
                    const vec = try self.interp.allocator.create(core.Vector);
                    const items = try self.interp.allocator.alloc(Value, count);
                    var i: u8 = count;
                    while (i > 0) {
                        i -= 1;
                        items[i] = self.pop();
                    }
                    vec.* = .{ .items = items };
                    try self.push(Value{ .vector = vec });
                },
                .list_to_vector => {
                    var args = core.ValueList.init(self.interp.allocator);
                    args.items = self.stack[self.stack_top - 1 .. self.stack_top];
                    var unlimited: u64 = std.math.maxInt(u64);
                    const result = try @import("primitives/vectors.zig").list_to_vector(self.interp, self.interp.root_env, args, self.fuel orelse &unlimited);
                    _ = self.pop();
                    try self.push(result);
                },
                .append_lists => {
                    var args = core.ValueList.init(self.interp.allocator);
                    args.items = self.stack[self.stack_top - 2 .. self.stack_top];
                    var unlimited: u64 = std.math.maxInt(u64);
                    const result = try @import("primitives/lists.zig").append(self.interp, self.interp.root_env, args, self.fuel orelse &unlimited);
                    self.stack_top -= 2;
                    try self.push(result);
                },
                .values_pack => {
                    const count = instr.a;
                    const mv = try self.interp.allocator.create(core.MultiValues);
                    const items = try self.interp.allocator.alloc(Value, count);
                    var i: u8 = count;
                    while (i > 0) {
                        i -= 1;
                        items[i] = self.pop();
                    }
                    mv.* = .{ .items = items };
                    try self.push(Value{ .multi_values = mv });
                },
            }
        }
    }

    // -----------------------------------------------------------------------
    // Execute a top-level FuncProto
    // -----------------------------------------------------------------------

    fn recordBacktrace(self: *VM) void {
        const interp = self.interp;
        const max = @import("interpreter.zig").MAX_BACKTRACE_FRAMES;
        var i = self.frame_count;
        while (i > 0 and interp.last_error.backtrace.items.len < max) {
            i -= 1;
            const fr = self.frames[i];
            const ip = if (fr.ip > 0) fr.ip - 1 else 0;
            const lines = fr.closure.proto.lines.items;
            interp.last_error.backtrace.append(interp.allocator, .{
                .name = fr.closure.proto.name,
                .file = fr.closure.proto.source_file,
                .line = if (ip < lines.len) lines[ip] else 0,
            }) catch return;
        }
    }

    pub fn runProto(self: *VM, proto: *FuncProto, fuel: ?*u64) ElzError!Value {
        self.fuel = fuel;
        const cl = try self.interp.allocator.create(VmClosure);
        cl.* = .{ .proto = proto, .upvals = &.{} };
        self.frames[0] = .{ .closure = cl, .ip = 0, .stack_base = 0 };
        self.frame_count = 1;
        self.prompts.clearRetainingCapacity();
        // Start with an empty working stack. The body code is responsible for
        // initialising its own locals (letrec emits load_false, let pushes init values).
        self.stack_top = 0;
        const result = self.runGuarded() catch |err| {
            // A continuation jump on its way to an outer run is not a failure.
            if (err == ElzError.EscapeContinuationInvoked) {
                self.closeUpvaluesAbove(0);
                return err;
            }
            // Record the source location of the failing instruction. Keep the
            // innermost location when nested VM runs propagate the error.
            if (self.frame_count > 0 and self.interp.last_error.line == null) {
                const fr = self.frames[self.frame_count - 1];
                const ip = if (fr.ip > 0) fr.ip - 1 else 0;
                const lines = fr.closure.proto.lines.items;
                if (ip < lines.len and lines[ip] != 0) {
                    self.interp.last_error.line = lines[ip];
                    self.interp.last_error.file = fr.closure.proto.source_file;
                }
            }
            // Nested VM runs unwind innermost first, so appending here keeps
            // the whole backtrace ordered from the failure outwards.
            if (self.interp.last_error.collect_backtrace) self.recordBacktrace();
            self.closeUpvaluesAbove(0);
            return err;
        };
        // Close all open upvalues before the stack is freed: this copies any open
        // upvalue values into the cell so subsequent accesses via the closed pointer
        // (from callProc or runFromEval) see valid values.
        self.closeUpvaluesAbove(0);
        return result;
    }
};

// ---------------------------------------------------------------------------
// VM pool
//
// A primitive that calls back into Elz (`map`, `apply`, `dynamic-wind`, ...)
// runs the callee on a nested VM. Allocating one per call would hand the
// collector a fresh multi-megabyte stack for every list element, so idle
// instances are kept on the interpreter and reused.
// ---------------------------------------------------------------------------

/// Deepest nesting of VM runs through primitive callbacks (`map`, `apply`,
/// `call/cc`, `guard`, ...). Each level uses several native stack frames.
const MAX_NATIVE_DEPTH: u32 = 600;

/// Maximum number of idle VMs retained. Deeper nesting still works; the extra
/// instances are simply not pooled.
const VM_POOL_LIMIT = 8;

fn acquireVm(interp: *@import("interpreter.zig").Interpreter) ElzError!*VM {
    if (interp.runtime.vm_pool.pop()) |machine| {
        machine.interp = interp;
        machine.reset();
        return machine;
    }
    const machine = interp.allocator.create(VM) catch return ElzError.OutOfMemory;
    machine.* = VM.init(interp) catch return ElzError.OutOfMemory;
    return machine;
}

fn releaseVm(interp: *@import("interpreter.zig").Interpreter, machine: *VM) void {
    machine.reset();
    const limit: usize = if (interp.gc_state.heap.memory.len <= 512 * 1024) 1 else VM_POOL_LIMIT;
    if (interp.runtime.vm_pool.items.len >= limit) {
        machine.deinit();
        interp.allocator.destroy(machine);
        return;
    }
    interp.runtime.vm_pool.append(interp.allocator, machine) catch {
        machine.deinit();
        interp.allocator.destroy(machine);
    };
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

fn isTruthy(v: Value) bool {
    return switch (v) {
        .boolean => |b| b,
        else => true,
    };
}

/// Entry point that can be used to run a vm_closure with a given argument list.
pub fn runFromEval(interp: *@import("interpreter.zig").Interpreter, cl: *VmClosure, args: core.ValueList) core.ElzError!Value {
    const vm_inst = try acquireVm(interp);
    defer releaseVm(interp, vm_inst);
    try vm_inst.push(Value{ .vm_closure = cl });
    for (args.items) |arg| try vm_inst.push(arg);
    try vm_inst.callVmClosure(cl, @intCast(args.items.len), false);
    const result = vm_inst.run();
    // Close all open upvalues before the stack is reused.
    vm_inst.closeUpvaluesAbove(0);
    return result;
}

/// Call any Elz value as a procedure with the given argument list.
/// Used by primitives that need to call back into Elz (e.g., `apply`, `map`,
/// `dynamic-wind`, `for-each`).
///
/// Because upvalues now store a direct `*Value` pointer into the owning VM's stack,
/// they remain valid across multiple VMs: the pointer still addresses the live stack
/// memory of the outer VM (which is suspended in a primitive call).  When the outer
/// VM's frame eventually exits, `closeUpvaluesAbove` will overwrite the open state
/// with a closed copy — leaving the pointer dangling but the cell valid.
pub fn callProc(interp: *@import("interpreter.zig").Interpreter, proc: Value, args: core.ValueList, fuel: ?*u64) ElzError!Value {
    var args_root: gc.Root = .{};
    interp.protect(&args_root, &args);
    defer args_root.deinit();
    var proc_root: gc.Root = .{};
    interp.protect(&proc_root, &proc);
    defer proc_root.deinit();
    // shortcut: collection pauses across native calls until their locals are rooted.
    interp.gc_state.paused += 1;
    defer interp.gc_state.paused -= 1;
    // Native callees need no VM frame, and this path has no argument limit.
    switch (proc) {
        .procedure => |prim| {
            var unlimited: u64 = std.math.maxInt(u64);
            return prim(interp, interp.root_env, args, fuel orelse &unlimited) catch |err|
                return interp.describePrimitiveFailure(err, prim, args.items.len);
        },
        .foreign_procedure => |ff| {
            const ffi_mod = @import("ffi.zig");
            const prev = ffi_mod.active_interp;
            const prev_fuel = ffi_mod.active_fuel;
            ffi_mod.active_interp = interp;
            ffi_mod.active_fuel = fuel;
            defer ffi_mod.active_interp = prev;
            defer ffi_mod.active_fuel = prev_fuel;
            return ff(interp.root_env, args) catch |err| switch (err) {
                ElzError.ExecutionBudgetExceeded, ElzError.TimeLimitExceeded => return @errorCast(err),
                else => return interp.failWith(ElzError.ForeignFunctionError, @errorName(err)),
            };
        },
        else => {},
    }
    // Each nested VM run consumes native stack; bound the nesting so deep
    // recursion through a primitive callback reports StackOverflow instead
    // of crashing the host.
    if (interp.runtime.native_depth >= MAX_NATIVE_DEPTH) return ElzError.StackOverflow;
    interp.runtime.native_depth += 1;
    defer interp.runtime.native_depth -= 1;
    const machine = try acquireVm(interp);
    defer releaseVm(interp, machine);
    machine.fuel = fuel;
    try machine.push(proc);
    if (args.items.len > std.math.maxInt(u8)) {
        // Only a variadic closure can take this many arguments: pass the
        // fixed parameters on the stack and the remainder as the rest list.
        if (proc != .vm_closure) return ElzError.TooManyLocals;
        const cl = proc.vm_closure;
        if (!cl.proto.variadic or args.items.len < cl.proto.arity) return ElzError.WrongArgumentCount;
        const fixed: usize = cl.proto.arity;
        for (args.items[0..fixed]) |arg| try machine.push(arg);
        var rest: Value = .nil;
        var i = args.items.len;
        while (i > fixed) {
            i -= 1;
            const pair = try interp.allocator.create(core.Pair);
            pair.* = .{ .car = args.items[i], .cdr = rest };
            rest = Value{ .pair = pair };
        }
        try machine.push(rest);
        // Enter the closure as if it had been called with arity + 1 values,
        // where the last one is already the rest list.
        try machine.ensureFrames(machine.frame_count + 1);
        const callee_pos = machine.stack_top - fixed - 2;
        for (0..fixed + 1) |k| machine.stack[callee_pos + k] = machine.stack[callee_pos + 1 + k];
        machine.stack_top = callee_pos + fixed + 1;
        machine.frames[machine.frame_count] = .{ .closure = cl, .ip = 0, .stack_base = callee_pos };
        machine.frame_count += 1;
    } else {
        for (args.items) |arg| try machine.push(arg);
        const argc: u8 = @intCast(args.items.len);
        try machine.callValue(machine.peek(argc), argc, false);
    }
    const result = machine.runGuarded();
    // Close all open upvalues before the stack is reused.
    machine.closeUpvaluesAbove(0);
    return result;
}

/// Pops dynamic-wind frames until `target` is innermost, running each `after`
/// thunk. Errors from those thunks are dropped, as the run is already failing.
fn unwindWinders(interp: *@import("interpreter.zig").Interpreter, target: ?*core.Winder) void {
    while (interp.runtime.cps.winders != target) {
        const w = interp.runtime.cps.winders orelse break;
        interp.runtime.cps.winders = w.next;
        var no_args = core.ValueList.init(interp.allocator);
        defer no_args.deinit();
        _ = callProc(interp, w.after, no_args, null) catch {};
    }
}

fn winderDepth(w: ?*core.Winder) usize {
    var n: usize = 0;
    var cur = w;
    while (cur) |x| : (cur = x.next) n += 1;
    return n;
}

/// The innermost dynamic-wind frame shared by both chains, or null.
fn commonWinder(a: ?*core.Winder, b: ?*core.Winder) ?*core.Winder {
    var x = a;
    var y = b;
    var dx = winderDepth(x);
    var dy = winderDepth(y);
    while (dx > dy) : (dx -= 1) x = x.?.next;
    while (dy > dx) : (dy -= 1) y = y.?.next;
    while (x != y) {
        x = x.?.next;
        y = y.?.next;
    }
    return x;
}

/// Pops dynamic-wind frames until `target` is innermost, running each `after`
/// thunk in the dynamic environment just outside its own frame.
fn leaveWinders(interp: *@import("interpreter.zig").Interpreter, target: ?*core.Winder, fuel: ?*u64) ElzError!void {
    var no_args = core.ValueList.init(interp.allocator);
    defer no_args.deinit();
    while (interp.runtime.cps.winders != target) {
        const w = interp.runtime.cps.winders.?;
        interp.runtime.cps.winders = w.next;
        _ = try callProc(interp, w.after, no_args, fuel);
    }
}

/// Enters a delimited continuation's saved dynamic-wind frames outermost first.
/// Each frame is allocated fresh and linked onto the caller's chain so
/// multi-shot invocations stay independent.
fn enterSegmentWinders(interp: *@import("interpreter.zig").Interpreter, saved: []const core.Continuation.SavedWinder, fuel: ?*u64) ElzError!void {
    var no_args = core.ValueList.init(interp.allocator);
    defer no_args.deinit();
    for (saved) |sw| {
        _ = try callProc(interp, sw.before, no_args, fuel);
        const w = interp.allocator.create(core.Winder) catch return ElzError.OutOfMemory;
        w.* = .{
            .before = sw.before,
            .after = sw.after,
            .next = interp.runtime.cps.winders,
        };
        interp.runtime.cps.winders = w;
    }
}

/// Moves the dynamic-wind state from the current chain to `target`: the
/// `after` thunks of frames being left run innermost first, then the `before`
/// thunks of frames being entered run outermost first, each in the dynamic
/// environment just outside its own frame.
fn rewind(interp: *@import("interpreter.zig").Interpreter, target: ?*core.Winder) ElzError!void {
    const common = commonWinder(interp.runtime.cps.winders, target);
    var no_args = core.ValueList.init(interp.allocator);
    defer no_args.deinit();
    try leaveWinders(interp, common, null);
    var entering: std.ArrayListUnmanaged(*core.Winder) = .empty;
    defer entering.deinit(interp.allocator);
    var cur = target;
    while (cur != common) : (cur = cur.?.next) {
        entering.append(interp.allocator, cur.?) catch return ElzError.OutOfMemory;
    }
    var i = entering.items.len;
    while (i > 0) {
        i -= 1;
        const w = entering.items[i];
        _ = try callProc(interp, w.before, no_args, null);
        interp.runtime.cps.winders = w;
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "vm basic execution" {
    const testing = std.testing;
    const compiler_mod = @import("compiler.zig");
    const interp_mod = @import("interpreter.zig");

    var interp = try interp_mod.Interpreter.init(.{});
    defer interp.deinit();

    const allocator = interp.allocator;
    const source = "(+ 1 2)";
    const parsed = try @import("parser.zig").read(source, allocator);
    const forms = [_]Value{parsed};

    var fuel: u64 = 1_000_000;
    const proto = try compiler_mod.Compiler.compileTopLevel(allocator, &interp, &forms, interp.root_env, &fuel);
    defer {
        proto.deinit();
        allocator.destroy(proto);
    }

    var vm = try VM.init(&interp);
    defer vm.deinit();

    const result = try vm.runProto(proto, null);
    try testing.expect(result == .exact_integer);
    try testing.expectEqual(@as(i64, 3), result.exact_integer);
}
