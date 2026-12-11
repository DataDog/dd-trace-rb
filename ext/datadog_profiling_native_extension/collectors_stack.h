#pragma once

#include <datadog/profiling.h>

#include "private_vm_api_access.h"
#include "stack_recorder.h"
#include "native_filenames.h"

// What a thread that is not running is doing, guessed from its top frame.
typedef enum {
  SAMPLE_STATE_UNKNOWN,
  SAMPLE_STATE_SLEEPING,
  SAMPLE_STATE_WAITING,
  SAMPLE_STATE_BLOCKED,
  SAMPLE_STATE_NETWORK,
} sample_state;

// SAMPLE_STATE_UNKNOWN unless the frame runs one of the methods threads usually block in; cfunc is used when iseq is NULL.
sample_state sample_state_for_frame(const rb_iseq_t *iseq, native_function_pointer cfunc);

#define MIN_FRAMES_LIMIT            400
#define MIN_FRAMES_LIMIT_AS_STRING "400"
#define MAX_FRAMES_LIMIT            600
#define MAX_FRAMES_LIMIT_AS_STRING "600"
_Static_assert(MAX_FRAMES_LIMIT <= UINT16_MAX, "Maximum frame count must fit in uint16_t");

// Longest qualified frame name we keep per frame in `sampling_buffer`. Longer names are still reported, they just get
// composed again on every sample; this bounds the per-thread memory the cache costs (max_frames * this).
#define MAX_CACHED_FRAME_NAME 96
_Static_assert(MAX_CACHED_FRAME_NAME <= UINT8_MAX, "Cached frame name length must fit in uint8_t");

// Per thread, where we store the stack sample
typedef struct {
  uint16_t max_frames;
  frame_info *stack_buffer;
  bool pending_sample;
  bool is_marking; // Used to avoid recording a sample when marking (marking can happen outside of GC as well)
  int pending_sample_result;
  // Qualified frame names from the last sample, MAX_CACHED_FRAME_NAME bytes per frame (NULL when not qualifying names).
  // A frame keeps its name for as long as it stays in `stack_buffer`, which is most of the time: between two samples
  // of a thread, usually only the frames close to the top of the stack change.
  char (*cached_names)[MAX_CACHED_FRAME_NAME];
} sampling_buffer;

// 1 per ThreadContext so effectively global.
// Used to pass the stack of ddog_prof_Location's to libdatadog.
typedef struct {
  ddog_prof_Location *ptr;
  uint16_t len;
  // This buffer is used when composing qualified method names (e.g. with module/class name).
  // Because we get only the individual parts from Ruby, we need scratch space to lay out the contiguous frame name for libdatadog to use.
  // The same big buffer is used to try to contain all of the qualified method names needed for a given stack, one after another.
  // Whenever we run out of space, we stop composing the full qualified names and fall back
  // to only showing the method names for that stack.
  // TODO: In the future we'd hopefully intern the qualified names into libdatadog and stop needing this buffer.
  char *qualified_name_buf;
  size_t qualified_name_buf_size;
} sample_locations;

void sample_thread(
  VALUE thread,
  sampling_buffer* buffer,
  sample_locations locations,
  VALUE recorder_instance,
  sample_values values,
  sample_labels labels,
  bool native_filenames_enabled,
  native_filenames_cache *filename_cache,
  bool show_classes
);
void record_placeholder_stack(
  VALUE recorder_instance,
  sample_values values,
  sample_labels labels,
  ddog_CharSlice placeholder_stack
);
bool prepare_sample_thread(VALUE thread, sampling_buffer *buffer);

void sample_locations_initialize(sample_locations *locations, uint16_t max_frames, bool show_classes);
void sample_locations_free(sample_locations *locations);

uint16_t sampling_buffer_check_max_frames(int max_frames);
void sampling_buffer_initialize(sampling_buffer *buffer, uint16_t max_frames, bool cache_names);
void sampling_buffer_free(sampling_buffer *buffer);
void sampling_buffer_mark(sampling_buffer *buffer);
static inline bool sampling_buffer_needs_marking(sampling_buffer *buffer) {
  return buffer->pending_sample && buffer->pending_sample_result > 0;
}
