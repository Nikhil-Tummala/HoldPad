// CSuppressionState — the ONLY state an active suppression tap callback reads. Lock-free, wait-free reads.
//
// Design goals (Phase 4C):
//  * FAIL OPEN BY CONSTRUCTION: the tap callback drops an event only while a claim is current AND now < start+HARD_CAP AND
//    now <= heartbeat+SOFT_WINDOW AND the emergency latch is clear. If every other thread hangs or dies, the claim expires
//    on its own (<= 150 ms after the last heartbeat; <= 5 s after it began).
//  * HARD DEADLINE IMMUTABLE: it is startNs + HPS_HARD_CAP_NS (a compile-time constant). startNs is written once, before the
//    claim is published, and no API can change it. Heartbeats only move the SOFT deadline.
//  * SOFT DEADLINE <= HARD DEADLINE: the reader uses min(heartbeat + SOFT, start + HARD).
//  * NO MIXING OF CLAIM GENERATIONS: one atomic `control` word = (epoch << 40 | generation). The reader loads it, reads the
//    slot of that generation, then re-loads it; any change => PASS. Every revoke increments the epoch, so (epoch, gen) pairs
//    never repeat (no ABA).
//  * STALE WRITERS CANNOT REVIVE A CLAIM: `hps_begin` is a compare-and-swap on the epoch the decision was made under; revoke
//    (emergency, watchdog, tap failure, normal release) bumps the epoch, so an older decision's begin fails. A heartbeat that
//    arrives after the soft window lapsed revokes instead of renewing (a late heartbeat never revives).
//  * EMERGENCY IS LATCHED: only `hps_emergency_clear` (explicit re-enable) clears it; begin refuses while latched.
//
// Threading: `hps_begin` and `hps_heartbeat` have ONE writer (the engine queue). `hps_revoke`, `hps_emergency_latch`,
// `hps_watchdog_check`, `hps_decide`, `hps_epoch` may be called from ANY thread at any time (including the tap callback and
// the emergency monitor). The state is allocated once and never freed in production: callbacks may run at any time.

#ifndef CSUPPRESSIONSTATE_H
#define CSUPPRESSIONSTATE_H

#include <stdint.h>
#include <stdbool.h>

#define HPS_HARD_CAP_NS    5000000000ULL   // 5 s: the PoC's hard maximum suppression duration
#define HPS_SOFT_WINDOW_NS  150000000ULL   // 150 ms: a claim lapses this long after its last heartbeat
#define HPS_SLOTS 8

typedef struct hps_state hps_state;

typedef enum {
    HPS_PASS_NO_CLAIM = 0,
    HPS_DROP = 1,
    HPS_PASS_EMERGENCY = 2,
    HPS_PASS_HARD_EXPIRED = 3,
    HPS_PASS_SOFT_EXPIRED = 4,
    HPS_PASS_RACE = 5,          // the claim changed while being read
    HPS_PASS_CLOCK = 6          // heartbeat/start in the future relative to now (clock anomaly): fail open
} hps_decision;

hps_state *hps_create(void);                    // zero-initialised; never freed by production code
void hps_destroy_for_tests(hps_state *s);

uint64_t hps_epoch(const hps_state *s);
uint64_t hps_current_gen(const hps_state *s);   // 0 = no current claim

// Engine (single writer). Returns the new generation (> 0), or 0 if refused: emergency latched, epoch changed since the
// decision was made, a claim is already current, or startNs == 0.
uint64_t hps_begin(hps_state *s, uint64_t expectedEpoch, uint64_t startNs);
// Returns true if the claim is still current and was renewed. Returns false (and revokes) if the soft window had already
// lapsed, the hard cap is reached, or the emergency latch is set; returns false (no effect) if `gen` is not current.
bool hps_heartbeat(hps_state *s, uint64_t gen, uint64_t nowNs);

// Any thread. Ends the current claim (if any) and ALWAYS advances the epoch, invalidating every decision made earlier.
void hps_revoke(hps_state *s);

void hps_emergency_latch(hps_state *s);         // any thread (emergency monitor): latch, then revoke
void hps_emergency_clear(hps_state *s);         // explicit re-enable only; advances the epoch
bool hps_emergency_latched(const hps_state *s);

// Engine liveness for the watchdog.
void hps_engine_beat(hps_state *s, uint64_t nowNs);
// Watchdog thread: if a claim is current and the engine has not beaten for > maxSilenceNs, revoke. Returns true if it revoked.
bool hps_watchdog_check(hps_state *s, uint64_t nowNs, uint64_t maxSilenceNs);

// ---- Phase 4C-1: emergency-monitor health, live authorisation, tap callback ---------------------------------------------------
// MONITOR HEALTH: the independent emergency monitor must be alive for ANY claim to exist. Default is UNHEALTHY (fail-safe).
// `hps_set_monitor_healthy(false)` immediately revokes the current claim; `hps_begin` is refused while unhealthy and `hps_heartbeat`
// revokes. Any thread may call it (the monitor's own thread does).
void hps_set_monitor_healthy(hps_state *s, bool healthy);
bool hps_monitor_healthy(const hps_state *s);

// LIVE AUTHORISATION: the active tap may drop events ONLY while this is set. Default is NOT authorised. Setting it is reserved for the
// Swift `LiveAuthorization` token (which cannot be built from simulated permissions). Clearing it also revokes the current claim.
void hps_live_authorize(hps_state *s);
void hps_live_deauthorize(hps_state *s);
bool hps_live_authorized(const hps_state *s);
uint64_t hps_live_authorize_attempts(const hps_state *s);     // diagnostics: S0/S1 require 0

// TAP CALLBACK CONTEXT — everything the (future) active tap callback touches. Plain C, process-lifetime, wait-free: no Swift objects,
// no reference counting, no locks, no allocation, no logging, no dispatch.
typedef struct hps_tap_context hps_tap_context;
#define HPS_TAP_DISABLED_BY_TIMEOUT    0xFFFFFFFEu     // CGEventType.tapDisabledByTimeout
#define HPS_TAP_DISABLED_BY_USER_INPUT 0xFFFFFFFFu     // CGEventType.tapDisabledByUserInput
#define HPS_FAIL_TIMEOUT    1u
#define HPS_FAIL_USER_INPUT 2u
hps_tap_context *hps_tap_context_create(hps_state *s);
// PASS-THROUGH-ONLY context (Phase 4C-1 S0): `hps_tap_callback` on it returns 0 for EVERY input, whatever the state says. The flag is set
// before the context exists for any tap and there is no setter: it cannot be cleared. It still counts events seen and records the two
// tap-disabled pseudo-events, so the lifecycle can be observed.
hps_tap_context *hps_tap_context_create_passthrough(hps_state *s);
bool hps_tap_context_is_passthrough(const hps_tap_context *c);
void hps_tap_context_destroy_for_tests(hps_tap_context *c);
// 1 = DROP this event; 0 = pass it. Drops only pointer-motion event types (mouseMoved 5, left/right/otherMouseDragged 6/7/27), only while
// live-authorised AND the monitor is healthy AND `hps_decide` says DROP. For the two tap-disabled pseudo-events it records the failure,
// REVOKES the claim and de-authorises (fail open) and returns 0.
int hps_tap_callback(hps_tap_context *c, uint32_t typeRaw, uint64_t nowNs);
// EXPECTED-NOTIFICATION ACCOUNTING. Hardware (tap-compare, 2026-12-28): an owner-initiated disable is followed by ONE tapDisabledByUserInput
// ≈0.1 ms later. The owner REGISTERS an expectation BEFORE each disable call (single slot, never a counter: no credits accumulate); the
// callback consumes it at most once, within HPS_EXPECT_WINDOW_NS. Anything else is a FAILURE: a second notification (duplicate), one after the
// window (stale, e.g. across a re-enable), one with no registration (foreign), and every tapDisabledByTimeout. A missing notification is fine
// (the expectation just expires). EVERY notification, expected or not, de-authorises and revokes; nothing here re-enables or re-authorises.
#define HPS_EXPECT_WINDOW_NS 200000000ull
// Returns a token (> 0) or 0 if the previous disable transition is still unresolved (pending and unexpired). An expired one is cleared first.
uint64_t hps_tap_expect_register(hps_tap_context *c, uint64_t nowNs);
void hps_tap_expect_cancel(hps_tap_context *c, uint64_t token);       // the disable call failed: no expectation
bool hps_tap_expect_pending(hps_tap_context *c, uint64_t nowNs);      // true = unresolved (do not re-enable); clears an expired expectation
uint32_t hps_tap_explained_count(const hps_tap_context *c);
uint32_t hps_tap_unexplained_count(const hps_tap_context *c);
uint32_t hps_tap_timeout_count(const hps_tap_context *c);
uint32_t hps_tap_expired_count(const hps_tap_context *c);
uint32_t hps_tap_failure_flags(const hps_tap_context *c);
void hps_tap_clear_failure(hps_tap_context *c);
// Diagnostics (never used for decisions): how many tap-disabled pseudo-events arrived, the first one's type and observation stamp.
uint32_t hps_tap_pseudo_count(const hps_tap_context *c);
uint32_t hps_tap_pseudo_type_at(const hps_tap_context *c, uint32_t i);   // i < 8
uint64_t hps_tap_pseudo_ns_at(const hps_tap_context *c, uint32_t i);
uint32_t hps_tap_first_pseudo_type(const hps_tap_context *c);
uint64_t hps_tap_first_pseudo_ns(const hps_tap_context *c);
uint64_t hps_tap_events_seen(const hps_tap_context *c);
uint64_t hps_tap_events_dropped(const hps_tap_context *c);
bool hps_is_pointer_motion_type(uint32_t typeRaw);

// Tap callback / tests. Consistent snapshot of the generation it decided on is returned through the out-parameters (may be NULL).
hps_decision hps_decide(const hps_state *s, uint64_t nowNs, uint64_t *genOut, uint64_t *startOut, uint64_t *heartbeatOut);

#endif
