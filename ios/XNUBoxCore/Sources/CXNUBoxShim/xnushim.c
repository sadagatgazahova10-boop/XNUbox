#include "xnushim.h"

#include <dlfcn.h>
#include <errno.h>
#include <libkern/OSCacheControl.h>
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#if defined(__APPLE__)
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE || TARGET_OS_SIMULATOR
#include <os/proc.h>
#endif
#endif

#ifndef MAP_JIT
#define MAP_JIT 0x0800
#endif

/* Resolved dynamically from libsystem_kernel.dylib on Darwin/iOS to avoid hard dyld symbol failures */
typedef int (*csops_fn)(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);
typedef void (*jit_write_protect_fn)(int enabled);

/* Thread-local Tier 1 sandbox state */
typedef struct {
    int active;
    int32_t virtual_pid;
    char cwd[1024];
    sigjmp_buf exit_env;
    int32_t exit_code;
    int32_t exited_via_shim;
    int32_t caught_signal;
} xnubox_tls_state;

static pthread_key_t g_tls_key;
static pthread_once_t g_tls_once = PTHREAD_ONCE_INIT;

static void xnubox_tls_destroy(void *ptr) {
    if (ptr != NULL) {
        free(ptr);
    }
}

static void xnubox_tls_init(void) {
    (void)pthread_key_create(&g_tls_key, xnubox_tls_destroy);
}

static xnubox_tls_state *xnubox_get_tls(void) {
    pthread_once(&g_tls_once, xnubox_tls_init);
    xnubox_tls_state *state = (xnubox_tls_state *)pthread_getspecific(g_tls_key);
    if (state == NULL) {
        state = (xnubox_tls_state *)calloc(1, sizeof(xnubox_tls_state));
        if (state != NULL) {
            (void)pthread_setspecific(g_tls_key, state);
        }
    }
    return state;
}

int xnubox_csops_status(pid_t pid, uint32_t *flags_out) {
    if (flags_out == NULL) {
        return EINVAL;
    }
    *flags_out = 0;

    csops_fn fn = (csops_fn)dlsym(RTLD_DEFAULT, "csops");
    if (fn == NULL) {
        return ENOSYS;
    }

    uint32_t flags = 0;
    pid_t target_pid = (pid <= 0) ? getpid() : pid;
    int rc = fn(target_pid, XNU_CS_OPS_STATUS, &flags, sizeof(flags));
    if (rc != 0) {
        return (errno != 0) ? errno : EPERM;
    }
    *flags_out = flags;
    return 0;
}

uint64_t xnubox_available_memory_bytes(void) {
#if defined(__APPLE__) && (TARGET_OS_IPHONE || TARGET_OS_SIMULATOR)
    if (__builtin_available(iOS 13.0, *)) {
        return (uint64_t)os_proc_available_memory();
    }
#endif
    return 0;
}

int xnubox_jit_probe_page(int *errno_out, int *has_write_protect_fn_out) {
    if (errno_out != NULL) {
        *errno_out = 0;
    }
    if (has_write_protect_fn_out != NULL) {
        *has_write_protect_fn_out = 0;
    }

#if !defined(__arm64__)
    return 3;
#else
    uint32_t flags = 0;
    if (xnubox_csops_status(getpid(), &flags) != 0 || (flags & XNU_CS_DEBUGGED) == 0) {
        return 1;
    }

    /* Resolve dynamically so iOS SDK headers marking pthread_jit_write_protect_np unavailable still compile. */
    jit_write_protect_fn write_protect =
        (jit_write_protect_fn)dlsym(RTLD_DEFAULT, "pthread_jit_write_protect_np");
    if (has_write_protect_fn_out != NULL) {
        *has_write_protect_fn_out = (write_protect != NULL) ? 1 : 0;
    }

    long raw_page_size = sysconf(_SC_PAGESIZE);
    size_t page_size = (raw_page_size >= 4096) ? (size_t)raw_page_size : 16384u;

    void *page = mmap(
        NULL,
        page_size,
        PROT_READ | PROT_WRITE | PROT_EXEC,
        MAP_PRIVATE | MAP_ANONYMOUS | MAP_JIT,
        -1,
        0
    );
    if (page == MAP_FAILED) {
        if (errno_out != NULL) {
            *errno_out = errno;
        }
        return 2;
    }

    if (write_protect != NULL) {
        write_protect(0); /* writable */
    }

    /* Minimal ARM64 trampoline probe: MOV W0, #42 ; RET */
    uint32_t *insns = (uint32_t *)page;
    insns[0] = 0x52800540u;
    insns[1] = 0xD65F03C0u;

    if (write_protect != NULL) {
        write_protect(1); /* executable */
    }
    sys_icache_invalidate(page, 8);

    typedef int (*probe_fn)(void);
    probe_fn fn = (probe_fn)page;
    int probe_val = fn();

    (void)munmap(page, page_size);
    return (probe_val == 42) ? 0 : 2;
#endif
}

typedef struct {
    const xnubox_tier1_request *req;
    xnubox_tier1_result res;
} tier1_thread_bundle;

static void *xnubox_tier1_thread_main(void *arg) {
    tier1_thread_bundle *bundle = (tier1_thread_bundle *)arg;
    xnubox_tls_state *tls = xnubox_get_tls();
    if (tls == NULL) {
        bundle->res.exit_code = ENOMEM;
        bundle->res.exited_via_shim = 0;
        bundle->res.caught_signal = 0;
        return NULL;
    }

    tls->active = 1;
    tls->virtual_pid = bundle->req->virtual_pid;
    tls->exit_code = 0;
    tls->exited_via_shim = 0;
    tls->caught_signal = 0;
    if (bundle->req->cwd != NULL && bundle->req->cwd[0] != '\0') {
        strlcpy(tls->cwd, bundle->req->cwd, sizeof(tls->cwd));
    } else {
        strlcpy(tls->cwd, "/", sizeof(tls->cwd));
    }

    int jmp_val = sigsetjmp(tls->exit_env, 1);
    if (jmp_val == 0) {
        if (bundle->req->entry != NULL) {
            bundle->res.exit_code = bundle->req->entry(bundle->req->context);
        } else {
            bundle->res.exit_code = 0;
        }
    } else {
        bundle->res.exit_code = tls->exit_code;
        bundle->res.exited_via_shim = tls->exited_via_shim;
        bundle->res.caught_signal = tls->caught_signal;
    }

    tls->active = 0;
    return NULL;
}

int xnubox_tier1_run(const xnubox_tier1_request *request, xnubox_tier1_result *result_out) {
    if (request == NULL || result_out == NULL) {
        return EINVAL;
    }

    tier1_thread_bundle bundle;
    memset(&bundle, 0, sizeof(bundle));
    bundle.req = request;

    pthread_attr_t attr;
    if (pthread_attr_init(&attr) != 0) {
        return errno;
    }
    /* Reserve comfortable stack for Tier 1 virtualized commands. */
    (void)pthread_attr_setstacksize(&attr, 2 * 1024 * 1024);

    pthread_t thread;
    int create_rc = pthread_create(&thread, &attr, xnubox_tier1_thread_main, &bundle);
    (void)pthread_attr_destroy(&attr);
    if (create_rc != 0) {
        return create_rc;
    }

    int join_rc = pthread_join(thread, NULL);
    if (join_rc != 0) {
        return join_rc;
    }

    *result_out = bundle.res;
    return 0;
}

void xnubox_shim_exit(int code) {
    xnubox_tls_state *tls = xnubox_get_tls();
    if (tls != NULL && tls->active) {
        tls->exit_code = code;
        tls->exited_via_shim = 1;
        siglongjmp(tls->exit_env, 1);
    }
    /* Never call host exit() silently if called outside a Tier 1 frame. */
}

int32_t xnubox_get_virtual_pid(void) {
    xnubox_tls_state *tls = xnubox_get_tls();
    if (tls != NULL && tls->active) {
        return tls->virtual_pid;
    }
    return (int32_t)getpid();
}

const char *xnubox_get_virtual_cwd(void) {
    xnubox_tls_state *tls = xnubox_get_tls();
    if (tls != NULL && tls->active && tls->cwd[0] != '\0') {
        return tls->cwd;
    }
    return "/";
}
