#pragma once

#include <ruby.h>
#include <stdbool.h>
#include <stdint.h>

#include "gvl_profiling_helper.h"

// Returns true if `thread_context_collector_resolve_otel_span_key_may_lose_gvl` needs to be called (which the caller
// must only do once the sample is over)
__attribute__((warn_unused_result)) bool thread_context_collector_sample(
  VALUE self_instance,
  long current_monotonic_wall_time_ns
);
__attribute__((warn_unused_result)) bool thread_context_collector_prepare_sample_inside_signal_handler(void);
void thread_context_collector_prepare_sample_on_gc_finish(void);
__attribute__((warn_unused_result)) bool thread_context_collector_sample_allocation(VALUE self_instance, per_thread_context *thread_context, unsigned int sample_weight, VALUE new_object);
void thread_context_collector_commit_heap_recordings_may_lose_gvl(VALUE self_instance);
void thread_context_collector_sample_skipped_allocation_samples(VALUE self_instance, unsigned int skipped_samples);
VALUE thread_context_collector_sample_after_gc(VALUE self_instance);
VALUE thread_context_collector_heap_update_may_lose_gvl(VALUE self_instance);
void thread_context_collector_resolve_otel_span_key_may_lose_gvl(VALUE self_instance);
void thread_context_collector_on_gc_start(VALUE self_instance);
__attribute__((warn_unused_result)) bool thread_context_collector_on_gc_finish(VALUE self_instance);
VALUE enforce_thread_context_collector_instance(VALUE object);
void thread_context_collector_stats(VALUE self_instance, VALUE stats_hash);
void thread_context_collector_stats_reset_not_thread_safe(VALUE self_instance);
VALUE thread_context_prepare_serialize(VALUE self_instance);
void thread_context_collector_reset_all_per_thread_contexts(VALUE self_instance);
void thread_context_collector_miteruby_reset_all_per_thread_contexts(void);
void thread_context_collector_profiler_internal_thread_started(void);
VALUE thread_context_collector_profiler_internal_thread_done(VALUE self_instance);
void thread_context_collector_on_gvl_waiting(per_thread_context *thread_context);
void thread_context_collector_on_gvl_released(per_thread_context *thread_context);

#ifndef NO_GVL_INSTRUMENTATION
  typedef enum {
    ON_GVL_RUNNING_UNKNOWN, // Thread is not known, it may not even be from the current Ractor
    ON_GVL_RUNNING_DONT_SAMPLE, // Thread is known, but "Waiting for GVL" period was too small to be sampled
    ON_GVL_RUNNING_SAMPLE, // Thread is known, and "Waiting for GVL" period should be sampled
  } on_gvl_running_enum;

  typedef struct {
    on_gvl_running_enum action;
    long waiting_for_gvl_duration_ns;
  } on_gvl_running_result;

  __attribute__((warn_unused_result)) on_gvl_running_result thread_context_collector_on_gvl_running(VALUE thread, per_thread_context *thread_context, uint32_t waiting_for_gvl_threshold_ns);
  VALUE thread_context_collector_sample_after_gvl_running(VALUE self_instance, VALUE current_thread, long current_monotonic_wall_time_ns);
#endif
