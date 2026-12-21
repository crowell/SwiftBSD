#pragma once

// One 16 KiB stack region. Disable its first 2 KiB MPU subregion.
#define USER_STACK_BASE 0x2002c000u
#define USER_STACK_LOW (USER_STACK_BASE + 2048u)
#define USER_STACK_TOP 0x20030000u

void svc_entry(void);
void fault_entry(void);
void user_service(void);
int process_command(const char *cmd, const char *args);
unsigned user_pid(void);
void user_stopped(unsigned pid, unsigned reason, int result);
enum { USER_EXIT, USER_KILLED, USER_FAULT };

// Called from handler mode or under app_lock.
unsigned task_current_user(void);
void task_suspend_user(void);
void task_resume_user(void);
void task_exit_user(unsigned reason, int result);
int guest_console_free(void);
