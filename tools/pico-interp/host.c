#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

extern int interp_run_tests(void);

void interp_report(const char *name, size_t len, int status)
{
    printf("INTERP %s %.*s\n", status < 0 ? "RUN" : status ? "FAIL" : "PASS", (int)len, name);
}

void interp_panic(const char *message, size_t len)
{
    fprintf(stderr, "INTERP PANIC %.*s\n", (int)len, message);
    exit(1);
}

void interp_host_write(const char *ptr, size_t len)
{
    (void)ptr;
    (void)len;
}

int64_t interp_host_time_ms(void)
{
    return 1234;
}

void interp_host_sleep_ms(uint64_t ms)
{
    (void)ms;
}

int main(void)
{
    return interp_run_tests() ? 1 : 0;
}
