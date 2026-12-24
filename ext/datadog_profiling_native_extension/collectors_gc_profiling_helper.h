#pragma once

// Every GC sample has thread id, thread name, state, event, gc cause and gc type. Major GCs also have gc reason.
#define GC_SAMPLE_MAX_LABELS 7

void gc_profiling_init(void);
bool gc_profiling_has_major_gc_finished(void);
uint8_t gc_profiling_set_metadata(ddog_prof_Label labels[static GC_SAMPLE_MAX_LABELS]);
