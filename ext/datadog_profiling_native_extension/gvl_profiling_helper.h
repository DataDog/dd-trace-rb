#pragma once

// This helper is used by the Datadog::Profiling::Collectors::ThreadContext to store data used when profiling the GVL.
// It's tested through that class' interfaces.
// ---

#include "extconf.h"

#include <ruby.h>
#include <sched.h>
#include <stdatomic.h>

#include "miteruby/event.h"

// Opaque to this header; the full definition lives in collectors_thread_context.c.
typedef struct per_thread_context per_thread_context;

// Miteruby's view of a thread's current period without the GVL.
typedef struct {
  // Guards the other fields, which the thread's GVL hooks and miteruby_report_suspended_threads all update.
  // Ruby documents no lock held during SUSPENDED and READY, and READY may run on another thread.
  // Never held across calls into Ruby or other locks, and never taken in a signal handler.
  atomic_flag lock;
  // period.suspended_at is 0 outside a period. An export moves it forward once it reports the period so far.
  miteruby_gvl_period_t period;
  // CPU used without the GVL in periods too short to report, added to the next period that is reported.
  cpu_time_t unreported_cpu;
} miteruby_gvl_tracking;

static inline void miteruby_gvl_tracking_lock(miteruby_gvl_tracking *gvl) {
  while (atomic_flag_test_and_set_explicit(&gvl->lock, memory_order_acquire)) sched_yield();
}

static inline void miteruby_gvl_tracking_unlock(miteruby_gvl_tracking *gvl) {
  atomic_flag_clear_explicit(&gvl->lock, memory_order_release);
}

miteruby_gvl_tracking *thread_context_miteruby_gvl_tracking(per_thread_context *thread_context);
// Requires the GVL.
cpu_time_t thread_context_cpu_time(per_thread_context *thread_context);

#ifdef HAVE_RUBY_THREAD_STORAGE_API
  #include <ruby/thread.h>

  extern rb_internal_thread_specific_key_t per_thread_context_key;

  void per_thread_context_tls_init(void);

  static inline per_thread_context* get_per_thread_context(VALUE thread) {
    return rb_internal_thread_specific_get(thread, per_thread_context_key);
  }

  static inline void set_per_thread_context(VALUE thread, per_thread_context* value) {
    rb_internal_thread_specific_set(thread, per_thread_context_key, value);
  }
#else
  static inline void per_thread_context_tls_init(void) { }

  // Implementing these on Ruby 3.2 requires access to private VM things, so the following methods are
  // implemented in `private_vm_api_access.c`
  per_thread_context* get_per_thread_context(VALUE thread);
  void set_per_thread_context(VALUE thread, per_thread_context* value);
#endif
