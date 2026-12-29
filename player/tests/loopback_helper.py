"""Launch a macOS test helper with a private loopback-only synthetic DNS name."""
from pathlib import Path
import subprocess


def helper_command(tmp: Path, host: str, exe: Path, ctl: Path) -> list[str]:
    # Map only this synthetic hostname inside the benchmark helper. The
    # system hosts file, DNS settings, and release helper stay untouched.
    resolver = tmp/'fixture_dns.c'
    resolver.write_text('''#include <netdb.h>
#include <string.h>
static int loopback(const char *name, const char *port, const struct addrinfo *hints, struct addrinfo **out) {
    return getaddrinfo(name && !strcmp(name, "fixture.apac.tb-cdn.pw") ? "127.0.0.1" : name, port, hints, out);
}
__attribute__((used,section("__DATA,__interpose")))
static const struct { const void *replacement, *original; } entries[] = {{ (void *)loopback, (void *)getaddrinfo }};
'''.replace('fixture.apac.tb-cdn.pw', host))
    dylib = tmp/'fixture_dns.dylib'
    subprocess.run(['/usr/bin/clang', '-dynamiclib', '-o', str(dylib), str(resolver)], check=True)
    # Only loopback TCP and this process's synthetic Unix sockets are allowed.
    policy = (f'(version 1)(allow default)(deny network-outbound)(allow network-outbound (remote ip "localhost:*"))'
              f'(allow network-outbound (remote unix-socket (subpath "{tmp.resolve()}")))'
              '(deny mach-lookup (global-name "com.apple.dnssd.service"))')
    return ['/usr/bin/sandbox-exec', '-p', policy, '/usr/bin/env',
            f'DYLD_INSERT_LIBRARIES={dylib}', str(exe), 'daemon', '--control', str(ctl)]
