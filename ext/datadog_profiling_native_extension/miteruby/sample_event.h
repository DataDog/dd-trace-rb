#pragma once

#include <ruby.h>

#include "raw_events_queue.h"
#include "event.h"
#include "../time_helpers.h"

#ifdef HAVE_MACH_THREAD_INFO
  #include <pthread.h>
  #include "../clock_id.h"
#endif

// ALL miteruby_sample_event_publish_* events MUST have the main ractor's GVL and no GC in progress. That's because
// we're about to grab Ruby VALUEs on the stack and we must tell the GC about them.
// (Aka, if you did that from another thread, we might grab things that the GC would later move or discard. Same
// if we're in the middle of GC: the GC might move the things we're grabbing, and perhaps our dmark was already called
// for this GC cycle so it won't get called again and won't see the new references).

// SIGPROF must already be blocked so another sampling signal cannot interrupt this call.
// Our signal handler runs with SIGPROF blocked automatically; simulated delivery blocks it explicitly.
bool miteruby_sample_event_publish_sighandler(miteruby_raw_events_queue_t *raw_events_queue);

// The non-signal-handler entry points require a non-NULL signal_mask including the producer signals.
bool miteruby_sample_event_publish_mask(miteruby_raw_events_queue_t *raw_events_queue, const sigset_t *signal_mask);

// For tests requiring deterministic CPU readings, including unavailable readings.
bool miteruby_sample_event_publish_testing(miteruby_raw_events_queue_t *raw_events_queue, value_thread_t thread, const sigset_t *signal_mask, cpu_time_t cpu_time);

static inline cpu_time_t miteruby_current_thread_cpu_time(void) {
  #ifdef HAVE_MACH_THREAD_INFO
    // Exports read other threads' CPU time with thread_cpu_time_for(), and mixing it with clock_gettime() makes
    // CPU time go backwards, see thread_cpu_time_for().
    thread_cpu_time cpu_time =
      thread_cpu_time_for((thread_cpu_time_id) {.valid = true, .clock_id = pthread_mach_thread_np(pthread_self())});
    return cpu_time.valid ? cpu_time.result_ns : INVALID_CPU_TIME;
  #else
    struct timespec cpu_time;
    if (clock_gettime(CLOCK_THREAD_CPUTIME_ID, &cpu_time) != 0) return INVALID_CPU_TIME;
    return SECONDS_AS_NS(cpu_time.tv_sec) + cpu_time.tv_nsec;
  #endif
}

bool miteruby_publish_gc_step(miteruby_raw_events_queue_t *queue, cpu_time_t start_cpu_time, monotonic_time_t start_wall_time);

// Same requirements as above, except that `thread` may be another thread, as long as it doesn't hold the GVL.
// signal_mask is NULL only when SIGPROF is already blocked.
bool miteruby_publish_gvl_period(
  miteruby_raw_events_queue_t *raw_events_queue, value_thread_t thread, const sigset_t *signal_mask, cpu_time_t cpu_time,
  monotonic_time_t end, miteruby_gvl_period_t period
);

// Like miteruby_publish_gvl_period, but interns the event into the current batch rather than the raw events queue,
// so it is part of the profile about to be serialized.
bool miteruby_intern_gvl_period_now(value_thread_t thread, cpu_time_t cpu_time, monotonic_time_t end, miteruby_gvl_period_t period);
