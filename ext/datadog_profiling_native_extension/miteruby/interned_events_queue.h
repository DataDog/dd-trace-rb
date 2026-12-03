#pragma once

#include <stddef.h>
#include <stdint.h>

// Consumer-only byte buffer of interned samples (miteruby_event_deduped_sample_t, see stack_dedup.h).
// A single allocation holds these fields and the data, so handing off a batch moves the whole queue by pointer.
typedef struct {
  // Bytes of data used so far; the next sample is appended here.
  size_t pos;
  // Size of data in bytes.
  size_t capacity;
  uint8_t data[];
} miteruby_interned_events_queue_t;

_Static_assert(offsetof(miteruby_interned_events_queue_t, data) % 8 == 0, "Queue data must preserve 8-byte event alignment");
