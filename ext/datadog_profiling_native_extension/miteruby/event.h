#pragma once

#include <ruby.h>
#include <stddef.h>
#include <stdint.h>
#include "../private_vm_api_access.h"
#include "../collectors_gc_profiling_helper.h"

// See design/EventDesign.md for field semantics and storage requirements.
typedef struct {
  VALUE value;
} value_thread_t;

typedef struct {
  // Cumulative thread CPU time in nanoseconds, or -1 when unavailable.
  long ns;
} cpu_time_t;

#define INVALID_CPU_TIME ((cpu_time_t) {.ns = -1})

typedef struct {
  // Monotonic observation time in nanoseconds.
  long ns;
} monotonic_time_t;

// See design/EventDesign.md for more details on why we store both cme and iseq.
typedef struct {
  const rb_callable_method_entry_t *cme;
  const rb_iseq_t *iseq;
} miteruby_function_t;

typedef struct {
  uint16_t value;
} miteruby_bytecode_pos_t;

#define MITERUBY_KIND_STACK_SAMPLE 0
#define MITERUBY_KIND_GC_STEP 1
#define MITERUBY_KIND_GVL_PERIOD 2

#define MITERUBY_SIZE_WORDS_BITS 13
#define MITERUBY_SIZE_WORDS_LIMIT (1U << MITERUBY_SIZE_WORDS_BITS)
#define MITERUBY_FRAME_COUNT_BITS 10
#define MITERUBY_FRAME_COUNT_LIMIT (1U << MITERUBY_FRAME_COUNT_BITS)

typedef struct __attribute__((packed)) {
  uint8_t kind;                                     // offset: 0
  uint32_t size_words : MITERUBY_SIZE_WORDS_BITS;   // offset: 1
  uint32_t frame_count : MITERUBY_FRAME_COUNT_BITS; // offset: 2, bit 5
  uint32_t stack_truncated : 1;                     // offset: 3, bit 7
  monotonic_time_t timestamp;                       // offset: 4
  cpu_time_t cpu_time;                              // offset: 12
  value_thread_t thread;                            // offset: 20
} miteruby_event_header_t;

typedef struct {
  miteruby_event_header_t header;
  gc_profile_metadata metadata;
  cpu_time_t start_cpu_time;
  monotonic_time_t start_wall_time;
} miteruby_gc_event_t;

_Static_assert(sizeof(miteruby_gc_event_t) % 8 == 0, "Raw GC events must occupy whole queue words");

typedef struct {
  miteruby_event_header_t header; // offset: 0
  miteruby_function_t frames[];   // offset: 32
} miteruby_event_stack_sample_t;

// A period the thread spent without the GVL, from SUSPENDED until the header's timestamp (RESUMED, or an export).
typedef struct {
  monotonic_time_t suspended_at;
  cpu_time_t suspended_cpu_time;
  // When the thread started waiting for the GVL; INVALID_TIME if it never did during the period.
  monotonic_time_t ready_at;
} miteruby_gvl_period_t;

// Same as a stack sample, with the period before the frames. The stack is the one at SUSPENDED: Ruby frames can't
// change without the GVL.
typedef struct {
  miteruby_event_header_t header; // offset: 0
  miteruby_gvl_period_t period;   // offset: 32
  miteruby_function_t frames[];   // offset: 56
} miteruby_event_gvl_period_t;

#define MITERUBY_ROUND_UP_TO_8_BYTES(size_bytes) (((size_t) (size_bytes) + 7) & ~(size_t) 7)

_Static_assert(sizeof(value_thread_t) == 8, "value_thread_t must be 8 bytes");
_Static_assert(sizeof(cpu_time_t) == 8, "cpu_time_t must be 8 bytes");
_Static_assert(sizeof(monotonic_time_t) == 8, "monotonic_time_t must be 8 bytes");
_Static_assert(
  offsetof(miteruby_function_t, cme) == 0 &&
    offsetof(miteruby_function_t, iseq) == sizeof(VALUE) &&
    sizeof(miteruby_function_t) == 2 * sizeof(VALUE),
  "Bulk marking requires contiguous VALUE-sized function references without padding"
);
_Static_assert(sizeof(miteruby_bytecode_pos_t) == 2, "miteruby_bytecode_pos_t must be 2 bytes");
_Static_assert(
  offsetof(miteruby_event_stack_sample_t, header.timestamp) == 4 &&
    offsetof(miteruby_event_stack_sample_t, header.cpu_time) == 12 &&
    offsetof(miteruby_event_stack_sample_t, header.thread) == 20 &&
    sizeof(miteruby_event_header_t) == 28,
  "Packed raw stack sample fields must match the queue layout"
);
_Static_assert(sizeof(miteruby_event_stack_sample_t) == 32 && offsetof(miteruby_event_stack_sample_t, frames) == 32, "miteruby_event_stack_sample_t frames must start after a 32-byte prefix");
_Static_assert(offsetof(miteruby_event_gvl_period_t, frames) == 56, "miteruby_event_gvl_period_t frames must start after a 56-byte prefix");

static inline void miteruby_mark_functions(const miteruby_function_t *functions, size_t count) {
  if (count > 0) rb_gc_mark_locations((const VALUE *)functions, (const VALUE *)(functions + count));
}

// NULL for events without a stack. Bytecode positions follow the header.frame_count frames.
static inline const miteruby_function_t *miteruby_event_frames(const miteruby_event_header_t *header) {
  if (header->kind == MITERUBY_KIND_STACK_SAMPLE) return ((const miteruby_event_stack_sample_t *)header)->frames;
  if (header->kind == MITERUBY_KIND_GVL_PERIOD) return ((const miteruby_event_gvl_period_t *)header)->frames;
  return NULL;
}
