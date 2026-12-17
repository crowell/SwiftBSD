/* Local CLI for the QEMU 10 library installed in UTM.app. */
#include <stdlib.h>
#include <string.h>
extern void qemu_init(int argc, char **argv);
extern int qemu_main_loop(void);
extern void qemu_cleanup(int status);
int main(int argc, char **argv) {
    char **args = calloc((size_t)argc + 3, sizeof(*args));
    if (!args) return 1;
    args[0] = argv[0];
    args[1] = "-L";
    args[2] = "/Applications/UTM.app/Contents/Resources/qemu";
    memcpy(args + 3, argv + 1, sizeof(*args) * (size_t)argc);
    qemu_init(argc + 2, args);
    int status = qemu_main_loop();
    qemu_cleanup(status);
    return status;
}
