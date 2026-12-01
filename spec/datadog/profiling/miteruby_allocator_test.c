#include "allocator.h"

#include <ruby.h>
#undef NDEBUG
#include <assert.h>
#include <errno.h>
#include <inttypes.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <unistd.h>

static int mmap_error, munmap_error;
static _Thread_local size_t mmap_length, munmap_length;
static long sysconf_override;

static long test_sysconf(int name) {
  return sysconf_override != 0 ? sysconf_override : sysconf(name);
}

static void *test_mmap(void *address, size_t length, int prot, int flags, int fd, off_t offset) {
  mmap_length = length;
  if (mmap_error != 0) {
    errno = mmap_error;
    return MAP_FAILED;
  }
  return mmap(address, length, prot, flags, fd, offset);
}

static int test_munmap(void *address, size_t length) {
  munmap_length = length;
  if (munmap_error != 0) {
    errno = munmap_error;
    return -1;
  }
  return munmap(address, length);
}

#define mmap test_mmap
#define sysconf test_sysconf
#define munmap test_munmap
#include "../../../ext/datadog_profiling_native_extension/miteruby/allocator.c"
#undef mmap
#undef munmap
#undef sysconf

#ifdef __linux__
static void test_mapping_name(const char *name, const char *expected_name) {
  miteruby_allocator_alloc_t allocation = miteruby_allocator_alloc(32, name);
  assert(allocation.ptr != NULL);

  FILE *maps = fopen("/proc/self/maps", "r");
  assert(maps != NULL);
  char line[1024];
  int found = 0;
  while (fgets(line, sizeof(line), maps) != NULL) {
    uintptr_t start, end;
    if (sscanf(line, "%" SCNxPTR "-%" SCNxPTR, &start, &end) == 2 &&
        (uintptr_t)allocation.ptr >= start && (uintptr_t)allocation.ptr < end) {
      assert(strstr(line, expected_name) != NULL);
      found = 1;
      break;
    }
  }
  assert(fclose(maps) == 0);
  assert(found);
  miteruby_allocator_free(allocation);
}
#endif

static void test_allocation(size_t size, size_t expected_pages) {
  size_t before = miteruby_allocator_currently_allocated_bytes_stat();
  miteruby_allocator_alloc_t allocation = miteruby_allocator_alloc(size, "test");
  assert(allocation.ptr != NULL);
  assert(mmap_length == size);
  assert(miteruby_allocator_currently_allocated_bytes_stat() == before + expected_pages * system_page_size);
  assert(allocation.size == size);
  assert((uintptr_t)allocation.ptr % (size_t)sysconf(_SC_PAGESIZE) == 0);
  unsigned char *bytes = allocation.ptr;

  for (size_t i = 0; i < size; i++) assert(bytes[i] == 0);
  memset(bytes, 0xa5, size);
  for (size_t i = 0; i < size; i++) assert(bytes[i] == 0xa5);
  uintptr_t mapping_address = (uintptr_t)allocation.ptr;
  miteruby_allocator_free(allocation);
  assert(munmap_length == size);
  assert(miteruby_allocator_currently_allocated_bytes_stat() == before);
  miteruby_allocator_free((miteruby_allocator_alloc_t) {0});
  assert(miteruby_allocator_currently_allocated_bytes_stat() == before);

  unsigned char residency;
  long page_size = sysconf(_SC_PAGESIZE);
  assert(page_size > 0);
  for (size_t offset = 0; offset < size; offset += page_size) {
    errno = 0;
    assert(mincore((void *)(mapping_address + offset), 1, (void *)&residency) == -1);
    assert(errno == ENOMEM);
  }
}

static void test_free_with_enomem(void) {
  size_t before = miteruby_allocator_currently_allocated_bytes_stat();
  miteruby_allocator_alloc_t allocation = miteruby_allocator_alloc(32, "test");
  assert(allocation.ptr != NULL);

  unsigned char *bytes = allocation.ptr;
  bytes[0] = 0x5a;
  munmap_error = ENOMEM;
  miteruby_allocator_free(allocation);
  munmap_error = 0;

  assert(miteruby_allocator_currently_allocated_bytes_stat() == before + system_page_size);
  assert(bytes[0] == 0x5a);
  miteruby_allocator_free(allocation);
  assert(miteruby_allocator_currently_allocated_bytes_stat() == before);
}

static void test_accounting(void) {
  miteruby_allocator_alloc_t first = miteruby_allocator_alloc(17, "test");
  miteruby_allocator_alloc_t second = miteruby_allocator_alloc(1000, "test");
  assert(first.ptr != NULL && second.ptr != NULL);
  assert(first.size == 17);
  assert(second.size == 1000);
  assert(miteruby_allocator_currently_allocated_bytes_stat() == 2 * system_page_size);
  assert(miteruby_allocator_alloc(0, "test").ptr == NULL);
  assert(miteruby_allocator_alloc(SIZE_MAX, "test").ptr == NULL);
  assert(miteruby_allocator_alloc(32, NULL).ptr == NULL);
  miteruby_allocator_free_sized(NULL, SIZE_MAX);
  assert(miteruby_allocator_currently_allocated_bytes_stat() == 2 * system_page_size);
  miteruby_allocator_free_sized(first.ptr, first.size);
  assert(miteruby_allocator_currently_allocated_bytes_stat() == system_page_size);
  miteruby_allocator_free(second);
  assert(miteruby_allocator_currently_allocated_bytes_stat() == 0);
}

typedef struct {
  miteruby_allocator_alloc_t allocations[64];
} thread_allocations;

static void *allocate_in_thread(void *arg) {
  thread_allocations *state = arg;
  for (size_t i = 0; i < 64; i++) {
    state->allocations[i] = miteruby_allocator_alloc(32, "test");
    assert(state->allocations[i].ptr != NULL);
  }
  return NULL;
}

static void *free_in_thread(void *arg) {
  thread_allocations *state = arg;
  for (size_t i = 0; i < 64; i++) {
    miteruby_allocator_free(state->allocations[i]);
  }
  return NULL;
}

static void test_concurrent_accounting(void) {
  pthread_t threads[4];
  thread_allocations states[4];
  for (size_t i = 0; i < 4; i++) assert(pthread_create(&threads[i], NULL, allocate_in_thread, &states[i]) == 0);
  for (size_t i = 0; i < 4; i++) assert(pthread_join(threads[i], NULL) == 0);
  assert(miteruby_allocator_currently_allocated_bytes_stat() == 4 * 64 * system_page_size);
  for (size_t i = 0; i < 4; i++) assert(pthread_create(&threads[i], NULL, free_in_thread, &states[i]) == 0);
  for (size_t i = 0; i < 4; i++) assert(pthread_join(threads[i], NULL) == 0);
  assert(miteruby_allocator_currently_allocated_bytes_stat() == 0);
}

static void free_with_unexpected_errno(void) {
  miteruby_allocator_alloc_t allocation = miteruby_allocator_alloc(32, "test");
  assert(allocation.ptr != NULL);
  munmap_error = EINVAL;
  miteruby_allocator_free(allocation);
}

static void expect_abort(void (*test)(void)) {
  pid_t child = fork();
  assert(child >= 0);
  if (child == 0) {
    test();
    _exit(0);
  }
  int status;
  assert(waitpid(child, &status, 0) == child);
  assert(WIFSIGNALED(status));
  assert(WTERMSIG(status) == SIGABRT);
}

int main(int argc, char **argv) {
  ruby_sysinit(&argc, &argv);
  RUBY_INIT_STACK;
  ruby_init();
  assert(miteruby_allocator_currently_allocated_bytes_stat() == 0);
  struct rlimit core_limit = {0, 0};
  assert(setrlimit(RLIMIT_CORE, &core_limit) == 0);

  long page_size = sysconf(_SC_PAGESIZE);
  assert(page_size > 16);
  assert(system_page_size == (size_t)page_size);
  const struct { size_t size, pages; } allocations[] = {
    {1, 1}, {16, 1}, {32, 1}, {(size_t)page_size - 1, 1},
    {(size_t)page_size, 1}, {(size_t)page_size + 1, 2}, {(size_t)page_size * 3, 3},
  };
  for (size_t i = 0; i < sizeof(allocations) / sizeof(allocations[0]); i++)
    test_allocation(allocations[i].size, allocations[i].pages);

  sysconf_override = -1;
  system_page_size = 4096;
  initialize_system_page_size();
  assert(system_page_size == 4096);
  test_allocation(1, 1);
  sysconf_override = 1024;
  system_page_size = 4096;
  initialize_system_page_size();
  assert(system_page_size == 4096);
  test_allocation(4096, 1);
  test_allocation(4097, 2);
  sysconf_override = 16384;
  system_page_size = 4096;
  initialize_system_page_size();
  assert(system_page_size == 16384);
  test_allocation(16384, 1);
  test_allocation(16385, 2);
  sysconf_override = 0;
  system_page_size = 4096;
  initialize_system_page_size();
  assert(system_page_size == (size_t)page_size);

  errno = 0;
  assert(miteruby_allocator_alloc(0, "test").ptr == NULL);
  assert(errno == EINVAL);
  errno = 0;
  assert(miteruby_allocator_alloc(SIZE_MAX, "test").ptr == NULL);
  assert(errno == EINVAL);
  errno = 0;
  assert(miteruby_allocator_alloc(100 * 1024 * 1024 + 1, "test").ptr == NULL);
  assert(errno == EINVAL);
  miteruby_allocator_free((miteruby_allocator_alloc_t) {0});
  mmap_error = ENOMEM;
  miteruby_allocator_alloc_t failed = miteruby_allocator_alloc(32, "test");
  assert(failed.ptr == NULL && failed.size == 0 && errno == ENOMEM);
  assert(miteruby_allocator_currently_allocated_bytes_stat() == 0);
  mmap_error = 0;

  miteruby_allocator_alloc_t allocation = miteruby_allocator_alloc(100 * 1024 * 1024, "test");
  assert(allocation.ptr != NULL);
  assert(allocation.size == 100 * 1024 * 1024);
  miteruby_allocator_free(allocation);
  assert(miteruby_allocator_currently_allocated_bytes_stat() == 0);

  test_free_with_enomem();
  test_accounting();
  test_concurrent_accounting();

#ifdef __linux__
  test_mapping_name("named_allocation", "[anon:miteruby.named_allocation]");
  char long_name[100];
  memset(long_name, 'a', sizeof(long_name) - 1);
  long_name[sizeof(long_name) - 1] = '\0';
  char expected_name[87];
  snprintf(expected_name, sizeof(expected_name), "[anon:miteruby.%.70s]", long_name);
  test_mapping_name(long_name, expected_name);
#endif

  expect_abort(free_with_unexpected_errno);
  return ruby_cleanup(0);
}
