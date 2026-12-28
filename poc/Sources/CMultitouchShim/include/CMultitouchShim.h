// CMultitouchShim — isolation boundary for Apple's PRIVATE MultitouchSupport.framework.
//
// Facts used here and their provenance:
//  * Function names/signatures: confirmed present as symbols in the macOS SDK stub on the dev machine; signatures
//    follow the MIT-licensed declarations in Kyome22/OpenMultitouchSupport (OpenMTInternal.h, (c) 2019 Takuto Nakamura)
//    and lillodipiazza/middleclick (MultitouchSupport.h, (c) 2026 lillo). See THIRD_PARTY_NOTICES.md.
//  * The MTTouch record layout is NOT declared here. These two references disagree beyond byte offset 40 and one
//    reports a macOS 26 change, so the shim hands out raw, bounds-checked bytes and the Swift decoder validates the
//    layout empirically.
//
// THREADING / LIFETIME (documented as required by the PoC brief)
//  * The framework invokes `hp_callback` on a private thread it owns, possibly one per device. The callback never
//    blocks on I/O, never allocates, never logs. It copies <= HP_MAX_RAW_BYTES into a fixed ring slot under a short
//    os_unfair_lock critical section and signals a semaphore.
//  * One consumer thread calls hp_mt_pop_frame().
//  * hp_mt_stop_all(): clears the "active" flag, unregisters callbacks, stops devices, then waits (bounded) until no
//    callback is in flight before anything is released. After it returns true no callback is running.
//  * Everything else (load, enumerate, start, stop, shutdown) must be called from ONE controlling thread.

#ifndef CMULTITOUCHSHIM_H
#define CMULTITOUCHSHIM_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#define HP_MAX_DEVICES 8
#define HP_MAX_RAW_BYTES 2048
#define HP_MAX_ASSUMED_STRIDE 128   // upper bound used to size the copy: numTouches * this, capped by bound and HP_MAX_RAW_BYTES
#define HP_MAX_TOUCHES 32
#define HP_RING_CAPACITY 256

// ---- loading / symbols -------------------------------------------------------------------------------------------

// Returns 0 on success; 1 = framework could not be loaded; 2 = a required symbol is missing.
int hp_mt_load(void);
const char *hp_mt_load_error(void);   // human-readable detail for non-zero results (static storage)

int hp_mt_symbol_count(void);
const char *hp_mt_symbol_name(int index);
int hp_mt_symbol_present(int index);  // 1 present, 0 missing
int hp_mt_symbol_required(int index); // 1 required, 0 optional

// ---- devices -----------------------------------------------------------------------------------------------------

typedef struct {
    int32_t  index;
    int32_t  isBuiltIn;       // 1/0, -1 unknown
    int32_t  hasDeviceID;     // 1 if deviceID valid
    uint64_t deviceID;
    int32_t  familyID;        // -1 unknown
    int32_t  surfaceWidth;    // MTDeviceGetSensorSurfaceDimensions, -1 unknown
    int32_t  surfaceHeight;
    int32_t  sensorRows;      // MTDeviceGetSensorDimensions, -1 unknown
    int32_t  sensorCols;
    int32_t  isRunning;       // -1 unknown
} HPDeviceInfo;

// Enumerates devices (no callbacks registered, nothing started). Keeps the framework's device list retained until
// hp_mt_shutdown(). Must not be called while devices are running. Returns the number of devices (<= capacity,
// <= HP_MAX_DEVICES) or a negative value if the framework is not loaded.
int hp_mt_enumerate(HPDeviceInfo *out, int capacity);

// Prepare an empty ring for a new consumer. Only the controlling thread may call this, after the
// previous consumer has joined and shutdown drained all callbacks. Does not load or access hardware.
bool hp_mt_prepare_stream(void);

// Registers the callback on, and starts, the device at `index` from the last enumeration and prepared stream. 0 on success.
int hp_mt_start(int index);

// Unregisters and stops every started device, then waits up to timeoutMs for in-flight callbacks to drain.
// Returns true if drained (no callback running). Idempotent.
bool hp_mt_stop_all(int timeoutMs);

// stop_all + release the retained device list. Returns false if callbacks did not drain; never
// release that list or restart in that case. Wakes a blocked hp_mt_pop_frame (returns -1).
bool hp_mt_shutdown(void);

// ---- frames ------------------------------------------------------------------------------------------------------

enum { HP_BOUND_NONE = 0, HP_BOUND_MALLOC = 1, HP_BOUND_VMREGION = 2 };
enum {
    HP_FLAG_UNBOUNDED   = 1u << 0,  // no readable bound could be established; no bytes were copied
    HP_FLAG_OVERSIZE    = 1u << 1,  // numTouches outside [0, HP_MAX_TOUCHES]; no bytes were copied
    HP_FLAG_TRUNCATED   = 1u << 2,  // copy limited by bound / buffer, not by numTouches * HP_MAX_ASSUMED_STRIDE
    HP_FLAG_NO_DEVICE   = 1u << 3,  // callback device pointer did not match a started device
};

typedef struct {
    uint64_t deviceID;        // 0 if unknown
    int32_t  deviceIndex;     // index from enumeration, -1 unknown
    int32_t  numTouches;      // as passed by the framework (not validated)
    int32_t  frameNumber;     // as passed by the framework
    int32_t  reserved;
    double   timestamp;       // as passed by the framework
    uint64_t hostTimeNs;      // CLOCK_UPTIME_RAW at callback entry
    uint32_t boundBytes;      // readable bytes established at the touches pointer (0 if none)
    uint32_t boundKind;       // HP_BOUND_*
    uint32_t copiedBytes;
    uint32_t flags;           // HP_FLAG_*
    uint8_t  raw[HP_MAX_RAW_BYTES];
} HPFrame;

// 1 = frame returned, 0 = timeout, -1 = shut down.
// timeoutMs < 0 waits for a frame or for hp_mt_shutdown() to signal the consumer.
int hp_mt_pop_frame(HPFrame *out, int timeoutMs);

typedef struct {
    uint64_t received;
    uint64_t dropped;         // ring full
    uint64_t oversize;
    uint64_t unbounded;
    uint64_t unknownDevice;
    uint64_t maxInFlight;
} HPCounters;
void hp_mt_counters(HPCounters *out);

// Exposed for unit tests: number of bytes readable starting at `p` (malloc_size, else VM region), 0 if unknown.
size_t hp_bound_for_pointer(const void *p, uint32_t *kind);

#endif
