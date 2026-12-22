#include <stdio.h>
#include <sys/utsname.h>

int main(void) {
    struct utsname u;
    if (uname(&u) == 0) {
        printf("Hello from the Kindle!\n");
        printf("  sysname : %s\n", u.sysname);
        printf("  machine : %s\n", u.machine);
        printf("  release : %s\n", u.release);
    } else {
        printf("Hello from the Kindle! (uname unavailable)\n");
    }
    return 0;
}
