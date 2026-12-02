#pragma once

#include <stdbool.h>
#include <stdarg.h>
#include "datadog_ruby_common.h"

// Public since Ruby 4.0 (https://bugs.ruby-lang.org/issues/20877); older Rubies export it without a header declaration.
// Be careful about using this in the profiler; see notes on is_current_thread_in_main_ractor_and_holding_the_gvl().
int ruby_thread_has_gvl_p(void);

// Initialize internal data needed by some ruby helpers. Should be called during start, before any actual
// usage of ruby helpers.
void ruby_helpers_init(void);

// Use this for methods registered with arity -1. Ruby accepts VALUE *argv or const VALUE *argv
// and uses a transparent union to describe both. Clang's strict check warns on either signature.
static inline void ddtrace_define_singleton_vararg(VALUE receiver, const char *name, VALUE (*method)(int, VALUE *, VALUE), int arity) {
  if (arity != -1) rb_raise(rb_eArgError, "Expected arity -1 for %s, got %d", name, arity);

  #ifdef __clang__
    #pragma clang diagnostic push
    #if __has_warning("-Wincompatible-function-pointer-types-strict")
      #pragma clang diagnostic ignored "-Wincompatible-function-pointer-types-strict"
    #endif
  #endif
  rb_define_singleton_method(receiver, name, method, -1);
  #ifdef __clang__
    #pragma clang diagnostic pop
  #endif
}

// Ruby's rb_scan_args macro casts its format string to char *.
#define ddtrace_rb_scan_args(...) __extension__ ({ \
  _Pragma("GCC diagnostic push") \
  _Pragma("GCC diagnostic ignored \"-Wcast-qual\"") \
  rb_scan_args(__VA_ARGS__); \
  _Pragma("GCC diagnostic pop") \
})

// Processes any pending interruptions, including exceptions to be raised.
// If there's an exception to be raised, it raises it. In that case, this function does not return.
static inline VALUE process_pending_interruptions(DDTRACE_UNUSED VALUE _) {
  rb_thread_check_ints();
  return Qnil;
}

// Calls process_pending_interruptions BUT "rescues" any exceptions to be raised, returning them instead as
// a non-zero `pending_exception`.
//
// Thus, if there's a non-zero `pending_exception`, the caller MUST call `rb_jump_tag(pending_exception)` after any
// needed clean-ups.
//
// Usage example:
//
// ```c
// foo = ruby_xcalloc(...);
// pending_exception = check_if_pending_exception();
// if (pending_exception) {
//   ruby_xfree(foo);
//   rb_jump_tag(pending_exception); // Re-raises exception
// }
// ```
__attribute__((warn_unused_result))
static inline int check_if_pending_exception(void) {
  int pending_exception;
  rb_protect(process_pending_interruptions, Qnil, &pending_exception);
  return pending_exception;
}

#define VALUE_COUNT(array) (sizeof(array) / sizeof(VALUE))

#ifdef NO_RB_HASH_BULK_INSERT
static inline void rb_hash_bulk_insert(long argc, const VALUE *argv, VALUE hash) {
  #ifdef __clang__
    #pragma clang diagnostic push
    #if __has_warning("-Wunsafe-buffer-usage")
      #pragma clang diagnostic ignored "-Wunsafe-buffer-usage"
    #endif
  #endif
  for (long i = 0; i < argc; i += 2) rb_hash_aset(hash, argv[i], argv[i + 1]);
  #ifdef __clang__
    #pragma clang diagnostic pop
  #endif
}
#endif

// Raises a SysErr exception with the formatted string as its message.
// See `raise_error` for details about telemetry messages.
#define raise_syserr(syserr_errno, fmt, ...) \
  private_raise_syserr(syserr_errno, "" fmt, ##__VA_ARGS__)

#define grab_gvl_and_raise(exception_class, fmt, ...) \
  private_grab_gvl_and_raise(exception_class, 0, "" fmt, ##__VA_ARGS__)

NORETURN(
  void private_raise_syserr(int syserr_errno, const char *fmt, ...)
  __attribute__ ((format (printf, 2, 3)))
);

NORETURN(
  void private_grab_gvl_and_raise(VALUE exception_class, int syserr_errno, const char *format_string, ...)
  __attribute__ ((format (printf, 3, 4)))
);



#define ENFORCE_SUCCESS_GVL(expression) ENFORCE_SUCCESS_HELPER(expression, true)
#define ENFORCE_SUCCESS_NO_GVL(expression) ENFORCE_SUCCESS_HELPER(expression, false)

#define ENFORCE_SUCCESS_HELPER(expression, have_gvl) \
  do { \
    int result_syserr_errno = expression; \
    if (RB_UNLIKELY(result_syserr_errno)) private_raise_enforce_syserr(result_syserr_errno, have_gvl, ADD_QUOTES(expression), __FILE__, __LINE__, __func__); \
  } while (0)

#define RUBY_NUM_OR_NIL(val, condition, conv) ((val condition) ? conv(val) : Qnil)
#define RUBY_AVG_OR_NIL(total, count) (((count) == 0) ? Qnil : DBL2NUM((double) (total) / (double) (count)))

// Called by ENFORCE_SUCCESS_HELPER; should not be used directly
NORETURN(void private_raise_enforce_syserr(
  int syserr_errno,
  bool have_gvl,
  const char *expression,
  const char *file,
  int line,
  const char *function_name
));

// Native wrapper to get the approximate/estimated current size of the passed
// object.
size_t ruby_obj_memsize_of(VALUE obj);

// Safely inspect any ruby object. If the object responds to 'inspect',
// return a string with the result of that call. Elsif the object responds to
// 'to_s', return a string with the result of that call. Otherwise, return Qnil.
VALUE ruby_safe_inspect(VALUE obj);

// You probably want ruby_safe_inspect instead; this is a lower-level dependency
// of it, that's being exposed here just to facilitate testing.
const char* safe_object_info(VALUE obj);

bool is_logging_gem_monkey_patch(const char *path);
