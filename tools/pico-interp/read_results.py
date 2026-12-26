"""Run the interpreter checks on the Pico SDK USB console."""

import argparse
import time

import serial

EXPECTED = {
    "arithmetic", "closures", "big_rationals", "host_io", "host_clock",
    "bounded_gc", "bounds",
}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", default="/dev/ttyACM0")
    args = parser.parse_args()
    with serial.Serial(args.port, 115200, timeout=0.2, exclusive=True) as port:
        port.reset_input_buffer()
        port.write(b"r")
        port.flush()
        deadline = time.monotonic() + 45
        passed = set()
        while time.monotonic() < deadline:
            line = port.readline().decode("ascii", errors="replace").strip()
            if not line.startswith("INTERP "):
                continue
            print(line, flush=True)
            if line.startswith(("INTERP FAIL ", "INTERP PANIC ")):
                return 1
            if line.startswith("INTERP PASS "):
                passed.add(line.removeprefix("INTERP PASS "))
            if line.startswith("INTERP RESULT "):
                return 0 if line.startswith("INTERP RESULT PASS failures=0 ") and passed == EXPECTED else 1
        print("No complete interpreter result within 45 seconds.", flush=True)
        return 1
    return None


if __name__ == "__main__":
    raise SystemExit(main())
