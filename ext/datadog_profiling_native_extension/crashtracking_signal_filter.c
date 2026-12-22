// NOTE: Like crashtracking_runtime_stacks.c, this file is a part of the profiling native extension even though it is
// used by the crashtracker, because on aarch64 it needs the Ruby VM private header access of the profiling extension.
//
// This also means that this functionality depends on the profiling native extension being available and loaded.
#ifndef _GNU_SOURCE
  #define _GNU_SOURCE // Needed for REG_RSP/REG_RBP
#endif
#include "extconf.h"

#if defined(__linux__)

#include <datadog/crashtracker.h>
#include "datadog_ruby_common.h"
#include "private_vm_api_access.h"
#include <signal.h>
#include <ucontext.h>

static enum ddog_crasht_SignalFilterAction signal_filter(int32_t signum, void *sig_info, void *ucontext);

void crashtracking_signal_filter_init(void) {
  if (ddog_crasht_register_signal_filter_callback(signal_filter) != DDOG_CRASHT_CALLBACK_RESULT_OK) {
    raise_error(rb_eRuntimeError, "Failed to register the crash tracker signal filter");
  }
}

#if defined(__x86_64__)
  // Mirrors the x86_64 `check_stack_overflow` in Ruby's signal.c, which is the same from Ruby 2.5 to 4.1.
  static bool ruby_recovers_from_stack_overflow(siginfo_t *info, ucontext_t *context) {
    const uintptr_t page_size = 4096; // Ruby assumes this size too
    uintptr_t fault_page = (uintptr_t) info->si_addr / page_size;
    uintptr_t sp_page = (uintptr_t) context->uc_mcontext.gregs[REG_RSP] / page_size;
    uintptr_t bp_page = (uintptr_t) context->uc_mcontext.gregs[REG_RBP] / page_size;

    // The SP is not decremented yet when a `push` fails, so the fault can be in the page below the SP
    return sp_page == fault_page || sp_page == fault_page + 1 || (sp_page <= fault_page && fault_page <= bp_page);
  }
#elif defined(__aarch64__)
  static bool ruby_recovers_from_stack_overflow(siginfo_t *info, DDTRACE_UNUSED ucontext_t *context) {
    return ruby_recovers_from_stack_overflow_at((uintptr_t) info->si_addr);
  }
#else
  static bool ruby_recovers_from_stack_overflow(DDTRACE_UNUSED siginfo_t *info, DDTRACE_UNUSED ucontext_t *context) {
    return false;
  }
#endif

// Called by libdatadog at the start of its signal handler, before it reports a crash. Must be async-signal-safe.
//
// The crashtracker runs before Ruby's own signal handler, so without this it would report a crash for a native stack
// overflow that Ruby then turns into a SystemStackError, and then stay disarmed for the rest of the process.
//
// The checks are stricter than Ruby's, so that we only skip faults that Ruby recovers from: skipping a real crash
// would lose its report.
static enum ddog_crasht_SignalFilterAction signal_filter(int32_t signum, void *sig_info, void *ucontext) {
  siginfo_t *info = sig_info;

  // Only faults reported by the kernel (Ruby only excludes SI_USER, e.g. `Process.kill("SEGV", pid)`)
  if (signum != SIGSEGV || info->si_code <= 0) return DDOG_CRASHT_SIGNAL_FILTER_ACTION_REPORT_CRASH;
  // Ruby's handler needs a Ruby thread, and calls rb_bug for a stack overflow during GC
  if (!ruby_native_thread_p() || rb_during_gc()) return DDOG_CRASHT_SIGNAL_FILTER_ACTION_REPORT_CRASH;

  if (ruby_recovers_from_stack_overflow(info, ucontext)) {
    // Let Ruby's handler raise the SystemStackError
    return DDOG_CRASHT_SIGNAL_FILTER_ACTION_SKIP_AND_CHAIN;
  }

  return DDOG_CRASHT_SIGNAL_FILTER_ACTION_REPORT_CRASH;
}

#else
// Keep init symbol to satisfy linkage on non linux platforms, but do nothing
void crashtracking_signal_filter_init(void) {}
#endif
