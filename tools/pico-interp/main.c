#include <stdint.h>
#include <stdio.h>
#include "pico/stdlib.h"
#include "pico/stdio_usb.h"

extern int interp_run_tests(void);

void interp_report(const char *name, size_t len, int status)
{
    printf("INTERP %s %.*s\n", status < 0 ? "RUN" : status ? "FAIL" : "PASS", (int)len, name);
    stdio_flush();
}

void interp_panic(const char *message, size_t len)
{
    printf("INTERP PANIC %.*s\n", (int)len, message);
    stdio_flush();
    for (;;) tight_loop_contents();
}

void interp_host_write(const char *ptr, size_t len)
{
    (void)ptr;
    (void)len;
}

int64_t interp_host_time_ms(void)
{
    return (int64_t)(time_us_64() / 1000ULL);
}

void interp_host_sleep_ms(uint64_t ms)
{
    sleep_ms((uint32_t)ms);
}

int main(void)
{
    stdio_init_all();
    for (;;)
    {
        if (getchar_timeout_us(100000) != 'r') continue;
        uint64_t start = time_us_64();
        int failures = interp_run_tests();
        printf("INTERP RESULT %s failures=%d heap_bytes=131072 elapsed_us=%llu\n",
               failures ? "FAIL" : "PASS", failures,
               (unsigned long long)(time_us_64() - start));
        stdio_flush();
    }
}
