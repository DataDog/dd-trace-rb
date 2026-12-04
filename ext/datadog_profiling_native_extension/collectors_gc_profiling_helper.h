#pragma once

#include <datadog/profiling.h>

// Every GC sample has thread id, thread name, state, event, gc cause and gc type. Major GCs also have gc reason.
#define GC_SAMPLE_MAX_LABELS 7
#define TIME_BETWEEN_GC_EVENTS_NS MILLIS_AS_NS(10)

enum gc_profile_string {
  GC_PROFILE_UNKNOWN,
  GC_PROFILE_MINOR,
  GC_PROFILE_MAJOR,
  GC_PROFILE_MARKING,
  GC_PROFILE_SWEEPING,
  GC_PROFILE_NOFREE,
  GC_PROFILE_OLDGEN,
  GC_PROFILE_SHADY,
  GC_PROFILE_FORCE,
  GC_PROFILE_OLDMALLOC,
  GC_PROFILE_NEWOBJ,
  GC_PROFILE_MALLOC,
  GC_PROFILE_METHOD,
  GC_PROFILE_CAPI,
  GC_PROFILE_STRESS,
  GC_PROFILE_STRING_COUNT,
};

typedef struct {
  uint8_t cause;
  uint8_t reason;
  uint8_t type;
  bool major_finished;
} gc_profile_metadata;

extern const ddog_CharSlice gc_profile_strings[GC_PROFILE_STRING_COUNT];
gc_profile_metadata gc_profiling_snapshot(void);
void gc_profiling_init(void);
bool gc_profiling_has_major_gc_finished(void);
uint8_t gc_profiling_set_metadata(ddog_prof_Label labels[static GC_SAMPLE_MAX_LABELS]);
