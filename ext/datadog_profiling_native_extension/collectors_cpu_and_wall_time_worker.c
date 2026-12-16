#include <ruby.h>
#include <ruby/thread.h>
#include <ruby/thread_native.h>
#include <ruby/debug.h>
#include <stdbool.h>
#include <stdatomic.h>
#include <signal.h>
#include <errno.h>

#include "helpers.h"
#include "ruby_helpers.h"
#include "collectors_thread_context.h"
#include "collectors_dynamic_sampling_rate.h"
#include "collectors_idle_sampling_helper.h"
#include "collectors_discrete_dynamic_sampler.h"
#include "private_vm_api_access.h"
#include "setup_signal_handler.h"
#include "time_helpers.h"
#include "unsafe_api_calls_check.h"

// miteruby_unity.h declares static helpers whose definitions live in miteruby_unity.c.
#pragma GCC diagnostic ignored "-Wunused-function"
#include "miteruby_unity.h"

#ifdef __APPLE__
  #include "macos_sampler_thread.h"
#endif

// Used to trigger the execution of Collectors::ThreadContext, which implements all of the sampling logic
// itself; this class only implements the "when to do it" part.
//
// This file implements the native bits of the Datadog::Profiling::Collectors::CpuAndWallTimeWorker class

// ---
// Here be dragons: This component is quite fiddly and probably one of the more complex in the profiler as it deals with
// multiple threads, signal handlers, global state, etc.
//
// ## Design notes for this class:
//
// ### Constraints
//
// Currently, sampling Ruby threads requires calling Ruby VM APIs that are only safe to call while holding on to the
// global VM lock (and are not async-signal safe -- cannot be called from a signal handler).
//
// @ivoanjo: As a note, I don't think we should think of this constraint as set in stone. Since we can reach inside the Ruby
// internals, we may be able to figure out a way of overcoming it. But it's definitely going to be hard so for now
// we're considering it as a given.
//
// ### Flow for triggering CPU/Wall-time samples
//
// The flow for triggering samples is as follows:
//
// 1. Inside the `run_sampling_trigger_loop` function (running in the `CpuAndWallTimeWorker` background thread),
// a `SIGPROF` signal gets sent to the current process.
//
// 2. The `handle_sampling_signal` signal handler function gets called to handle the `SIGPROF` signal.
//
//   Which thread the signal handler function gets called on by the operating system is quite important. We need to perform
// an operation -- calling the `rb_postponed_job_register_one` API -- that can only be called from the thread that
// is holding on to the global VM lock. So this is the thread we're "hoping" our signal lands on.
//
//   The signal never lands on the `CpuAndWallTimeWorker` background thread because we explicitly block it off from that
// thread in `block_sigprof_signal_handler_from_running_in_current_thread`.
//
//   If the signal lands on a thread that is not holding onto the global VM lock, we can't proceed to the next step,
// and we need to restart the sampling flow from step 1. (There's still quite a few improvements we can make here,
// but this is the current state of the implementation).
//
// 3. Inside `handle_sampling_signal`, if it's getting executed by the Ruby thread that is holding the global VM lock,
// we can call `rb_postponed_job_register_one` to ask the Ruby VM to call our `sample_from_postponed_job` function
// "as soon as it can".
//
// 4. The Ruby VM calls our `sample_from_postponed_job` from a thread holding the global VM lock. A sample is recorded by
// calling `thread_context_collector_sample`.
//
//
// ### Hooks and TracePoints
//
// This class uses various hooks:
// * A RUBY_INTERNAL_EVENT_GC_ENTER & RUBY_INTERNAL_EVENT_GC_EXIT TracePoint
// * A RUBY_INTERNAL_EVENT_NEWOBJ "event hook"/internal tracepoint
// * A GVL thread event hook
//
// We refer to those collectively as "hooks".
//
// ### Hooks and Forking
//
// When the Ruby VM forks, the CPU/Wall-time profiling stops naturally because it's triggered by a background thread
// that doesn't get automatically restarted by the VM on the child process. (The profiler does trigger its restart at
// some point -- see `Profiling::Tasks::Setup` for details).
//
// But this doesn't apply to any hooks this class may use, which will continue to be active. Thus, we need to
// always remember consider this case of -- the worker thread may not be alive but the hooks can continue to
// trigger samples.
//
// ---

// Maximum allowed value for an allocation weight. Attempts to use higher values will result in clamping.
// See https://docs.google.com/document/d/1lWLB714wlLBBq6T4xZyAc4a5wtWhSmr4-hgiPKeErlA/edit#heading=h.ugp0zxcj5iqh
// (Datadog-only link) for research backing the choice of this value.
static const unsigned int MAX_ALLOC_WEIGHT = 10000;

#ifndef NO_POSTPONED_TRIGGER
  // Used to call the rb_postponed_job_trigger from Ruby 3.3+. These get initialized in
  // `collectors_cpu_and_wall_time_worker_init` below and always get reused after that.
  static rb_postponed_job_handle_t sample_from_postponed_job_handle;
  static rb_postponed_job_handle_t after_gc_from_postponed_job_handle;
  static rb_postponed_job_handle_t after_gvl_running_from_postponed_job_handle;
  static rb_postponed_job_handle_t commit_heap_recordings_from_postponed_job_may_lose_gvl_handle;
#endif

// Contains state for a single CpuAndWallTimeWorker instance
typedef struct {
  // These are immutable after initialization

  bool gc_profiling_enabled;
  bool no_signals_workaround_enabled;
  bool dynamic_sampling_rate_enabled;
  bool allocation_profiling_enabled;
  bool allocation_counting_enabled;
  bool gvl_profiling_enabled;
  bool skip_idle_samples_for_testing;
  bool sighandler_sampling_enabled;
  bool miteruby_enabled;
  uint32_t cpu_sampling_interval_ms;
  // Minimum duration of a "Waiting for GVL" period to trigger a sample
  uint32_t waiting_for_gvl_threshold_ns;
  VALUE self_instance;
  VALUE thread_context_collector_instance;
  VALUE idle_sampling_helper_instance;
  idle_sampling_loop_state *idle_sampling_helper_state;
  VALUE owner_thread;
  dynamic_sampling_rate_state cpu_dynamic_sampling_rate;
  discrete_dynamic_sampler allocation_sampler;
  VALUE gc_tracepoint; // Used to get gc start/finish information

  // These are mutable and used to signal things between the worker thread and other threads

  atomic_bool should_run;
  // When something goes wrong during sampling, we record the Ruby exception here, so that it can be "re-raised" on
  // the CpuAndWallTimeWorker thread
  VALUE failure_exception;
  const char *failure_exception_during_operation;
  // Used by `_native_stop` to flag the worker thread to start (see comment on `_native_sampling_loop`)
  VALUE stop_thread;

  // Others

  // Used to detect/avoid nested sampling, and intended to behave as a lock to ensure the profiler doesn't recurse on itself,
  // e.g. when on_newobj_event gets triggered by a memory allocation that happens during another sample, or when the
  // signal handler gets triggered while we're already in the middle of sampling.
  //
  // It's not an actual lock because we rely on the GVL for correct synchronization
  // (and thus this flag is only valid when we know we have the GVL).
  // Exception: `on_gvl_event` sets it for RUBY_INTERNAL_THREAD_EVENT_RESUMED without the GVL -- see the notes there.
  //
  // Similar to a lock, it should not be held across long-running operations,
  // **in particular it MUST NEVER be held during operations where we might lose the GVL**
  // because effectively that would stop the profiler from working until control
  // goes back to that special thread, which on a contended Ruby app, can take hundreds of ms (or more).
  //
  // Because what we want is "profiler doesn't recurse on itself" we want this to behave as a non-reentrant lock
  // (FIXME: We should have checks for this)
  //
  // @ivoanjo: Right now we always sample inside `safely_call`; if that ever changes, this flag may need to become
  // volatile/atomic/have some barriers to ensure it's visible during e.g. signal handlers.
  bool during_sample;
  // Used from the signal handler to ask for a sample at the end of GC.
  // The GC_EXIT event is emitted by the thread that had the GVL + was doing GC, e.g. Ruby won't switch threads between
  // this flag getting set in the signal handler and the GC_EXIT event.
  bool prepare_sample_on_gc_finish;

  #ifndef NO_GVL_INSTRUMENTATION
  // Only set when sampling is active (gets created at start and cleaned on stop)
  rb_internal_thread_event_hook_t *gvl_profiling_hook;
  #endif

  struct stats {
    // # Generic stats
    // How many times we tried to trigger a sample
    unsigned int trigger_sample_attempts;
    // How many times extra sleep was triggered by dynamic sampling rate
    unsigned int trigger_sample_extra_sleep;
    // How many times we tried to simulate signal delivery
    unsigned int trigger_simulated_signal_delivery_attempts;
    // How many times we actually simulated signal delivery
    unsigned int simulated_signal_delivery;
    // How many times we actually called rb_postponed_job_register_one from the signal handler
    unsigned int signal_handler_enqueued_sample;
    // How many times we prepared a sample (sampled directly) from the signal handler
    unsigned int signal_handler_prepared_sample;
    // How many times we actually tried to interrupt a thread for sampling
    unsigned int interrupt_thread_attempts;

    // # CPU/Walltime sampling stats
    // How many times we actually CPU/wall sampled
    unsigned int cpu_sampled;
    // How many times we skipped a CPU/wall sample because of the dynamic sampling rate mechanism
    unsigned int cpu_skipped;
    // Min/max/total wall-time spent on CPU/wall sampling
    uint64_t cpu_sampling_time_ns_min;
    uint64_t cpu_sampling_time_ns_max;
    uint64_t cpu_sampling_time_ns_total;

    // # Allocation sampling stats
    // How many times we actually allocation sampled
    uint64_t allocation_sampled;
    // How many times we skipped an allocation sample because of the dynamic sampling rate mechanism
    uint64_t allocation_skipped;
    // Min/max/total wall-time spent on allocation sampling
    uint64_t allocation_sampling_time_ns_min;
    uint64_t allocation_sampling_time_ns_max;
    uint64_t allocation_sampling_time_ns_total;
    // How many times we saw allocations being done inside a sample
    unsigned int allocations_during_sample;

    // # GVL profiling stats
    // Note that this tracks two kind of samples from RESUMED:
    // * samples when Waiting for GVL for more than the threshold
    // * samples for the skip-samples-while-without-GVL optimization,
    //   which are needed to attribute the time without GVL to the correct Ruby stack

    // How many times we triggered the after_gvl_running sampling
    unsigned int after_gvl_running;
    // How many times we skipped the after_gvl_running sampling
    unsigned int gvl_dont_sample;
    // Min/max/total wall-time spent on gvl sampling
    uint64_t gvl_sampling_time_ns_min;
    uint64_t gvl_sampling_time_ns_max;
    uint64_t gvl_sampling_time_ns_total;

    struct vm_metrics {
      // Total time spent waiting for the GVL
      uint64_t gvl_waiting_time_ns_total;
    } vm_metrics;
  } stats;
} cpu_and_wall_time_worker_state;

void collectors_cpu_and_wall_time_worker_init(VALUE profiling_module);
static VALUE _native_new(VALUE klass);
static VALUE _native_initialize(int argc, VALUE *argv, DDTRACE_UNUSED VALUE _self);
static void cpu_and_wall_time_worker_typed_data_mark(void *state_ptr);
static VALUE _native_sampling_loop(VALUE self, VALUE instance);
static VALUE _native_profiler_internal_thread_started(VALUE self_instance);
static VALUE _native_profiler_internal_thread_done(VALUE self_instance);
static VALUE _native_prepare_serialize(DDTRACE_UNUSED VALUE self, VALUE self_instance);
static VALUE _native_stop(DDTRACE_UNUSED VALUE _self, VALUE self_instance, VALUE worker_thread);
static VALUE stop(VALUE self_instance, VALUE optional_exception, const char *optional_exception_during_operation);
static void stop_state(cpu_and_wall_time_worker_state *state, VALUE optional_exception, const char *optional_operation_name);
static void handle_sampling_signal(DDTRACE_UNUSED int _signal, DDTRACE_UNUSED siginfo_t *_info, DDTRACE_UNUSED void *_ucontext);
static void *run_sampling_trigger_loop(void *state_ptr);
static void interrupt_sampling_trigger_loop(void *state_ptr);
static void sample_from_postponed_job(DDTRACE_UNUSED void *_unused);
static VALUE rescued_sample_from_postponed_job(VALUE self_instance);
static VALUE _native_current_sigprof_signal_handler(DDTRACE_UNUSED VALUE self);
static VALUE release_gvl_and_run_sampling_trigger_loop(VALUE instance);
static VALUE _native_is_running(DDTRACE_UNUSED VALUE self, VALUE instance);
static VALUE _native_failure_exception_during_operation(DDTRACE_UNUSED VALUE self, VALUE instance);
static void testing_signal_handler(DDTRACE_UNUSED int _signal, DDTRACE_UNUSED siginfo_t *_info, DDTRACE_UNUSED void *_ucontext);
static VALUE _native_install_testing_signal_handler(DDTRACE_UNUSED VALUE self);
static VALUE _native_remove_testing_signal_handler(DDTRACE_UNUSED VALUE self);
static VALUE _native_trigger_sample(DDTRACE_UNUSED VALUE self);
static VALUE _native_gc_tracepoint(DDTRACE_UNUSED VALUE self, VALUE instance);
static void on_gc_event(VALUE tracepoint_data, DDTRACE_UNUSED void *unused);
static void handle_gc_event(cpu_and_wall_time_worker_state *state, rb_event_flag_t event);
static VALUE _native_on_gc_event(VALUE self, VALUE instance, VALUE event, VALUE during_sample);
static VALUE _native_request_prepare_on_gc_finish(VALUE self, VALUE instance);
static void after_gc_from_postponed_job(DDTRACE_UNUSED void *_unused);
static VALUE safely_call(
  VALUE (*function_to_call_safely)(VALUE),
  VALUE function_to_call_safely_arg,
  VALUE instance,
  VALUE (*handle_sampling_failure)(VALUE, VALUE)
);
static VALUE _native_simulate_handle_sampling_signal(DDTRACE_UNUSED VALUE self);
static VALUE _native_miteruby_raw_events_queue_empty(DDTRACE_UNUSED VALUE self);
static VALUE _native_miteruby_consumer_consume_loop(DDTRACE_UNUSED VALUE self);
static VALUE _native_miteruby_reset_after_fork(DDTRACE_UNUSED VALUE self);
static VALUE _native_miteruby_consumer_prepare_serialize(VALUE self, VALUE serializer_instance);
static VALUE _native_miteruby_consumer_drain(DDTRACE_UNUSED VALUE self);
static VALUE _native_miteruby_report_suspended_threads(DDTRACE_UNUSED VALUE self);
static VALUE _native_miteruby_sample_event_publish_mask(DDTRACE_UNUSED VALUE self);
static VALUE _native_miteruby_sample_event_publish_testing(DDTRACE_UNUSED VALUE self, VALUE thread, VALUE cpu_time);
static VALUE _native_miteruby_read_sample_headers(DDTRACE_UNUSED VALUE self);
static VALUE _native_miteruby_wake_reader(DDTRACE_UNUSED VALUE self);
static VALUE _native_simulate_sample_from_postponed_job(DDTRACE_UNUSED VALUE self);
static VALUE _native_reset_after_fork(DDTRACE_UNUSED VALUE self, VALUE instance);
static VALUE _native_is_sigprof_blocked_in_current_thread(DDTRACE_UNUSED VALUE self);
static VALUE _native_stats(DDTRACE_UNUSED VALUE self, VALUE instance);
static VALUE _native_stats_reset_not_thread_safe(DDTRACE_UNUSED VALUE self, VALUE instance);
void *simulate_sampling_signal_delivery(DDTRACE_UNUSED void *_unused);
static void grab_gvl_and_sample(void);
static void reset_stats_not_thread_safe(cpu_and_wall_time_worker_state *state);
static void sleep_for(uint64_t time_ns);
static VALUE _native_allocation_count(DDTRACE_UNUSED VALUE self);
static void on_newobj_event(DDTRACE_UNUSED VALUE unused1, DDTRACE_UNUSED void *unused2);
static void disable_hooks(cpu_and_wall_time_worker_state *state);
static VALUE _native_with_blocked_sigprof(DDTRACE_UNUSED VALUE self);
static VALUE rescued_sample_allocation(VALUE tracepoint_data);
static VALUE rescued_commit_heap_recordings_may_lose_gvl(VALUE self_instance);
static void delayed_error(cpu_and_wall_time_worker_state *state, const char *error);
static VALUE _native_delayed_error(DDTRACE_UNUSED VALUE self, VALUE instance, VALUE error_msg);
static VALUE _native_hold_signals(DDTRACE_UNUSED VALUE self);
static VALUE _native_resume_signals(DDTRACE_UNUSED VALUE self);
#ifndef NO_GVL_INSTRUMENTATION
  static void on_gvl_event(rb_event_flag_t event_id, const rb_internal_thread_event_data_t *event_data, DDTRACE_UNUSED void *_unused);
  static void after_gvl_running_from_postponed_job(DDTRACE_UNUSED void *_unused);
  static VALUE rescued_after_gvl_running_from_postponed_job(VALUE self_instance);
  static VALUE handle_sampling_failure_rescued_after_gvl_running_from_postponed_job(VALUE self_instance, VALUE exception);
#endif
static VALUE _native_gvl_profiling_hook_active(DDTRACE_UNUSED VALUE self, VALUE instance);
static VALUE handle_sampling_failure_rescued_sample_from_postponed_job(VALUE self_instance, VALUE exception);
static VALUE handle_sampling_failure_thread_context_collector_sample_after_gc(VALUE self_instance, VALUE exception);
static VALUE handle_sampling_failure_thread_context_collector_heap_update(VALUE self_instance, VALUE exception);
static VALUE handle_sampling_failure_rescued_sample_allocation(VALUE self_instance, VALUE exception);
static VALUE handle_sampling_failure_rescued_commit_heap_recordings(VALUE self_instance, VALUE exception);
static inline void during_sample_enter(cpu_and_wall_time_worker_state* state);
static inline void during_sample_exit(cpu_and_wall_time_worker_state* state);
static void commit_heap_recordings_from_postponed_job_may_lose_gvl(DDTRACE_UNUSED void *_unused);

// We're using `on_newobj_event` function with `rb_add_event_hook2`, which requires in its public signature a function
// with signature `rb_event_hook_func_t` which doesn't match `on_newobj_event`.
//
// But in practice, because we pass the `RUBY_EVENT_HOOK_FLAG_RAW_ARG` flag to  `rb_add_event_hook2`, it casts the
// expected signature into a `rb_event_hook_raw_arg_func_t`:
// > typedef void (*rb_event_hook_raw_arg_func_t)(VALUE data, const rb_trace_arg_t *arg); (from vm_trace.c)
// which does match `on_newobj_event`.
//
// So TL;DR we're just doing this here to avoid the warning and explain why the apparent mismatch in function signatures.
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wcast-function-type"
  static const rb_event_hook_func_t on_newobj_event_as_hook = (rb_event_hook_func_t) on_newobj_event;
#pragma GCC diagnostic pop

// Note on sampler global state safety:
//
// Both `active_sampler_instance` and `active_sampler_instance_state` are **GLOBAL** state. Be careful when accessing
// or modifying them.
// In particular, it's important to only mutate them while holding the global VM lock, to ensure correctness.
//
// This global state is needed because a bunch of functions on this file need to access it from situations
// (e.g. signal handler) where it's impossible or just awkward to pass it as an argument.
static VALUE active_sampler_instance = Qnil;
static cpu_and_wall_time_worker_state *active_sampler_instance_state = NULL;

static miteruby_raw_events_queue_t *miteruby_raw_events_queue;
static pid_t miteruby_process_id;
static cpu_time_t miteruby_gc_start_cpu_time = INVALID_CPU_TIME;
static monotonic_time_t miteruby_gc_start_wall_time = INVALID_TIME;

// See handle_sampling_signal for details on what this does
#ifdef NO_POSTPONED_TRIGGER
  static void *gc_finalize_deferred_workaround;
#endif

// Used to implement CpuAndWallTimeWorker._native_allocation_count . To be able to use cheap thread-local variables
// (here with `__thread`, see https://gcc.gnu.org/onlinedocs/gcc/Thread-Local.html), this needs to be global.
//
// Carryover of state between profiler instances can happen and is not considered to be a problem -- see expectations for this
// API documented in profiling.rb .
static __thread uint64_t allocation_count = 0;

void collectors_cpu_and_wall_time_worker_init(VALUE profiling_module) {
  rb_global_variable(&active_sampler_instance);

  miteruby_init_can_overflow();
  miteruby_raw_events_queue = miteruby_consumer_init();
  miteruby_process_id = getpid();

  #ifndef NO_POSTPONED_TRIGGER
    unsigned int unused_flags = 0;
    sample_from_postponed_job_handle = rb_postponed_job_preregister(unused_flags, sample_from_postponed_job, NULL);
    after_gc_from_postponed_job_handle = rb_postponed_job_preregister(unused_flags, after_gc_from_postponed_job, NULL);
    after_gvl_running_from_postponed_job_handle = rb_postponed_job_preregister(unused_flags, after_gvl_running_from_postponed_job, NULL);
    commit_heap_recordings_from_postponed_job_may_lose_gvl_handle =
      rb_postponed_job_preregister(unused_flags, commit_heap_recordings_from_postponed_job_may_lose_gvl, NULL);

    if (
      sample_from_postponed_job_handle == POSTPONED_JOB_HANDLE_INVALID ||
      after_gc_from_postponed_job_handle == POSTPONED_JOB_HANDLE_INVALID ||
      after_gvl_running_from_postponed_job_handle == POSTPONED_JOB_HANDLE_INVALID ||
      commit_heap_recordings_from_postponed_job_may_lose_gvl_handle == POSTPONED_JOB_HANDLE_INVALID
    ) {
      raise_error(rb_eRuntimeError, "Failed to register profiler postponed jobs (got POSTPONED_JOB_HANDLE_INVALID)");
    }
  #else
    gc_finalize_deferred_workaround = objspace_ptr_for_gc_finalize_deferred_workaround();
  #endif

  VALUE collectors_module = rb_define_module_under(profiling_module, "Collectors");
  VALUE collectors_cpu_and_wall_time_worker_class = rb_define_class_under(collectors_module, "CpuAndWallTimeWorker", rb_cObject);
  // Hosts methods used for testing the native code using RSpec
  VALUE testing_module = rb_define_module_under(collectors_cpu_and_wall_time_worker_class, "Testing");

  // Instances of the CpuAndWallTimeWorker class are "TypedData" objects.
  // "TypedData" objects are special objects in the Ruby VM that can wrap C structs.
  // In this case, it wraps the cpu_and_wall_time_worker_state.
  //
  // Because Ruby doesn't know how to initialize native-level structs, we MUST override the allocation function for objects
  // of this class so that we can manage this part. Not overriding or disabling the allocation function is a common
  // gotcha for "TypedData" objects that can very easily lead to VM crashes, see for instance
  // https://bugs.ruby-lang.org/issues/18007 for a discussion around this.
  rb_define_alloc_func(collectors_cpu_and_wall_time_worker_class, _native_new);

  ddtrace_define_singleton_vararg(collectors_cpu_and_wall_time_worker_class, "_native_initialize", _native_initialize, -1);
  rb_define_singleton_method(collectors_cpu_and_wall_time_worker_class, "_native_sampling_loop", _native_sampling_loop, 1);
  rb_define_method(collectors_cpu_and_wall_time_worker_class, "_native_profiler_internal_thread_started", _native_profiler_internal_thread_started, 0);
  rb_define_method(collectors_cpu_and_wall_time_worker_class, "_native_profiler_internal_thread_done", _native_profiler_internal_thread_done, 0);
  rb_define_singleton_method(collectors_cpu_and_wall_time_worker_class, "_native_prepare_serialize", _native_prepare_serialize, 1);
  rb_define_singleton_method(collectors_cpu_and_wall_time_worker_class, "_native_miteruby_consumer_consume_loop", _native_miteruby_consumer_consume_loop, 0);
  rb_define_singleton_method(collectors_cpu_and_wall_time_worker_class, "_native_miteruby_consumer_drain", _native_miteruby_consumer_drain, 0);
  rb_define_singleton_method(collectors_cpu_and_wall_time_worker_class, "_native_miteruby_report_suspended_threads", _native_miteruby_report_suspended_threads, 0);
  rb_define_singleton_method(collectors_cpu_and_wall_time_worker_class, "_native_miteruby_reset_after_fork", _native_miteruby_reset_after_fork, 0);
  rb_define_singleton_method(collectors_cpu_and_wall_time_worker_class, "_native_miteruby_consumer_prepare_serialize", _native_miteruby_consumer_prepare_serialize, 1);
  rb_define_singleton_method(collectors_cpu_and_wall_time_worker_class, "_native_stop", _native_stop, 2);
  rb_define_singleton_method(collectors_cpu_and_wall_time_worker_class, "_native_reset_after_fork", _native_reset_after_fork, 1);
  rb_define_singleton_method(collectors_cpu_and_wall_time_worker_class, "_native_stats", _native_stats, 1);
  rb_define_singleton_method(collectors_cpu_and_wall_time_worker_class, "_native_stats_reset_not_thread_safe", _native_stats_reset_not_thread_safe, 1);
  rb_define_singleton_method(collectors_cpu_and_wall_time_worker_class, "_native_allocation_count", _native_allocation_count, 0);
  rb_define_singleton_method(collectors_cpu_and_wall_time_worker_class, "_native_is_running?", _native_is_running, 1);
  rb_define_singleton_method(collectors_cpu_and_wall_time_worker_class, "_native_failure_exception_during_operation", _native_failure_exception_during_operation, 1);
  rb_define_singleton_method(testing_module, "_native_current_sigprof_signal_handler", _native_current_sigprof_signal_handler, 0);
  rb_define_singleton_method(collectors_cpu_and_wall_time_worker_class, "_native_hold_signals", _native_hold_signals, 0);
  rb_define_singleton_method(collectors_cpu_and_wall_time_worker_class, "_native_resume_signals", _native_resume_signals, 0);
  rb_define_singleton_method(testing_module, "_native_install_testing_signal_handler", _native_install_testing_signal_handler, 0);
  rb_define_singleton_method(testing_module, "_native_remove_testing_signal_handler", _native_remove_testing_signal_handler, 0);
  rb_define_singleton_method(testing_module, "_native_trigger_sample", _native_trigger_sample, 0);
  rb_define_singleton_method(testing_module, "_native_gc_tracepoint", _native_gc_tracepoint, 1);
  rb_define_singleton_method(testing_module, "_native_on_gc_event", _native_on_gc_event, 3);
  rb_define_singleton_method(testing_module, "_native_request_prepare_on_gc_finish", _native_request_prepare_on_gc_finish, 1);
  rb_define_singleton_method(testing_module, "_native_simulate_handle_sampling_signal", _native_simulate_handle_sampling_signal, 0);
  rb_define_singleton_method(testing_module, "_native_miteruby_raw_events_queue_empty?", _native_miteruby_raw_events_queue_empty, 0);
  rb_define_singleton_method(testing_module, "_native_miteruby_wake_reader", _native_miteruby_wake_reader, 0);
  rb_define_singleton_method(testing_module, "_native_miteruby_sample_event_publish_mask", _native_miteruby_sample_event_publish_mask, 0);
  rb_define_singleton_method(testing_module, "_native_miteruby_sample_event_publish_testing", _native_miteruby_sample_event_publish_testing, 2);
  rb_define_singleton_method(testing_module, "_native_miteruby_read_sample_headers", _native_miteruby_read_sample_headers, 0);
  rb_define_singleton_method(testing_module, "_native_simulate_sample_from_postponed_job", _native_simulate_sample_from_postponed_job, 0);
  rb_define_singleton_method(testing_module, "_native_is_sigprof_blocked_in_current_thread", _native_is_sigprof_blocked_in_current_thread, 0);
  rb_define_singleton_method(testing_module, "_native_with_blocked_sigprof", _native_with_blocked_sigprof, 0);
  rb_define_singleton_method(testing_module, "_native_delayed_error", _native_delayed_error, 2);
  rb_define_singleton_method(testing_module, "_native_gvl_profiling_hook_active", _native_gvl_profiling_hook_active, 1);
}

// This structure is used to define a Ruby object that stores a pointer to a cpu_and_wall_time_worker_state
// See also https://github.com/ruby/ruby/blob/master/doc/extension.rdoc for how this works
static const rb_data_type_t cpu_and_wall_time_worker_typed_data = {
  .wrap_struct_name = "Datadog::Profiling::Collectors::CpuAndWallTimeWorker",
  .function = {
    .dmark = cpu_and_wall_time_worker_typed_data_mark,
    .dfree = RUBY_DEFAULT_FREE,
    .dsize = NULL, // We don't track memory usage (although it'd be cool if we did!)
    //.dcompact = NULL, // FIXME: Add support for compaction
  },
  .flags = RUBY_TYPED_FREE_IMMEDIATELY
};

static VALUE _native_new(VALUE klass) {
  long now = monotonic_wall_time_now_ns();

  cpu_and_wall_time_worker_state *state = ruby_xcalloc(1, sizeof(cpu_and_wall_time_worker_state));

  // Note: Any exceptions raised from this note until the TypedData_Wrap_Struct call will lead to the state memory
  // being leaked.

  state->gc_profiling_enabled = false;
  state->no_signals_workaround_enabled = false;
  state->dynamic_sampling_rate_enabled = true;
  state->allocation_profiling_enabled = false;
  state->allocation_counting_enabled = false;
  state->gvl_profiling_enabled = false;
  state->skip_idle_samples_for_testing = false;
  state->sighandler_sampling_enabled = false;
  state->miteruby_enabled = false;
  state->cpu_sampling_interval_ms = 10;
  state->waiting_for_gvl_threshold_ns = 10 * 1000 * 1000;
  state->thread_context_collector_instance = Qnil;
  state->idle_sampling_helper_instance = Qnil;
  state->idle_sampling_helper_state = NULL;
  state->owner_thread = Qnil;
  dynamic_sampling_rate_init(&state->cpu_dynamic_sampling_rate);
  state->gc_tracepoint = Qnil;

  atomic_init(&state->should_run, false);
  state->failure_exception = Qnil;
  state->failure_exception_during_operation = NULL;
  state->stop_thread = Qnil;

  during_sample_exit(state);

  #ifndef NO_GVL_INSTRUMENTATION
    state->gvl_profiling_hook = NULL;
  #endif

  reset_stats_not_thread_safe(state);
  discrete_dynamic_sampler_init(&state->allocation_sampler, "allocation", now);

  // Note: As of this writing, no new Ruby objects get created and stored in the state. If that ever changes, remember
  // to keep them on the stack and mark them with RB_GC_GUARD -- otherwise it's possible for a GC to run and
  // since the instance representing the state does not yet exist, such objects will not get marked.

  return state->self_instance = TypedData_Wrap_Struct(klass, &cpu_and_wall_time_worker_typed_data, state);
}

static VALUE _native_initialize(int argc, VALUE *argv, DDTRACE_UNUSED VALUE _self) {
  VALUE options;
  ddtrace_rb_scan_args(argc, argv, "0:", &options);
  if (options == Qnil) options = rb_hash_new();

  VALUE self_instance = rb_hash_fetch(options, ID2SYM(rb_intern("self_instance")));
  VALUE thread_context_collector_instance = rb_hash_fetch(options, ID2SYM(rb_intern("thread_context_collector")));
  VALUE gc_profiling_enabled = rb_hash_fetch(options, ID2SYM(rb_intern("gc_profiling_enabled")));
  VALUE idle_sampling_helper_instance = rb_hash_fetch(options, ID2SYM(rb_intern("idle_sampling_helper")));
  VALUE no_signals_workaround_enabled = rb_hash_fetch(options, ID2SYM(rb_intern("no_signals_workaround_enabled")));
  VALUE dynamic_sampling_rate_enabled = rb_hash_fetch(options, ID2SYM(rb_intern("dynamic_sampling_rate_enabled")));
  VALUE dynamic_sampling_rate_overhead_target_percentage = rb_hash_fetch(options, ID2SYM(rb_intern("dynamic_sampling_rate_overhead_target_percentage")));
  VALUE allocation_profiling_enabled = rb_hash_fetch(options, ID2SYM(rb_intern("allocation_profiling_enabled")));
  VALUE allocation_counting_enabled = rb_hash_fetch(options, ID2SYM(rb_intern("allocation_counting_enabled")));
  VALUE gvl_profiling_enabled = rb_hash_fetch(options, ID2SYM(rb_intern("gvl_profiling_enabled")));
  VALUE skip_idle_samples_for_testing = rb_hash_fetch(options, ID2SYM(rb_intern("skip_idle_samples_for_testing")));
  VALUE sighandler_sampling_enabled = rb_hash_fetch(options, ID2SYM(rb_intern("sighandler_sampling_enabled")));
  VALUE miteruby_enabled = rb_hash_fetch(options, ID2SYM(rb_intern("miteruby_enabled")));
  VALUE cpu_sampling_interval_ms = rb_hash_fetch(options, ID2SYM(rb_intern("cpu_sampling_interval_ms")));
  VALUE waiting_for_gvl_threshold_ns = rb_hash_fetch(options, ID2SYM(rb_intern("waiting_for_gvl_threshold_ns")));

  ENFORCE_BOOLEAN(gc_profiling_enabled);
  ENFORCE_BOOLEAN(no_signals_workaround_enabled);
  ENFORCE_BOOLEAN(dynamic_sampling_rate_enabled);
  ENFORCE_TYPE(dynamic_sampling_rate_overhead_target_percentage, T_FLOAT);
  ENFORCE_BOOLEAN(allocation_profiling_enabled);
  ENFORCE_BOOLEAN(allocation_counting_enabled);
  ENFORCE_BOOLEAN(gvl_profiling_enabled);
  ENFORCE_BOOLEAN(skip_idle_samples_for_testing);
  ENFORCE_BOOLEAN(sighandler_sampling_enabled);
  ENFORCE_BOOLEAN(miteruby_enabled);
  ENFORCE_TYPE(cpu_sampling_interval_ms, T_FIXNUM);
  ENFORCE_TYPE(waiting_for_gvl_threshold_ns, T_FIXNUM);

  int sampling_interval_ms = NUM2INT(cpu_sampling_interval_ms);
  if (sampling_interval_ms < 1) raise_error(rb_eArgError, "cpu_sampling_interval_ms must be a positive integer");

  cpu_and_wall_time_worker_state *state;
  TypedData_Get_Struct(self_instance, cpu_and_wall_time_worker_state, &cpu_and_wall_time_worker_typed_data, state);

  state->gc_profiling_enabled = (gc_profiling_enabled == Qtrue);
  state->no_signals_workaround_enabled = (no_signals_workaround_enabled == Qtrue);
  state->dynamic_sampling_rate_enabled = (dynamic_sampling_rate_enabled == Qtrue);
  state->allocation_profiling_enabled = (allocation_profiling_enabled == Qtrue);
  state->allocation_counting_enabled = (allocation_counting_enabled == Qtrue);
  state->gvl_profiling_enabled = (gvl_profiling_enabled == Qtrue);
  state->skip_idle_samples_for_testing = (skip_idle_samples_for_testing == Qtrue);
  state->sighandler_sampling_enabled = (sighandler_sampling_enabled == Qtrue);
  state->miteruby_enabled = (miteruby_enabled == Qtrue);
  state->cpu_sampling_interval_ms = (uint32_t) sampling_interval_ms;
  state->waiting_for_gvl_threshold_ns = NUM2UINT(waiting_for_gvl_threshold_ns);

  // These hooks record exclusively through ThreadContext and StackRecorder.
  if (state->miteruby_enabled) {
    state->allocation_profiling_enabled = false;
    state->allocation_counting_enabled = false;
  }

  double total_overhead_target_percentage = NUM2DBL(dynamic_sampling_rate_overhead_target_percentage);
  if (!state->allocation_profiling_enabled) {
    dynamic_sampling_rate_set_overhead_target_percentage(&state->cpu_dynamic_sampling_rate, total_overhead_target_percentage);
  } else {
    // TODO: May be nice to offer customization here? Distribute available "overhead" margin with a bias towards one or the other
    // sampler.
    dynamic_sampling_rate_set_overhead_target_percentage(&state->cpu_dynamic_sampling_rate, total_overhead_target_percentage / 2);
    discrete_dynamic_sampler_set_overhead_target_percentage(
      &state->allocation_sampler, total_overhead_target_percentage / 2, monotonic_wall_time_now_ns()
    );
  }

  state->thread_context_collector_instance = state->miteruby_enabled ? Qnil :
    enforce_thread_context_collector_instance(thread_context_collector_instance);
  state->idle_sampling_helper_instance = idle_sampling_helper_instance;
  state->idle_sampling_helper_state = idle_sampling_helper_get_state(idle_sampling_helper_instance);
  state->gc_tracepoint = rb_tracepoint_new(Qnil, RUBY_INTERNAL_EVENT_GC_ENTER | RUBY_INTERNAL_EVENT_GC_EXIT, on_gc_event, NULL /* unused */);

  return Qtrue;
}

// Since our state contains references to Ruby objects, we need to tell the Ruby GC about them
static void cpu_and_wall_time_worker_typed_data_mark(void *state_ptr) {
  cpu_and_wall_time_worker_state *state = (cpu_and_wall_time_worker_state *) state_ptr;

  rb_gc_mark(state->thread_context_collector_instance);
  rb_gc_mark(state->idle_sampling_helper_instance);
  rb_gc_mark(state->owner_thread);
  rb_gc_mark(state->failure_exception);
  rb_gc_mark(state->stop_thread);
  rb_gc_mark(state->gc_tracepoint);
}

// Called in a background thread created in CpuAndWallTimeWorker#start
static VALUE _native_sampling_loop(DDTRACE_UNUSED VALUE _self, VALUE instance) {
  cpu_and_wall_time_worker_state *state;
  TypedData_Get_Struct(instance, cpu_and_wall_time_worker_state, &cpu_and_wall_time_worker_typed_data, state);

  // If we already got a delayed exception registered even before starting, raise before starting
  if (state->failure_exception != Qnil) {
    disable_hooks(state);
    rb_exc_raise(state->failure_exception);
  }

  cpu_and_wall_time_worker_state *old_state = active_sampler_instance_state;
  if (old_state != NULL) {
    if (is_thread_alive(old_state->owner_thread)) {
      raise_error(rb_eRuntimeError, "Could not start CpuAndWallTimeWorker: There's already another instance of CpuAndWallTimeWorker active in a different thread");
    } else {
      // The previously active thread seems to have died without cleaning up after itself.
      // In this case, we can still go ahead and start the profiler BUT we make sure to disable any existing hooks
      // first as:
      // a) If this is a new instance of the CpuAndWallTimeWorker, we don't want the hooks from the old instance
      //    being kept around
      // b) If this is the same instance of the CpuAndWallTimeWorker if we call enable on a tracepoint that is already
      //    enabled, it will start firing more than once, see https://bugs.ruby-lang.org/issues/19114 for details.
      disable_hooks(old_state);
    }
  }

  // We use `stop_thread` to distinguish when `_native_stop` was called before we actually had a chance to start. In this
  // situation we stop immediately and never even start the sampling trigger loop.
  if (state->stop_thread == rb_thread_current()) return Qnil;

  _native_profiler_internal_thread_started(instance);

  // Reset the dynamic sampling rate state, if any (reminder: the monotonic clock reference may change after a fork)
  dynamic_sampling_rate_reset(&state->cpu_dynamic_sampling_rate);
  discrete_dynamic_sampler_reset(&state->allocation_sampler, monotonic_wall_time_now_ns());

  // Reset per-thread state, if any. This ensures there's no leftover state from a previous profiler run that would
  // affect or be included in samples taken by this profiler about to run.
  //
  // NOTE: This needs to be called before we enable any hooks or anything that could trigger samples (e.g.
  // reset cannot be concurrent with any sampling activity)
  if (state->miteruby_enabled) {
    miteruby_consumer_reset();
    if (state->gvl_profiling_enabled) thread_context_collector_miteruby_reset_all_per_thread_contexts();
  } else {
    thread_context_collector_reset_all_per_thread_contexts(state->thread_context_collector_instance);
  }

  // This write to a global is thread-safe BECAUSE we're still holding on to the global VM lock at this point
  active_sampler_instance_state = state;
  active_sampler_instance = instance;
  state->owner_thread = rb_thread_current();

  atomic_store(&state->should_run, true);

  block_sigprof_signal_handler_from_running_in_current_thread(); // We want to interrupt the thread with the global VM lock, never this one

  #ifdef __APPLE__
    // Promote the native thread that will run the sampling loop to a realtime scheduling policy so
    // its periodic wake-ups are not subject to the default ~1-2ms timeshare wake latency. The matching
    // demote happens below in this same function, alongside the SIGPROF unblock dance, so both per-thread
    // policy changes are reverted before Ruby reuses this native thread for an unrelated Ruby thread.
    promote_sampler_thread_to_realtime(MILLIS_AS_NS(state->cpu_sampling_interval_ms));
  #endif

  // Release GVL, get to the actual work!
  int exception_state;
  rb_protect(release_gvl_and_run_sampling_trigger_loop, instance, &exception_state);

  // The sample trigger loop finished (either cleanly or with an error); let's clean up

  disable_hooks(state);

  active_sampler_instance_state = NULL;
  active_sampler_instance = Qnil;
  state->owner_thread = Qnil;

  // If this `Thread` is about to die, why is this important? It's because Ruby caches native threads for a period after
  // the `Thread` dies, and reuses them if a new Ruby `Thread` gets created. This means that while conceptually the
  // worker background `Thread` is about to die, the low-level native OS thread can be reused for something else in the Ruby app.
  // Then, the reused thread would "inherit" the SIGPROF blocking, which is... really unexpected.
  // This actually caused a flaky test -- the `native_extension_spec.rb` creates a `Thread` and tries to specifically
  // send SIGPROF signals to it, and oops it could fail if it got the reused native thread from the worker which still
  // had SIGPROF delivery blocked. :hide_the_pain_harold:
  unblock_sigprof_signal_handler_from_running_in_current_thread();

  #ifdef __APPLE__
    // Pairs with promote_sampler_thread_to_realtime above. Same reasoning as the SIGPROF unblock:
    // Ruby may reuse this native thread for an unrelated Ruby thread that would otherwise inherit
    // our scheduler policy. Doing it here also covers the exception path, since grab_gvl_and_sample
    // can raise and unwind out of the sampling loop.
    demote_sampler_thread_from_realtime();
  #endif

  // Why replace and not use remove the signal handler? We do this because when a process receives a SIGPROF without
  // having an explicit signal handler set up, the process will instantly terminate with a confusing
  // "Profiling timer expired" message left behind. (This message doesn't come from us -- it's the default message for
  // an unhandled SIGPROF. Pretty confusing UNIX/POSIX behavior...)
  //
  // Unfortunately, because signal delivery is asynchronous, there's no way to guarantee that there are no pending
  // profiler-sent signals by the time we get here and want to clean up.
  // @ivoanjo: I suspect this will never happen, but the cost of getting it wrong is really high (VM terminates) so this
  // is a just-in-case situation.
  //
  // Note 2: If exception_state is set, we have a pending exception that we'll re-raise below.
  // In that case, we don't want replace_sigprof_signal_handler_with_empty_handler to raise another exception.
  replace_sigprof_signal_handler_with_empty_handler(handle_sampling_signal, !exception_state);

  // Ensure that instance is not garbage collected while the native sampling loop is running; this is probably not needed, but just in case
  RB_GC_GUARD(instance);

  if (exception_state) rb_jump_tag(exception_state); // Re-raise any exception that happened

  return Qnil;
}

static VALUE during_sample_exit_ensure(VALUE state_ptr) {
  during_sample_exit((cpu_and_wall_time_worker_state *) state_ptr);
  return Qnil;
}

static VALUE _native_profiler_internal_thread_started(VALUE self_instance) {
  cpu_and_wall_time_worker_state *state;
  TypedData_Get_Struct(self_instance, cpu_and_wall_time_worker_state, &cpu_and_wall_time_worker_typed_data, state);

  if (!state->miteruby_enabled) thread_context_collector_profiler_internal_thread_started();
  return Qnil;
}

static VALUE _native_profiler_internal_thread_done(VALUE self_instance) {
  cpu_and_wall_time_worker_state *state;
  TypedData_Get_Struct(self_instance, cpu_and_wall_time_worker_state, &cpu_and_wall_time_worker_typed_data, state);

  if (state->miteruby_enabled) return Qnil;

  during_sample_enter(state);
  return rb_ensure(
    thread_context_collector_profiler_internal_thread_done, state->thread_context_collector_instance,
    during_sample_exit_ensure, (VALUE) state
  );
}

// This method exists so that we run `thread_context_prepare_serialize` protected with
// `during_sample_enter`/`during_sample_exit` before we actually serialize.
//
// That's why in normal operation we go through the `CpuAndWallTimeWorker` and not directly to the `ThreadContext` to
// serialize.
static VALUE _native_prepare_serialize(DDTRACE_UNUSED VALUE self, VALUE self_instance) {
  cpu_and_wall_time_worker_state *state;
  TypedData_Get_Struct(self_instance, cpu_and_wall_time_worker_state, &cpu_and_wall_time_worker_typed_data, state);

  if (state->miteruby_enabled) rb_raise(rb_eArgError, "Miteruby uses its own serializer");

  during_sample_enter(state);
  return rb_ensure(
    thread_context_prepare_serialize, state->thread_context_collector_instance,
    during_sample_exit_ensure, (VALUE) state
  );
}

static VALUE _native_stop(DDTRACE_UNUSED VALUE _self, VALUE self_instance, VALUE worker_thread) {
  cpu_and_wall_time_worker_state *state;
  TypedData_Get_Struct(self_instance, cpu_and_wall_time_worker_state, &cpu_and_wall_time_worker_typed_data, state);

  state->stop_thread = worker_thread;

  return stop(self_instance, Qnil, NULL);
}

// When providing an `optional_exception`, `optional_exception_during_operation` should be provided as well
static void stop_state(cpu_and_wall_time_worker_state *state, VALUE optional_exception, const char *optional_exception_during_operation) {
  atomic_store(&state->should_run, false);
  state->failure_exception = optional_exception;
  state->failure_exception_during_operation = optional_exception_during_operation;

  // Disable the hooks as soon as possible, so the VM doesn't keep on calling them
  disable_hooks(state);
}

static VALUE stop(VALUE self_instance, VALUE optional_exception, const char *optional_exception_during_operation) {
  cpu_and_wall_time_worker_state *state;
  TypedData_Get_Struct(self_instance, cpu_and_wall_time_worker_state, &cpu_and_wall_time_worker_typed_data, state);

  stop_state(state, optional_exception, optional_exception_during_operation);

  return Qtrue;
}

// NOTE: Remember that this will run in the thread and within the scope of user code, including user C code.
// We need to be careful not to change any state that may be observed OR to restore it if we do. For instance, if anything
// we do here can set `errno`, then we must be careful to restore the old `errno` after the fact.
//
// Neither this handler nor its callees may dereference Ruby objects before confirming GVL ownership or during GC.
// Holding the GVL is not enough: we may have interrupted GC itself, with Ruby heap pages protected by compaction.
static void handle_sampling_signal(DDTRACE_UNUSED int _signal, DDTRACE_UNUSED siginfo_t *_info, DDTRACE_UNUSED void *_ucontext) {
  // We must first check that we landed on the correct thread and can proceed.
  // We must never touch the state before we confirm that we have landed on the thread that is holding the GVL on the main
  // ractor as otherwise we may be concurrent with the profiler shutting down and removing its state.
  if (
    !ruby_native_thread_p() || // Not a Ruby thread
    !is_current_thread_in_main_ractor_and_holding_the_gvl() // Not safe to enqueue a sample from this thread
  ) return;

  cpu_and_wall_time_worker_state *state = active_sampler_instance_state; // Read from global variable, see "sampler global state safety" note above

  // This can potentially happen if the CpuAndWallTimeWorker was stopped while the signal delivery was happening; nothing to do
  if (state == NULL) return;

  // We assume there can be no concurrent nor nested calls to handle_sampling_signal because
  // a) we get triggered using SIGPROF, and the docs state a second SIGPROF will not interrupt an existing one (see sigaction docs on sa_mask)
  // b) we validate we are in the thread that has the global VM lock; if a different thread gets a signal, it will return early
  //    because it will not have the global VM lock
  // c) `simulate_sampling_signal_delivery` calls us directly instead of via a real SIGPROF, and blocks SIGPROF delivery on its
  //    thread for the duration of that call, so it can't be nested into by a real SIGPROF either

  // TODO: Event will get marked as coming from the signal handler even if we were called from simulate_sampling_signal_delivery
  if (state->miteruby_enabled) {
    if (!rb_during_gc()) miteruby_sample_event_publish_sighandler(miteruby_raw_events_queue);
    return;
  }

  state->stats.signal_handler_enqueued_sample++;

  bool sample_from_signal_handler =
    state->sighandler_sampling_enabled &&
    // Don't sample if we're already in the middle of processing a sample
    !state->during_sample;

  if (sample_from_signal_handler) {
    if (rb_during_gc()) {
      // During GC Ruby might be marking our buffer or compacting (moving) where iseqs live so we skip preparing the
      // sample immediately, and instead defer preparation until GC_EXIT.
      //
      // When GC profiling is disabled, we just fall back to sampling the stack after GC finishes, e.g. it's the
      // equivalent of disabling `sample_from_signal_handler` for samples that happen during GC.
      state->prepare_sample_on_gc_finish = true;
    } else {
      // Buffer current stack trace. Note that this will not actually record the sample, for that we still need to wait
      // until the postponed job below gets run.
      bool prepared = thread_context_collector_prepare_sample_inside_signal_handler();

      if (prepared) state->stats.signal_handler_prepared_sample++;
    }
  }

  #ifndef NO_POSTPONED_TRIGGER // Ruby 3.3+
    rb_postponed_job_trigger(sample_from_postponed_job_handle);
  #else
    // Passing in `gc_finalize_deferred_workaround` is a workaround for https://bugs.ruby-lang.org/issues/19991 (for Ruby < 3.3)
    //
    // TL;DR the `rb_postponed_job_register_one` API is not atomic (which is why it got replaced by `rb_postponed_job_trigger`)
    // and in rare cases can cause VM crashes.
    //
    // Specifically, if we're interrupting `rb_postponed_job_flush` (the function that processes postponed jobs), the way
    // that this function reads the jobs is not atomic, and can cause our call to
    // `rb_postponed_job_register(function, arg)` to clobber an existing job that is getting dequeued.
    // Clobbering an existing job is somewhat annoying, but the worst part is that it can happen that we clobber only
    // the existing job's arguments.
    // As surveyed in https://github.com/ruby/ruby/pull/8949#issuecomment-1821441370 clobbering the arguments turns out
    // to not matter in many cases as usually `rb_postponed_job_register` calls in the VM and ecosystem ignore the argument.
    //
    // https://bugs.ruby-lang.org/issues/19991 is the exception: inside Ruby's `gc.c`, when dealing with object
    // finalizers, Ruby calls `gc_finalize_deferred_register` which internally calls
    // `rb_postponed_job_register_one(gc_finalize_deferred, objspace)`.
    // Clobbering this call means that `gc_finalize_deferred` would get called with `NULL`, causing a segmentation fault.
    //
    // Note that this is quite rare: our signal needs to land at exactly the point where the VM has read the function
    // to execute, but has yet to read the arguments. @ivoanjo: I could only reproduce it by manually changing the VM
    // code to simulate this happening.
    //
    // Thus, our workaround is simple: we pass in objspace as our argument, just in case the clobbering happens.
    // In the happy path, we never use this argument so it makes no difference. In the buggy path, we avoid crashing the VM.
    rb_postponed_job_register(0, sample_from_postponed_job, gc_finalize_deferred_workaround /* instead of NULL */);
  #endif
}

// Runs without the GVL: neither this loop nor its callees may dereference Ruby objects until they reacquire it.
// GC compaction can protect Ruby heap pages while this loop runs, so even reading an object's header is unsafe.
static void *run_sampling_trigger_loop(void *state_ptr) {
  cpu_and_wall_time_worker_state *state = (cpu_and_wall_time_worker_state *) state_ptr;

  uint64_t minimum_time_between_signals = MILLIS_AS_NS(state->cpu_sampling_interval_ms);

  while (atomic_load(&state->should_run)) {
    state->stats.trigger_sample_attempts++;

    if (state->no_signals_workaround_enabled) {
      // In the no_signals_workaround_enabled mode, the profiler never sends SIGPROF signals.
      //
      // This is a fallback for a few incompatibilities and limitations -- see the code that decides when to enable
      // `no_signals_workaround_enabled` in `Profiling::Component` for details.
      //
      // Thus, we instead pretty please ask Ruby to let us run. This means profiling data can be biased by when the Ruby
      // scheduler chooses to schedule us.
      state->stats.trigger_simulated_signal_delivery_attempts++;
      grab_gvl_and_sample(); // Note: Can raise exceptions
    } else {
      current_gvl_owner owner = main_ractor_gvl_owner();
      if (owner.valid) {
        // Note that reading the GVL owner and sending them a signal is a race -- the Ruby VM keeps on executing while
        // we're doing this, so we may still not signal the correct thread from time to time, but our signal handler
        // includes a check to see if it got called in the right thread
        state->stats.interrupt_thread_attempts++;

        // Pick up any last-minute attempts to stop before we send the signal
        if (!atomic_load(&state->should_run)) return NULL;

        pthread_kill(owner.owner, SIGPROF);
      } else {
        // MITERUBY TODO: Because miteruby is expected to handle off-cpu sampling completely via the GVL instrumentation API,
        // triggering the idle sampling helper and pushing samples via there. But that's not yet in-place so I'm adding
        // this TODO here so we don't forget to revisit this soon.

        if (state->skip_idle_samples_for_testing) {
          // This was added to make sure our tests don't accidentally pass due to idle samples. Specifically, if we
          // comment out the thread interruption code inside `if (owner.valid)` above, our tests should not pass!
        } else {
          // If no thread owns the Global VM Lock, the application is probably idle at the moment. We still want to sample
          // so we "ask a friend" (the IdleSamplingHelper component) to grab the GVL and simulate getting a SIGPROF.
          //
          // In a previous version of the code, we called `grab_gvl_and_sample` directly BUT this was problematic because
          // Ruby may concurrently get busy and so the CpuAndWallTimeWorker would be blocked in line to acquire the GVL
          // for an uncontrolled amount of time. (This can still happen to the IdleSamplingHelper, but the
          // CpuAndWallTimeWorker will still be free to interrupt the Ruby VM and keep sampling for the entire blocking period).
          state->stats.trigger_simulated_signal_delivery_attempts++;
          idle_sampling_helper_request_action(state->idle_sampling_helper_state, grab_gvl_and_sample);
        }
      }
    }

    sleep_for(minimum_time_between_signals);

    // The dynamic sampling rate module keeps track of how long samples are taking, and in here we extend our sleep time
    // to take that into account.
    // Note that we deliberately should NOT combine this sleep_for with the one above because the result of
    // `dynamic_sampling_rate_get_sleep` may have changed while the above sleep was ongoing.
    uint64_t extra_sleep =
      dynamic_sampling_rate_get_sleep(&state->cpu_dynamic_sampling_rate, monotonic_wall_time_now_ns());
    if (state->dynamic_sampling_rate_enabled && extra_sleep > 0) {
      state->stats.trigger_sample_extra_sleep++;
      sleep_for(extra_sleep);
    }
  }

  return NULL; // Unused
}

// This is called by the Ruby VM when it wants to shut down the background thread
static void interrupt_sampling_trigger_loop(void *state_ptr) {
  cpu_and_wall_time_worker_state *state = (cpu_and_wall_time_worker_state *) state_ptr;

  atomic_store(&state->should_run, false);
}

  // Note: If we ever want to get rid of the postponed job execution, remember not to clobber Ruby exceptions, as
  // this function does this helpful job for us now -- https://github.com/ruby/ruby/commit/a98e343d39c4d7bf1e2190b076720f32d9f298b3.
static void sample_from_postponed_job(DDTRACE_UNUSED void *_unused) {
  cpu_and_wall_time_worker_state *state = active_sampler_instance_state; // Read from global variable, see "sampler global state safety" note above

  // This can potentially happen if the CpuAndWallTimeWorker was stopped while the postponed job was waiting to be executed; nothing to do
  if (state == NULL || state->miteruby_enabled) return;

  // @ivoanjo: I'm not sure this can ever happen because `handle_sampling_signal` only enqueues this callback if
  // it's running on the main Ractor, but just in case...
  if (!ddtrace_rb_ractor_main_p()) {
    return; // We're not on the main Ractor; we currently don't support profiling non-main Ractors
  }

  during_sample_enter(state);

  // Rescue against any exceptions that happen during sampling
  VALUE needs_otel_span_key = safely_call(
    rescued_sample_from_postponed_job,
    state->self_instance,
    state->self_instance,
    handle_sampling_failure_rescued_sample_from_postponed_job
  );

  during_sample_exit(state);

  // Extracting the otel span key can lose the GVL, so we move it outside `during_sample`
  // (It can't raise: it rescues its own exceptions)
  if (needs_otel_span_key == Qtrue) {
    thread_context_collector_resolve_otel_span_key_may_lose_gvl(state->thread_context_collector_instance);
  }
}

static uint64_t sampling_elapsed_ns(long start_ns, long finish_ns) {
  if (finish_ns < start_ns) {
    raise_error(rb_eRuntimeError, "BUG: Unexpected wall time going backwards when tracking overhead");
  }
  return (uint64_t) (finish_ns - start_ns);
}

static VALUE rescued_sample_from_postponed_job(VALUE self_instance) {
  cpu_and_wall_time_worker_state *state;
  TypedData_Get_Struct(self_instance, cpu_and_wall_time_worker_state, &cpu_and_wall_time_worker_typed_data, state);

  long wall_time_ns_before_sample = monotonic_wall_time_now_ns();

  if (state->dynamic_sampling_rate_enabled && !dynamic_sampling_rate_should_sample(&state->cpu_dynamic_sampling_rate, wall_time_ns_before_sample)) {
    state->stats.cpu_skipped++;
    return Qfalse;
  }

  state->stats.cpu_sampled++;

  bool needs_otel_span_key =
    thread_context_collector_sample(state->thread_context_collector_instance, wall_time_ns_before_sample);

  long wall_time_ns_after_sample = monotonic_wall_time_now_ns();

  uint64_t sampling_time_ns = sampling_elapsed_ns(wall_time_ns_before_sample, wall_time_ns_after_sample);

  state->stats.cpu_sampling_time_ns_min = uint64_min_of(sampling_time_ns, state->stats.cpu_sampling_time_ns_min);
  state->stats.cpu_sampling_time_ns_max = uint64_max_of(sampling_time_ns, state->stats.cpu_sampling_time_ns_max);
  state->stats.cpu_sampling_time_ns_total += sampling_time_ns;

  dynamic_sampling_rate_after_sample(&state->cpu_dynamic_sampling_rate, wall_time_ns_after_sample, sampling_time_ns);

  return needs_otel_span_key ? Qtrue : Qfalse;
}

// This method exists only to enable testing Datadog::Profiling::Collectors::CpuAndWallTimeWorker behavior using RSpec.
// It SHOULD NOT be used for other purposes.
static VALUE _native_current_sigprof_signal_handler(DDTRACE_UNUSED VALUE self) {
  struct sigaction existing_signal_handler_config = {.sa_sigaction = NULL};
  if (sigaction(SIGPROF, NULL, &existing_signal_handler_config) != 0) {
    rb_sys_fail("Failed to probe existing handler");
  }

  if (existing_signal_handler_config.sa_sigaction == handle_sampling_signal) {
    return ID2SYM(rb_intern("profiling"));
  } else if (existing_signal_handler_config.sa_sigaction == empty_signal_handler) {
    return ID2SYM(rb_intern("empty"));
  } else if (existing_signal_handler_config.sa_sigaction != NULL) {
    return ID2SYM(rb_intern("other"));
  } else {
    return Qnil;
  }
}

static void reset_miteruby_gc_start(void) {
  miteruby_gc_start_cpu_time = INVALID_CPU_TIME;
  miteruby_gc_start_wall_time = INVALID_TIME;
}

static VALUE release_gvl_and_run_sampling_trigger_loop(VALUE instance) {
  cpu_and_wall_time_worker_state *state;
  TypedData_Get_Struct(instance, cpu_and_wall_time_worker_state, &cpu_and_wall_time_worker_typed_data, state);

  // Final preparations: Setup signal handler and enable hooks. We run these here and not in `_native_sampling_loop`
  // because they may raise exceptions.
  install_sigprof_signal_handler(handle_sampling_signal, "handle_sampling_signal");
  if (state->miteruby_enabled) reset_miteruby_gc_start();
  if (state->gc_profiling_enabled) rb_tracepoint_enable(state->gc_tracepoint);
  if (state->allocation_profiling_enabled) {
    rb_add_event_hook2(
      on_newobj_event_as_hook,
      RUBY_INTERNAL_EVENT_NEWOBJ,
      state->self_instance,
      (rb_event_hook_flag_t) (RUBY_EVENT_HOOK_FLAG_SAFE | RUBY_EVENT_HOOK_FLAG_RAW_ARG)
    );
  }

  if (state->gvl_profiling_enabled) {
    #ifndef NO_GVL_INSTRUMENTATION
      state->gvl_profiling_hook = rb_internal_thread_add_event_hook(
        on_gvl_event,
        (
          // For now we're only asking for these events, even though there's more
          // (e.g. check docs or gvl-tracing gem)
          RUBY_INTERNAL_THREAD_EVENT_SUSPENDED | /* released gvl */
          RUBY_INTERNAL_THREAD_EVENT_READY /* waiting for gvl */ |
          RUBY_INTERNAL_THREAD_EVENT_RESUMED /* running/runnable */
        ),
        NULL
      );
    #else
      raise_error(rb_eArgError, "GVL profiling is not supported in this Ruby version");
    #endif
  }

  // Flag the profiler as running before we release the GVL, in case anyone's waiting to know about it
  rb_funcall(instance, rb_intern("signal_running"), 0);

  rb_thread_call_without_gvl(run_sampling_trigger_loop, state, interrupt_sampling_trigger_loop, state);

  // If we stopped sampling due to an exception, re-raise it (now in the worker thread)
  if (state->failure_exception != Qnil) rb_exc_raise(state->failure_exception);

  _native_profiler_internal_thread_done(instance);

  return Qnil;
}

// This method exists only to enable testing Datadog::Profiling::Collectors::CpuAndWallTimeWorker behavior using RSpec.
// It SHOULD NOT be used for other purposes.
static VALUE _native_is_running(DDTRACE_UNUSED VALUE self, VALUE instance) {
  cpu_and_wall_time_worker_state *state = active_sampler_instance_state; // Read from global variable, see "sampler global state safety" note above

  return (state != NULL && is_thread_alive(state->owner_thread) && state->self_instance == instance) ? Qtrue : Qfalse;
}

static VALUE _native_failure_exception_during_operation(DDTRACE_UNUSED VALUE self, VALUE instance) {
  cpu_and_wall_time_worker_state *state;
  TypedData_Get_Struct(instance, cpu_and_wall_time_worker_state, &cpu_and_wall_time_worker_typed_data, state);

  if (state->failure_exception_during_operation == NULL) return Qnil;

  return rb_str_new_cstr(state->failure_exception_during_operation);
}

static void testing_signal_handler(DDTRACE_UNUSED int _signal, DDTRACE_UNUSED siginfo_t *_info, DDTRACE_UNUSED void *_ucontext) {
  /* Does nothing on purpose */
}

// This method exists only to enable testing Datadog::Profiling::Collectors::CpuAndWallTimeWorker behavior using RSpec.
// It SHOULD NOT be used for other purposes.
static VALUE _native_install_testing_signal_handler(DDTRACE_UNUSED VALUE self) {
  install_sigprof_signal_handler(testing_signal_handler, "testing_signal_handler");
  return Qtrue;
}

// This method exists only to enable testing Datadog::Profiling::Collectors::CpuAndWallTimeWorker behavior using RSpec.
// It SHOULD NOT be used for other purposes.
static VALUE _native_remove_testing_signal_handler(DDTRACE_UNUSED VALUE self) {
  remove_sigprof_signal_handler();
  return Qtrue;
}

// This method exists only to enable testing Datadog::Profiling::Collectors::CpuAndWallTimeWorker behavior using RSpec.
// It SHOULD NOT be used for other purposes.
static VALUE _native_trigger_sample(DDTRACE_UNUSED VALUE self) {
  sample_from_postponed_job(NULL);
  return Qtrue;
}

// This method exists only to enable testing Datadog::Profiling::Collectors::CpuAndWallTimeWorker behavior using RSpec.
// It SHOULD NOT be used for other purposes.
static VALUE _native_gc_tracepoint(DDTRACE_UNUSED VALUE self, VALUE instance) {
  cpu_and_wall_time_worker_state *state;
  TypedData_Get_Struct(instance, cpu_and_wall_time_worker_state, &cpu_and_wall_time_worker_typed_data, state);

  return state->gc_tracepoint;
}

// Implements tracking of cpu-time and wall-time spent doing GC. This function is called by Ruby from the `gc_tracepoint`
// when the RUBY_INTERNAL_EVENT_GC_ENTER and RUBY_INTERNAL_EVENT_GC_EXIT events are triggered.
//
// See the comments on
// * thread_context_collector_on_gc_start
// * thread_context_collector_on_gc_finish
// * thread_context_collector_sample_after_gc
//
// For the expected times in which to call them, and their assumptions.
//
// Safety: This function gets called while Ruby is doing garbage collection. While Ruby is doing garbage collection,
// *NO ALLOCATION* is allowed. This function, and any it calls must never trigger memory or object allocation.
// This includes exceptions and use of ruby_xcalloc (because xcalloc can trigger GC)!
static void on_gc_event(VALUE tracepoint_data, DDTRACE_UNUSED void *unused) {
  if (!ddtrace_rb_ractor_main_p()) {
    return; // We're not on the main Ractor; we currently don't support profiling non-main Ractors
  }

  rb_event_flag_t event = rb_tracearg_event_flag(rb_tracearg_from_tracepoint(tracepoint_data));
  if (event != RUBY_INTERNAL_EVENT_GC_ENTER && event != RUBY_INTERNAL_EVENT_GC_EXIT) return; // Unknown event

  cpu_and_wall_time_worker_state *state = active_sampler_instance_state; // Read from global variable, see "sampler global state safety" note above

  // This should not happen in a normal situation because the tracepoint is always enabled after the instance is set
  // and disabled before it is cleared, but just in case...
  if (state == NULL) return;

  handle_gc_event(state, event);
}

static void handle_gc_event(cpu_and_wall_time_worker_state *state, rb_event_flag_t event) {
  if (state->miteruby_enabled) {
    // TODO: Right now we emit a step event for every GC, whereas we should coalesce small steps like we do in the existing profiler
    if (event == RUBY_INTERNAL_EVENT_GC_ENTER) {
      miteruby_gc_start_cpu_time = miteruby_current_thread_cpu_time();
      miteruby_gc_start_wall_time = monotonic_wall_time_now_ns();
    } else if (event == RUBY_INTERNAL_EVENT_GC_EXIT) {
      miteruby_publish_gc_step(miteruby_raw_events_queue, miteruby_gc_start_cpu_time, miteruby_gc_start_wall_time);
      reset_miteruby_gc_start();
    }
    return;
  }

  if (event == RUBY_INTERNAL_EVENT_GC_ENTER) {
    // A signal can arrive after GC_EXIT while `rb_during_gc` is still true; discard requests from the previous GC step.
    state->prepare_sample_on_gc_finish = false;
    thread_context_collector_on_gc_start(state->thread_context_collector_instance);
  } else if (event == RUBY_INTERNAL_EVENT_GC_EXIT) {
    if (state->prepare_sample_on_gc_finish && !state->during_sample) {
      during_sample_enter(state);
      thread_context_collector_prepare_sample_on_gc_finish();
      during_sample_exit(state);
    }
    bool should_flush = thread_context_collector_on_gc_finish(state->thread_context_collector_instance);

    // We use rb_postponed_job_register_one to ask Ruby to run thread_context_collector_sample_after_gc when the
    // thread collector flags it's time to flush.
    if (should_flush) {
      #ifndef NO_POSTPONED_TRIGGER // Ruby 3.3+
        rb_postponed_job_trigger(after_gc_from_postponed_job_handle);
      #else
        rb_postponed_job_register_one(0, after_gc_from_postponed_job, NULL);
      #endif
    }
  }
}

static VALUE _native_request_prepare_on_gc_finish(DDTRACE_UNUSED VALUE self, VALUE instance) {
  cpu_and_wall_time_worker_state *state;
  TypedData_Get_Struct(instance, cpu_and_wall_time_worker_state, &cpu_and_wall_time_worker_typed_data, state);
  state->prepare_sample_on_gc_finish = true;
  return Qnil;
}

static VALUE _native_on_gc_event(DDTRACE_UNUSED VALUE self, VALUE instance, VALUE event, VALUE during_sample) {
  cpu_and_wall_time_worker_state *state;
  TypedData_Get_Struct(instance, cpu_and_wall_time_worker_state, &cpu_and_wall_time_worker_typed_data, state);
  ENFORCE_BOOLEAN(during_sample);
  rb_event_flag_t event_flag;
  if (event == ID2SYM(rb_intern("enter"))) event_flag = RUBY_INTERNAL_EVENT_GC_ENTER;
  else if (event == ID2SYM(rb_intern("exit"))) event_flag = RUBY_INTERNAL_EVENT_GC_EXIT;
  else rb_raise(rb_eArgError, "Expected :enter or :exit");

  bool was_during_sample = state->during_sample;
  if (during_sample == Qtrue) during_sample_enter(state);
  debug_enter_unsafe_context();
  handle_gc_event(state, event_flag);
  debug_leave_unsafe_context();
  if (!was_during_sample) during_sample_exit(state);
  return Qnil;
}

static void after_gc_from_postponed_job(DDTRACE_UNUSED void *_unused) {
  cpu_and_wall_time_worker_state *state = active_sampler_instance_state; // Read from global variable, see "sampler global state safety" note above

  // This can potentially happen if the CpuAndWallTimeWorker was stopped while the postponed job was waiting to be executed; nothing to do
  if (state == NULL || state->miteruby_enabled) return;

  // @ivoanjo: I'm not sure this can ever happen because `on_gc_event` only enqueues this callback if
  // it's running on the main Ractor, but just in case...
  if (!ddtrace_rb_ractor_main_p()) {
    return; // We're not on the main Ractor; we currently don't support profiling non-main Ractors
  }

  during_sample_enter(state);

  safely_call(
    thread_context_collector_sample_after_gc,
    state->thread_context_collector_instance,
    state->self_instance,
    handle_sampling_failure_thread_context_collector_sample_after_gc
  );

  during_sample_exit(state);

  // This part runs separately from above because it may lose the GVL and we don't want `during_sample` to be set in
  // such a situation
  safely_call(
    thread_context_collector_heap_update_may_lose_gvl,
    state->thread_context_collector_instance,
    state->self_instance,
    handle_sampling_failure_thread_context_collector_heap_update
  );
}

// Equivalent to Ruby begin/rescue call, where we call a C function and jump to the exception handler if an
// exception gets raised within
static VALUE safely_call(
  VALUE (*function_to_call_safely)(VALUE),
  VALUE function_to_call_safely_arg,
  VALUE instance,
  VALUE (*handle_sampling_failure)(VALUE, VALUE)
) {
  VALUE exception_handler_function_arg = instance;
  return rb_rescue2(
    function_to_call_safely,
    function_to_call_safely_arg,
    handle_sampling_failure,
    exception_handler_function_arg,
    rb_eException, // rb_eException is the base class of all Ruby exceptions
    0 // Required by API to be the last argument
  );
}

// This method exists only to enable testing Datadog::Profiling::Collectors::CpuAndWallTimeWorker behavior using RSpec.
// It SHOULD NOT be used for other purposes.
static VALUE _native_simulate_handle_sampling_signal(DDTRACE_UNUSED VALUE self) {
  handle_sampling_signal(0, NULL, NULL);
  return Qtrue;
}

static VALUE _native_miteruby_raw_events_queue_empty(DDTRACE_UNUSED VALUE self) {
  uint32_t write_position = (uint32_t) atomic_load(&miteruby_raw_events_queue->write_state);
  // read_position advances only after the consumer finishes copying the borrowed record.
  return atomic_load(&miteruby_raw_events_queue->read_position) == write_position ? Qtrue : Qfalse;
}

// TODO: Enforce there's only one thread running a consumer loop + handle forking.
static VALUE _native_miteruby_consumer_consume_loop(DDTRACE_UNUSED VALUE self) {
  miteruby_consumer_consume_loop(miteruby_raw_events_queue);
  return Qnil;
}

// Reset in the child before restarting consumption. The before-fork hook joined the consumer,
// leaving its mutex unlocked, its tables consistent, and no semaphore waiters.
static VALUE _native_miteruby_reset_after_fork(DDTRACE_UNUSED VALUE self) {
  pid_t process_id = getpid();
  if (miteruby_process_id == process_id) return Qfalse;

  sigset_t previous_mask;
  int error = pthread_sigmask(SIG_BLOCK, sigprof_signal_mask, &previous_mask);
  if (error != 0) raise_syserr(error, "Failed to block SIGPROF for miteruby fork reset");

  int result = miteruby_raw_events_queue_reset_after_fork(miteruby_raw_events_queue);
  int init_error = errno;

  error = pthread_sigmask(SIG_SETMASK, &previous_mask, NULL);
  if (error != 0) raise_syserr(error, "Failed to restore SIGPROF mask after miteruby fork reset");
  if (result != 0) raise_syserr(init_error, "Failed to initialize miteruby queue after fork");

  reset_miteruby_gc_start();
  miteruby_consumer_reset();
  miteruby_process_id = process_id;
  return Qtrue;
}

// A thread can stay without the GVL across exports, or never resume, so report each long period so far and restart it.
// Holding the GVL keeps these threads from resuming meanwhile, so their stacks stay the same.
static void miteruby_report_suspended_threads(cpu_and_wall_time_worker_state *state) {
  monotonic_time_t now = monotonic_wall_time_now_ns();
  VALUE threads = rb_ary_new();
  ddtrace_thread_list(threads);
  for (long i = 0; i < RARRAY_LEN(threads); i++) {
    VALUE thread = rb_ary_entry(threads, i);
    per_thread_context *thread_context = get_per_thread_context(thread);
    if (thread_context == NULL) continue;
    cpu_time_t cpu_time = thread_context_cpu_time(thread_context);

    miteruby_gvl_tracking *gvl = thread_context_miteruby_gvl_tracking(thread_context);
    miteruby_gvl_tracking_lock(gvl);
    miteruby_gvl_period_t period = gvl->period;
    bool report = period.suspended_at != 0 && now - period.suspended_at >= state->waiting_for_gvl_threshold_ns;
    if (report) {
      if (period.suspended_cpu_time != INVALID_CPU_TIME) period.suspended_cpu_time -= gvl->unreported_cpu;
      gvl->unreported_cpu = 0;
      gvl->period.suspended_at = now;
      gvl->period.suspended_cpu_time = cpu_time;
    }
    miteruby_gvl_tracking_unlock(gvl);
    if (!report) continue;

    miteruby_intern_gvl_period_now((value_thread_t) {.value = thread}, cpu_time, now, period);
  }
  RB_GC_GUARD(threads);
}

static VALUE _native_miteruby_consumer_drain(DDTRACE_UNUSED VALUE self) {
  miteruby_consumer_drain();
  return Qnil;
}

static VALUE _native_miteruby_report_suspended_threads(DDTRACE_UNUSED VALUE self) {
  // Before reporting suspended threads: a thread's earlier events must be interned before its newer ones.
  miteruby_consumer_drain();

  cpu_and_wall_time_worker_state *state = active_sampler_instance_state; // Read from global variable, see "sampler global state safety" note above
  if (state != NULL && state->miteruby_enabled && state->gvl_profiling_enabled) miteruby_report_suspended_threads(state);
  return Qnil;
}

static VALUE _native_miteruby_consumer_prepare_serialize(VALUE self, VALUE serializer_instance) {
  _native_miteruby_report_suspended_threads(self);
  miteruby_consumer_prepare_serialize(serializer_instance);
  return Qnil;
}

static VALUE _native_miteruby_sample_event_publish_mask(DDTRACE_UNUSED VALUE self) {
  return miteruby_sample_event_publish_mask(miteruby_raw_events_queue, sigprof_signal_mask) ? Qtrue : Qfalse;
}

static VALUE _native_miteruby_wake_reader(DDTRACE_UNUSED VALUE self) {
  miteruby_raw_events_queue_wake_consumer(miteruby_raw_events_queue);
  return Qnil;
}

static VALUE _native_miteruby_sample_event_publish_testing(DDTRACE_UNUSED VALUE self, VALUE thread, VALUE cpu_time) {
  ENFORCE_THREAD(thread);
  return miteruby_sample_event_publish_testing(
    miteruby_raw_events_queue, (value_thread_t) {.value = thread}, sigprof_signal_mask, NUM2LONG(cpu_time)
  ) ? Qtrue : Qfalse;
}

static VALUE _native_miteruby_read_sample_headers(DDTRACE_UNUSED VALUE self) {
  VALUE headers = rb_ary_new();
  while (true) {
    miteruby_raw_events_queue_record_t record = miteruby_raw_events_queue_read(miteruby_raw_events_queue, NULL);
    if (record.data == NULL) {
      if (record.rejected_count != 0) continue;
      return headers;
    }
    const miteruby_event_header_t *header = (const miteruby_event_header_t *)record.data;
    if (header->kind != MITERUBY_KIND_STACK_SAMPLE) continue;
    VALUE sample_header = rb_hash_new();
    rb_hash_aset(sample_header, ID2SYM(rb_intern("stack_truncated")), header->stack_truncated ? Qtrue : Qfalse);
    rb_hash_aset(sample_header, ID2SYM(rb_intern("frame_count")), UINT2NUM(header->frame_count));
    rb_hash_aset(sample_header, ID2SYM(rb_intern("cpu_time_ns")), LONG2NUM(header->cpu_time));
    rb_ary_push(headers, sample_header);
  }
}

// This method exists only to enable testing Datadog::Profiling::Collectors::CpuAndWallTimeWorker behavior using RSpec.
// It SHOULD NOT be used for other purposes.
static VALUE _native_simulate_sample_from_postponed_job(DDTRACE_UNUSED VALUE self) {
  sample_from_postponed_job(NULL);
  return Qtrue;
}

// After the Ruby VM forks, this method gets called in the child process to clean up any leftover state from the parent.
//
// Assumption: This method gets called BEFORE restarting profiling. Note that profiling-related hooks may still
// be active, so we make sure to disable them before calling into anything else, so that there are no components
// attempting to trigger samples at the same time as the reset is done.
//
// In the future, if we add more other components with hooks, we will need to coordinate stopping all such
// hooks before doing the other cleaning steps.
//
// Note that tests call this method directly in the same process without forking,
// and in such a case non-current Threads keep running.
static VALUE _native_reset_after_fork(DDTRACE_UNUSED VALUE self, VALUE instance) {
  cpu_and_wall_time_worker_state *state;
  TypedData_Get_Struct(instance, cpu_and_wall_time_worker_state, &cpu_and_wall_time_worker_typed_data, state);

  // Disable all hooks, so that there are no more attempts to mutate the profile
  disable_hooks(state);

  private_vm_api_access_self_test();

  reset_stats_not_thread_safe(state);

  // Remove all state from the `Collectors::ThreadState` and connected downstream components
  if (!state->miteruby_enabled) rb_funcall(state->thread_context_collector_instance, rb_intern("reset_after_fork"), 0);

  return Qtrue;
}

static VALUE _native_is_sigprof_blocked_in_current_thread(DDTRACE_UNUSED VALUE self) {
  return is_sigprof_blocked_in_current_thread();
}

static VALUE _native_stats(DDTRACE_UNUSED VALUE self, VALUE instance) {
  cpu_and_wall_time_worker_state *state;
  TypedData_Get_Struct(instance, cpu_and_wall_time_worker_state, &cpu_and_wall_time_worker_typed_data, state);

  unsigned long total_cpu_samples_attempted = state->stats.cpu_sampled + state->stats.cpu_skipped;
  VALUE effective_cpu_sample_rate =
    RUBY_AVG_OR_NIL(state->stats.cpu_sampled, total_cpu_samples_attempted);
  unsigned long total_allocation_samples_attempted = state->stats.allocation_sampled + state->stats.allocation_skipped;
  VALUE effective_allocation_sample_rate =
    RUBY_AVG_OR_NIL(state->stats.allocation_sampled, total_allocation_samples_attempted);

  VALUE allocation_sampler_snapshot = state->allocation_profiling_enabled && state->dynamic_sampling_rate_enabled ?
    discrete_dynamic_sampler_state_snapshot(&state->allocation_sampler) : Qnil;

  VALUE stats_as_hash = rb_hash_new();
  VALUE arguments[] = {
    ID2SYM(rb_intern("trigger_sample_attempts")),                    /* => */ UINT2NUM(state->stats.trigger_sample_attempts),
    ID2SYM(rb_intern("trigger_sample_extra_sleep")),                 /* => */ UINT2NUM(state->stats.trigger_sample_extra_sleep),
    ID2SYM(rb_intern("trigger_simulated_signal_delivery_attempts")), /* => */ UINT2NUM(state->stats.trigger_simulated_signal_delivery_attempts),
    ID2SYM(rb_intern("simulated_signal_delivery")),                  /* => */ UINT2NUM(state->stats.simulated_signal_delivery),
    ID2SYM(rb_intern("signal_handler_enqueued_sample")),             /* => */ UINT2NUM(state->stats.signal_handler_enqueued_sample),
    ID2SYM(rb_intern("signal_handler_prepared_sample")),             /* => */ UINT2NUM(state->stats.signal_handler_prepared_sample),
    ID2SYM(rb_intern("interrupt_thread_attempts")),                  /* => */ UINT2NUM(state->stats.interrupt_thread_attempts),

    // CPU Stats
    ID2SYM(rb_intern("cpu_sampled")),                /* => */ UINT2NUM(state->stats.cpu_sampled),
    ID2SYM(rb_intern("cpu_skipped")),                /* => */ UINT2NUM(state->stats.cpu_skipped),
    ID2SYM(rb_intern("cpu_effective_sample_rate")),  /* => */ effective_cpu_sample_rate,
    ID2SYM(rb_intern("cpu_sampling_time_ns_min")),   /* => */ RUBY_NUM_OR_NIL(state->stats.cpu_sampling_time_ns_min, != UINT64_MAX, ULL2NUM),
    ID2SYM(rb_intern("cpu_sampling_time_ns_max")),   /* => */ RUBY_NUM_OR_NIL(state->stats.cpu_sampling_time_ns_max, > 0, ULL2NUM),
    ID2SYM(rb_intern("cpu_sampling_time_ns_total")), /* => */ RUBY_NUM_OR_NIL(state->stats.cpu_sampling_time_ns_total, > 0, ULL2NUM),
    ID2SYM(rb_intern("cpu_sampling_time_ns_avg")),   /* => */ RUBY_AVG_OR_NIL(state->stats.cpu_sampling_time_ns_total, state->stats.cpu_sampled),

    // Allocation stats
    ID2SYM(rb_intern("allocation_sampled")),                /* => */ state->allocation_profiling_enabled ? ULONG2NUM(state->stats.allocation_sampled) : Qnil,
    ID2SYM(rb_intern("allocation_skipped")),                /* => */ state->allocation_profiling_enabled ? ULONG2NUM(state->stats.allocation_skipped) : Qnil,
    ID2SYM(rb_intern("allocation_effective_sample_rate")),  /* => */ effective_allocation_sample_rate,
    ID2SYM(rb_intern("allocation_sampling_time_ns_min")),   /* => */ RUBY_NUM_OR_NIL(state->stats.allocation_sampling_time_ns_min, != UINT64_MAX, ULL2NUM),
    ID2SYM(rb_intern("allocation_sampling_time_ns_max")),   /* => */ RUBY_NUM_OR_NIL(state->stats.allocation_sampling_time_ns_max, > 0, ULL2NUM),
    ID2SYM(rb_intern("allocation_sampling_time_ns_total")), /* => */ RUBY_NUM_OR_NIL(state->stats.allocation_sampling_time_ns_total, > 0, ULL2NUM),
    ID2SYM(rb_intern("allocation_sampling_time_ns_avg")),   /* => */ RUBY_AVG_OR_NIL(state->stats.allocation_sampling_time_ns_total, state->stats.allocation_sampled),
    ID2SYM(rb_intern("allocation_sampler_snapshot")),       /* => */ allocation_sampler_snapshot,
    ID2SYM(rb_intern("allocations_during_sample")),         /* => */ state->allocation_profiling_enabled ? UINT2NUM(state->stats.allocations_during_sample) : Qnil,

    // GVL profiling stats
    ID2SYM(rb_intern("after_gvl_running")),          /* => */ UINT2NUM(state->stats.after_gvl_running),
    ID2SYM(rb_intern("gvl_dont_sample")),            /* => */ UINT2NUM(state->stats.gvl_dont_sample),
    ID2SYM(rb_intern("gvl_sampling_time_ns_min")),   /* => */ RUBY_NUM_OR_NIL(state->stats.gvl_sampling_time_ns_min, != UINT64_MAX, ULL2NUM),
    ID2SYM(rb_intern("gvl_sampling_time_ns_max")),   /* => */ RUBY_NUM_OR_NIL(state->stats.gvl_sampling_time_ns_max, > 0, ULL2NUM),
    ID2SYM(rb_intern("gvl_sampling_time_ns_total")), /* => */ RUBY_NUM_OR_NIL(state->stats.gvl_sampling_time_ns_total, > 0, ULL2NUM),
    ID2SYM(rb_intern("gvl_sampling_time_ns_avg")),   /* => */ RUBY_AVG_OR_NIL(state->stats.gvl_sampling_time_ns_total, state->stats.after_gvl_running),
    ID2SYM(rb_intern("gvl_waiting_time_ns_total")),  /* => */ state->gvl_profiling_enabled ? ULL2NUM(state->stats.vm_metrics.gvl_waiting_time_ns_total) : Qnil,
  };
  rb_hash_bulk_insert(VALUE_COUNT(arguments), arguments, stats_as_hash);

  if (state->miteruby_enabled) {
    miteruby_consumer_stats(stats_as_hash);
  } else {
    thread_context_collector_stats(state->thread_context_collector_instance, stats_as_hash);
  }

  return stats_as_hash;
}

static VALUE _native_stats_reset_not_thread_safe(DDTRACE_UNUSED VALUE self, VALUE instance) {
  cpu_and_wall_time_worker_state *state;
  TypedData_Get_Struct(instance, cpu_and_wall_time_worker_state, &cpu_and_wall_time_worker_typed_data, state);
  reset_stats_not_thread_safe(state);
  if (!state->miteruby_enabled) thread_context_collector_stats_reset_not_thread_safe(state->thread_context_collector_instance);
  return Qnil;
}

void *simulate_sampling_signal_delivery(DDTRACE_UNUSED void *_unused) {
  cpu_and_wall_time_worker_state *state = active_sampler_instance_state; // Read from global variable, see "sampler global state safety" note above

  // This can potentially happen if the CpuAndWallTimeWorker was stopped while the IdleSamplingHelper was trying to execute this action
  if (state == NULL) return NULL;

  // Since this is not a real signal firing, we need to block SIGPROF delivery on this thread to avoid an actual SIGPROF
  // signal coming in nested and interrupting us on this thread. Thus we respect the invariant of "no nesting" for `handle_sampling_signal`.
  //
  // Not needed when `no_signals_workaround_enabled` is set: no SIGPROFs are ever sent in that mode, so there's nothing to mask.
  if (!state->no_signals_workaround_enabled) block_sigprof_signal_handler_from_running_in_current_thread();

  state->stats.simulated_signal_delivery++;

  // `handle_sampling_signal` does a few things extra on top of `sample_from_postponed_job` so that's why we don't shortcut here
  handle_sampling_signal(0, NULL, NULL);

  if (!state->no_signals_workaround_enabled) unblock_sigprof_signal_handler_from_running_in_current_thread();

  return NULL; // Unused
}

static void grab_gvl_and_sample(void) { rb_thread_call_with_gvl(simulate_sampling_signal_delivery, NULL); }

static void reset_stats_not_thread_safe(cpu_and_wall_time_worker_state *state) {
  // NOTE: This is not really thread safe so ongoing sampling operations that are concurrent with a reset can have their stats:
  //       * Lost (writes after stats retrieval but before reset).
  //       * Included in the previous stats window (writes before stats retrieval and reset).
  //       * Included in the following stats window (writes after stats retrieval and reset).
  //       Given the expected infrequency of resetting (~once per 60s profile) and the auxiliary/non-critical nature of these stats
  //       this momentary loss of accuracy is deemed acceptable to keep overhead to a minimum.

  state->stats = (struct stats) {
    // All these values are initialized to their highest value possible since we always take the min between existing and latest sample
    .cpu_sampling_time_ns_min        = UINT64_MAX,
    .allocation_sampling_time_ns_min = UINT64_MAX,
    .gvl_sampling_time_ns_min        = UINT64_MAX,
    // Other fields are reset to 0
  };
}

static void sleep_for(uint64_t time_ns) {
  // As a simplification, we currently only support setting .tv_nsec
  if (time_ns >= SECONDS_AS_NS(1)) {
    grab_gvl_and_raise(rb_eArgError, "sleep_for can only sleep for less than 1 second, time_ns: %"PRIu64, time_ns);
  }

  struct timespec time_to_sleep = {.tv_nsec = (long) time_ns};

  while (nanosleep(&time_to_sleep, &time_to_sleep) != 0) {
    if (errno == EINTR) {
      // We were interrupted. nanosleep updates "time_to_sleep" to contain only the remaining time, so we just let the
      // loop keep going.
    } else {
      ENFORCE_SUCCESS_NO_GVL(errno);
    }
  }
}

static VALUE _native_allocation_count(DDTRACE_UNUSED VALUE self) {
  cpu_and_wall_time_worker_state *state = active_sampler_instance_state;

  bool are_allocations_being_tracked = state != NULL && state->allocation_profiling_enabled && state->allocation_counting_enabled;

  return are_allocations_being_tracked ? ULL2NUM(allocation_count) : Qnil;
}

// Implements memory-related profiling events. This function is called by Ruby via the `rb_add_event_hook2`
// when the RUBY_INTERNAL_EVENT_NEWOBJ event is triggered.
//
// This function is called from the RUBY_INTERNAL_EVENT_NEWOBJ tracepoint so it should neither allocate in the
// Ruby heap nor release the GVL (https://github.com/DataDog/dd-trace-rb/pull/4240).
//
// When allocation sampling is enabled, this function gets called for almost all* objects allocated by the Ruby VM.
// (*In some weird cases the VM may skip this tracepoint.)
//
// At a high level, there's two paths through this function:
// 1. should_sample == false -> return
// 2. should_sample == true -> sample
//
// On big applications, path 1. is the hottest, since we don't sample every object. So it's quite important for it to
// be as fast as possible.
//
// NOTE: You may be wondering why we don't use any of the arguments to this function. It turns out it's possible to just
// call `rb_tracearg_from_tracepoint(anything)` anywhere during this function or its callees to get the data, so that's
// why it's not being passed as an argument.
static void on_newobj_event(DDTRACE_UNUSED VALUE unused1, DDTRACE_UNUSED void *unused2) {
  cpu_and_wall_time_worker_state *state = active_sampler_instance_state; // Read from global variable, see "sampler global state safety" note above

  // This should not happen in a normal situation because the tracepoint is always enabled after the instance is set
  // and disabled before it is cleared, but just in case...
  if (state == NULL) return;

  if (RB_UNLIKELY(state->allocation_counting_enabled)) {
    // Update thread-local allocation count
    if (RB_UNLIKELY(allocation_count == UINT64_MAX)) {
      allocation_count = 0;
    } else {
      allocation_count++;
    }
  }

  // In rare cases, we may actually be allocating an object as part of profiler sampling. We don't want to recursively
  // sample, so we just return early
  if (state->during_sample) {
    state->stats.allocations_during_sample++;
    return;
  }

  VALUE current_thread = rb_thread_current();

  // If Ruby is in the middle of raising an exception, we don't want to try to sample. This is because if we accidentally
  // trigger an exception inside the profiler code, bad things will happen (specifically, Ruby will try to kill off the
  // thread even though we may try to catch the exception).
  //
  // Note that "in the middle of raising an exception" means the exception itself has already been allocated.
  // What's getting allocated now is probably the backtrace objects (@ivoanjo or at least that's what I've observed)
  if (is_raised_flag_set(current_thread)) {
    return;
  }

  per_thread_context *thread_context = get_per_thread_context(current_thread);
  if (!thread_context) {
    // Context is created eagerly via on_thread_begin_event, so this should not normally be NULL.
    // We keep the guard since we can't allocate here (inside on_newobj_event).
    return;
  }

  // Hot path: Dynamic sampling rate is usually enabled and the sampling decision is usually false
  if (RB_LIKELY(state->dynamic_sampling_rate_enabled && !discrete_dynamic_sampler_should_sample(&state->allocation_sampler))) {
    state->stats.allocation_skipped++;

    bool needs_readjust = discrete_dynamic_sampler_skipped_sample(&state->allocation_sampler, monotonic_coarse_wall_time_now_ns());
    if (RB_UNLIKELY(needs_readjust)) {
      // We rarely readjust, so this is a cold path
      // Also, while above we used the cheaper monotonic_coarse, for this call we want the regular monotonic call,
      // which is why we end up getting time "again".
      discrete_dynamic_sampler_readjust(
        &state->allocation_sampler, monotonic_wall_time_now_ns()
      );
    }

    return;
  }

  // From here on, we've decided to go ahead with the sample, which is way less common than skipping it

  discrete_dynamic_sampler_before_sample(
    &state->allocation_sampler, monotonic_wall_time_now_ns()
  );

  during_sample_enter(state);

  // Rescue against any exceptions that happen during sampling
  safely_call(
    rescued_sample_allocation,
    (VALUE) thread_context,
    state->self_instance,
    handle_sampling_failure_rescued_sample_allocation
  );

  if (state->dynamic_sampling_rate_enabled) {
    uint64_t sampling_time_ns = discrete_dynamic_sampler_after_sample(&state->allocation_sampler, monotonic_wall_time_now_ns());
    // NOTE: To keep things lean when dynamic sampling rate is disabled we skip clock interactions which is
    //       why we're fine with having this inside this conditional.
    state->stats.allocation_sampling_time_ns_min = uint64_min_of(sampling_time_ns, state->stats.allocation_sampling_time_ns_min);
    state->stats.allocation_sampling_time_ns_max = uint64_max_of(sampling_time_ns, state->stats.allocation_sampling_time_ns_max);
    state->stats.allocation_sampling_time_ns_total += sampling_time_ns;
  }

  state->stats.allocation_sampled++;

  during_sample_exit(state);
}

static void disable_hooks(cpu_and_wall_time_worker_state *state) {
  if (state->gc_tracepoint != Qnil) {
    rb_tracepoint_disable(state->gc_tracepoint);
  }

  rb_remove_event_hook_with_data(on_newobj_event_as_hook, state->self_instance);

  #ifndef NO_GVL_INSTRUMENTATION
    if (state->gvl_profiling_hook) {
      rb_internal_thread_remove_event_hook(state->gvl_profiling_hook);
      state->gvl_profiling_hook = NULL;
    }
  #endif
}

static VALUE _native_with_blocked_sigprof(DDTRACE_UNUSED VALUE self) {
  block_sigprof_signal_handler_from_running_in_current_thread();
  int exception_state;
  VALUE result = rb_protect(rb_yield, Qundef, &exception_state);
  unblock_sigprof_signal_handler_from_running_in_current_thread();

  if (exception_state) {
    rb_jump_tag(exception_state);
  } else {
    return result;
  }
}

static VALUE rescued_sample_allocation(VALUE arg) {
  per_thread_context *thread_context = (per_thread_context*) arg;
  cpu_and_wall_time_worker_state *state = active_sampler_instance_state; // Read from global variable, see "sampler global state safety" note above

  // This should not happen in a normal situation because on_newobj_event already checked for this, but just in case...
  if (state == NULL) return Qnil;

  // If we're getting called from inside a tracepoint/event hook, Ruby exposes the data using this function.
  rb_trace_arg_t *data = rb_tracearg_from_tracepoint(Qnil);
  VALUE new_object = rb_tracearg_object(data);

  unsigned long allocations_since_last_sample = state->dynamic_sampling_rate_enabled ?
    // if we're doing dynamic sampling, ask the sampler how many events since last sample
    discrete_dynamic_sampler_events_since_last_sample(&state->allocation_sampler) :
    // if we aren't, then we're sampling every event
    1;

  // To control bias from sampling, we clamp the maximum weight attributed to a single allocation sample. This avoids
  // assigning a very large number to a sample, if for instance the dynamic sampling mechanism chose a really big interval.
  unsigned int weight = allocations_since_last_sample > MAX_ALLOC_WEIGHT ? MAX_ALLOC_WEIGHT : (unsigned int) allocations_since_last_sample;
  bool needs_commit = thread_context_collector_sample_allocation(state->thread_context_collector_instance, thread_context, weight, new_object);
  // ...but we still represent the skipped samples in the profile, thus the data will account for all allocations.
  if (weight < allocations_since_last_sample) {
    uint32_t skipped_samples = (uint32_t) uint64_min_of(allocations_since_last_sample - weight, UINT32_MAX);
    thread_context_collector_sample_skipped_allocation_samples(state->thread_context_collector_instance, skipped_samples);
  }

  if (needs_commit) {
    #ifndef NO_POSTPONED_TRIGGER
      rb_postponed_job_trigger(commit_heap_recordings_from_postponed_job_may_lose_gvl_handle);
    #else
      rb_postponed_job_register_one(0, commit_heap_recordings_from_postponed_job_may_lose_gvl, NULL);
    #endif
  }

  // Return a dummy VALUE because we're called from rb_rescue2 which requires it
  return Qnil;
}

static void delayed_error(cpu_and_wall_time_worker_state *state, const char *error) {
  // If we can't raise an immediate exception at the calling site, use the asynchronous flow through the main worker loop.
  stop_state(state, rb_exc_new_cstr(rb_eRuntimeError, error), "delayed_error");
}

static VALUE _native_delayed_error(DDTRACE_UNUSED VALUE self, VALUE instance, VALUE error_msg) {
  ENFORCE_TYPE(error_msg, T_STRING);

  cpu_and_wall_time_worker_state *state;
  TypedData_Get_Struct(instance, cpu_and_wall_time_worker_state, &cpu_and_wall_time_worker_typed_data, state);

  delayed_error(state, rb_string_value_cstr(&error_msg));

  return Qnil;
}

// Masks SIGPROF interruptions for the current thread. Please don't use this -- you may end up with incomplete
// profiling data.
static VALUE _native_hold_signals(DDTRACE_UNUSED VALUE self) {
  block_sigprof_signal_handler_from_running_in_current_thread();
  return Qtrue;
}

// Unmasks SIGPROF interruptions for the current thread. If there's a pending sample, it'll be triggered inside this
// method.
static VALUE _native_resume_signals(DDTRACE_UNUSED VALUE self) {
  unblock_sigprof_signal_handler_from_running_in_current_thread();
  return Qtrue;
}

#ifndef NO_GVL_INSTRUMENTATION
  // Same constraints as on_gvl_event. SUSPENDED and RESUMED run on `thread` itself; READY may not.
  static void on_gvl_event_miteruby(
    cpu_and_wall_time_worker_state *state, rb_event_flag_t event_id, VALUE thread, miteruby_gvl_tracking *gvl
  ) {
    // Read the clock with the lock held: a timestamp stored by an earlier update is then never later than `now`,
    // so the durations below are never negative.
    if (event_id == RUBY_INTERNAL_THREAD_EVENT_SUSPENDED) {
      cpu_time_t cpu_time = miteruby_current_thread_cpu_time();
      miteruby_gvl_tracking_lock(gvl);
      // SUSPENDED can repeat without RESUMED, so restart the period rather than keep an earlier start:
      // on Ruby 3.3+ an interrupted thread keeps the GVL and runs Ruby code before suspending again.
      gvl->period = (miteruby_gvl_period_t) {
        .suspended_at = monotonic_wall_time_now_ns(),
        .suspended_cpu_time = cpu_time,
      };
      miteruby_gvl_tracking_unlock(gvl);
    } else if (event_id == RUBY_INTERNAL_THREAD_EVENT_READY) {
      miteruby_gvl_tracking_lock(gvl);
      gvl->period.ready_at = monotonic_wall_time_now_ns();
      miteruby_gvl_tracking_unlock(gvl);
    } else if (event_id == RUBY_INTERNAL_THREAD_EVENT_RESUMED) {
      bool during_gc = rb_during_gc();
      cpu_time_t cpu_time = miteruby_current_thread_cpu_time();
      miteruby_gvl_tracking_lock(gvl);
      monotonic_time_t now = monotonic_wall_time_now_ns();
      miteruby_gvl_period_t period = gvl->period;
      gvl->period.suspended_at = 0;
      bool report = false;
      if (period.suspended_at != 0 && !during_gc) {
        // A C extension can release the GVL many times for less than the threshold each, e.g. zlib once per 16 KiB of
        // output. So report a period also once the CPU used without the GVL since the last report reaches the threshold:
        // like a CPU-time timer, this picks periods in proportion to the CPU they use.
        cpu_time_t unreported_cpu = gvl->unreported_cpu;
        if (cpu_time != INVALID_CPU_TIME && period.suspended_cpu_time != INVALID_CPU_TIME) {
          unreported_cpu += long_max_of(0, cpu_time - period.suspended_cpu_time);
        }
        report = now - period.suspended_at >= state->waiting_for_gvl_threshold_ns ||
          unreported_cpu >= state->waiting_for_gvl_threshold_ns;
        if (report && period.suspended_cpu_time != INVALID_CPU_TIME) period.suspended_cpu_time -= gvl->unreported_cpu;
        gvl->unreported_cpu = report ? 0 : unreported_cpu;
      }
      miteruby_gvl_tracking_unlock(gvl);
      if (period.suspended_at == 0) return;

      if (period.ready_at != 0) {
        monotonic_time_t waiting_since = long_max_of(period.ready_at, period.suspended_at);
        state->stats.vm_metrics.gvl_waiting_time_ns_total += (uint64_t) (now - waiting_since);
      }

      if (!report) return;

      // SIGPROF isn't blocked here, and this thread may already look like the GVL owner to the signal handler:
      // the mask keeps the handler from interrupting us while we hold the queue lock.
      miteruby_publish_gvl_period(
        miteruby_raw_events_queue, (value_thread_t) {.value = thread}, sigprof_signal_mask, cpu_time, now, period
      );
    } else {
      rb_bug("[ddtrace] Unexpected value in on_gvl_event_miteruby (%u)\n", event_id);
    }
  }

  static void on_gvl_event(rb_event_flag_t event_id, const rb_internal_thread_event_data_t *event_data, DDTRACE_UNUSED void *_unused) {
    // Be very careful about touching the `state` here or doing anything at all:
    // This function can get called without the GVL (see below), and potentially from non-main Ractors!
    //
    // Note, even though these events can get called without the GVL, they synchronize-with enabling/disabling of
    // the hook that calls us using a read-write lock. Thus, disabling the hook cannot be concurrent with calling this function,
    // and once the disable finishes there can't be "late" calls into this function.

    // What Ruby 3.2 to 4.1 actually do, which differs from the docs on rb_internal_thread_add_event_hook():
    // * SUSPENDED: runs on the thread itself, which still owns the GVL (the handoff comes after the hook).
    //   Holds the scheduler lock, except on 3.2, for untimed sleeps (any sleep on a dedicated thread on 4.1),
    //   and for M:N waits on 3.3/3.4. Can repeat without RESUMED: back to back on 3.2, and on 3.3+ when an
    //   interrupted thread keeps the GVL and runs Ruby code before suspending again.
    // * READY: the thread doesn't own the GVL. On 3.3+ it often runs on another thread (the thread's creator, a waker,
    //   the timer thread, another Ractor), so be careful with native thread locals not tied to the thread object.
    //   Holds the scheduler lock, sometimes also the thread's interrupt lock or a Ractor lock.
    // * RESUMED: runs on the thread itself, which owns the GVL, holding the scheduler lock except on an M:N thread's
    //   first run. With M:N threads it may run on a different native thread than SUSPENDED did.
    // All three hold the read side of Ruby's hooks rwlock, and none hold the VM lock.

    #ifdef HAVE_RUBY_THREAD_STORAGE_API
      VALUE target_thread = event_data->thread;
    #else
      (void) event_data;
      // On Ruby 3.2 the event does not carry the thread, but all events fire on the thread itself.
      // However, during early thread startup rb_thread_current() can crash because the execution context (Fiber) isn't
      // stored in TLS yet; ruby_native_thread_p() guards against this.
      if (!ruby_native_thread_p()) return;
      VALUE target_thread = rb_thread_current();
    #endif

    // TODO: `rb_internal_thread_specific_get` is documented as "async and native thread safe.",
    // unclear if that holds during GC compaction.
    per_thread_context* thread_context = get_per_thread_context(target_thread);
    if (!thread_context) return;
    // If non-NULL the thread is profiled and from the main Ractor

    cpu_and_wall_time_worker_state *state = active_sampler_instance_state; // Read from global variable, see "sampler global state safety" note above
    if (state != NULL && state->miteruby_enabled) {
      on_gvl_event_miteruby(state, event_id, target_thread, thread_context_miteruby_gvl_tracking(thread_context));
      return;
    }

    if (event_id == RUBY_INTERNAL_THREAD_EVENT_SUSPENDED) { /* released gvl */
      thread_context_collector_on_gvl_released(thread_context);
    } else if (event_id == RUBY_INTERNAL_THREAD_EVENT_READY) { /* waiting for gvl */
      thread_context_collector_on_gvl_waiting(thread_context);
    } else if (event_id == RUBY_INTERNAL_THREAD_EVENT_RESUMED) { /* running/runnable */
      // We must only use async-signal-safe functions here and not call arbitrary Ruby APIs and not allocate!
      // One might assume RUBY_INTERNAL_THREAD_EVENT_RESUMED means having the GVL and running that thread.
      // However, the reality is more complicated (https://bugs.ruby-lang.org/issues/22098),
      // it only "sort of" has the GVL but not fully, and it's called while holding the scheduler lock,
      // so we do as little work as possible here, and perform the sample in a postponed_job.
      if (state == NULL) return; // This should not happen, but just in case...

      // on_gvl_running prepares a stack sample so we need to gate it with `during_sample_enter` to avoid a
      // SIGPROF signal coming in during that function and potentially causing a corrupted final state.
      //
      // TODO: Currently, the sample prepared in on_gvl_running can still be clobbered if the signal handler runs
      // after `during_sample_exit` but before `after_gvl_running_from_postponed_job` gets to run. We'll need to fix
      // that next.
      during_sample_enter(state);

      on_gvl_running_result result =
        thread_context_collector_on_gvl_running(target_thread, thread_context, state->waiting_for_gvl_threshold_ns);

      during_sample_exit(state);

      if (result.waiting_for_gvl_duration_ns > 0) {
        state->stats.vm_metrics.gvl_waiting_time_ns_total += (uint64_t) result.waiting_for_gvl_duration_ns;
      }

      if (result.action == ON_GVL_RUNNING_SAMPLE) {
        #ifndef NO_POSTPONED_TRIGGER
          rb_postponed_job_trigger(after_gvl_running_from_postponed_job_handle);
        #else
          rb_postponed_job_register_one(0, after_gvl_running_from_postponed_job, NULL);
        #endif
      } else if (result.action == ON_GVL_RUNNING_DONT_SAMPLE) {
        state->stats.gvl_dont_sample++;
      }
    } else {
      rb_bug("[ddtrace] Unexpected value in on_gvl_event (%u)\n", event_id);
    }
  }

  static void after_gvl_running_from_postponed_job(DDTRACE_UNUSED void *_unused) {
    cpu_and_wall_time_worker_state *state = active_sampler_instance_state; // Read from global variable, see "sampler global state safety" note above

    // This can potentially happen if the CpuAndWallTimeWorker was stopped while the postponed job was waiting to be executed; nothing to do
    if (state == NULL || state->miteruby_enabled) return;

    during_sample_enter(state);

    // Rescue against any exceptions that happen during sampling
    safely_call(
      rescued_after_gvl_running_from_postponed_job,
      state->self_instance,
      state->self_instance,
      handle_sampling_failure_rescued_after_gvl_running_from_postponed_job
    );

    during_sample_exit(state);
  }

  static VALUE rescued_after_gvl_running_from_postponed_job(VALUE self_instance) {
    cpu_and_wall_time_worker_state *state;
    TypedData_Get_Struct(self_instance, cpu_and_wall_time_worker_state, &cpu_and_wall_time_worker_typed_data, state);

    long wall_time_ns_before_sample = monotonic_wall_time_now_ns();
    thread_context_collector_sample_after_gvl_running(state->thread_context_collector_instance, rb_thread_current(), wall_time_ns_before_sample);
    long wall_time_ns_after_sample = monotonic_wall_time_now_ns();

    uint64_t sampling_time_ns = sampling_elapsed_ns(wall_time_ns_before_sample, wall_time_ns_after_sample);

    state->stats.gvl_sampling_time_ns_min = uint64_min_of(sampling_time_ns, state->stats.gvl_sampling_time_ns_min);
    state->stats.gvl_sampling_time_ns_max = uint64_max_of(sampling_time_ns, state->stats.gvl_sampling_time_ns_max);
    state->stats.gvl_sampling_time_ns_total += sampling_time_ns;

    state->stats.after_gvl_running++;

    return Qnil;
  }

  static VALUE _native_gvl_profiling_hook_active(DDTRACE_UNUSED VALUE self, VALUE instance) {
    cpu_and_wall_time_worker_state *state;
    TypedData_Get_Struct(instance, cpu_and_wall_time_worker_state, &cpu_and_wall_time_worker_typed_data, state);

    return state->gvl_profiling_hook != NULL ? Qtrue : Qfalse;
  }

  static VALUE handle_sampling_failure_rescued_after_gvl_running_from_postponed_job(VALUE self_instance, VALUE exception) {
    stop(self_instance, exception, "rescued_after_gvl_running_from_postponed_job");
    return Qnil;
  }
#else
  static VALUE _native_gvl_profiling_hook_active(DDTRACE_UNUSED VALUE self, DDTRACE_UNUSED VALUE instance) {
    return Qfalse;
  }
#endif

static VALUE handle_sampling_failure_rescued_sample_from_postponed_job(VALUE self_instance, VALUE exception) {
  stop(self_instance, exception, "rescued_sample_from_postponed_job");
  return Qnil;
}

static VALUE handle_sampling_failure_thread_context_collector_sample_after_gc(VALUE self_instance, VALUE exception) {
  stop(self_instance, exception, "thread_context_collector_sample_after_gc");
  return Qnil;
}

static VALUE handle_sampling_failure_thread_context_collector_heap_update(VALUE self_instance, VALUE exception) {
  stop(self_instance, exception, "thread_context_collector_heap_update_may_lose_gvl");
  return Qnil;
}

static VALUE handle_sampling_failure_rescued_sample_allocation(VALUE self_instance, VALUE exception) {
  stop(self_instance, exception, "rescued_sample_allocation");
  return Qnil;
}

static VALUE handle_sampling_failure_rescued_commit_heap_recordings(VALUE self_instance, VALUE exception) {
  stop(self_instance, exception, "rescued_commit_heap_recordings_may_lose_gvl");
  return Qnil;
}

static VALUE rescued_commit_heap_recordings_may_lose_gvl(VALUE self_instance) {
  cpu_and_wall_time_worker_state *state;
  TypedData_Get_Struct(self_instance, cpu_and_wall_time_worker_state, &cpu_and_wall_time_worker_typed_data, state);

  thread_context_collector_commit_heap_recordings_may_lose_gvl(state->thread_context_collector_instance);

  // Return a dummy VALUE because we're called from rb_rescue2 which requires it
  return Qnil;
}

// This postponed job callback is used to commit heap allocation recordings.
// During on_newobj_event, we can't take the weak reference the heap recorder needs to track the object, so we defer
// that until after the event completes.
static void commit_heap_recordings_from_postponed_job_may_lose_gvl(DDTRACE_UNUSED void *_unused) {
  cpu_and_wall_time_worker_state *state = active_sampler_instance_state;

  if (state == NULL || state->miteruby_enabled || !ddtrace_rb_ractor_main_p()) return;

  if (state->during_sample) {
    delayed_error(state, "commit_heap_recordings_from_postponed_job_may_lose_gvl called during_sample");
    return;
  }

  // NOTE: We're not updating the allocation_sampler here.
  // This means work done in this function isn't accounted for as profiler overhead.
  // This is acceptable as the amount of work done here is expected to be small.
  safely_call(
    rescued_commit_heap_recordings_may_lose_gvl,
    state->self_instance,
    state->self_instance,
    handle_sampling_failure_rescued_commit_heap_recordings
  );
}

static inline void during_sample_enter(cpu_and_wall_time_worker_state* state) {
  // Tell the compiler it's not allowed to reorder the `during_sample` flag with anything that happens after.
  //
  // In a few cases, we may be checking this flag from a signal handler, so we need to make sure the compiler didn't
  // get clever and reordered things in such a way that makes us miss the flag update.
  //
  // See https://github.com/ruby/ruby/pull/11036 for a similar change made to the Ruby VM with more context.
  state->during_sample = true;
  atomic_signal_fence(memory_order_seq_cst);
}

static inline void during_sample_exit(cpu_and_wall_time_worker_state* state) {
  // See `during_sample_enter` for more context; in this case we set the fence before to make sure anything that
  // happens before the fence is not reordered with the flag update.
  atomic_signal_fence(memory_order_seq_cst);
  state->during_sample = false;
}
