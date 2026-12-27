#ifndef XNUBOX_SHIM_H
#define XNUBOX_SHIM_H

#include <stdint.h>
#include <stddef.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Darwin code-signing flags (from XNU <sys/codesign.h>) */
#define XNU_CS_OPS_STATUS      0
#define XNU_CS_VALID           0x00000001u
#define XNU_CS_ADHOC           0x00000002u
#define XNU_CS_HARD            0x00000100u
#define XNU_CS_KILL            0x00000200u
#define XNU_CS_RESTRICT        0x00000800u
#define XNU_CS_ENFORCEMENT     0x00001000u
#define XNU_CS_REQUIRE_LV      0x00002000u
#define XNU_CS_PLATFORM_BINARY 0x04000000u
#define XNU_CS_DEBUGGED        0x10000000u

/*
 * Calls Darwin csops(pid, CS_OPS_STATUS, flags_out, sizeof(uint32_t)).
 * Returns 0 on success, or errno on failure.
 * Never fabricates CS_DEBUGGED.
 */
int xnubox_csops_status(pid_t pid, uint32_t *flags_out);

/*
 * Returns remaining Jetsam memory headroom in bytes via os_proc_available_memory(),
 * or 0 if unavailable on the host platform.
 */
uint64_t xnubox_available_memory_bytes(void);

/*
 * Probes whether MAP_JIT + pthread_jit_write_protect_np + sys_icache_invalidate
 * work inside the current process.
 * Strictly refuses to mmap(MAP_JIT) unless csops() reports CS_DEBUGGED.
 *
 * Return codes:
 *   0  = JIT page mapped, written, RX-flipped, icache invalidated, and unmapped cleanly.
 *   1  = Refused because CS_DEBUGGED is not set.
 *   2  = mmap(MAP_JIT) failed (see errno_out).
 *   3  = Unsupported architecture (requires arm64).
 */
int xnubox_jit_probe_page(int *errno_out, int *has_write_protect_fn_out);

/*
 * Tier 1 in-process pthread sandbox execution context.
 * Uses thread-local virtual PID/CWD, pipe stdout/stderr redirection,
 * and sigsetjmp/siglongjmp to catch xnubox_shim_exit() without killing the app.
 */
typedef int (*xnubox_tier1_entry_fn)(void *context);

typedef struct {
    int32_t virtual_pid;
    const char *cwd;
    xnubox_tier1_entry_fn entry;
    void *context;
} xnubox_tier1_request;

typedef struct {
    int32_t exit_code;
    int32_t exited_via_shim;
    int32_t caught_signal;
} xnubox_tier1_result;

int xnubox_tier1_run(const xnubox_tier1_request *request, xnubox_tier1_result *result_out);
void xnubox_shim_exit(int code);
int32_t xnubox_get_virtual_pid(void);
const char *xnubox_get_virtual_cwd(void);

#ifdef __cplusplus
}
#endif

#endif /* XNUBOX_SHIM_H */
