#include <ruby.h>

#include "raw_events_queue_marking.h"
#include "../setup_signal_handler.h"
#include "event.h"

static void miteruby_raw_events_queue_mark_event(const uint64_t *data) {
  const miteruby_event_header_t *header = (const miteruby_event_header_t *)data;
  rb_gc_mark(header->thread.value);
  if (header->kind != MITERUBY_KIND_STACK_SAMPLE) return;
  const miteruby_event_stack_sample_t *event = (const miteruby_event_stack_sample_t *)data;

  // Each frame is a contiguous pair of VALUE-sized CME/ISEQ references without padding (asserted in event.h),
  // so rb_gc_mark_locations can scan the whole frames array.
  miteruby_mark_functions(event->frames, event->header.frame_count);
}

MITERUBY_INTERNAL void miteruby_raw_events_queue_mark(miteruby_raw_events_queue_t *raw_events_queue) {
  // NOTE: ObjectSpace can also invoke dmark outside GC, where the signal handler would otherwise try to take our lock.
  //       Hence we mask out the signal as well during marking, even though the signal handler shouldn't try to push
  //       on the queue in the middle of GC.
  miteruby_raw_events_queue_visit(raw_events_queue, miteruby_raw_events_queue_mark_event, sigprof_signal_mask);
}
