#!/usr/bin/env python3
"""Run unmodified ATF programs from the FreeBSD release on two kernels."""
import argparse
import csv
import hashlib
import io
import json
import os
from pathlib import Path
import runpy
import shlex
import shutil
import subprocess
import tarfile
import tempfile

import reference

ROOT = reference.ROOT
# SHA256 from releases/{arm64/aarch64,amd64/amd64}/15.2-RELEASE/MANIFEST.
TESTS = {
    "arm64": "699edb959b6f31642bfc847ab2abee91a599530f320ba4d1ec98a63ef8c2ee5c",
    "amd64": "b682e816fd96ac3fab39e4eb9c5c18f15fd9d2e18067748a0950c10a0a3d083d",
}
# Independent ATF cases that need neither an installed Kyua database nor
# special host devices. Run every named case explicitly and check the result
# file as well as the exit status. A skip must never count as a pass.
WAIT_VARIANTS = ("waitpid waitid wait3 wait4 wait6 waitpid_options waitid_options "
                 "wait3_options wait4_options wait6_options")
LIBC = {
    "listen": "listen_err listen_low_port",
    "queue": "slist_test stailq_test",
    "errno": "errno_basic",
    "cpuset": "newset transient",
    "mlock": "mlock_clip mlock_err mlock_limits mlock_mmap mlock_nested mlock_unaligned munlock_unlocked",
    "mmap": "mmap_loan mmap_err mmap_prot_1 mmap_prot_2 mmap_prot_3 mmap_truncate mmap_va0",
    "msync": "msync_err msync_async msync_sync msync_invalidate",
    "connect": "connect_foreign_family connect_low_port",
    "sendfile": "s_negative_not_descriptor s_negative_not_socket_file_descriptor " + " ".join(
        f"{case}_{version}" for case in (
            "fd_negative_bad_fd", "fd_positive_file", "fd_positive_shm", "flags",
            "hdtr_negative_bad_pointers", "hdtr_positive", "offset_negative_value_less_than_zero",
            "s_negative_not_connected_socket", "s_negative_udp_socket", "sbytes_negative",
            "sbytes_positive") for version in ("v4", "v6")),
    "chroot": "chroot_basic chroot_err",
    "getlogin": "getlogin_same getlogin_r_err setlogin_err setlogin_basic",
    "bind": "bind_foreign_family",
    "getsockname": "getsockname_unix",
    "msgget": "msgget_excl msgget_exit msgget_init msgget_mode msgget_limit",
    "msgctl": "msgctl_err msgctl_perm msgctl_pid msgctl_set msgctl_time",
    "msgrcv": "msgrcv_basic msgrcv_block msgrcv_err msgrcv_mtype msgrcv_nonblock msgrcv_truncate",
    "msgsnd": "msgsnd_block msgsnd_count msgsnd_err msgsnd_nonblock msgsnd_perm",
    "getrusage": "getrusage_err getrusage_sig getrusage_utime_back",
    "getitimer": "getitimer_empty getitimer_err setitimer_basic setitimer_err setitimer_old",
    "setrlimit": "setrlimit_basic setrlimit_current setrlimit_err setrlimit_fsize setrlimit_memlock setrlimit_nofile_1 setrlimit_nofile_2",
    "mkfifo": "mkfifo_block mkfifo_err mkfifo_nonblock mkfifo_stat",
    "getcontext": "getcontext_err setcontext_err setcontext_link",
    "ucontext": "ucontext_basic",
    "swapcontext": "swapcontext_basic",
    "issetugid": "issetugid_egid issetugid_euid issetugid_rgid issetugid_ruid",
    "kill": "kill_basic kill_err kill_perm kill_pgrp_neg kill_pgrp_zero",
    "setuid": "setuid_real setuid_root",
    "nanosleep": "nanosleep_basic nanosleep_err nanosleep_eintr nanosleep_sig",
    "sigaction": "sigaction_basic sigaction_noflags sigaction_resethand",
    "sigqueue": "sigqueue_basic sigqueue_err sigqueue_rt",
    "sigtimedwait": "sigtimedwait_all0timeout sigtimedwait_small_timeout sigtimedwait_NULL_timeout",
    "wait": "wait6_invalid wait6_exited wait6_terminated wait6_stop_and_go wait6_stopgo_loop",
    "wait_noproc": "wait " + WAIT_VARIANTS,
    "wait_noproc_wnohang": WAIT_VARIANTS,
    "truncate": "ftruncate_basic truncate_basic",
    "umask": "umask_fork umask_open umask_previous",
    "mknod": "mknod_err mknod_exist mknod_stat",
    "unlink": "unlink_basic unlink_err unlink_fifo",
    "write": "write_err write_pipe write_pos write_ret writev_iovmax",
    "getpid": "getpid_process getpid_thread",
    "gettimeofday": "gettimeofday_err gettimeofday_mono",
    "getsid": "getsid_current getsid_err getsid_process",
    "getgroups": "getgroups_err getgroups_getgid getgroups_setgid getgroups_zero",
    "clock_gettime": "clock_gettime_real",
    "clock_nanosleep": "clock_nanosleep_remain",
    "timer_create": ("timer_create_err timer_create_real timer_create_mono timer_create_real_expire "
                     "timer_create_mono_expire timer_thread_create_real timer_thread_create_mono "
                     "timer_thread_create_real_expire timer_thread_create_mono_expire"),
    "access": "access_fault access_inval access_notdir access_notexist access_text access_toolong",
    "dup": "dup2_basic dup2_err dup2_max dup2_mode dup3_err dup3_max dup3_mode dup_err dup_max dup_mode",
    "fsync": "fsync_err fsync_sync",
    "link": "link_count link_err link_stat",
    "mkdir": "mkdir_err mkdir_mode mkdir_trail",
    "pipe2": "pipe2_basic pipe2_consume pipe2_nonblock pipe2_cloexec pipe2_einval",
    "socketpair": "inet null_sv socketpair_basic socketpair_nonblock socketpair_cloexec socketpair_stream",
    "posix_fallocate": "ebadf",
    "kevent": "kevent_zerotimer",
    "pipe": "pipe_restart",
    "select": "pselect_timeout pselect_sigmask",
    "stat": "stat_chflags stat_dir stat_err stat_mtime stat_perm stat_size stat_symlink stat_socket",
    "poll": "poll_basic poll_err",
    "mprotect": "mprotect_access mprotect_err mprotect_write",
    "mincore": "mincore_err mincore_resid",
}
# The release ships POSIX directory-relative I/O cases in libc/c063.
C063 = {
    "faccessat": ("faccessat_fd faccessat_fdcwd faccessat_fdcwderr faccessat_fderr1 "
                  "faccessat_fderr2 faccessat_fderr3 faccessat_fdlink faccessat_abs "
                  "faccessat_abs_fddir faccessat_abs_fdcwd"),
    "fchmodat": ("fchmodat_fd fchmodat_fdcwd fchmodat_fdcwderr fchmodat_fderr1 "
                 "fchmodat_fderr2 fchmodat_fderr3 fchmodat_fdlink"),
    "fchownat": ("fchownat_fd fchownat_fdcwd fchownat_fdcwderr fchownat_fderr1 "
                 "fchownat_fderr2 fchownat_fderr3 fchownat_fdlink"),
    "fexecve": "fexecve",
    "fstatat": ("fstatat_fd fstatat_fdcwd fstatat_fdcwderr fstatat_fderr1 "
                "fstatat_fderr2 fstatat_fderr3 fstatat_fdlink"),
    "linkat": "linkat_fd linkat_fdcwd linkat_fdcwderr linkat_fderr linkat_fdlink1 linkat_fdlink2",
    "mkdirat": "mkdirat_fd mkdirat_fdcwd mkdirat_fdcwderr mkdirat_fderr",
    "mkfifoat": "mkfifoat_fd mkfifoat_fdcwd mkfifoat_fdcwderr mkfifoat_fderr mknodat_s_ififo",
    "mknodat": "mknodat_fd mknodat_fdcwd mknodat_fdcwderr mknodat_fderr",
    "o_search": "o_search_root_flag1 o_search_root_flag2 o_search_notdir o_search_getdents",
    "openat": "openat_fd openat_fdcwd openat_fdcwderr openat_fderr1 openat_fderr2 openat_fderr3",
    "readlinkat": ("readlinkat_fd readlinkat_fdcwd readlinkat_fdcwderr "
                   "readlinkat_fderr1 readlinkat_fderr2"),
    "renameat": "renameat_fd renameat_fdcwd renameat_fdcwderr renameat_fderr",
    "symlinkat": "symlinkat_fd symlinkat_fdcwd symlinkat_fdcwderr symlinkat_fderr",
    "unlinkat": ("unlinkat_fd unlinkat_fdcwd unlinkat_fdcwderr unlinkat_fderr1 "
                 "unlinkat_fderr2 unlinkat_fderr3 unlinkat_dir"),
    "utimensat": ("utimensat_fd utimensat_fdcwd utimensat_fdcwderr utimensat_fderr1 "
                  "utimensat_fderr2 utimensat_fderr3 utimensat_fdlink"),
}
LIBUTIL_CPU = {"util_cpuset": "invalid invalidchar all normalsyntax"}
LIBC_SETJMP = {
    "setjmp": "setjmp _setjmp sigsetjmp_save sigsetjmp_nosave longjmp_zero _longjmp_zero",
    "threadjmp": "setjmp _setjmp sigsetjmp_save sigsetjmp_nosave",
}
LIBC_GEN = {
    "getentropy": "getentropy_count getentropy_fault getentropy_sizes",
    "opendir": "opendir_ok fdopendir_ok fdopendir_ebadf fdopendir_enotdir opendir_fifo",
    "dir": "seekdir_basic",
    "dir2": "telldir_after_seekdir telldir_at_end_of_block",
    "ftok": "ftok_err ftok_link",
    "getcwd": "getcwd_err getcwd_fts",
    "popen": "popen_all_modes_test popen_rmodes_test popen_wmodes_test popen_rwmodes_test",
    "realpath": "realpath_basic realpath_huge realpath_symlink",
    "realpath2": "realpath_null realpath_empty realpath_buffer_overflow realpath_empty_symlink",
    "ttyname": "ttyname_err ttyname_r_err ttyname_r_stdin ttyname_stdin",
    "scandir": "scandir_test fdscandir_test scandirat_test scandir_none scandir_error",
    "alarm": "alarm_basic alarm_fork alarm_previous",
    "nice": "nice_priority nice_root nice_thread",
    "libc_cpuset": "cpuset_err cpuset_set cpuset_size",
    "pause": "pause_basic pause_kill",
    "raise": "raise_err raise_ret raise_sig raise_stress",
    "assert": "assert_false assert_true",
    "sig2str": ("sig2str_valid sig2str_invalid str2sig_rtmin_rtmax str2sig_invalid_rt "
                "str2sig_fullname str2sig_lowercase str2sig_numeric str2sig_invalid"),
    "sigsetops": "posix_sigsetop_test extended_sigsetop_test",
    "posix_spawn": ("posix_spawn_simple_test posix_spawn_no_such_command_negative_test "
                    "posix_spawnp_enoexec_fallback posix_spawnp_enoexec_fallback_null_argv0"),
    "makecontext": ("makecontext_arg1 makecontext_arg2 makecontext_arg3 makecontext_arg4 "
                    "makecontext_arg5 makecontext_arg6"),
    "timespec_getres": ("timespec_getres_supported timespec_getres_clock timespec_getres_null "
                        "timespec_getres_unsupported timespec_getres_timespec_get timespec_getres_stable"),
}
LIBC_SPAWN = {
    "spawnattr": "t_spawnattr",
    "fileactions": ("t_spawn_fileactions t_spawn_open_nonexistent t_spawn_reopen t_spawn_openmode "
                    "t_spawn_empty_fileactions t_spawn_chdir t_spawn_fchdir"),
    "spawn": "t_spawn_ls t_spawnp_ls t_spawn_zero t_spawn_missing t_spawn_nonexec t_spawn_child",
}
SPAWN_HELPERS = ("h_fileactions", "h_spawn", "h_spawnattr", "h_zero", "h_nonexec")
LIBC_STDLIB = {
    # cxx__thread_inf_dtors unconditionally skips in the no-libthr binary.
    "cxa_thread_atexit_nothr": "cxx__nothr cxx__thread_local_main",
    "cxa_thread_atexit": ("cxx__thr cxx__thread_local_before cxx__thread_local_after "
                          "cxx__thread_local_add_while_calling_dtors cxx__thread_inf_dtors"),
}
LIBTHR = {
    "pthread_kill": "simple",
    "atfork": "preinit_atfork basic_atfork multi_atfork",
    "sigmask": "upcalls_not_started before_threads respected_while_running incorrect_mask_bug",
    "pthread_sigqueue": "pthread_sigqueue",
    "pthread_tryjoin": "pthread_tryjoin",
    "preempt": "preempt1",
    "fork": "fork",
    "fpu": "fpu",
    "sleep": "sleep1",
    "umtx_op": "batching",
    "siglongjmp": "siglongjmp1",
    "sigsuspend": "sigsuspend",
    "barrier": "barrier",
    "equal": "pthread_equal",
    "once": "once1 once2 once3",
    "mutex": "mutex1 mutex2 mutex3 mutex4 mutexattr1 mutexattr2",
    "timedmutex": ("timedmutex1 timedmutex2 timedmutex3 timedmutex4 "
                   "mutex1 mutex2 mutex3 mutex4 mutexattr1 mutexattr2"),
    "cond": ("signal_delay_wait signal_before_unlock signal_before_unlock_static_init "
             "signal_wait_race cond_timedwait_race broadcast bogus_timedwaits destroy_busy "
             "destroy_after_cancel destroy_after_signal condattr"),
    "condwait": ("cond_wait_real cond_wait_mono cond_clockwait_real cond_clockwait_mono "
                 "cond_klockwait_real cond_klockwait_mono"),
    "join": "pthread_join",
    "detach": "pthread_detach",
    "rwlock": "rwlock1 rwlock_static",
    "sem": "named unnamed before_start_no_threads before_start_one_thread",
}
LIBTHR_SHELL = {
    "atexit": "atexit",
    "cancel": "register_while_disabled",
    "exit": "main_thread",
    "resolv": "resolv",
}
# Keep ATF's srcdir helpers next to the shell programs under their original names.
HELPERS = ("h_atexit", "h_cancel", "h_exit", "h_resolv", "d_mach")
LIBTHR_DSO = {
    "dlopen": "dlopen dlopen_mutex dlopen_mutex_libc dlopen_mutex_libpthread",
    "main_pthread_create": "main_pthread_create_main main_pthread_create_dso",
}
LIBRT = {
    "sched": ("sched_getparam sched_priority sched_setscheduler_1 sched_setscheduler_2 "
              "sched_setscheduler_3 sched_setscheduler_4 sched_rr_get_interval_1 sched_rr_get_interval_2"),
    "rt_sem": ("basic child timedwait clockwait_monotonic_absolute clockwait_monotonic_relative "
               "clockwait_absolute_intr_remaining clockwait_relative_intr_remaining"),
}
FILE = {
    "closefrom": ("closerange_basic closerange_CLOEXEC closerange_CLOFORK closefrom_negative_one "
                  "closefrom_zero closefrom_simple closefrom_zero_twice closefrom_in_holes closefrom_with_holes"),
    "fcntlflags": "read_only_null read_write_null write_only_null exec_only_sh fioasync_dev_null",
    "fspacectl": ("aligned_dealloc aligned_dealloc_eof aligned_dealloc_offmax "
                  "unaligned_dealloc unaligned_dealloc_eof unaligned_dealloc_offmax"),
    # path_ioctl also requires /dev/mem. The native opath probe
    # checks the descriptor and device restrictions using /dev/null.
    "path": ("path_access path_aio path_capsicum path_capsicum_empty path_directory "
             "path_empty path_empty_root path_event path_fcntl path_fexecve path_fifo path_funlinkat "
             "path_io path_lock path_pipe_fstatat path_rights path_unix path_unlinked"),
}
POSIXSHM = {
    "memfd": (
        "truncate_seals get_seals mmap_write_seal basic write_seal dup_seals immutable_seals "
        "cloexec disallowed_sealing"
    ),
    "posixshm": (
        "rename_to_replace open_invalid_path rename_to_noreplace rename_to_anon rename_to_self "
        "open_write_only open_nonexisting_object rename_from_nonexisting open_anon reopen_object "
        "rename_bad_path_pointer rename_to_exchange rename_to_exchange_nonexisting open_after_link "
        "rename_from_anon trunc_resets_object unlink_path_too_long rename_bad_flag "
        "shm_functionality_across_fork readonly_mmap_write open_extra_flags "
        "unlink_bad_path_pointer cloexec remap_object open_path_too_long open_anon_readonly "
        "open_create_existing_object mode open_bad_path_pointer fallocate"
    ),
}
KERN = {
    "unix_seqpacket": ("create_socket create_socketpair listen_unbound bind listen_bound connect "
                       "send_before_accept send_to_closed accept fcntl_nonblock resize_buffers "
                       "resize_connected_buffers send_recv send_recv_nonblocking send_recv_with_connect "
                       "shutdown_send shutdown_send_sigpipe shutdown_recv sendrecv_8k sendrecv_8k_nonblocking "
                       "implied_connect sendto_recvfrom eagain_8k_8k sendrecv_16k sendrecv_16k_nonblocking "
                       "sendrecv_32k sendrecv_32k_nonblocking pipe_8k_8k pipe_simulator_8k_8k"),
    "resolve_beneath": ("faccessat_beneath fchmodat_beneath unlinkat_rmdir_beneath utimensat_beneath "
                        "linkat_beneath getfhat_beneath unlinkat_beneath funlinkat_beneath "
                        "funlinkat_rmdir_beneath chflagsat_beneath fchownat_beneath"),
    "inotify": ("inotify_capsicum inotify_coalesce inotify_mask_create inotify_devfs "
                "inotify_queue_overflow inotify_event_access_file inotify_event_access_dir "
                "inotify_event_attrib inotify_event_close_nowrite inotify_event_close_write "
                "inotify_event_create inotify_event_delete inotify_event_delete_ignored "
                "inotify_event_move inotify_event_move_dir inotify_event_open"),
    "kern_descrip": "dup2__simple dup2__ebadf_when_2nd_arg_out_of_range",
    "getdirentries": ("getdirentries_ok getdirentries_ebadf getdirentries_efault "
                      "getdirentries_einval getdirentries_enoent getdirentries_enotdir"),
}
# These sys/kern binaries ship under their bare names without a _test suffix.
KERN_PROCESS = {
    "reaper": ("reaper_wait_child_first reaper_wait_grandchild_first reaper_sigchld_child_first "
               "reaper_sigchld_grandchild_first reaper_status reaper_getpids reaper_kill_badsig "
               "reaper_kill_sigzero reaper_kill_empty reaper_kill_normal reaper_kill_subtree reaper_pdfork"),
    "socket_msg_trunc": "recv_trunc_afunix_dgram recv_trunc_afinet_udp recv_trunc_afinet6_udp",
    "unix_dgram": "selfgetpeername",
    "unix_stream": (
        "getpeereid connected_writability unconnected_writability peershutdown_readability "
        "peershutdown_writability peerclosed_writability_level peerclosed_writability_edge "
        "full_writability_kevent full_writability_poll full_writability_select "
        "peershutdown_wakeup_kevent peershutdown_wakeup_poll peershutdown_wakeup_select "
        "ourshutdown_kevent send_0 SO_SNDTIMEO"
    ),
    "unix_passfd_stream": (
        "simple_send_fd simple_send_fd_msg_cmsg_cloexec simple_send_fd_msg_cmsg_clofork two_files "
        "send_and_close send_and_cancel control_creates_records"
    ),
    "copy_file_range": "copy_file_range_invalid copy_file_range_offset copy_file_range_truncate",
    "tty_pts": "fionread",
    # sys/kern/timerfd is installed without a _test suffix. The performance
    # case requires SMP. argument_checks uses uninitialized times at line 499
    # after a failed gettime. Tests/abi/timerfd.c checks initialized inputs.
    "timerfd": (
        "timerfd__many_timers timerfd__simple_timer timerfd__simple_periodic_timer "
        "timerfd__complex_periodic_timer timerfd__reset_periodic_timer "
        "timerfd__reenable_periodic_timer timerfd__expire_five timerfd__simple_gettime "
        "timerfd__simple_blocking_periodic_timer timerfd__upgrade_simple_to_complex "
        "timerfd__absolute_timer timerfd__absolute_timer_in_the_past timerfd__reset_absolute "
        "timerfd__argument_overflow timerfd__short_evfilt_timer_timeout "
        "timerfd__unmodified_errno timerfd__reset_to_very_long timerfd__missed_events "
        "timerfd_root__zero_read_on_abs_realtime timerfd_root__read_on_abs_realtime_no_interval "
        "timerfd_root__cancel_on_set timerfd_root__cancel_on_set_init "
        "timerfd_root__clock_change_notification timerfd_root__advance_time_no_cancel"
    ),
    "basic_signal": "signal_test",
    "pdeathsig": "arg_validation fork_no_inherit exec_inherit signal_delivered",
    "exterr_test": "gettext_extended gettext_noextended gettext_noextended_after_extended",
    "sysctl_kern_proc": "sysctl_kern_proc_cwd sysctl_kern_proc_filedesc",
    "sys_getrandom": "getrandom_count getrandom_fault getrandom_randomness",
    "kill_zombie": "kill_zombie",
    "sigaltstack": "ss_onstack",
    "waitpid_nohang": "waitpid_nohang",
    "pdrfork": "child_gets_no_pidfd einval rfprocdesc rfspawn",
    "pdwait": ("basic capsicum enotcap ebadf twice efault1 efault2 efault3 einval "
               "pdwait_after_waitpid pdkill_after_pdwait"),
    "procdesc": ("pddupfd_basic pdopenpid_basic pdopenpid_cloexec pdopenpid_einval pdopenpid_emfile "
                 "pdopenpid_esrch pdopenpid_child pdopenpid_capmode pdopenpid_pdfork_then_open "
                 "pdopenpid_fork_then_open pdopenpid_close_one_of_two pdopenpid_open_twice "
                 "pdopenpid_pdwait_only_one pdopenpid_self pdopenpid_no_wakeup pdopenpid_exiting "
                 "poll_exit_wakeup poll_close_race"),
    "sigwait": ("test_sigtimedwait_timeout_eagain0 test_sigtimedwait_timeout_eagain1 "
                "test_sigtimedwait_timeout_eagain2 test_sigtimedwait_timeout_eagain3 "
                "test_sigtimedwait_large_timeout_eintr test_sigtimedwait_infinity "
                "test_sigtimedwait_einval test_sigwait_eintr test_sigwaitinfo_eintr"),
}
PIPE = {
    "pipe_kqueue": ("pipe_kqueue__write_end pipe_kqueue__closed_read_end "
                    "pipe_kqueue__closed_read_end_register_before_close pipe_kqueue__closed_write_end "
                    "pipe_kqueue__closed_write_end_register_before_close"),
}
GROUPS = (("lib/libc/sys", LIBC), ("lib/libc/c063", C063),
          ("lib/libutil", LIBUTIL_CPU), ("lib/libc/setjmp", LIBC_SETJMP), ("lib/libc/gen", LIBC_GEN),
          ("lib/libc/gen/posix_spawn", LIBC_SPAWN), ("lib/libc/stdlib", LIBC_STDLIB),
          ("lib/libthr", LIBTHR),
          ("lib/libthr", LIBTHR_SHELL), ("lib/libthr/dlopen", LIBTHR_DSO),
          ("lib/librt", LIBRT), ("sys/kern", KERN), ("sys/kern", KERN_PROCESS),
          ("sys/kern/pipe", PIPE), ("sys/file", FILE), ("sys/posixshm", POSIXSHM))
CASES = {name: cases for _, group in GROUPS for name, cases in group.items()}
if len(CASES) != sum(len(group) for _, group in GROUPS):
    raise ValueError("Two upstream test binaries share a guest name")


# Respect the require.user metadata when invoking ATF without Kyua.
UNPRIVILEGED = {
    "realpath2": "realpath_partial",
    "nice": "nice_err",
    "posix_spawn": "posix_spawnp_eacces",
    "fcntlflags": "creat_directory_permissions",
    "path": "path_directory_not_root path_empty_not_root",
    "access": "access_access",
    "chroot": "chroot_perm",
    "getlogin": "setlogin_perm",
    "link": "link_perm",
    "mkfifo": "mkfifo_perm",
    "mknod": "mknod_perm",
    "mkdir": "mkdir_perm",
    "unlink": "unlink_perm",
    "setrlimit": "setrlimit_nproc setrlimit_perm setrlimit_stack",
    "setuid": "setuid_perm",
    "truncate": "ftruncate_err truncate_err",
    "o_search": ("o_search_perm1 o_search_perm2 o_search_unpriv_flag1 o_search_unpriv_flag2 "
                 "o_search_nord o_search_revokex"),
}


def programs(cpu, directory):
    archive = directory / "tests.txz"
    reference.verify(archive, TESTS[cpu])
    requested = {"./usr/tests/sys/kern/pdeathsig_helper": "pdeathsig_helper"}
    for group, cases in GROUPS:
        suffix = "" if cases is KERN_PROCESS else "_test"
        for name in cases:
            # Keep guest names distinct for programs sharing a basename.
            program = {"pthread_kill": "kill", "rt_sem": "sem", "libc_cpuset": "cpuset",
                       "util_cpuset": "cpuset"}.get(name, name)
            requested[f"./usr/tests/{group}/{program}{suffix}"] = name
    requested["./usr/tests/lib/libc/gen/spawnp_enoexec.sh"] = "spawnp_enoexec.sh"
    for name in SPAWN_HELPERS:
        requested[f"./usr/tests/lib/libc/gen/posix_spawn/{name}"] = name
    for name in HELPERS:
        requested[f"./usr/tests/lib/libthr/{name}"] = name
    found = {}
    with tarfile.open(archive, "r|xz") as tar:
        for member in tar:
            if member.name not in requested:
                continue
            name = requested.pop(member.name)
            if not member.isfile() or not 0 < member.size < 4 << 20:
                raise ValueError(f"Expected an ATF program at {member.name}")
            data = tar.extractfile(member).read()
            if name in LIBTHR_SHELL:
                if not data.startswith(b"#! /usr/libexec/atf-sh\n"):
                    raise ValueError(f"Unexpected ATF interpreter for {member.name}")
            elif name in ("h_zero", "h_nonexec", "spawnp_enoexec.sh"):
                # Executable fixtures exercise ENOEXEC and missing interpreters.
                if data.startswith(b"\x7fELF"):
                    raise ValueError(f"Expected a non-ELF spawn fixture at {member.name}")
            elif name != "d_mach" and (data[:4] != b"\x7fELF" or
                                       int.from_bytes(data[18:20], "little") != reference.RELEASE[cpu][2]):
                raise ValueError(f"Wrong architecture for {member.name}")
            found[name] = data
    if requested:
        raise ValueError(f"Missing ATF programs {requested}")
    return found


def case_names():
    names = [f"{program}:{case}" for group in (CASES, UNPRIVILEGED)
             for program, cases in group.items() for case in cases.split()]
    if not UNPRIVILEGED.keys() <= CASES.keys() or len(names) != len(set(names)):
        raise ValueError("Missing unprivileged test binary or duplicate ATF case")
    return set(names)


# Keep the guest exit status and host result parser in agreement. An
# expected failure in another case or with another reason is a failure.
KNOWN_FAILURES = {
    "mutex:mutexattr2": "PR # 211802",
    "timedmutex:mutexattr2": "PR # 211802",
    "mknod:mknod_stat": "mknod does not allow S_IFREG:",
    "sendfile:sbytes_negative_v4": "bug 232210: EFAULT assert fails because copyout(9) call is not checked:",
    "sendfile:sbytes_negative_v6": "bug 232210: EFAULT assert fails because copyout(9) call is not checked:",
}
UFS_FAILURES = {"getdirentries:getdirentries_einval": "incorrectly returns 0 instead of EINVAL on ufs:"}


def results(data, *, ufs=False):
    known = KNOWN_FAILURES | UFS_FAILURES if ufs else KNOWN_FAILURES
    # Check the host manifest independently of the runner baked into the
    # guest. An old image can otherwise satisfy its own older total.
    expected = case_names()
    found = {}
    for line in data.decode(errors="replace").splitlines():
        if not line.startswith("ATF ") or " passed, " in line:
            continue
        fields = line.split(" ", 3)
        if len(fields) != 4:
            raise ValueError(f"Malformed ATF result {line!r}")
        _, name, status, outcome = fields
        if name in found or name not in expected:
            raise ValueError(f"Repeated or unknown ATF case {name}")
        if status != "0":
            raise ValueError(f"Failed ATF program {line}")
        if outcome == "passed":
            found[name] = outcome
        elif outcome.startswith("expected_failure: ") and name in known and known[name] in outcome:
            found[name] = "expected_failure"
        else:
            raise ValueError(f"Unexpected ATF result {line}")
    missing = expected - found.keys()
    if missing:
        raise ValueError(f"Missing ATF results {sorted(missing)}")
    return found


def report(cpu, kernel):
    return reference.CACHE / f"atf-{kernel}-{cpu}.json"


def record(cpu, kernel, data):
    rows = results(data, ufs=kernel == "freebsd")
    reference.CACHE.mkdir(exist_ok=True, parents=True)
    report(cpu, kernel).write_text(json.dumps(rows, indent=2, sort_keys=True) + "\n")


def unique_rows(pairs):
    rows = dict(pairs)
    if len(rows) != len(pairs):
        raise ValueError("Repeated ATF case in saved report")
    return rows


def compare():
    runs = {(cpu, kernel): json.loads(report(cpu, kernel).read_text(), object_pairs_hook=unique_rows)
            for cpu in TESTS for kernel in ("swiftbsd", "freebsd")}
    names = case_names()
    if any(run.keys() != names for run in runs.values()):
        raise ValueError("ATF suite changed. Rerun all four guests with make check-atf")
    for name in sorted(names):
        values = {key: run[name] for key, run in runs.items()}
        if set(values.values()) == {"passed"}:
            continue
        if name in KNOWN_FAILURES and set(values.values()) == {"expected_failure"}:
            continue
        if name in UFS_FAILURES and all(
                result == ("expected_failure" if kernel == "freebsd" else "passed")
                for (_, kernel), result in values.items()):
            continue
        raise ValueError(f"Different ATF results for {name} {values}")
    print(f"Compared {len(names)} ATF cases on both CPUs and both kernels")
    return runs


def matrix():
    """Include gaps from the raw release listings, even across different architectures."""
    runs = compare()
    selected = case_names()
    names = set(selected)
    listed = {}
    for cpu in TESTS:
        path = reference.CACHE / f"atf-inventory-{cpu}.log"
        raw = path.read_bytes()
        if b"ATF-EXIT 0" not in raw.splitlines():
            raise ValueError(f"Incomplete inventory {path}")
        # Re-parse against the current selection. A previous summary can
        # still have the right total after swapping two case names.
        listed[cpu] = selected.union(inventory(raw)["unselected"])
        names.update(listed[cpu])
    path = reference.CACHE / "atf-matrix.csv"
    with path.open("w", newline="") as stream:
        writer = csv.writer(stream)
        writer.writerow(["Program", "Case", *(f"{kernel} {cpu}" for cpu, kernel in runs)])
        for name in sorted(names):
            statuses = [rows.get(name, "unselected" if name in listed[cpu] else "not_listed")
                        for (cpu, _), rows in runs.items()]
            writer.writerow([*name.split(":", 1), *statuses])
    print(f"Wrote {len(names)} distinct cases in {len(CASES)} enrolled programs to {path}")
    return path


def filename(name):
    if name in HELPERS or name in SPAWN_HELPERS or name in ("pdeathsig_helper", "spawnp_enoexec.sh"):
        return name
    return f"atf-{name}"


def driver(prefix, *, ufs=False):
    failures = KNOWN_FAILURES | UFS_FAILURES if ufs else KNOWN_FAILURES
    known = [f"            {name}:0:expected_failure:*{shlex.quote(reason)}*) xfail=$((xfail + 1)) ;;"
             for name, reason in failures.items()]
    config = ["ATFSH=/usr/libexec/atf-sh"]
    if ufs:
        # The mini-memstick lacks /usr/tests. Resolve only this absolute
        # dlopen pathname to the same DSO from the verified base archive.
        config = ["ATFSH=/tmp/atf-sh", "export ATF_PKGDATADIR=/tmp ATF_LIBEXECDIR=/tmp",
                  "export LD_LIBMAP=/usr/tests/lib/libthr/dlopen//h_pthread_dlopen.so=/tmp/h_pthread_dlopen.so.1"]
    # Both boot media have read-only roots. Put permission cases in a
    # root-owned chroot where mkdir below /usr tests EACCES, not EROFS.
    if ufs:
        config += ["box=/tmp/permroot",
                   "mkdir -m 755 $box $box/lib $box/libexec $box/etc $box/usr || exit 2",
                   "mkdir -m 700 $box/root && touch $box/root/.profile || exit 2",
                   "cp /libexec/ld-elf.so.1 $box/libexec || exit 2",
                   "cp /lib/libc.so.7 /lib/libsys.so.7 /tmp/libprivateatf-c.so.1 $box/lib || exit 2",
                   "cp /tmp/atf-mkdir /tmp/atf-unlink $box || exit 2"]
    else:
        config += ["box=/permroot", "mount -t tmpfs -o mode=0755 tmpfs $box/usr || exit 2"]
    lines = ["#!/bin/sh", *config, "ulimit -c 0", "export __RUNNING_INSIDE_ATF_RUN=internal-yes-value",
             "failed=0 passed=0 xfail=0", "cd /tmp || exit 2",
             "run() {", '    user="$1"; prog="$2"; shift 2', '    for name do',
             '        echo "BEGIN $prog:$name"',
             '        mkdir work && cd work || exit 2',
             '        resultfile=result',
             '        if [ "$name" = mkdir_perm ] || [ "$name" = unlink_perm ]; then',
             '            resultfile=$box/usr/result',
             '            : > "$resultfile" && chown 65534:65534 "$resultfile" || exit 2',
             '            chroot -u 65534 -g 65534 -G 65534 "$box" /atf-"$prog" -r /usr/result "$name"',
             '        elif [ "$user" = nobody ]; then',
             '            chown 65534:65534 . || exit 2',
             '            src=""',
             '            if [ "$name" = truncate_err ]; then src="-s /tmp"; fi',
             '            chroot -u 65534 -g 65534 -G 65534 / /bin/sh -c '
             f"""'cd /tmp/work && exec "$@"' sh {prefix}/atf-"$prog" $src -r result "$name" """,
             '        elif [ "$prog" = posixshm ]; then',
             f'            TMPDIR=/tmp/work {prefix}/atf-"$prog" -r result "$name"',
             '        elif [ "$user" = shell ]; then',
             f'            "$ATFSH" {prefix}/atf-"$prog" -r result "$name"',
             '        else',
             f'            {prefix}/atf-"$prog" -r result "$name"',
             '        fi',
             '        rc=$?', '        result=$(cat "$resultfile")',
             # t_spawn_fileactions writes its payload without a trailing newline.
             '        echo',
             '        echo "ATF $prog:$name $rc $result"',
             '        case "$prog:$name:$rc:$result" in',
             *known,
             '            *:0:passed) passed=$((passed + 1)) ;;',
             '            *) failed=1 ;;',
             '        esac',
             '        case "$prog:$name" in',
             '            msgget:msgget_limit) ;;',
             # These page-locking tests temporarily raise vm.max_user_wired.
             '            msg*|setrlimit:setrlimit_fsize|setrlimit:setrlimit_memlock|'
             'mlock:mlock_err|mlock:mlock_mmap|mlock:mlock_nested|mlock:mlock_unaligned)',
             f'                {prefix}/atf-"$prog" "${{name}}:cleanup" || exit 2 ;;',
             # FreeBSD 15.2 posixshm_test has no cleanup hooks. It uses
             # /$TMPDIR/tmp.XXXXXX%d in the shared memory namespace.
             # Deleting the working directory leaves these names live.
             '            posixshm:rename_to_replace|posixshm:rename_to_exchange_nonexisting)',
             '                posixshmcontrol rm //tmp/work/tmp.XXXXXX1 || exit 2 ;;',
             '            posixshm:rename_to_self|posixshm:cloexec)',
             '                posixshmcontrol rm //tmp/work/tmp.XXXXXX0 || exit 2 ;;',
             '            posixshm:rename_to_noreplace|posixshm:rename_to_exchange|posixshm:rename_bad_flag)',
             '                posixshmcontrol rm //tmp/work/tmp.XXXXXX0 //tmp/work/tmp.XXXXXX1 || exit 2 ;;',
             '        esac',
             '        cd .. && rm -rf work || exit 2',
             '    done', '}']
    # The ATF source directory must be writable as a filesystem, with a
    # root-owned non-writable fixture, so truncate fails with EACCES.
    if prefix != "/tmp":
        lines.append(f"ln -s {prefix}/atf-truncate /tmp/atf-truncate || exit 2")
    lines.append("touch /tmp/truncate_test.root_owned && chmod 0644 /tmp/truncate_test.root_owned || exit 2")
    count = 0
    last = []
    for user, group in (("root", CASES), ("nobody", UNPRIVILEGED)):
        for name, cases in group.items():
            tests = cases.split()
            count += len(tests)
            # This test enters capability mode before trying to kill its
            # grandchild by PID. Shut the guest down immediately after it
            # so the sleeper cannot affect subsequent tests.
            if name == "procdesc" and "pdopenpid_capmode" in tests:
                tests.remove("pdopenpid_capmode")
                last.append(f"run {user} {name} pdopenpid_capmode")
            if tests:
                mode = "shell" if name in LIBTHR_SHELL else user
                lines.append(f"run {mode} {name} {' '.join(tests)}")
    lines.extend(last)
    lines += ['echo "ATF $passed passed, $xfail expected failure, failure flag $failed"',
              f'[ "$failed" = 0 ] && [ "$((passed + xfail))" = {count} ] || exit 1',
              'echo "atf probe passed"']
    return ("\n".join(lines) + "\n").encode("ascii")


def build(cpu, directory):
    base = runpy.run_path(str(ROOT / "Tools/pack-base.py"))
    archive = directory / "base.txz"
    image = directory / "atf.img"
    site = base["site_files"](ROOT / "Config", archive, image)
    binaries = programs(cpu, directory)
    binaries["probe"] = driver("/usr/bin")
    machine = reference.RELEASE[cpu][2]
    reference.verify(archive, next(h for h, m in base["ARCHIVES"].items() if machine == m))
    with archive.open("rb") as source, tempfile.TemporaryDirectory(dir=directory) as work:
        temp = Path(work) / "atf.img"
        with temp.open("wb") as output:
            output.write(bytes(base["HEADER"].size))
            nodes = base["payloads"](source, output)
            base["add_site"](nodes, output, site)
            for name, data in binaries.items():
                entry = tarfile.TarInfo(f"./usr/bin/{filename(name)}")
                entry.mode = 0o755
                path = base["absolute"](entry.name)
                if path in nodes:
                    raise ValueError(f"Unexpected base file {path!r}")
                output.write(bytes(-output.tell() % 4096))
                nodes[path] = base["Node"](entry, output.tell(), len(data))
                output.write(data)
            # Keep the interpreter and libraries on the immutable image.
            # Only /usr inside the test chroot gets a writable tmpfs.
            box = b"/permroot"
            if box in nodes:
                raise ValueError("Permission fixture collides with base image")
            for child in (b"", b"/lib", b"/libexec", b"/usr", b"/etc", b"/root"):
                entry = tarfile.TarInfo("." + (box + child).decode("ascii"))
                entry.type = tarfile.DIRTYPE
                entry.mode = 0o700 if child == b"/root" else 0o755
                nodes[box + child] = base["Node"](entry)
            nodes[box + b"/root/.profile"] = base["Node"](tarfile.TarInfo("./permroot/root/.profile"))
            for source in (b"/lib/libc.so.7", b"/lib/libsys.so.7", b"/libexec/ld-elf.so.1",
                           b"/usr/lib/libprivateatf-c.so.1", b"/usr/bin/atf-mkdir", b"/usr/bin/atf-unlink"):
                target = box + source.removeprefix(b"/usr/bin").removeprefix(b"/usr")
                entry = tarfile.TarInfo("." + target.decode("ascii"))
                entry.type = tarfile.LNKTYPE
                entry.linkname = "." + source.decode("ascii")
                nodes[target] = base["Node"](entry)
            base["finish"](machine, nodes, output)
        temp.replace(image)


def inventory_driver():
    # Ask the release binaries for their complete listings. No test bodies
    # run and the listing has its own log, independent of the pass matrix.
    lines = ["#!/bin/sh", "cd /tmp || exit 2", "export ATF_PKGDATADIR=/tmp ATF_LIBEXECDIR=/tmp",
             "export __RUNNING_INSIDE_ATF_RUN=internal-yes-value"]
    for name in CASES:
        interpreter = "/tmp/atf-sh " if name in LIBTHR_SHELL else ""
        lines += [f"echo LIST {name}", f"{interpreter}/tmp/{filename(name)} -l || exit 2",
                  "echo END-LIST"]
    return ("\n".join(lines) + "\n").encode("ascii")


def inventory(data):
    seen, names = set(), set()
    current = None
    for line in data.decode(errors="replace").splitlines():
        if line.startswith("LIST "):
            name = line[5:]
            if current is not None or name not in CASES or name in seen:
                raise ValueError(f"Unexpected program listing {line!r}")
            current = name
            seen.add(name)
            count = 0
        elif line == "END-LIST":
            if current is None or not count:
                raise ValueError(f"Empty or unexpected listing for {current}")
            current = None
        elif current is not None and line.startswith("ident: "):
            case = line[7:].strip()
            full = f"{current}:{case}"
            if not case or full in names:
                raise ValueError(f"Empty or repeated test name {full}")
            names.add(full)
            count += 1
    if current is not None or seen != CASES.keys():
        raise ValueError("Incomplete ATF program listings")
    selected = case_names()
    if selected - names:
        raise ValueError(f"Cases absent from this release {sorted(selected - names)}")
    return {"programs": len(seen), "listed": len(names), "selected": len(selected),
            "unselected": sorted(names - selected)}


def stock(cpu, directory, args):
    listing = args.mode == "inventory"
    binaries = programs(cpu, directory)
    qemu = shutil.which("qemu-system-" + ("aarch64" if cpu == "arm64" else "x86_64"))
    if not qemu:
        raise ValueError("Install QEMU for the selected architecture")
    firmware = Path(os.getenv("QEMU_FIRMWARE", Path(qemu).resolve().parents[1] / "share/qemu"))
    reference.CACHE.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory(dir=reference.CACHE) as tmp:
        work = Path(tmp)
        disk = reference.media(cpu, args.fetch, work)
        path = work / "atf.tar"
        # The mini-memstick omits the private ATF runtime. Use the exact
        # release runtime from the Swift guest's base system, on /tmp only.
        base = runpy.run_path(str(ROOT / "Tools/pack-base.py"))
        source = directory / "base.txz"
        reference.verify(source, next(h for h, m in base["ARCHIVES"].items()
                                     if m == reference.RELEASE[cpu][2]))
        needed = {"./usr/lib/libprivateatf-c.so.1", "./usr/lib/libprivateatf-c++.so.2",
                  "./lib/libc++.so.1", "./lib/libcxxrt.so.1", "./lib/libgcc_s.so.1",
                  "./usr/libexec/atf-sh", "./usr/libexec/atf-check", "./usr/share/atf/libatf-sh.subr",
                  "./usr/tests/lib/libthr/dlopen/h_pthread_dlopen.so.1"}
        runtime = {}
        with tarfile.open(source, "r|xz") as tar:
            for entry in tar:
                if entry.name not in needed:
                    continue
                if not entry.isfile() or not 0 < entry.size < 4 << 20:
                    raise ValueError(f"Invalid ATF runtime file {entry.name}")
                runtime[Path(entry.name).name] = tar.extractfile(entry).read()
                needed.remove(entry.name)
        if needed:
            raise ValueError(f"Missing ATF runtime files {needed}")
        # newfs creates the mount root mode 0755. Tests dropping to
        # nobody need the standard sticky, writable /tmp permissions.
        script = [b"cd /tmp && chmod 1777 /tmp || exit 2",
                  b"ifconfig lo0 127.0.0.1 up || exit 2", b"ifconfig lo0 inet6 ::1/128 alias || exit 2"]
        with tarfile.open(path, mode="w", format=tarfile.USTAR_FORMAT) as archive:
            def add(name, data):
                entry = tarfile.TarInfo(name)
                entry.size, entry.mode = len(data), 0o755
                archive.addfile(entry, io.BytesIO(data))
            runtime.update((filename(name), data) for name, data in binaries.items())
            for name, data in runtime.items():
                add(name, data)
                digest = hashlib.sha256(data).hexdigest()
                script.append(f'test "$(sha256 -q {name})" = {digest} || exit 2'.encode())
            script.extend([b"LD_LIBRARY_PATH=/tmp /bin/sh /tmp/cases.sh", b'echo "ATF-EXIT $?"', b"echo REFERENCE-DONE"])
            add("cases.sh", inventory_driver() if listing else driver("/tmp", ufs=True))
            add("run.sh", b"\n".join(script) + b"\n")
        argv = reference.command(cpu, qemu, firmware, disk, path, args.accel)
        stem = f"atf-inventory-{cpu}" if listing else f"atf-{cpu}"
        log = reference.CACHE / f"{stem}.log"
        # inotify_queue_overflow creates 16,385 files at the release
        # defaults. A 64 MiB UFS volume runs out of inodes first.
        data = reference.run(cpu, argv, log, volume_mib=384, timeout=720)
        if listing:
            if b"ATF-EXIT 0" not in data.splitlines():
                raise SystemExit(f"Failed to list ATF programs, see {log}")
            counts = inventory(data)
            path = log.with_suffix(".json")
            path.write_text(json.dumps(counts, indent=2) + "\n")
            print(f"{cpu} selects {counts['selected']} of {counts['listed']} cases in "
                  f"{counts['programs']} enrolled programs. Remaining names in {path}")
            return
        for line in data.splitlines():
            if line.startswith(b"ATF "):
                print(line.decode(errors="replace"))
        if b"ATF-EXIT 0" not in data.splitlines() or b"atf probe passed" not in data.splitlines():
            raise SystemExit(f"Upstream ATF failed, see {log}")
        record(cpu, "freebsd", data)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("build", "fetch", "stock", "run", "compare", "inventory", "matrix"))
    parser.add_argument("cpu", choices=TESTS, nargs="?")
    parser.add_argument("--fetch", action="store_true")
    parser.add_argument("--accel", choices=("hvf", "tcg", "auto"), default="auto")
    args, rest = parser.parse_known_args()
    if args.mode in ("compare", "matrix"):
        if args.cpu or rest:
            parser.error(f"{args.mode} reads the saved result files")
        if args.mode == "matrix":
            matrix()
        else:
            compare()
        return
    cpu = args.cpu
    if not cpu:
        parser.error("specify arm64 or amd64")
    directory = reference.BUILD if cpu == "arm64" else reference.BUILD / "x86_64"
    if args.mode == "run":
        guest = runpy.run_path(str(ROOT / "Tests/threads.py"))
        data = guest["run"](rest, (("atf", None),), timeout=900)
        record(cpu, "swiftbsd", data)
        return
    if rest:
        parser.error(f"Unexpected arguments {rest}")
    if args.mode == "fetch":
        path = directory / "tests.txz"
        directory.mkdir(exist_ok=True, parents=True)
        if not path.exists():
            platform = reference.RELEASE[cpu][0]
            url = f"https://download.freebsd.org/releases/{platform}/15.2-RELEASE/tests.txz"
            with tempfile.TemporaryDirectory(dir=directory) as tmp:
                output = Path(tmp) / "tests.txz"
                subprocess.run(["curl", "-fSL", "--proto", "=https", "--retry", "3", "-o", output, url],
                               check=True)
                reference.verify(output, TESTS[cpu])
                output.replace(path)
        reference.verify(path, TESTS[cpu])
    elif args.mode == "build":
        build(cpu, directory)
    else:
        stock(cpu, directory, args)


if __name__ == "__main__":
    main()
