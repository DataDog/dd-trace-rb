#undef PB_ENABLE_MALLOC  // For pb.h, before any header can include it
#define PB_BUFFER_ONLY 1 // For pb.h, before any header can include it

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

#include "miteruby/pprof/pb_common.c"
#include "miteruby/pprof/pb_encode.c"

#ifdef __clang__
  #pragma clang diagnostic push
  #if __has_warning("-Wtentative-definition-compat")
    #pragma clang diagnostic ignored "-Wtentative-definition-compat"
  #endif
#endif
#include "miteruby/pprof/pprof_fragments.pb.c"
#ifdef __clang__
  #pragma clang diagnostic pop
#endif

#ifdef __clang__
  #pragma clang diagnostic push
  #pragma clang diagnostic ignored "-Wcomma"
  #pragma clang diagnostic ignored "-Wcovered-switch-default"
  #if __has_warning("-Wlifetime-safety-intra-tu-suggestions")
    #pragma clang diagnostic ignored "-Wlifetime-safety-intra-tu-suggestions"
  #endif
  #pragma clang diagnostic ignored "-Wsign-conversion"
  #pragma clang diagnostic ignored "-Wswitch-default"
  #pragma clang diagnostic ignored "-Wused-but-marked-unused"
#endif
#include "miteruby/pprof/zstd.c" // Needs to come before serializer.c (serializer uses definitions from this file)
#ifdef __clang__
  #pragma clang diagnostic pop
#endif

#include "miteruby/serializer.c"

_Static_assert(
  _Generic(((pb_ostream_t *) 0)->callback, const int *: 1, default: 0),
  "nanopb did not correctly pickup PB_BUFFER_ONLY=1"
);
