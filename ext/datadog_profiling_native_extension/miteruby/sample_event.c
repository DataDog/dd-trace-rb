#include <ruby.h>

#include "sample_event.h"
#include "can_overflow.h"
#include "consumer.h"
#include "../collectors_stack.h" // for MAX_FRAMES_LIMIT
#include "../helpers.h"
#include "../private_vm_api_access.h"
#include "../time_helpers.h"

#include <errno.h>
#include <alloca.h>
#include <string.h>

#define MITERUBY_BYTES_PER_FRAME (sizeof(miteruby_function_t) + sizeof(miteruby_bytecode_pos_t))
// GVL periods have the larger prefix.
#define MITERUBY_MAX_SIZE_BYTES \
  MITERUBY_ROUND_UP_TO_8_BYTES(sizeof(miteruby_event_gvl_period_t) + MAX_FRAMES_LIMIT * MITERUBY_BYTES_PER_FRAME)

_Static_assert(MITERUBY_MAX_SIZE_BYTES / sizeof(uint64_t) < MITERUBY_SIZE_WORDS_LIMIT, "Raw sample size must fit in size_words");
_Static_assert(MAX_FRAMES_LIMIT < MITERUBY_FRAME_COUNT_LIMIT, "Raw frame count must fit in frame_count");

#define MAX_FRAMES_LIMIT_PLUS_ONE (MAX_FRAMES_LIMIT + 1) // The 1 is to detect truncation -- if we get LIMIT+1 frames from Ruby we know that LIMIT will be truncated
typedef frame_info miteruby_sample_frames_t[MAX_FRAMES_LIMIT_PLUS_ONE];
#define MITERUBY_PUBLISH_STACK_BUDGET (sizeof(miteruby_sample_frames_t) + MITERUBY_MAX_SIZE_BYTES + KiB_AS_BYTES(16))

// A NULL raw_events_queue interns the event right away, see miteruby_consumer_intern_event_now.
static bool miteruby_sample_event_publish_internal(
  miteruby_raw_events_queue_t *raw_events_queue, value_thread_t thread, const sigset_t *signal_mask, cpu_time_t cpu_time,
  monotonic_time_t timestamp, const miteruby_gvl_period_t *period
);
static inline monotonic_time_t monotonic_time_now(void);

static bool miteruby_sample_event_try_publish(
  miteruby_raw_events_queue_t *raw_events_queue, value_thread_t thread, const sigset_t *signal_mask, cpu_time_t cpu_time
) {
  if (miteruby_can_overflow(MITERUBY_PUBLISH_STACK_BUDGET)) return false;

  return miteruby_sample_event_publish_internal(raw_events_queue, thread, signal_mask, cpu_time, monotonic_time_now(), NULL);
}

bool miteruby_publish_gvl_period(
  miteruby_raw_events_queue_t *raw_events_queue, value_thread_t thread, const sigset_t *signal_mask, cpu_time_t cpu_time,
  monotonic_time_t end, miteruby_gvl_period_t period
) {
  if (miteruby_can_overflow(MITERUBY_PUBLISH_STACK_BUDGET)) return false;

  return miteruby_sample_event_publish_internal(raw_events_queue, thread, signal_mask, cpu_time, end, &period);
}

bool miteruby_intern_gvl_period_now(value_thread_t thread, cpu_time_t cpu_time, monotonic_time_t end, miteruby_gvl_period_t period) {
  if (miteruby_can_overflow(MITERUBY_PUBLISH_STACK_BUDGET)) return false;

  return miteruby_sample_event_publish_internal(NULL, thread, NULL, cpu_time, end, &period);
}

bool miteruby_sample_event_publish_sighandler(miteruby_raw_events_queue_t *raw_events_queue) {
  int saved_errno = errno;
  bool published = miteruby_sample_event_try_publish(
    raw_events_queue, (value_thread_t) {.value = rb_thread_current()}, NULL, miteruby_current_thread_cpu_time()
  );
  errno = saved_errno;
  return published;
}

bool miteruby_sample_event_publish_mask(miteruby_raw_events_queue_t *raw_events_queue, const sigset_t *signal_mask) {
  return miteruby_sample_event_try_publish(
    raw_events_queue, (value_thread_t) {.value = rb_thread_current()}, signal_mask, miteruby_current_thread_cpu_time()
  );
}

bool miteruby_sample_event_publish_testing(miteruby_raw_events_queue_t *raw_events_queue, value_thread_t thread, const sigset_t *signal_mask, cpu_time_t cpu_time) {
  return miteruby_sample_event_try_publish(raw_events_queue, thread, signal_mask, cpu_time);
}

static inline monotonic_time_t monotonic_time_now(void) {
  return (monotonic_time_t) {.ns = monotonic_wall_time_now_ns()};
}

bool miteruby_publish_gc_step(miteruby_raw_events_queue_t *queue, cpu_time_t start_cpu_time, monotonic_time_t start_wall_time) {
  if (start_wall_time.ns == INVALID_TIME) return false;

  gc_profile_metadata metadata = gc_profiling_snapshot();
  value_thread_t thread = {.value = rb_thread_current()};
  cpu_time_t end_cpu_time = miteruby_current_thread_cpu_time();
  monotonic_time_t end_wall_time = monotonic_time_now();
  miteruby_gc_event_t step = {
    .header = {
      .size_words = sizeof(step) / sizeof(uint64_t),
      .kind = MITERUBY_KIND_GC_STEP,
      .thread = thread,
      .cpu_time = end_cpu_time,
      .timestamp = end_wall_time,
    },
    .metadata = metadata,
    .start_cpu_time = start_cpu_time,
    .start_wall_time = start_wall_time,
  };
  // The SIGPROF handler skips enqueueing during GC. If that changes, set this to SIGPROF
  // or the handler could deadlock trying to acquire the interrupted thread's queue lock.
  return miteruby_raw_events_queue_try_write(queue, (const uint64_t *)&step, step.header.size_words, NULL);
}

// TODO: Revisit upstream rb_profile_frames if we accept its block/eval fidelity trade-off (see design/EventDesign.md),
// or an upstream API supplies the frame metadata and bytecode positions needed for deferred symbolication.
// TODO: Emit correlation data from tracing (trace id, span id, endpoint)
static __attribute__((noinline)) bool miteruby_sample_event_publish_internal(
  miteruby_raw_events_queue_t *raw_events_queue, value_thread_t thread, const sigset_t *signal_mask, cpu_time_t cpu_time,
  monotonic_time_t timestamp, const miteruby_gvl_period_t *period
) {
  miteruby_sample_frames_t frames;
  int captured_frames = ddtrace_rb_profile_frames(thread.value, 0, MAX_FRAMES_LIMIT_PLUS_ONE, frames, true);

  if (captured_frames < 0) captured_frames = 0;
  bool truncated = captured_frames > MAX_FRAMES_LIMIT;
  uint16_t frame_count = truncated ? MAX_FRAMES_LIMIT : (uint16_t) captured_frames;

  size_t prefix_bytes = period != NULL ? sizeof(miteruby_event_gvl_period_t) : sizeof(miteruby_event_stack_sample_t);
  size_t used_bytes = prefix_bytes + frame_count * MITERUBY_BYTES_PER_FRAME;
  size_t size_bytes = MITERUBY_ROUND_UP_TO_8_BYTES(used_bytes);

  // Note: We use stack-allocated storage, and thus it's not zero-initialized. So we need to make sure to never read or
  // use garbage. Every byte the queue copies should be initialized, including the padding it reads when it copies the final whole word.
  #pragma GCC diagnostic push
  #pragma GCC diagnostic ignored "-Walloca" // The caller probes MITERUBY_PUBLISH_STACK_BUDGET, which includes the largest event.
  miteruby_event_gvl_period_t *event = alloca(size_bytes);
  #pragma GCC diagnostic pop
  memset(event, 0, prefix_bytes); // Zero the event

  event->header.kind = period != NULL ? MITERUBY_KIND_GVL_PERIOD : MITERUBY_KIND_STACK_SAMPLE;
  event->header.timestamp = timestamp;
  event->header.cpu_time = cpu_time;
  event->header.thread = thread;
  event->header.stack_truncated = truncated;
  event->header.frame_count = frame_count;
  if (period != NULL) event->period = *period;

  miteruby_function_t *event_frames = (miteruby_function_t *)((uint8_t *)event + prefix_bytes);
  miteruby_bytecode_pos_t *bytecode_positions = (miteruby_bytecode_pos_t *)&event_frames[frame_count];
  for (uint16_t i = 0; i < frame_count; i++) {
    const frame_info *frame = &frames[i];
    event_frames[i] = (miteruby_function_t) {
      .cme = frame->cme,
      .iseq = frame->is_ruby_frame ? frame->as.ruby_frame.iseq : NULL,
    };
    // Important: Here we deal in bytecode positions, not lines. We need to distinguish between 0 (valid bytecode
    // position) and a sentinel value (-1) that tells us "this is not a valid bytecode position, don't try to look it up".
    int bytecode_position = frame->is_ruby_frame ? frame->as.ruby_frame.line : 0;
    bytecode_positions[i].value =
      bytecode_position >= 0 && bytecode_position < UINT16_MAX ? (uint16_t) bytecode_position : UINT16_MAX;
  }
  memset((uint8_t *)event + used_bytes, 0, size_bytes - used_bytes); // Zero the tail padding
  event->header.size_words = (uint32_t) (size_bytes / sizeof(uint64_t));

  if (raw_events_queue == NULL) return miteruby_consumer_intern_event_now(&event->header);
  return miteruby_raw_events_queue_try_write(raw_events_queue, (const uint64_t *)event, event->header.size_words, signal_mask);
}
