#define _GNU_SOURCE 1
#define MITERUBY_INTERNAL static
#include "../../../ext/datadog_profiling_native_extension/miteruby/can_overflow.c"

#undef NDEBUG
#include <assert.h>
#include "c_test_helpers.h"
#include <pthread.h>
#include <stdint.h>

#define THREAD_STACK_SIZE (512 * 1024)

// Threads can get more stack than requested: macOS gives 524 KiB when asked for 512 KiB.
static size_t current_thread_stack_size(void) {
#if defined(__APPLE__)
  return pthread_get_stacksize_np(pthread_self());
#else
  pthread_attr_t attr;
  size_t size;
  assert(pthread_getattr_np(pthread_self(), &attr) == 0);
  assert(pthread_attr_getstacksize(&attr, &size) == 0);
  assert(pthread_attr_destroy(&attr) == 0);
  return size;
#endif
}

static void *check_guarded_stack(void *unused) {
  (void) unused;
  size_t stack_size = current_thread_stack_size();
  assert(stack_size >= THREAD_STACK_SIZE);
  assert(!miteruby_can_overflow(8 * 1024));
  assert(miteruby_can_overflow(stack_size));
  return NULL;
}

C_TEST_MAIN(miteruby_can_overflow_test) {
  assert(!miteruby_can_overflow(SIZE_MAX));
  if (!miteruby_init_can_overflow()) {
    assert(!miteruby_can_overflow(SIZE_MAX));
    return;
  }
  assert(miteruby_can_overflow(SIZE_MAX));

  pthread_attr_t attr;
  pthread_t thread;
  assert(pthread_attr_init(&attr) == 0);
  assert(pthread_attr_setstacksize(&attr, THREAD_STACK_SIZE) == 0);
  assert(pthread_create(&thread, &attr, check_guarded_stack, NULL) == 0);
  assert(pthread_attr_destroy(&attr) == 0);
  assert(pthread_join(thread, NULL) == 0);
}
