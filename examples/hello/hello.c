/* The program in the README's Quick start: build it on Windows with qcc, run it on QNX with
 * houseguest run. SPDX-License-Identifier: MIT */
#include <stdio.h>
#include <sys/utsname.h>

int main(void)
{
    struct utsname u;

    if (uname(&u) != 0) {
        perror("uname");
        return 1;
    }
    printf("Hello from %s %s on %s\n", u.sysname, u.release, u.machine);
    return 0;
}
