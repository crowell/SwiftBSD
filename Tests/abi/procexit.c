// libuv adds a one-shot exit filter as soon as the child has exec'd.
// Cover both races and confirm that delivery is independent of waitpid.
#include <sys/types.h>
#include <sys/event.h>
#include <sys/wait.h>
#include <errno.h>
#include <stdio.h>
#include <unistd.h>

#define CHECK(e) do { if (!(e)) { \
    fprintf(stderr, "procexit line %d failed (%s), errno %d\n", __LINE__, #e, errno); \
    return 1; } } while (0)

int
main(void)
{
    int kq = kqueue();
    CHECK(kq >= 0);
    struct timespec timeout = { 2, 0 }, zero = { 0, 0 };
    struct kevent change, event;
    for (int late = 0; late < 2; late++) {
        int gate[2], status;
        CHECK(pipe(gate) == 0);
        pid_t pid = fork();
        CHECK(pid >= 0);
        if (pid == 0) {
            char c;
            close(gate[1]);
            _exit(read(gate[0], &c, 1) == 1 ? 37 : 91);
        }
        close(gate[0]);
        if (late) {
            CHECK(write(gate[1], "x", 1) == 1);
            CHECK(wait6(P_PID, pid, &status, WEXITED | WNOWAIT, NULL, NULL) == pid);
        }
        EV_SET(&change, pid, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT, 0, &gate);
        CHECK(kevent(kq, &change, 1, NULL, 0, NULL) == 0);
        if (!late) {
            CHECK(kevent(kq, NULL, 0, &event, 1, &zero) == 0);
            CHECK(write(gate[1], "x", 1) == 1);
        } else {
            CHECK(waitpid(pid, &status, 0) == pid);
        }
        close(gate[1]);
        CHECK(kevent(kq, NULL, 0, &event, 1, &timeout) == 1);
        CHECK(event.ident == (uintptr_t)pid && event.filter == EVFILT_PROC);
        CHECK((event.flags & (EV_EOF | EV_ONESHOT)) == (EV_EOF | EV_ONESHOT));
        CHECK(event.fflags == NOTE_EXIT && event.udata == &gate);
        if (!late)
            CHECK(waitpid(pid, &status, 0) == pid);
        CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 37 && event.data == status);
        CHECK(kevent(kq, NULL, 0, &event, 1, &zero) == 0);
        CHECK(kevent(kq, &change, 1, NULL, 0, NULL) == -1 && errno == ESRCH);
    }
    close(kq);
    puts("procexit probe passed");
    return 0;
}
