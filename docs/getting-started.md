# Getting Started

This guide covers building the interpreter, using the REPL, running script files, and adding Elz to a Zig project.

## Prerequisites

Building Elz needs Zig 0.17.1 and GNU Make. The garbage collector is written in Zig. The REPL links a C line editor, which Zig compiles itself.

```bash
# Debian and Ubuntu
sudo apt-get install make
```

With Nix installed, `make shell` enters a development shell from `flake.nix` that provides Zig 0.17.1 and every other tool the Makefile uses, so nothing below needs installing by hand.

Zig is available from [ziglang.org/download](https://ziglang.org/download/). The Makefile looks for it at `~/.local/share/zig/0.17.1/zig` and falls back to `zig` on the `PATH`; override the location with `make ZIG=/path/to/zig <target>`.

## Build from Source

```bash
git clone https://github.com/Element0Lang/element-0.git
cd element-0
make build
```

This produces `zig-out/bin/elz-repl` and the FFI example programs. Prebuilt binaries for tagged releases are on the [release page](https://github.com/Element0Lang/element-0/releases).

## The REPL

```bash
make repl
```

The prompt shows the input number. It reads forms and prints each value with `write`, so strings show their quotes. A form that is still open at the end of a line continues on the next line behind a `...` prompt. The last three printed values are bound to `$1`, `$2`, and `$3`. Type `.exit` or press Ctrl-D to leave.

```scheme
[1]> (define (square x)
...    (* x x))
[2]> (map square '(1 2 3))
(1 4 9)
[3]> (apply + $1)
14
[4]> (expt 2 100)
1267650600228229401496703205376
```

An error prints its message, the input and line it came from, and the chain of calls that led to it. The session continues with all definitions intact, and `.error` shows the last report again.

```scheme
[5]> (define (g x) (car x))
[6]> (define (f x) (+ 1 (g x)))
[7]> (f 5)
Error: car: expected a pair, got an integer
At: [5]:1
Backtrace:
  0: g  ([5]:1)
  1: f  ([6]:1)
  2: <top level>  ([7]:1)
```

On Linux and macOS the REPL has line editing, a history file at `~/.elz_history`, and Tab completion of global names and special forms. Ctrl-C discards the input typed so far. The Windows build reads plain lines from the console without these features.

`display` writes text without a newline. The interactive REPL finishes an open
output line before drawing its next prompt, so the text remains visible. Scripts
and piped sessions keep the usual behavior and need `newline` when they want one.

If `~/.elzrc` exists, the REPL runs it before the first prompt, which is the place for personal helper definitions. Pass `--no-rc` to skip it, and `--quiet` to suppress the banner.

Lines that start with a dot and a letter are REPL commands.

| Command | Effect |
| --- | --- |
| `.help` | Show the command list. |
| `.load <file>` | Run a source file in the current session. Definitions stay available afterwards. |
| `.time <expr>` | Evaluate an expression and print how long it took. |
| `.apropos <prefix>` | List the global names that start with a prefix. |
| `.error` | Show the last error report again. |
| `.clear` | Clear the screen. |
| `.exit` | Leave the REPL. |

The `--eval` flag evaluates an expression from the command line, and `--interactive` drops into the REPL after running a file or expression, with its definitions loaded.

```bash
./zig-out/bin/elz-repl --eval '(expt 2 64)'
./zig-out/bin/elz-repl --interactive examples/elz/e14-greetings-lib.elz
```

## Running a Script

```bash
./zig-out/bin/elz-repl examples/elz/e13-hello-world.elz
```

The file can also be given with `--file`. Arguments after the file belong to the script, and `(command-line)` returns the file name followed by those arguments. Put `--` before an argument that starts with a dash.

```bash
./zig-out/bin/elz-repl script.elz input.txt -- --fast
```

The value of the last top-level form is displayed unless it is unspecified. An uncaught error stops the run, prints the error code, message, and source location, and exits with status 1:

```
--- Runtime Error ---
ErrorCode: SymbolNotFound
Message: Symbol 'undefined-name' not found.
At: script.elz:3
In form: (display (undefined-name 1))
```

When the failure happens inside a procedure, a `Backtrace:` section lists the calls that led to it.

`--bench N` runs the file N times and prints timing statistics. Each iteration has a
10-second execution limit. Use `--bench-timeout-ms` to change that limit.
Pass `--bench-json` to print one JSON object per benchmark to stderr, including
microsecond-precision timings in milliseconds, garbage collection counts, and
heap usage. A failed iteration reports the error and exits with a nonzero status
without printing timings. `--verbose` prints what the program is doing.

`make bench` builds in ReleaseFast mode and runs the 12 benchmark programs sequentially,
three times each. The workloads are sized for a short local run. `BENCH_ITERS` changes
the iteration count, and `BENCH` selects one program. Earley now parses eight tokens,
Nboyer uses size zero, and Tak and Nqueens repeat their work 50 times. Timings for
these workloads cannot be compared directly with the previous larger workloads.
`make bench-report` runs `tools/run_benches.py` to write a JSON report to
`zig-out/bench-results.json`. Set `BENCH_BASELINE` to a previous report to check for
regressions, and use `tools/run_benches.py --help` for Markdown summary, JSONL history,
and GitHub Actions output options.
`zig build benches` also defaults to three iterations; pass `-Doptimize=ReleaseFast`
for timing measurements.

## Building for WebAssembly

The library and the FFI examples build for `wasm32-wasi`. The REPL does not, since it needs a terminal.

```bash
zig build -Dtarget=wasm32-wasi -Doptimize=ReleaseSmall --prefix zig-out/wasm
node tools/run_wasi.mjs zig-out/wasm/bin/e1_ffi_pow.wasm
```

Native and WASI builds use the same precise collector. Each interpreter owns its
heap, and `deinit` releases it. Native Zig locals must be protected with explicit
roots when they need to survive evaluation or collection. See the
[Embedding Guide](embedding.md#the-interpreter).

## Using Elz from Zig

Add Elz as a dependency of your project. Replace `<branch_or_tag>` with a branch such as `main` or a release tag:

```bash
zig fetch --save=elz "https://github.com/Element0Lang/element-0/archive/<branch_or_tag>.tar.gz"
```

Then make the module available to your executable in `build.zig`:

```zig
const elz_dep = b.dependency("elz", .{});
exe.root_module.addImport("elz", elz_dep.module("elz"));
```

A minimal program that evaluates a script and calls back into Zig:

```zig
const std = @import("std");
const elz = @import("elz");

fn zig_multiply(a: f64, b: f64) f64 {
    return a * b;
}

pub fn main() !void {
    var interpreter = try elz.Interpreter.init(.{});
    defer interpreter.deinit();

    // Register a Zig function under the name `zig-mul`.
    try elz.define_foreign_func(interpreter.root_env, "zig-mul", zig_multiply);

    var fuel: u64 = 100_000;
    const result = try interpreter.evalString("(zig-mul 7 6)", &fuel);

    var buffer: [256]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(interpreter.io, &buffer);
    try elz.write(result, &writer.interface);
    try writer.interface.writeAll("\n");
    try writer.interface.flush();
}
```

The [Embedding Guide](embedding.md) covers the rest of the API, including richer Zig types, calling Element 0 closures from Zig, sandboxing, and error reporting.

## Running the Tests

```bash
make test-all          # Zig unit, property, and integration tests, plus the Element 0 test files
make test-conformance  # the vendored R7RS suite; prints a score
make lint              # zig fmt --check
```

`make help` lists every target.
