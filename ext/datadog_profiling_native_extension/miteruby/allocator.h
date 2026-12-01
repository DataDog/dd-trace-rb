#pragma once

#include <stddef.h>

// The miteruby allocator is used as a replacement for libc malloc (or Ruby APIs) for keeping the miteruby state.
//
// By *avoiding Ruby APIs*, we avoid:
// * Triggering more GC cycles than without the profiler
// * Needing to worry about the safety of triggering GC in the middle of profiler work
//
// By *avoiding libc malloc*, we guarantee that:
// * We can't cause fragmentation with our allocations
// * We can't crash due to incorrect allocator state (looking at you, very suspicious jemalloc crash telemetry)
//
// Finally, we get accurate accounting of the memory we use: they show up independently in /proc/pid/maps and
// even get tagged with the name of the allocation on most Linux setups.

typedef struct {
  void *ptr;
  size_t size;
} miteruby_allocator_alloc_t;

// Returns zero-initialized memory, directly backed by mmap (does not rely on libc malloc).
// The returned pointer is page-aligned.
//
// Allocating memory in this way is slower than malloc, so this is intended for big chunks that
// will back arenas/pools/large buffers and happen **rarely**, not small linked list nodes that
// get allocated/deallocated all the time.
void *miteruby_allocator_alloc_raw(size_t size, const char *name);
// Pass the original allocation base and requested byte count.
void miteruby_allocator_free_sized(void *ptr, size_t size);

static inline miteruby_allocator_alloc_t miteruby_allocator_alloc(size_t size, const char *name) {
  void *ptr = miteruby_allocator_alloc_raw(size, name);
  return (miteruby_allocator_alloc_t) {.ptr = ptr, .size = ptr ? size : 0};
}

static inline void miteruby_allocator_free(miteruby_allocator_alloc_t allocation) {
  miteruby_allocator_free_sized(allocation.ptr, allocation.size);
}

// Returns the total bytes that were allocated from the OS and not yet released with free, for statistics.
//
// Note 1: This is "allocated bytes" and not in-use bytes because memory pages in the range returned by our allocator
//         are only page paged-in lazily by the OS when accessed.
//         Thus for instance on our arrays, as long as we read/write sequentially from the beginning, if we don't
//         fill them, we may never need resident memory backing the whole range.
// Note 2: This is rounded up to page size.
//
// => Thus in practice this value is an upper bound on the resident memory backing the allocator.
size_t miteruby_allocator_currently_allocated_bytes_stat(void);

// Verstable's size helper requires a non-empty bucket array and takes a mutable table pointer.
#define MITERUBY_VERSTABLE_ALLOCATED_BYTES(name) \
  static inline size_t name##_allocated_bytes(name table) { \
    return name##_bucket_count(&table) ? name##_total_alloc_size(&table) : 0; \
  }
