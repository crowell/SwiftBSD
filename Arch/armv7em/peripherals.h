// Synchronous shell commands. Only the console thread owns these devices.
#pragma once

// Return 1 if cmd names a peripheral command, including on syntax errors.
int peripheral_command(const char *cmd, const char *args);
