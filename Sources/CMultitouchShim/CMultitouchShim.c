// CMultitouchShim.c — see header for threading/lifetime rules and provenance.

#include "CMultitouchShim.h"

#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <malloc/malloc.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

// ---- function-pointer types (return types of Start/Stop are reported inconsistently by references; results of those
//      two calls are therefore treated as informational only) ---------------------------------------------------------

typedef int (*HPContactCallback)(void *device, const void *touches, int32_t numTouches, double timestamp, int32_t frame);

typedef CFMutableArrayRef (*fn_CreateList)(void);
typedef void (*fn_Register)(void *, HPContactCallback);
typedef void (*fn_Unregister)(void *, HPContactCallback);
typedef int  (*fn_Start)(void *, int);
typedef int  (*fn_Stop)(void *);
typedef bool (*fn_Bool)(void *);
typedef int  (*fn_GetU64)(void *, uint64_t *);
typedef int  (*fn_GetInt)(void *, int *);
typedef int  (*fn_GetTwoInts)(void *, int *, int *);

enum {
    SYM_CreateList, SYM_Register, SYM_Unregister, SYM_Start, SYM_Stop, SYM_IsBuiltIn,
    SYM_GetDeviceID, SYM_GetFamilyID, SYM_GetSurfaceDims, SYM_GetSensorDims, SYM_IsRunning,
    SYM_COUNT
};

static const struct { const char *name; int required; } kSymbols[SYM_COUNT] = {
    [SYM_CreateList]     = { "MTDeviceCreateList", 1 },
    [SYM_Register]       = { "MTRegisterContactFrameCallback", 1 },
    [SYM_Unregister]     = { "MTUnregisterContactFrameCallback", 1 },
    [SYM_Start]          = { "MTDeviceStart", 1 },
    [SYM_Stop]           = { "MTDeviceStop", 1 },
    [SYM_IsBuiltIn]      = { "MTDeviceIsBuiltIn", 1 },
    [SYM_GetDeviceID]    = { "MTDeviceGetDeviceID", 0 },
    [SYM_GetFamilyID]    = { "MTDeviceGetFamilyID", 0 },
    [SYM_GetSurfaceDims] = { "MTDeviceGetSensorSurfaceDimensions", 0 },
    [SYM_GetSensorDims]  = { "MTDeviceGetSensorDimensions", 0 },
    [SYM_IsRunning]      = { "MTDeviceIsRunning", 0 },
};

static const char *kFrameworkPath = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport";

static void *g_handle;
static void *g_sym[SYM_COUNT];
static char g_err[256];
static int g_loadResult;

// Device state: written only by the controlling thread, and only while no callback can be running
// (before registration / after drain). The callback reads g_started/g_startedCount.
static CFMutableArrayRef g_list;
static int g_listCount;
static void *g_started[HP_MAX_DEVICES];
static int g_startedIndex[HP_MAX_DEVICES];
static uint64_t g_startedID[HP_MAX_DEVICES];
static atomic_int g_startedCount;

static atomic_bool g_active;
static atomic_bool g_shutdown;
static bool g_streamPrepared; // controlling thread only; no second owner/consumer
static atomic_int g_inflight;
static atomic_uint_fast64_t g_maxInflight;
static atomic_uint_fast64_t c_received, c_dropped, c_oversize, c_unbounded, c_unknownDevice;

// Ring
static HPFrame g_ring[HP_RING_CAPACITY];
static uint32_t g_head, g_tail;   // protected by g_lock
static os_unfair_lock g_lock = OS_UNFAIR_LOCK_INIT;
static dispatch_semaphore_t g_sem;

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

// ---- bound -------------------------------------------------------------------------------------------------------

size_t hp_bound_for_pointer(const void *p, uint32_t *kind) {
    if (kind) *kind = HP_BOUND_NONE;
    if (!p) return 0;

    // 1) A heap allocation that starts exactly at p: malloc_size() is the allocation size.
    size_t ms = malloc_size(p);
    if (ms > 0) {
        if (kind) *kind = HP_BOUND_MALLOC;
        return ms;
    }

    // 2) Otherwise, only guarantee it's readable up to the end of the VM region that contains it.
    mach_vm_address_t addr = (mach_vm_address_t)(uintptr_t)p;
    mach_vm_size_t size = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    kern_return_t kr = mach_vm_region(mach_task_self(), &addr, &size, VM_REGION_BASIC_INFO_64,
                                      (vm_region_info_t)&info, &count, &object);
    if (kr != KERN_SUCCESS) return 0;
    if (addr > (mach_vm_address_t)(uintptr_t)p) return 0;          // p lies in an unmapped gap
    if (!(info.protection & VM_PROT_READ)) return 0;
    if (kind) *kind = HP_BOUND_VMREGION;
    return (size_t)(addr + size - (mach_vm_address_t)(uintptr_t)p);
}

// ---- the callback (framework-owned thread) -----------------------------------------------------------------------

static int hp_callback(void *device, const void *touches, int32_t n, double ts, int32_t frame) {
    int cur = atomic_fetch_add(&g_inflight, 1) + 1;
    uint_fast64_t prevMax = atomic_load_explicit(&g_maxInflight, memory_order_relaxed);
    while ((uint_fast64_t)cur > prevMax &&
           !atomic_compare_exchange_weak_explicit(&g_maxInflight, &prevMax, (uint_fast64_t)cur,
                                                  memory_order_relaxed, memory_order_relaxed)) {}

    if (atomic_load(&g_active)) {
        uint64_t host = now_ns();
        int idx = -1;
        uint64_t devID = 0;
        int sc = atomic_load(&g_startedCount);
        for (int i = 0; i < sc; i++) {
            if (g_started[i] == device) { idx = g_startedIndex[i]; devID = g_startedID[i]; break; }
        }

        uint32_t flags = 0, boundKind = HP_BOUND_NONE, copied = 0;
        size_t bound = 0;
        if (idx < 0) { flags |= HP_FLAG_NO_DEVICE; atomic_fetch_add(&c_unknownDevice, 1); }

        if (n < 0 || n > HP_MAX_TOUCHES) {
            flags |= HP_FLAG_OVERSIZE; atomic_fetch_add(&c_oversize, 1);
        } else if (n > 0) {
            bound = hp_bound_for_pointer(touches, &boundKind);
            if (bound == 0) { flags |= HP_FLAG_UNBOUNDED; atomic_fetch_add(&c_unbounded, 1); }
            else {
                size_t want = (size_t)n * HP_MAX_ASSUMED_STRIDE;
                size_t len = want;
                if (len > bound) len = bound;
                if (len > HP_MAX_RAW_BYTES) len = HP_MAX_RAW_BYTES;
                if (len < want) flags |= HP_FLAG_TRUNCATED;
                copied = (uint32_t)len;
            }
        }

        atomic_fetch_add(&c_received, 1);
        os_unfair_lock_lock(&g_lock);
        uint32_t used = g_head - g_tail;
        if (used >= HP_RING_CAPACITY) {
            os_unfair_lock_unlock(&g_lock);
            atomic_fetch_add(&c_dropped, 1);
        } else {
            HPFrame *slot = &g_ring[g_head % HP_RING_CAPACITY];
            slot->deviceID = devID;
            slot->deviceIndex = idx;
            slot->numTouches = n;
            slot->frameNumber = frame;
            slot->reserved = 0;
            slot->timestamp = ts;
            slot->hostTimeNs = host;
            slot->boundBytes = (uint32_t)(bound > UINT32_MAX ? UINT32_MAX : bound);
            slot->boundKind = boundKind;
            slot->copiedBytes = copied;
            slot->flags = flags;
            if (copied) memcpy(slot->raw, touches, copied);
            g_head++;
            os_unfair_lock_unlock(&g_lock);
            dispatch_semaphore_signal(g_sem);
        }
    }

    atomic_fetch_sub(&g_inflight, 1);
    return 0;
}

// ---- load / symbols ----------------------------------------------------------------------------------------------

int hp_mt_load(void) {
    if (g_handle) return g_loadResult;
    g_err[0] = 0;
    g_handle = dlopen(kFrameworkPath, RTLD_NOW | RTLD_LOCAL);
    if (!g_handle) {
        const char *e = dlerror();
        snprintf(g_err, sizeof g_err, "dlopen failed: %s", e ? e : "(no detail)");
        return 1;
    }
    int missingRequired = 0;
    char missing[200] = {0};
    for (int i = 0; i < SYM_COUNT; i++) {
        g_sym[i] = dlsym(g_handle, kSymbols[i].name);
        if (!g_sym[i] && kSymbols[i].required) {
            missingRequired++;
            size_t used = strlen(missing);
            snprintf(missing + used, sizeof missing - used, "%s%s", used ? ", " : "", kSymbols[i].name);
        }
    }
    if (missingRequired) {
        snprintf(g_err, sizeof g_err, "required symbol(s) missing: %s", missing);
        g_loadResult = 2;
    }
    return g_loadResult;
}

const char *hp_mt_load_error(void) { return g_err; }
int hp_mt_symbol_count(void) { return SYM_COUNT; }
const char *hp_mt_symbol_name(int i) { return (i >= 0 && i < SYM_COUNT) ? kSymbols[i].name : NULL; }
int hp_mt_symbol_present(int i) { return (i >= 0 && i < SYM_COUNT && g_sym[i]) ? 1 : 0; }
int hp_mt_symbol_required(int i) { return (i >= 0 && i < SYM_COUNT) ? kSymbols[i].required : 0; }

// ---- devices -----------------------------------------------------------------------------------------------------

static void release_list(void) {
    if (g_list) { CFRelease(g_list); g_list = NULL; }
    g_listCount = 0;
}

int hp_mt_enumerate(HPDeviceInfo *out, int capacity) {
    if (!g_handle || !g_sym[SYM_CreateList]) return -1;
    if (atomic_load(&g_startedCount) > 0) return -2;   // refuse while running
    release_list();
    g_list = ((fn_CreateList)g_sym[SYM_CreateList])();
    if (!g_list) return 0;
    CFIndex n = CFArrayGetCount(g_list);
    if (n > HP_MAX_DEVICES) n = HP_MAX_DEVICES;
    g_listCount = (int)n;
    for (int i = 0; i < n && i < capacity; i++) {
        void *dev = (void *)CFArrayGetValueAtIndex(g_list, i);
        HPDeviceInfo *d = &out[i];
        memset(d, 0, sizeof *d);
        d->index = i; d->isBuiltIn = -1; d->familyID = -1; d->surfaceWidth = d->surfaceHeight = -1;
        d->sensorRows = d->sensorCols = -1; d->isRunning = -1;
        d->isBuiltIn = ((fn_Bool)g_sym[SYM_IsBuiltIn])(dev) ? 1 : 0;
        if (g_sym[SYM_GetDeviceID]) {
            uint64_t id = 0;
            // OSStatus result: 0 == noErr
            if (((fn_GetU64)g_sym[SYM_GetDeviceID])(dev, &id) == 0) { d->hasDeviceID = 1; d->deviceID = id; }
        }
        if (g_sym[SYM_GetFamilyID]) { int v = -1; if (((fn_GetInt)g_sym[SYM_GetFamilyID])(dev, &v) == 0) d->familyID = v; }
        if (g_sym[SYM_GetSurfaceDims]) {
            int w = -1, h = -1;
            if (((fn_GetTwoInts)g_sym[SYM_GetSurfaceDims])(dev, &w, &h) == 0) { d->surfaceWidth = w; d->surfaceHeight = h; }
        }
        if (g_sym[SYM_GetSensorDims]) {
            int r = -1, c = -1;
            if (((fn_GetTwoInts)g_sym[SYM_GetSensorDims])(dev, &r, &c) == 0) { d->sensorRows = r; d->sensorCols = c; }
        }
        if (g_sym[SYM_IsRunning]) d->isRunning = ((fn_Bool)g_sym[SYM_IsRunning])(dev) ? 1 : 0;
    }
    return g_listCount < capacity ? g_listCount : capacity;
}

bool hp_mt_prepare_stream(void) {
    if (g_streamPrepared || atomic_load(&g_startedCount) != 0 || atomic_load(&g_inflight) != 0) return false;
    if (!g_sem) g_sem = dispatch_semaphore_create(0);
    if (!g_sem) return false;
    // Nothing is registered or consuming here. Discard frames and the old shutdown wake-up.
    os_unfair_lock_lock(&g_lock);
    g_head = g_tail = 0;
    os_unfair_lock_unlock(&g_lock);
    while (dispatch_semaphore_wait(g_sem, DISPATCH_TIME_NOW) == 0) {}
    g_streamPrepared = true;
    atomic_store(&g_shutdown, false);
    return true;
}

int hp_mt_start(int index) {
    if (!g_handle || g_loadResult != 0 || !g_list || !g_streamPrepared) return -1;
    if (index < 0 || index >= g_listCount) return -2;
    int sc = atomic_load(&g_startedCount);
    if (sc >= HP_MAX_DEVICES) return -3;
    for (int i = 0; i < sc; i++) if (g_startedIndex[i] == index) return -4;

    void *dev = (void *)CFArrayGetValueAtIndex(g_list, index);
    uint64_t id = 0;
    if (g_sym[SYM_GetDeviceID]) ((fn_GetU64)g_sym[SYM_GetDeviceID])(dev, &id);

    // Publish device identity BEFORE the callback is registered: the entry is fully written, then the (atomic,
    // seq_cst) count is raised, so a callback that sees the new count sees the complete entry.
    g_started[sc] = dev;
    g_startedIndex[sc] = index;
    g_startedID[sc] = id;
    atomic_store(&g_startedCount, sc + 1);

    atomic_store(&g_active, true);
    ((fn_Register)g_sym[SYM_Register])(dev, hp_callback);
    ((fn_Start)g_sym[SYM_Start])(dev, 0);   // result informational only (see type comment)
    return 0;
}

bool hp_mt_stop_all(int timeoutMs) {
    atomic_store(&g_active, false);
    int started = atomic_load(&g_startedCount);
    for (int i = 0; i < started; i++) {
        void *dev = g_started[i];
        ((fn_Unregister)g_sym[SYM_Unregister])(dev, hp_callback);
        ((fn_Stop)g_sym[SYM_Stop])(dev);
    }
    // Wait for in-flight callbacks. Devices remain retained by g_list, so a late callback still sees valid memory.
    int waited = 0;
    while (atomic_load(&g_inflight) > 0 && waited < timeoutMs) { usleep(1000); waited++; }
    bool drained = atomic_load(&g_inflight) == 0;
    if (drained) atomic_store(&g_startedCount, 0);   // only forget devices once nothing can read the table
    return drained;
}

bool hp_mt_shutdown(void) {
    bool drained = hp_mt_stop_all(1000);
    atomic_store(&g_shutdown, true);
    g_streamPrepared = false;
    if (g_sem) dispatch_semaphore_signal(g_sem);
    if (drained) release_list();   // if not drained, leak the list rather than risk use-after-free
    return drained;
}

// ---- consumer ----------------------------------------------------------------------------------------------------

int hp_mt_pop_frame(HPFrame *out, int timeoutMs) {
    if (atomic_load(&g_shutdown) || !g_sem) return -1;
    dispatch_time_t t = timeoutMs < 0 ? DISPATCH_TIME_FOREVER : dispatch_time(DISPATCH_TIME_NOW, (int64_t)timeoutMs * NSEC_PER_MSEC);
    dispatch_semaphore_wait(g_sem, t);
    if (atomic_load(&g_shutdown)) return -1;

    os_unfair_lock_lock(&g_lock);
    if (g_head == g_tail) { os_unfair_lock_unlock(&g_lock); return 0; }
    HPFrame *slot = &g_ring[g_tail % HP_RING_CAPACITY];
    size_t headerBytes = offsetof(HPFrame, raw);
    memcpy(out, slot, headerBytes);
    if (slot->copiedBytes) memcpy(out->raw, slot->raw, slot->copiedBytes);
    g_tail++;
    os_unfair_lock_unlock(&g_lock);
    return 1;
}

void hp_mt_counters(HPCounters *out) {
    out->received = atomic_load(&c_received);
    out->dropped = atomic_load(&c_dropped);
    out->oversize = atomic_load(&c_oversize);
    out->unbounded = atomic_load(&c_unbounded);
    out->unknownDevice = atomic_load(&c_unknownDevice);
    out->maxInFlight = atomic_load(&g_maxInflight);
}
