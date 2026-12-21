// 2.11BSD/PDP-11 signal ABI. Only guest register state is saved in the
// user data map. libc also uses sigreturn to implement longjmp.
#include "guest.h"

#define BIT(sig) (1u << ((sig)-1))
#define FIXED (BIT(9) | BIT(17))

int guest_sigaction(unsigned trampoline, unsigned sig, unsigned set, unsigned old) {
    if (!sig || sig > 31 || (BIT(sig) & FIXED)) return -M_EINVAL;
    struct action action;
    if (set && guest_copyin(set, &action, sizeof action)) return -M_EFAULT;
    if (old && guest_copyout(old, &cur->actions[sig], sizeof action)) return -M_EFAULT;
    if (set) {
        cur->actions[sig] = action;
        cur->trampoline = trampoline;
        if (action.handler == 1) cur->signals &= ~BIT(sig);
    }
    return 0;
}

int guest_sigreturn(unsigned addr) {
    word sc[10];
    if ((addr & 1) || guest_copyin(addr, sc, sizeof sc)) return -M_EFAULT;
    if ((sc[7] & 1) || sc[7] >= cur->textlen || (sc[3] & 1)) return -M_EINVAL;
    cur->mask = (((unsigned)sc[1] << 16) | sc[2]) & ~FIXED;
    cur->r[6] = sc[3];
    cur->r[5] = sc[4];
    cur->r[1] = sc[5];
    cur->r[0] = sc[6];
    cur->r[7] = sc[7];
    cur->r[8] = sc[8] & 15;
    return RESTORED;
}

void guest_signal(void) {
    unsigned ready = cur->signals & ~cur->mask;
    if (!ready) return;
    unsigned sig = 1;
    while (!(ready & BIT(sig))) ++sig;
    cur->signals &= ~BIT(sig);
    struct action a = cur->actions[sig];
    if (a.handler == 1) return;
    if (!a.handler) {
        if (sig != 20 && sig != 19 && sig != 28 && sig != 16 && sig != 23)
            guest_exit(cur, sig);
        return;
    }
    // Non-restarting calls return EINTR. Restartable calls re-enter the
    // original trap after the libc trampoline restores the register file.
    if (cur->pending) {
        if (a.flags & 2) cur->r[7] -= 2;
        else { cur->r[0] = 4; cur->r[8] |= 1; }
        cur->pending = 0;
    }
    unsigned sp = cur->r[6] - 26u;
    word frame[13] = {
        sig, 0, sp+6, 0, cur->mask >> 16, cur->mask,
        cur->r[6], cur->r[5], cur->r[1], cur->r[0], cur->r[7], 0170000 | cur->r[8], 0
    };
    if (!cur->trampoline || sp < cur->brk || guest_copyout(sp, frame, sizeof frame)) {
        guest_exit(cur, 11);
        return;
    }
    cur->mask |= (BIT(sig) | ((unsigned)a.hi << 16) | a.lo) & ~FIXED;
    cur->r[6] = (word)sp;
    cur->r[7] = (word)cur->trampoline;
    cur->r[0] = a.handler;
}
