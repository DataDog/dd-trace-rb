#pragma once

#define MITERUBY_INTERNAL static
#undef PB_ENABLE_MALLOC
#define PB_BUFFER_ONLY 1
#include "../../../ext/datadog_profiling_native_extension/miteruby/pprof/pb_common.c"
#include "../../../ext/datadog_profiling_native_extension/miteruby/pprof/pb_encode.c"
#include "../../../ext/datadog_profiling_native_extension/miteruby/can_overflow.c"
#include "../../../ext/datadog_profiling_native_extension/miteruby/allocator.c"
#include "../../../ext/datadog_profiling_native_extension/miteruby/compressed_deltas.c"
#include "../../../ext/datadog_profiling_native_extension/miteruby/raw_events_queue.c"
#include "../../../ext/datadog_profiling_native_extension/miteruby/sample_event.c"
