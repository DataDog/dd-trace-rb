#pragma once

// Each C test is built as a Ruby extension (see native_c_tests_spec.rb): requiring it runs this function.
#define C_TEST_MAIN(name) __attribute__((visibility("default"))) void Init_##name(void)

#include <errno.h>
#include <sys/types.h>
#include <sys/wait.h>

// After ruby_init, Ruby's signal handlers can interrupt waitpid with EINTR when the child exits.
static inline pid_t waitpid_retrying(pid_t pid, int *status) {
  pid_t result;
  do {
    result = waitpid(pid, status, 0);
  } while (result == -1 && errno == EINTR);
  return result;
}
