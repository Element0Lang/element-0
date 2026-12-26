## Pico Interpreter Test

This harness runs the Element 0 interpreter inside a static 128-KiB buffer on a
Raspberry Pi Pico 2 WH without an OS. It links the Zig library object against
the Pico SDK's C startup and USB console code.

### Build

Set `PLAYGROUND` to your Pico SDK checkout and `ZIG` to Zig 0.17.0. Run these
commands from the Element 0 root.

```bash
nix develop "$PLAYGROUND" --command cmake -G Ninja \
  -S tools/pico-interp -B zig-out/pico-interp \
  -DPICO_SDK_PATH="$PLAYGROUND/external/pico-sdk" -DZIG="$ZIG"
nix develop "$PLAYGROUND" --command cmake --build zig-out/pico-interp -j4
```

### Host Check

The host runs the same Zig checks through a C driver.

```bash
"$ZIG" build-obj -OReleaseSafe -fcompiler-rt -lc --dep elz \
  -Mroot=tools/pico-interp/checks.zig -Melz=src/lib.zig \
  -femit-bin=zig-out/interp-host-checks.o
cc -no-pie tools/pico-interp/host.c zig-out/interp-host-checks.o -o zig-out/interp-host-checks
./zig-out/interp-host-checks
```
