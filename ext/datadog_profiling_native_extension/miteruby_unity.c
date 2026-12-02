#define _GNU_SOURCE 1 // For can_overflow.c, needs to come before other system headers

// Ruby headers repeat some declarations. On Ruby 4.0, both headers below declare ruby_thread_has_gvl_p.
// Include them here so the warning is active again when we compile the miteruby .c files.
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wredundant-decls"
#include "ruby_helpers.h"
#include <ruby/thread.h>
#pragma GCC diagnostic pop

// Bundled zstd and nanopb declare static functions the profiler never uses.
#pragma GCC diagnostic ignored "-Wunused-function"
#include "miteruby_unity.h"

// Poor person's LTO. Building miteruby as one translation unit lets the compiler
// inline calls across source files. In our measurements, this sped up serialization,
// shortened clean builds, and made the profiler shared library smaller.
//
// Include each new miteruby .c file here so it gets built.
// And it's easy to undo if we ever change our minds?
#include "miteruby/can_overflow.c"
#include "miteruby/allocator.c"
#include "miteruby/compressed_deltas.c"
#include "miteruby/raw_events_queue.c"
#include "miteruby/raw_events_queue_marking.c"
#include "miteruby/sample_event.c"
#include "miteruby/stack_dedup.c"
#include "miteruby/consumer.c"

// nanopb settings tweaks need to come before the first nanopb include, including serializer.c otherwise they wouldn't be applied correctly
#undef PB_ENABLE_MALLOC  // The profiler owns all allocations and only writes to memory buffers.
#define PB_BUFFER_ONLY 1 // The profiler only writes to memory buffers.
#include "miteruby/pprof/pb_common.c"
#include "miteruby/pprof/pb_encode.c"
#include "miteruby/pprof/pprof_fragments.pb.c"

#include "miteruby/pprof/zstd.c" // Needs to come before serializer.c (serializer uses definitions from this file)

#include "miteruby/serializer.c"
