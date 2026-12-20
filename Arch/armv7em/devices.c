#include "platform.h"
#include "ble.h"
#include "flashfs.h"
#include "peripherals.h"

// The shell passes a borrowed, trimmed ASCII span, without a C terminator.
int device_command(const unsigned char *bytes, unsigned length) {
    char line[97];
    if (!length || length >= sizeof line) return 0;
    for (unsigned i = 0; i < length; ++i) line[i] = bytes[i];
    line[length] = 0;
    char *args = line;
    while (*args && *args != ' ') ++args;
    while (*args == ' ') *args++ = 0;
    return fs_command(line, args) || peripheral_command(line, args) || ble_command(line, args);
}
