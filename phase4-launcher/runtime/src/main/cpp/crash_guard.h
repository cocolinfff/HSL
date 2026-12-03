#pragma once

// Install evidence channels before the engine starts: stdio redirection,
// fatal-signal handler, boot banner. Idempotent; safe to call more than once.
#ifdef __cplusplus
extern "C" {
#endif
void hsts_host_boot(void);
#ifdef __cplusplus
}
#endif
