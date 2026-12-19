// Exercise pipe wakeups while unrelated readers remain blocked. Each hot
// round trip alternates two pipes, so a wake-all scheduler retries the idle
// readers thousands of times. Every reader must still finish when sent data.
#include <sys/resource.h>
#include <sys/wait.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "pipe wake failure at line %d: %s (errno=%d)\n", __LINE__, #x, errno); \
    _exit(99); \
} } while (0)

// The smallest SwiftBSD profile has eight pipe endpoints: three data pipes
// and one acknowledgement pipe fit without depending on desktop capacity.
enum { IDLE = 2, CHILDREN = IDLE + 1, ROUNDS = 3000 };
static int data[CHILDREN][2], ack[2];

static uint64_t
usec(void)
{
    struct timespec ts;
    CHECK(clock_gettime(CLOCK_MONOTONIC, &ts) == 0);
    return (uint64_t)ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
}

static void
child(int id)
{
    char byte;
    for (int i = 0; i < CHILDREN; i++) {
        CHECK(close(data[i][1]) == 0);
        if (i != id) CHECK(close(data[i][0]) == 0);
    }
    CHECK(close(ack[0]) == 0);
    if (id != 0) CHECK(close(ack[1]) == 0);
    int count = id == 0 ? ROUNDS : 1;
    for (int i = 0; i < count; i++) {
        CHECK(read(data[id][0], &byte, 1) == 1 && byte == 'x');
        if (id == 0) CHECK(write(ack[1], &byte, 1) == 1);
    }
    CHECK(close(data[id][0]) == 0);
    if (id == 0) CHECK(close(ack[1]) == 0);
    _exit(0);
}

int
main(void)
{
    pid_t children[CHILDREN];
    for (int i = 0; i < CHILDREN; i++) CHECK(pipe(data[i]) == 0);
    CHECK(pipe(ack) == 0);
    for (int i = 0; i < CHILDREN; i++) {
        children[i] = fork();
        CHECK(children[i] >= 0);
        if (children[i] == 0) child(i);
    }
    CHECK(close(ack[1]) == 0);
    for (int i = 0; i < CHILDREN; i++) CHECK(close(data[i][0]) == 0);
    char byte;
    // Let children reach their blocking read before the timed loop.
    struct timespec settle = { .tv_sec = 0, .tv_nsec = 50000000 };
    CHECK(nanosleep(&settle, NULL) == 0);
    uint64_t start = usec();
    for (int i = 0; i < ROUNDS; i++) {
        CHECK(write(data[0][1], "x", 1) == 1);
        CHECK(read(ack[0], &byte, 1) == 1 && byte == 'x');
    }
    int status;
    CHECK(waitpid(children[0], &status, 0) == children[0]);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    uint64_t wall = usec() - start;
    for (int i = 1; i < CHILDREN; i++) CHECK(write(data[i][1], "x", 1) == 1);
    long idle_switches = 0;
    for (int i = 1; i < CHILDREN; i++) {
        struct rusage ru;
        CHECK(wait4(children[i], &status, 0, &ru) == children[i]);
        CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0);
        idle_switches += ru.ru_nvcsw;
    }
    for (int i = 0; i < CHILDREN; i++) CHECK(close(data[i][1]) == 0);
    CHECK(close(ack[0]) == 0);
    printf("pipe wake rounds=%d idle=%d wall-us=%ju idle-vcsw=%ld\n",
        ROUNDS, IDLE, (uintmax_t)wall, idle_switches);
    puts("pipe wake probe passed");
    return 0;
}
