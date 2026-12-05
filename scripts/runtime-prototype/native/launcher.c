#include <limits.h>
#include <mach-o/dyld.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
    char image[PATH_MAX], resolved[PATH_MAX], ruby[PATH_MAX], script[PATH_MAX];
    uint32_t size = sizeof(image);
    if (argc != 7 || _NSGetExecutablePath(image, &size) || !realpath(image, resolved)) return 1;
    char *last = strrchr(resolved, '/');
    if (!last) return 1;
    *last = 0;
    if (snprintf(ruby, sizeof(ruby), "%s/../Resources/ruby/bin/ruby", resolved) >= sizeof(ruby) ||
        snprintf(script, sizeof(script), "%s/../Resources/runtime.rb", resolved) >= sizeof(script)) return 1;
    char *args[] = {ruby, "--disable-gems", script, argv[1], argv[2], argv[3], argv[4], argv[5], argv[6], NULL};
    char *env[] = {"PATH=/usr/bin:/bin", "LANG=en_US.UTF-8", "TZ=UTC", NULL};
    execve(ruby, args, env);
    perror("Native Ruby could not start");
    return 1;
}
