#pragma once

// Only the shell thread calls these routines. BLE carries data, never commands.
void ble_service(void);
int ble_command(const char *cmd, const char *args);
