#include "CSuppressionState.h"

#include <stdatomic.h>
#include <stdlib.h>

#define GEN_BITS 40
#define GEN_MASK ((1ULL << GEN_BITS) - 1ULL)
#define EPOCH_MASK ((1ULL << 24) - 1ULL)

typedef struct {
    _Atomic uint64_t startNs;       // written once per generation, before publication
    _Atomic uint64_t heartbeatNs;   // written only by the engine
} hps_slot;

struct hps_state {
    _Atomic uint64_t control;       // (epoch << 40) | generation; generation 0 = no claim
    _Atomic uint64_t nextGen;       // engine only
    _Atomic uint32_t emergency;     // latched
    _Atomic uint64_t engineBeatNs;
    _Atomic uint32_t monitorHealthy;   // default 0: no claims until the emergency monitor has proven it is alive
    _Atomic uint32_t liveAuthorized;   // default 0: the active tap passes everything
    _Atomic uint64_t authorizeAttempts; // diagnostics: how many times anything called hps_live_authorize (S0/S1 require 0)
    hps_slot slots[HPS_SLOTS];
};

struct hps_tap_context {
    hps_state *state;
    _Atomic uint32_t failureFlags;
    _Atomic uint64_t eventsSeen;
    _Atomic uint64_t eventsDropped;
    _Atomic uint32_t pseudoCount;          // diagnostics only: number of tap-disabled pseudo-events seen
    _Atomic uint32_t firstPseudoType;      // diagnostics only: type of the first one (0 = none yet)
    _Atomic uint64_t firstPseudoNs;        // diagnostics only: observation stamp of the first one
    _Atomic uint32_t pseudoTypes[8];       // diagnostics only: type and stamp of the first 8 pseudo-events (index = arrival order)
    _Atomic uint64_t pseudoNsAt[8];
    // Expected-notification accounting (see hps_tap_expect_register): ONE slot, never a counter, so credits cannot accumulate.
    _Atomic uint64_t expectDeadlineNs;     // 0 = no expectation; else the observation time after which the expectation has expired
    _Atomic uint32_t explainedCount;       // user-input notifications matched to an owner-initiated disable (not failures)
    _Atomic uint32_t unexplainedCount;     // user-input notifications with no live expectation: duplicate / stale / foreign (FAILURES)
    _Atomic uint32_t timeoutCount;         // tapDisabledByTimeout (ALWAYS a failure)
    _Atomic uint32_t expiredCount;         // expectations that expired unconsumed (a missing notification: acceptable)
    uint32_t passThroughOnly;          // set once at creation, before the context is published to any tap; never written again
};

hps_state *hps_create(void) { return (hps_state *)calloc(1, sizeof(hps_state)); }
void hps_destroy_for_tests(hps_state *s) { free(s); }

static inline uint64_t epoch_of(uint64_t c) { return (c >> GEN_BITS) & EPOCH_MASK; }
static inline uint64_t gen_of(uint64_t c) { return c & GEN_MASK; }

uint64_t hps_epoch(const hps_state *s) { return epoch_of(atomic_load(&s->control)); }
uint64_t hps_current_gen(const hps_state *s) { return gen_of(atomic_load(&s->control)); }

void hps_revoke(hps_state *s) {
    uint64_t c = atomic_load(&s->control);
    for (;;) {
        uint64_t desired = ((epoch_of(c) + 1) & EPOCH_MASK) << GEN_BITS;     // generation 0, epoch + 1
        if (atomic_compare_exchange_weak(&s->control, &c, desired)) return;
    }
}

uint64_t hps_begin(hps_state *s, uint64_t expectedEpoch, uint64_t startNs) {
    if (startNs == 0) return 0;
    if (atomic_load(&s->emergency)) return 0;
    if (!atomic_load(&s->monitorHealthy)) return 0;                          // no claim without a live emergency monitor
    uint64_t c = atomic_load(&s->control);
    if (epoch_of(c) != (expectedEpoch & EPOCH_MASK) || gen_of(c) != 0) return 0;
    uint64_t gen = (atomic_fetch_add(&s->nextGen, 1) + 1) & GEN_MASK;
    if (gen == 0) return 0;
    hps_slot *sl = &s->slots[gen % HPS_SLOTS];
    atomic_store(&sl->startNs, startNs);
    atomic_store(&sl->heartbeatNs, startNs);
    uint64_t desired = (c & ~GEN_MASK) | gen;                                // same epoch, new generation
    if (!atomic_compare_exchange_strong(&s->control, &c, desired)) return 0; // a revoke raced us: the decision is stale
    if (atomic_load(&s->emergency) || !atomic_load(&s->monitorHealthy)) { hps_revoke(s); return 0; }   // latched / lost between the check and the publish
    return gen;
}

bool hps_heartbeat(hps_state *s, uint64_t gen, uint64_t nowNs) {
    uint64_t c = atomic_load(&s->control);
    if (gen == 0 || gen_of(c) != gen) return false;                          // not the current claim: no effect
    hps_slot *sl = &s->slots[gen % HPS_SLOTS];
    uint64_t start = atomic_load(&sl->startNs), hb = atomic_load(&sl->heartbeatNs);
    if (atomic_load(&s->emergency) || !atomic_load(&s->monitorHealthy) || nowNs >= start + HPS_HARD_CAP_NS || nowNs > hb + HPS_SOFT_WINDOW_NS) {
        hps_revoke(s);                                                       // late heartbeat never revives a lapsed claim
        return false;
    }
    if (nowNs > hb) atomic_store(&sl->heartbeatNs, nowNs);
    return atomic_load(&s->control) == c;
}

void hps_emergency_latch(hps_state *s) { atomic_store(&s->emergency, 1); hps_revoke(s); }
void hps_emergency_clear(hps_state *s) { atomic_store(&s->emergency, 0); hps_revoke(s); }
bool hps_emergency_latched(const hps_state *s) { return atomic_load(&s->emergency) != 0; }

void hps_set_monitor_healthy(hps_state *s, bool healthy) {
    if (!healthy) { atomic_store(&s->monitorHealthy, 0); hps_revoke(s); }    // order: flag first, then revoke (a begin in between is refused/revoked)
    else atomic_store(&s->monitorHealthy, 1);
}
bool hps_monitor_healthy(const hps_state *s) { return atomic_load(&s->monitorHealthy) != 0; }

void hps_live_authorize(hps_state *s) { atomic_fetch_add(&s->authorizeAttempts, 1); atomic_store(&s->liveAuthorized, 1); }
uint64_t hps_live_authorize_attempts(const hps_state *s) { return atomic_load(&s->authorizeAttempts); }
void hps_live_deauthorize(hps_state *s) { atomic_store(&s->liveAuthorized, 0); hps_revoke(s); }
bool hps_live_authorized(const hps_state *s) { return atomic_load(&s->liveAuthorized) != 0; }

hps_tap_context *hps_tap_context_create(hps_state *s) {
    hps_tap_context *c = (hps_tap_context *)calloc(1, sizeof(hps_tap_context));
    if (c) c->state = s;
    return c;
}
hps_tap_context *hps_tap_context_create_passthrough(hps_state *s) {
    hps_tap_context *c = hps_tap_context_create(s);
    if (c) c->passThroughOnly = 1;
    return c;
}
bool hps_tap_context_is_passthrough(const hps_tap_context *c) { return c->passThroughOnly != 0; }
void hps_tap_context_destroy_for_tests(hps_tap_context *c) { free(c); }

bool hps_is_pointer_motion_type(uint32_t t) { return t == 5u || t == 6u || t == 7u || t == 27u; }   // mouseMoved, left/right/otherMouseDragged

int hps_tap_callback(hps_tap_context *c, uint32_t typeRaw, uint64_t nowNs) {
    atomic_fetch_add_explicit(&c->eventsSeen, 1, memory_order_relaxed);
    if (typeRaw == HPS_TAP_DISABLED_BY_TIMEOUT || typeRaw == HPS_TAP_DISABLED_BY_USER_INPUT) {
        uint32_t idx = atomic_fetch_add_explicit(&c->pseudoCount, 1, memory_order_relaxed);
        if (idx < 8) { atomic_store(&c->pseudoNsAt[idx], nowNs); atomic_store(&c->pseudoTypes[idx], typeRaw); }
        uint32_t none = 0;
        if (atomic_compare_exchange_strong(&c->firstPseudoType, &none, typeRaw)) atomic_store(&c->firstPseudoNs, nowNs);
        if (typeRaw == HPS_TAP_DISABLED_BY_TIMEOUT) {
            atomic_fetch_add_explicit(&c->timeoutCount, 1, memory_order_relaxed);
            atomic_fetch_or(&c->failureFlags, HPS_FAIL_TIMEOUT);                // a timeout is ALWAYS a failure
        } else {
            // user-input notification: expected ONLY if an owner-initiated disable registered an expectation that is still live and unconsumed.
            uint64_t d = atomic_load(&c->expectDeadlineNs);
            if (d != 0 && nowNs <= d && atomic_compare_exchange_strong(&c->expectDeadlineNs, &d, 0)) {
                atomic_fetch_add_explicit(&c->explainedCount, 1, memory_order_relaxed);          // consumed: a second one would be a duplicate
            } else {
                atomic_fetch_add_explicit(&c->unexplainedCount, 1, memory_order_relaxed);        // duplicate / stale / foreign: a FAILURE
                atomic_fetch_or(&c->failureFlags, HPS_FAIL_USER_INPUT);
            }
        }
        hps_live_deauthorize(c->state);                                      // EVERY such notification (expected or not) revokes authority at once
        return 0;                                                            // and nothing here ever re-enables or re-authorises
    }
    if (c->passThroughOnly) return 0;                                       // S0: this context can NEVER drop, whatever the state says
    if (!hps_is_pointer_motion_type(typeRaw)) return 0;                     // defence in depth beyond the event mask
    if (!atomic_load(&c->state->liveAuthorized) || !atomic_load(&c->state->monitorHealthy)) return 0;
    if (hps_decide(c->state, nowNs, NULL, NULL, NULL) != HPS_DROP) return 0;
    atomic_fetch_add_explicit(&c->eventsDropped, 1, memory_order_relaxed);
    return 1;
}
uint64_t hps_tap_expect_register(hps_tap_context *c, uint64_t nowNs) {
    uint64_t d = atomic_load(&c->expectDeadlineNs);
    if (d != 0) {
        if (nowNs <= d) return 0;                                           // the previous disable transition is still unresolved
        if (!atomic_compare_exchange_strong(&c->expectDeadlineNs, &d, 0)) return 0;
        atomic_fetch_add_explicit(&c->expiredCount, 1, memory_order_relaxed);   // expired unconsumed: a missing notification, acceptable
    }
    uint64_t token = nowNs + HPS_EXPECT_WINDOW_NS, zero = 0;
    return atomic_compare_exchange_strong(&c->expectDeadlineNs, &zero, token) ? token : 0;
}
void hps_tap_expect_cancel(hps_tap_context *c, uint64_t token) {
    if (token == 0) return;
    uint64_t t = token;
    atomic_compare_exchange_strong(&c->expectDeadlineNs, &t, 0);
}
bool hps_tap_expect_pending(hps_tap_context *c, uint64_t nowNs) {
    uint64_t d = atomic_load(&c->expectDeadlineNs);
    if (d == 0) return false;
    if (nowNs <= d) return true;
    if (atomic_compare_exchange_strong(&c->expectDeadlineNs, &d, 0)) atomic_fetch_add_explicit(&c->expiredCount, 1, memory_order_relaxed);
    return false;
}
uint32_t hps_tap_explained_count(const hps_tap_context *c) { return atomic_load(&c->explainedCount); }
uint32_t hps_tap_unexplained_count(const hps_tap_context *c) { return atomic_load(&c->unexplainedCount); }
uint32_t hps_tap_timeout_count(const hps_tap_context *c) { return atomic_load(&c->timeoutCount); }
uint32_t hps_tap_expired_count(const hps_tap_context *c) { return atomic_load(&c->expiredCount); }
uint32_t hps_tap_failure_flags(const hps_tap_context *c) { return atomic_load(&c->failureFlags); }
void hps_tap_clear_failure(hps_tap_context *c) { atomic_store(&c->failureFlags, 0); }
uint32_t hps_tap_pseudo_count(const hps_tap_context *c) { return atomic_load(&c->pseudoCount); }
uint32_t hps_tap_pseudo_type_at(const hps_tap_context *c, uint32_t i) { return i < 8 ? atomic_load(&c->pseudoTypes[i]) : 0; }
uint64_t hps_tap_pseudo_ns_at(const hps_tap_context *c, uint32_t i) { return i < 8 ? atomic_load(&c->pseudoNsAt[i]) : 0; }
uint32_t hps_tap_first_pseudo_type(const hps_tap_context *c) { return atomic_load(&c->firstPseudoType); }
uint64_t hps_tap_first_pseudo_ns(const hps_tap_context *c) { return atomic_load(&c->firstPseudoNs); }
uint64_t hps_tap_events_seen(const hps_tap_context *c) { return atomic_load(&c->eventsSeen); }
uint64_t hps_tap_events_dropped(const hps_tap_context *c) { return atomic_load(&c->eventsDropped); }

void hps_engine_beat(hps_state *s, uint64_t nowNs) { atomic_store(&s->engineBeatNs, nowNs); }

bool hps_watchdog_check(hps_state *s, uint64_t nowNs, uint64_t maxSilenceNs) {
    if (gen_of(atomic_load(&s->control)) == 0) return false;
    uint64_t beat = atomic_load(&s->engineBeatNs);
    if (beat == 0 || nowNs > beat + maxSilenceNs) { hps_revoke(s); return true; }
    return false;
}

hps_decision hps_decide(const hps_state *s, uint64_t nowNs, uint64_t *genOut, uint64_t *startOut, uint64_t *heartbeatOut) {
    if (atomic_load(&s->emergency)) return HPS_PASS_EMERGENCY;
    uint64_t c1 = atomic_load(&s->control);
    uint64_t gen = gen_of(c1);
    if (gen == 0) return HPS_PASS_NO_CLAIM;
    const hps_slot *sl = &s->slots[gen % HPS_SLOTS];
    uint64_t start = atomic_load(&sl->startNs), hb = atomic_load(&sl->heartbeatNs);
    if (atomic_load(&s->control) != c1) return HPS_PASS_RACE;               // the generation changed under us
    if (genOut) *genOut = gen;
    if (startOut) *startOut = start;
    if (heartbeatOut) *heartbeatOut = hb;
    if (hb < start || nowNs < start || nowNs < hb) return HPS_PASS_CLOCK;
    if (nowNs >= start + HPS_HARD_CAP_NS) return HPS_PASS_HARD_EXPIRED;
    if (nowNs > hb + HPS_SOFT_WINDOW_NS) return HPS_PASS_SOFT_EXPIRED;
    return HPS_DROP;
}
