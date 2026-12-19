// Exercise the FreeBSD VT, fbio and sysmouse ABI on a disposable root.
// QMP supplies one key press and a mouse move with a left click.
#include <sys/types.h>
#include <sys/consio.h>
#include <sys/fbio.h>
#include <sys/ioctl.h>
#include <sys/kbio.h>
#include <sys/mman.h>
#include <sys/mouse.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <termios.h>
#include <unistd.h>

#define CHECK(test) do {                                                     \
    if (!(test)) {                                                           \
        fprintf(stderr, "NativeVideo:%d %s, errno %d\n", __LINE__, #test, errno); \
        return 1;                                                            \
    }                                                                        \
} while (0)

int
main(void)
{
    int vt = open("/dev/ttyv8", O_RDWR | O_NONBLOCK);
    CHECK(vt >= 0);
    int index = 0;
    CHECK(ioctl(vt, VT_OPENQRY, &index) == 0 && index == 9);
    CHECK(ioctl(vt, VT_ACTIVATE, index) == 0);
    CHECK(ioctl(vt, VT_WAITACTIVE, index) == 0);
    CHECK(ioctl(vt, KDSETMODE, KD_GRAPHICS) == 0);
    CHECK(ioctl(vt, KDSKBMODE, K_RAW) == 0);
    struct termios saved, raw, actual;
    CHECK(tcgetattr(vt, &saved) == 0);
    raw = saved;
    cfmakeraw(&raw);
    raw.c_iflag |= IGNBRK | IGNPAR;
    raw.c_cc[VMIN] = 1;
    raw.c_cc[VTIME] = 0;
    CHECK(tcsetattr(vt, TCSAFLUSH, &raw) == 0);
    CHECK(tcgetattr(vt, &actual) == 0 && actual.c_iflag == raw.c_iflag);
    CHECK(actual.c_lflag == raw.c_lflag && actual.c_cc[VMIN] == 1);
    CHECK(tcsetattr(vt, TCSADRAIN, &saved) == 0);
    CHECK(tcsetattr(vt, TCSANOW, &raw) == 0);
    struct fbtype fb;
    struct fb_rgboffs rgb;
    unsigned int stride;
    CHECK(ioctl(vt, FBIOGTYPE, &fb) == 0);
    CHECK(ioctl(vt, FBIO_GETLINEWIDTH, &stride) == 0);
    CHECK(ioctl(vt, FBIO_GETRGBOFFS, &rgb) == 0);
    CHECK(fb.fb_width >= 640 && fb.fb_height >= 384 && fb.fb_depth == 32);
    CHECK(stride >= 4 * fb.fb_width && fb.fb_size == stride * fb.fb_height);
    CHECK((rgb.red == 0 || rgb.red == 16) && rgb.green == 8 && rgb.blue == 16 - rgb.red);
    size_t length = fb.fb_size;
    int rw = PROT_READ | PROT_WRITE;
    CHECK(mmap(NULL, length + 4096, rw, MAP_SHARED, vt, 0) == MAP_FAILED);
    CHECK(mmap(NULL, 4096, PROT_READ, MAP_SHARED, vt, length) == MAP_FAILED);
    uint32_t *pixels = mmap(NULL, length, rw, MAP_SHARED, vt, 0);
    CHECK(pixels != MAP_FAILED);
    CHECK(mprotect(pixels, length, PROT_EXEC | PROT_READ) == -1);
    CHECK(mprotect(pixels, length, PROT_NONE) == 0);
    CHECK(mprotect(pixels, length, rw) == 0);
    uint32_t color = (0x12 << rgb.red) | (0x78 << rgb.green) | (0xae << rgb.blue);
    for (int row = 0; row < fb.fb_height; row++)
        for (int col = 0; col < fb.fb_width; col++)
            pixels[row * (stride / 4) + col] = color;
    int mouse = open("/dev/sysmouse", O_RDONLY | O_NONBLOCK);
    CHECK(mouse >= 0);
    int level = 1;
    CHECK(ioctl(mouse, MOUSE_SETLEVEL, &level) == 0);
    printf("NATIVE-VIDEO %dx%d\n", fb.fb_width, fb.fb_height);
    fflush(stdout);
    int make = 0, release = 0, motion = 0, pressed = 0, clicked = 0;
    for (int i = 0; i < 2000; i++) {
        uint8_t event[8];
        ssize_t n = read(vt, event, sizeof(event));
        CHECK(n >= 0 || errno == EAGAIN);
        for (int j = 0; j < n; j++) {
            if (event[j] == 0x1e)
                make = 1;
            if (event[j] == 0x9e && make)
                release = 1;
        }
        n = read(mouse, event, sizeof(event));
        CHECK(n == sizeof(event) || (n < 0 && errno == EAGAIN));
        if (n > 0) {
            CHECK((event[0] & 0xf8) == 0x80);
            if (event[1] || event[2] || event[3] || event[4])
                motion = 1;
            if (!(event[0] & 4))
                pressed = 1;
            else if (pressed)
                clicked = 1;
        }
        if (release && motion && clicked)
            break;
        usleep(10000);
    }
    CHECK(make && release);
    CHECK(motion && pressed && clicked);
    CHECK(munmap(pixels, length) == 0);
    CHECK(close(mouse) == 0);
    // Closing the last reference must also restore text after an Xorg
    // crash, even if the server never requested KD_TEXT or K_XLATE.
    CHECK(close(vt) == 0);
    puts("NATIVE-VIDEO-PASS");
    return 0;
}
