#pragma once

// Called by the serial shell. Returns zero for unrelated commands.
int fs_command(const char *cmd, const char *args);
