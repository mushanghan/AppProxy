#ifndef AP_PLATFORM_H
#define AP_PLATFORM_H
#include <stdint.h>
int ap_process_ids(int32_t *ids, int bytes);
int ap_process_path(int32_t pid, char *buffer, uint32_t bytes);
int ap_available_port(void);
uint64_t ap_process_start_token(int32_t pid);
int ap_suspend_child(int32_t pid);
#endif
