#include "extconf.h"
#include <limits.h>

// This file exports functions used to access private Ruby VM APIs and internals.
// To do this, it imports a few VM internal (private) headers.
// We rely on the datadog-ruby_core_source gem to get access to private VM headers; see
// https://github.com/DataDog/datadog-ruby_core_source for details.
//
// **Important Note**: Our medium/long-term plan is to stop relying on all private Ruby headers, and instead request and
// contribute upstream changes so that they become official public VM APIs.
//
// In the meanwhile, be very careful when changing things here :)

#include <ruby/defines.h>

// We can't do anything about warnings in VM headers, so we just use this technique to suppress them.
// See https://nelkinda.com/blog/suppress-warnings-in-gcc-and-clang/#d11e364 for details.
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wshadow"
#pragma GCC diagnostic ignored "-Wunused-parameter"
#pragma GCC diagnostic ignored "-Wattributes"
#pragma GCC diagnostic ignored "-Wpragmas"
#pragma GCC diagnostic ignored "-Wexpansion-to-defined"
  #include <vm_core.h>
#pragma GCC diagnostic pop

#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wunused-parameter"
  #include <iseq.h>
  #ifdef HAVE_ZJIT_FRAME
    #include <zjit.h>
  #endif
#pragma GCC diagnostic pop

#ifndef NO_INTERNAL_CLASS_HEADER_INCLUDE
  #pragma GCC diagnostic push
  #pragma GCC diagnostic ignored "-Wunused-parameter"
    #include <internal/class.h>
  #pragma GCC diagnostic pop
#endif

#include <ruby.h>

#ifndef NO_RACTOR_HEADER_INCLUDE
  #pragma GCC diagnostic push
  #pragma GCC diagnostic ignored "-Wunused-parameter"
    #include <ractor_core.h>
  #pragma GCC diagnostic pop
#endif

// This file can't include datadog_ruby_common.h so we replicate this here
#ifdef __GNUC__
  #define DDTRACE_UNUSED  __attribute__((unused))
#else
  #define DDTRACE_UNUSED
#endif

#include "private_vm_api_access.h"

#ifdef HAVE_RUBY_RACTOR_H
  typedef rb_ractor_t gvl_owner_context_t;
#else
  typedef rb_vm_t gvl_owner_context_t;
#endif

static inline const rb_callable_method_entry_t* get_cfunc_method_entry(const rb_control_frame_t *cfp);
static const rb_callable_method_entry_t* safe_vm_frame_method_entry(const rb_control_frame_t *cfp);
static gvl_owner_context_t *get_gvl_owner_context(void);

typedef struct {
  gvl_owner_context_t *main_ractor_gvl_owner_context;
  const rb_data_type_t *thread_data_type;
  const rb_data_type_t *method_data_type;
} private_vm_api_global_t;

// Initialized once on the main ractor with the GVL held, before sampling starts; never rewritten.
// The native context stays at the same address across GC compaction and forks from the main ractor.
static private_vm_api_global_t private_vm_api_global;

void private_vm_api_access_init(void) {
  private_vm_api_global.thread_data_type = RTYPEDDATA_TYPE(rb_thread_current());
  private_vm_api_global.method_data_type = RTYPEDDATA_TYPE(rb_obj_method(rb_cObject, ID2SYM(rb_intern("new"))));
  private_vm_api_global.main_ractor_gvl_owner_context = get_gvl_owner_context();
}

void private_vm_api_access_self_test(void) {
  if (private_vm_api_global.main_ractor_gvl_owner_context != get_gvl_owner_context()) {
    rb_raise(rb_eRuntimeError, "BUG: main_ractor_gvl_owner_context changed unexpectedly");
  }
}

// MRI has a similar rb_thread_ptr() function which we can't call it directly
// because Ruby does not expose the thread_data_type publicly.
// Instead, we have our own version of that function, and we initialize the thread_data_type pointer
// from a known-correct object: the current thread.
//
// Note that beyond returning the rb_thread_struct*, rb_check_typeddata() raises an exception
// if the argument passed in is not actually a `Thread` instance.
static inline rb_thread_t *thread_struct_from_object(VALUE thread) {
  return (rb_thread_t *) rb_check_typeddata(thread, private_vm_api_global.thread_data_type);
}

rb_nativethread_id_t pthread_id_for(VALUE thread) {
  // struct rb_native_thread was introduced in Ruby 3.2: https://github.com/ruby/ruby/pull/5836
  #ifndef NO_RB_NATIVE_THREAD
    struct rb_native_thread* native_thread = thread_struct_from_object(thread)->nt;
    // This can be NULL on Ruby 3.3 with MN threads (RUBY_MN_THREADS=1)
    if (native_thread == NULL) {
      return 0;
    }
    return native_thread->thread_id;
  #else
    return thread_struct_from_object(thread)->thread_id;
  #endif
}

// Combines checking for main ractor and GVL in one check that can be done safely from a signal handler, even
// if the thread is not a Ruby thread or if we're in the middle of GC.
//
// Note that Ruby has `ruby_thread_has_gvl_p`, but unfortunately it can return true in a signal
// handler even when the thread doesn't hold the GVL. It assumes that a thread outside a "blocking region" holds
// the GVL, but the scheduler can also take it away (https://bugs.ruby-lang.org/issues/19172).
//
// This must not touch Ruby objects, since GC compaction may have protected their heap pages.
bool is_current_thread_in_main_ractor_and_holding_the_gvl(void) {
  current_gvl_owner owner = main_ractor_gvl_owner();
  return owner.valid && pthread_equal(pthread_self(), owner.owner);
}

#ifdef HAVE_RUBY_RACTOR_H
static inline rb_ractor_t *ddtrace_get_ractor(void) {
  #ifndef USE_RACTOR_INTERNAL_APIS_DIRECTLY // Ruby >= 3.3
    return thread_struct_from_object(rb_thread_current())->ractor;
  #else
    return GET_RACTOR();
  #endif
}
#endif

static gvl_owner_context_t *get_gvl_owner_context(void) {
  if (!ddtrace_rb_ractor_main_p()) {
    rb_raise(rb_eRuntimeError, "BUG: get_gvl_owner_context must be called from the main ractor");
  }

  #ifdef HAVE_RUBY_RACTOR_H
    return ddtrace_get_ractor();
  #else
    return GET_VM();
  #endif
}

#ifndef NO_GVL_OWNER // Ruby < 2.6 doesn't have the owner/running field
// NOTE: Reading the owner in this is a racy read, because we're not grabbing the lock that Ruby uses to protect it.
//
// While we could potentially grab this lock, I (@ivoanjo) think we actually don't need it because:
// * In the case where a thread owns the GVL and calls `main_ractor_gvl_owner`, it will always see the correct value. That's
//   because every thread sets itself as the owner when it grabs the GVL and unsets itself at the end.
//   That means that `is_current_thread_in_main_ractor_and_holding_the_gvl` is always accurate.
// * In a case where we observe a different thread, then this may change by the time we do something with this value
//   anyway. So unless we want to prevent the Ruby scheduler from switching threads, we need to deal with races here.
current_gvl_owner main_ractor_gvl_owner(void) {
  if (private_vm_api_global.main_ractor_gvl_owner_context == NULL) return (current_gvl_owner) {.valid = false};

  const rb_thread_t *current_owner =
    #ifndef NO_RB_THREAD_SCHED // Introduced in Ruby 3.2 as a replacement for struct rb_global_vm_lock_struct
      private_vm_api_global.main_ractor_gvl_owner_context->threads.sched.running;
    #elif HAVE_RUBY_RACTOR_H
      private_vm_api_global.main_ractor_gvl_owner_context->threads.gvl.owner;
    #else
      private_vm_api_global.main_ractor_gvl_owner_context->gvl.owner;
    #endif

  if (current_owner == NULL) {
    return (current_gvl_owner) {.valid = false};
  }

  #ifndef NO_RB_NATIVE_THREAD
    struct rb_native_thread* current_owner_native_thread = current_owner->nt;

    // This can be NULL on Ruby 3.3 with MN threads (RUBY_MN_THREADS=1)
    if (current_owner_native_thread == NULL) {
      return (current_gvl_owner) {.valid = false};
    }

    return (current_gvl_owner) {.valid = true, .owner = current_owner_native_thread->thread_id};
  #else
    return (current_gvl_owner) {.valid = true, .owner = current_owner->thread_id};
  #endif
}
#else
current_gvl_owner main_ractor_gvl_owner(void) {
  rb_vm_t *vm = private_vm_api_global.main_ractor_gvl_owner_context;
  if (vm == NULL) return (current_gvl_owner) {.valid = false};

  // BIG Issue: Ruby < 2.6 did not have the owner field. The really nice thing about the owner field is that it's
  // "atomic" -- when a thread sets it, it "declares" two things in a single step
  // * Declaration 1: Someone has the GVL
  // * Declaration 2: That someone is the specific thread
  //
  // Observation 1: On older versions of Ruby, this ownership concept is actually split. Specifically, `gvl.acquired`
  // is a boolean that represents declaration 1 above, and `vm->running_thread` (or `ruby_current_thread`/
  // `ruby_current_execution_context_ptr`) represents declaration 2.
  //
  // Observation 2: In addition, when a thread releases the GVL, it only sets `gvl.acquired` back to 0 **BUT CRUCIALLY
  // DOES NOT CHANGE THE OTHER global variables**.
  //
  // Observation 1+2 above lead to the following possible race:
  // * Thread A grabs the GVL (`gvl.acquired == 1`)
  // * Thread A sets `running_thread` (`gvl.acquired == 1` + `running_thread == Thread A`)
  // * Thread A releases the GVL (`gvl.acquired == 0` + `running_thread == Thread A`)
  // * Thread B grabs the GVL (`gvl.acquired == 1` + `running_thread == Thread A`)
  // * Thread A calls main_ractor_gvl_owner. Due to the current state (`gvl.acquired == 1` + `running_thread == Thread A`), this
  //   function returns an incorrect result.
  // * Thread B finally sets `running_thread` (`gvl.acquired == 1` + `running_thread == Thread B`)
  //
  // This is especially problematic because we use `main_ractor_gvl_owner` to implement `is_current_thread_in_main_ractor_and_holding_the_gvl` which
  // is called in a signal handler to decide "is it safe for me to call `rb_postponed_job_register_one` or not".
  // (See constraints in `collectors_cpu_and_wall_time_worker.c` comments for why).
  //
  // Thus an incorrect `is_current_thread_in_main_ractor_and_holding_the_gvl` result may lead to issues inside `rb_postponed_job_register_one`.
  //
  // For this reason we default to use the "no signals workaround" on Ruby 2.5 by default, and we print a
  // warning when customers force-enable it.
  bool gvl_acquired = vm->gvl.acquired != 0;
  rb_thread_t *current_owner = vm->running_thread;

  if (!gvl_acquired || current_owner == NULL) {
    return (current_gvl_owner) {.valid = false};
  }

  return (current_gvl_owner) {.valid = true, .owner = current_owner->thread_id};
}
#endif // NO_GVL_OWNER

uint64_t native_thread_id_for(VALUE thread) {
  // Ruby 3.1+ exposes the Linux thread ID returned by gettid() and shown in /proc.
  #if !defined(NO_THREAD_TID) && defined(__linux__)
    #ifndef NO_RB_NATIVE_THREAD
      struct rb_native_thread* native_thread = thread_struct_from_object(thread)->nt;
      if (native_thread == NULL) {
        return 0;
      }
      int tid = native_thread->tid;
    #else
      int tid = thread_struct_from_object(thread)->tid;
    #endif
    return tid > 0 ? (uint64_t) tid : 0;
  #else
    rb_nativethread_id_t pthread_id = pthread_id_for(thread);

    #ifdef __APPLE__
      uint64_t result;
      // On macOS, this gives us the same identifier that shows up in activity monitor
      int error = pthread_threadid_np(pthread_id, &result);
      if (error) {
        rb_syserr_fail(error, "Unexpected failure in pthread_threadid_np");
      }
      return result;
    #else
      // Fallback, when we have nothing better (e.g. on Ruby < 3.1 on Linux)
      // @ivoanjo: In the future we may want to explore some potential hacks to get the actual tid on linux
      // (e.g. https://stackoverflow.com/questions/558469/how-do-i-get-a-thread-id-from-an-arbitrary-pthread-t )
      return (uint64_t) pthread_id;
    #endif
  #endif
}

// Tries to match rb_thread_list() but that method isn't accessible to extensions
void ddtrace_thread_list(VALUE result_array) {
  rb_thread_t *thread = NULL;

  // Ruby 3 Safety: Our implementation is inspired by `rb_ractor_thread_list` BUT that method wraps the operations below
  // with `RACTOR_LOCK` and `RACTOR_UNLOCK`.
  //
  // This initially made me believe that one MUST grab the ractor lock (which is different from the ractor-scoped Global
  // VM Lock) in able to iterate the `threads.set`. This turned out not to be the case: upon further study of the VM
  // codebase in 3.2-master, 3.1 and 3.0, there's quite a few places where `threads.set` is accessed without grabbing
  // the ractor lock: `ractor_mark` (ractor.c), `thgroup_list` (thread.c), `rb_check_deadlock` (thread.c), etc.
  //
  // I suspect the design in `rb_ractor_thread_list` may be done that way to perhaps in the future expose it to be
  // called from a different Ractor, but I'm not sure...
  #ifdef __clang__
    #pragma clang diagnostic push
    // Ruby's list iterator uses typeof when the compiler supports it. That's a GNU extension
    // in C11, and we build the profiler with -std=gnu11, so it's fine here.
    #pragma clang diagnostic ignored "-Wlanguage-extension-token"
  #endif
  #ifdef HAVE_RUBY_RACTOR_H
    // Ruby 3.0 and 3.1 still use list_for_each.
    #ifndef ccan_list_for_each
      #define ccan_list_for_each list_for_each
    #endif

    rb_ractor_t *current_ractor = ddtrace_get_ractor();
    ccan_list_for_each(&current_ractor->threads.set, thread, lt_node)
  #else
    rb_vm_t *vm = GET_VM();
    list_for_each(&vm->living_threads, thread, vmlt_node)
  #endif
  #ifdef __clang__
    #pragma clang diagnostic pop
  #endif
    {
      enum rb_thread_status status = thread->status;
      if (status == THREAD_RUNNABLE || status == THREAD_STOPPED || status == THREAD_STOPPED_FOREVER) {
        rb_ary_push(result_array, thread->self);
      }
    }
}

bool is_thread_alive(VALUE thread) {
  return thread_struct_from_object(thread)->status != THREAD_KILLED;
}

VALUE thread_name_for(VALUE thread) {
  return thread_struct_from_object(thread)->name;
}

#ifdef ROOT_FIBER_REQUIRES_SWITCH
  static VALUE noop_fiber_body(
    DDTRACE_UNUSED VALUE _yielded_arg,
    DDTRACE_UNUSED VALUE _callback_arg,
    DDTRACE_UNUSED int _argc,
    DDTRACE_UNUSED const VALUE *_argv,
    DDTRACE_UNUSED VALUE _blockarg
  ) {
    return Qnil;
  }
#endif

// This test validates the layout of the rb_thread_t structure. Because the fields we check are near the end of
// the structure, if somehow we can't read the values we set, this probably means we're getting the structure wrong
// and we should stop immediately (this includes covering the use of `stat_insn_usage` on Ruby <= 3.2).
//
// One example where this happens is in patches such as
// https://github.com/gitlabhq/omnibus-gitlab/blob/master/config/patches/ruby/thread-memory-allocations-3.2.patch
// that add items to the structure and thus shift its fields from where we expect.
static VALUE self_test_thread_struct_in_thread(DDTRACE_UNUSED void *unused) {
  VALUE thread = rb_thread_current();
  rb_thread_t *thread_struct = thread_struct_from_object(thread);

  // Check the size of the rb_thread_t struct first, when possible, to avoid out-of-bounds field reads if the runtime
  // rb_thread_t is smaller than we expect. For a new thread with `th->root_fiber` set + no thread-local keys,
  // we expect the reported size to be exactly the same as `rb_thread_t`.

  // Ruby's thread_memsize() includes the VM stack if `th->root_fiber` is NULL, and we want to avoid that to compare the sizes.
  // On Ruby < 4.1, rb_fiber_current() is enough as it sets `th->root_fiber` to the root Fiber.
  // Since 4.1 (https://github.com/ruby/ruby/commit/eaa83e505f) only a fiber switch sets that field, so we resume a new fiber to set the field.
  // TODO for 4.1.0: we can remove this whole new Fiber and resume thanks to https://github.com/ruby/ruby/pull/20847.
  #ifdef ROOT_FIBER_REQUIRES_SWITCH
    VALUE noop_fiber = rb_fiber_new(noop_fiber_body, Qnil);
    rb_fiber_resume(noop_fiber, 0, NULL);
    RB_GC_GUARD(noop_fiber);
  #endif
  VALUE fiber = rb_fiber_current();

  if (RARRAY_LEN(rb_funcall(thread, rb_intern("keys"), 0)) == 0) {
    size_t actual_size = private_vm_api_global.thread_data_type->function.dsize(thread_struct);
    if (actual_size != sizeof(rb_thread_t)) {
      return rb_sprintf("size mismatch (Ruby reports %zu bytes, profiler expects %zu)", actual_size, sizeof(rb_thread_t));
    }
  }

  if (thread_struct->root_fiber != DATA_PTR(fiber)) {
    return rb_str_new_cstr("root_fiber does not match the current fiber");
  }

  // Are we reading the name from the right place?
  VALUE name = rb_obj_freeze(rb_str_new_cstr("dd-prof-test"));
  rb_funcall(thread, rb_intern("name="), 1, name);
  // We check for rb_method_basic_definition_p to avoid the issue in https://github.com/DataDog/dd-trace-rb/issues/6582:
  // If `Thread#name` gets redefined, we fall back to the next steps, rather than failing the self-test.
  // (This means we don't block users of the `semantic_logger` gem from profiling)
  if (thread_struct->name != name && rb_method_basic_definition_p(rb_cThread, rb_intern("name"))) {
    return rb_str_new_cstr("name does not match the assigned name");
  }

  #ifdef HAVE_RB_EXT_RACTOR_SAFE
    bool original_ractor_safe = thread_struct->ext_config.ractor_safe;
    rb_ext_ractor_safe(!original_ractor_safe);
    if (thread_struct->ext_config.ractor_safe != !original_ractor_safe) {
      return rb_str_new_cstr("ext_config.ractor_safe did not change after toggling it");
    }
    rb_ext_ractor_safe(original_ractor_safe);
    if (thread_struct->ext_config.ractor_safe != original_ractor_safe) {
      return rb_str_new_cstr("ext_config.ractor_safe did not match after restoring it");
    }
  #endif

  return Qnil;
}

void self_test_thread_struct(void) {
  // We do this in a separate thread to isolate any of the changes we make
  VALUE error = rb_funcall(rb_thread_create(self_test_thread_struct_in_thread, NULL), rb_intern("value"), 0);

  if (!NIL_P(error)) rb_raise(rb_eRuntimeError, "rb_thread_t self-test failed: %"PRIsVALUE, error);
}

// -----------------------------------------------------------------------------
// The sources below are modified versions of code extracted from the Ruby project.
// Each function is annotated with its origin, why we imported it, and the changes made.
//
// The Ruby project copyright and license follow:
// -----------------------------------------------------------------------------
// Copyright (C) 1993-2013 Yukihiro Matsumoto. All rights reserved.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions
// are met:
// 1. Redistributions of source code must retain the above copyright
//    notice, this list of conditions and the following disclaimer.
// 2. Redistributions in binary form must reproduce the above copyright
//    notice, this list of conditions and the following disclaimer in the
//    documentation and/or other materials provided with the distribution.
//
// THIS SOFTWARE IS PROVIDED BY THE AUTHOR AND CONTRIBUTORS ``AS IS'' AND
// ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
// IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
// ARE DISCLAIMED.  IN NO EVENT SHALL THE AUTHOR OR CONTRIBUTORS BE LIABLE
// FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
// DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS
// OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
// HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT
// LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY
// OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF
// SUCH DAMAGE.

// Taken from upstream vm_core.h at commit 5f10bd634fb6ae8f74a4ea730176233b0ca96954 (March 2022, Ruby 3.2 trunk)
// Copyright (C) 2004-2007 Koichi Sasada
// to support our custom rb_profile_frames (see below)
// Modifications: None
#define ISEQ_BODY(iseq) ((iseq)->body)

#ifdef NO_ISEQ_HELPERS
  #define ISEQ_LOCAL(iseq) (ISEQ_BODY(iseq)->local_iseq)
  #define ISEQ_PARENT(iseq) (ISEQ_BODY(iseq)->parent_iseq)
  #define iseq_body_iseq_size(body) ((body)->iseq_size)
#endif

// Ruby's rb_iseq_line_no does no input checking so we do it here just-in-case
uint32_t safe_rb_iseq_line_no(const rb_iseq_t *iseq, size_t pos) {
  if (RB_UNLIKELY(iseq == NULL || pos >= iseq_body_iseq_size(ISEQ_BODY(iseq)))) return 0;

  // Ruby is a bit weird with line numbers. As of Ruby 4.0, it stores line_no as an int,
  // and eval("__LINE__", binding, "example.rb", -123) gives you -123. But rb_iseq_line_no
  // returns that line as an unsigned int, so negative lines wrap to values above INT_MAX.
  // We report those as line 0 (unknown).
  unsigned int line = rb_iseq_line_no(iseq, pos);
  return line <= INT_MAX ? line : 0;
}

// Taken from upstream vm_backtrace.c at commit 5f10bd634fb6ae8f74a4ea730176233b0ca96954 (March 2022, Ruby 3.2 trunk)
// Copyright (C) 1993-2012 Yukihiro Matsumoto
// to support our custom rb_profile_frames (see below)
// Modifications:
// * Validate iseq and pos before calling `rb_iseq_line_no` as a safety measure (see comment below for details)
// * Empty out pc == NULL branch
//
// `node_id` gets used depending on Ruby VM compilation settings (USE_ISEQ_NODE_ID being defined).
// To avoid getting false "unused argument" warnings in setups where it's not used, we need to do this weird dance
// with diagnostic stuff. See https://nelkinda.com/blog/suppress-warnings-in-gcc-and-clang/#d11e364 for details.
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wunused-parameter"
static inline int
calc_pos(const rb_iseq_t *iseq, const VALUE *pc, uint32_t *lineno, int *node_id) {
  VM_ASSERT(iseq);
  VM_ASSERT(ISEQ_BODY(iseq));
  VM_ASSERT(ISEQ_BODY(iseq)->iseq_encoded);
  if (pc == NULL) {
    rb_bug("calc_pos: pc should never be NULL because for ddtrace_rb_profile_frames iseq && !pc is skipped");
  } else {
    ptrdiff_t n = pc - ISEQ_BODY(iseq)->iseq_encoded;
    VM_ASSERT(n >= 0);

    // In PROF-11475 we spotted a crash when calling `rb_iseq_line_no` from this method.
    // We were only able to reproduce this issue on Ruby 2.6 and 2.7, not 2.5 or the 3.x series (tried 3.0, 3.2 and 3.4).
    // Note that going out of bounds doesn't crash every time, as usual with C we may just read garbage or get lucky.
    //
    // For those problematic Rubies, we observed that when we try to take a sample in the middle of processing the
    // VM `LEAVE` instruction, the value of `n` can violate the documented assumptions above and be
    // `n > iseq_body_iseq_size(ISEQ_BODY(iseq))`.
    //
    // To work around this and any other potential issues, we validate here that the bytecode position is sane.
    if (RB_UNLIKELY(n < 0 || n > iseq_body_iseq_size(ISEQ_BODY(iseq)))) {
      return 0;
    }

    size_t pos = (size_t) n; /* no overflow */
    if (LIKELY(pos)) {
      /* use pos-1 because PC points next instruction at the beginning of instruction */
      pos--;
    } else {
#if VMDEBUG && defined(HAVE_BUILTIN___BUILTIN_TRAP)
      /* SDR() is not possible; that causes infinite loop. */
      rb_print_backtrace();
      __builtin_trap();
#endif
    }

    if (lineno) {
      *lineno = safe_rb_iseq_line_no(iseq, pos);
    }
#ifdef USE_ISEQ_NODE_ID
    if (node_id) {
      *node_id = rb_iseq_node_id(iseq, pos);
    }
#endif
    return 1;
  }
}
#pragma GCC diagnostic pop

// Taken from upstream vm_backtrace.c at commit 5f10bd634fb6ae8f74a4ea730176233b0ca96954 (March 2022, Ruby 3.2 trunk)
// Copyright (C) 1993-2012 Yukihiro Matsumoto
// to support our custom rb_profile_frames (see below)
// Modifications: use the profiler's source line type.
static inline uint32_t
calc_lineno(const rb_iseq_t *iseq, const VALUE *pc) {
  uint32_t lineno;
  if (calc_pos(iseq, pc, &lineno, NULL)) {
    return lineno;
  }
  return 0;
}

// Derived from calc_pos: preserves its bounds validation and PC adjustment, but returns the bytecode position
// so miteruby can defer line lookup. Invalid positions or positions that don't fit in int return -1.
static int profile_frame_bytecode_pos(const rb_iseq_t *iseq, const VALUE *pc) {
  if (iseq == NULL || pc == NULL) {
    rb_bug("profile_frame_bytecode_pos: iseq and pc should never be NULL when called by ddtrace_rb_profile_frames");
  }

  ptrdiff_t pos = pc - ISEQ_BODY(iseq)->iseq_encoded;
  if (pos < 0 || (size_t) pos > iseq_body_iseq_size(ISEQ_BODY(iseq))) return -1;

  if (LIKELY(pos)) {
    pos--;
  }
  return pos <= INT_MAX ? (int) pos : -1;
}

// Taken from upstream vm_backtrace.c at commit 5f10bd634fb6ae8f74a4ea730176233b0ca96954 (March 2022, Ruby 3.2 trunk)
// Copyright (C) 1993-2012 Yukihiro Matsumoto
// Modifications:
// * Renamed rb_profile_frames => ddtrace_rb_profile_frames
// * Add thread argument (this is now upstream, actually!)
// * Add frame_flags.is_ruby_frame argument
// * Removed `if (lines)` tests -- require/assume that like `buff`, `lines` is always specified
// * Skip dummy frame that shows up in main thread
// * Add `end_cfp == NULL` and `end_cfp <= cfp` safety checks. These are used in a bunch of places in
//   `vm_backtrace.c` (`backtrace_each`, `backtrace_size`, `rb_ec_partial_backtrace_object`) but are conspicuously
//   absent from `rb_profile_frames`. Oversight?
// * Skip frames where `cfp->iseq && !cfp->pc`. These seem to be internal and are skipped by `backtrace_each` in
//   `vm_backtrace.c`.
// * Check thread status and do not sample if thread has been killed.
// * Match Ruby reference stack trace APIs that use the iseq instead of the callable method entry to get information
//   for iseqs created from calls to `eval` and `instance_eval`. This makes it so that `rb_profile_frame_path` on
//   the `VALUE` returned by rb_profile_frames returns `(eval)` instead of the path of the file where the `eval`
//   was called from.
// * Imported fix from https://github.com/ruby/ruby/pull/7116 to avoid sampling threads that are still being created
// * Imported fix from https://github.com/ruby/ruby/pull/8415 to avoid potential crash when using YJIT.
// * Add frame_flags.same_frame and logic to skip redoing work if the buffer already contains the same data we're collecting
// * Skipped use of rb_callable_method_entry_t (cme) for Ruby frames as it doesn't impact us.
// * Imported fix from https://github.com/ruby/ruby/pull/8280 to keep us closer to upstream
// * Added potential fix for https://github.com/ruby/ruby/pull/13643 (this one is a just-in-case, unclear if it happens
//   for ddtrace)
// * Reversed order of iteration to better enable caching
//
// What is rb_profile_frames?
// `rb_profile_frames` is a Ruby VM debug API added for use by profilers for sampling the stack trace of a Ruby thread.
// Its main other user is the stackprof profiler: https://github.com/tmm1/stackprof .
//
// Why do we need a custom version of rb_profile_frames?
//
// There are a few reasons:
// 1. To backport improved behavior to older Rubies. Prior to Ruby 3.0 (https://github.com/ruby/ruby/pull/3299),
//    rb_profile_frames skipped CFUNC frames, aka frames that are implemented with native code, and thus the resulting
//    stacks were quite incomplete as a big part of the Ruby standard library is implemented with native code.
//
// 2. To extend this function to work with any thread. The upstream rb_profile_frames function only targets the current
//    thread, and to support wall-clock profiling we require sampling other threads. This is only safe because of the
//    Global VM Lock. (We don't yet support sampling Ractors beyond the main one; we'll need to find a way to do it
//    safely first.)
//
// 3. To get more information out of the Ruby VM. The Ruby VM has a lot more information than is exposed through
//    rb_profile_frames, and by making our own copy of this function we can extract more of this information.
//    See for backtracie gem (https://github.com/ivoanjo/backtracie) for an exploration of what can potentially be done.
//
// 4. Because we haven't yet submitted patches to upstream Ruby. As with any changes on the `private_vm_api_access.c`,
//    our medium/long-term plan is to contribute upstream changes and make it so that we don't need any of this
//    on modern Rubies.
//
// 5. To make rb_profile_frames behave more like the Ruby-level reference stack trace APIs (`Thread#backtrace_locations`
//    and friends). We've found quite a few situations where the data from rb_profile_frames and the reference APIs
//    disagree, and quite a few of them seem oversights/bugs (speculation from my part) rather than deliberate
//    decisions.
//
// In miteruby mode:
// * We disable caching (the buffer has no previous state to be used)
// * We do not resolve line numbers (we keep the bytecode index); -1 when it's not valid/shouldn't be used
int ddtrace_rb_profile_frames(VALUE thread, int start, int limit, frame_info *stack_buffer, bool miteruby_mode) {
  int i;
  // Modified from upstream: Instead of using `GET_EC` to collect info from the current thread,
  // support sampling any thread (including the current) passed as an argument
  rb_thread_t *th = thread_struct_from_object(thread);
  const rb_execution_context_t *ec = th->ec;

  // As of this writing, we don't support profiling with MN enabled, and this only happens in that mode, but as we
  // probably want to experiment with it in the future, I've decided to import https://github.com/ruby/ruby/pull/9310
  // here.
  if (ec == NULL) {
    return 0;
  }

  // Avoid sampling dead threads
  if (th->status == THREAD_KILLED) {
    return 0;
  }

  const rb_control_frame_t *cfp = ec->cfp;

  // This happens on newly-created threads (we even had a flaky test because of it)
  if (cfp == NULL) {
    return PLACEHOLDER_STACK_IN_NATIVE_CODE;
  }

  // I suspect this won't happen for ddtrace, but just-in-case we've imported a potential fix for
  // https://github.com/ruby/ruby/pull/13643 by assuming that these can be NULL/zero with the cfp being non-NULL yet.
  if (ec->vm_stack == NULL || ec->vm_stack_size == 0) {
    return 0;
  }

  const rb_control_frame_t *end_cfp = RUBY_VM_END_CONTROL_FRAME(ec);
  #ifndef NO_JIT_RETURN
    const rb_control_frame_t *top = cfp;
  #endif
  const rb_callable_method_entry_t *cme;

  // `vm_backtrace.c` includes this check in several methods. This happens on newly-created threads, and may
  // also (not entirely sure) happen on dead threads
  if (end_cfp == NULL) {
    return PLACEHOLDER_STACK_IN_NATIVE_CODE;
  }

  // Fix: Skip dummy frame that shows up in main thread.
  //
  // According to a comment in `backtrace_each` (`vm_backtrace.c`), there's two dummy frames that we should ignore
  // at the base of every thread's stack.
  // (see https://github.com/ruby/ruby/blob/4bd38e8120f2fdfdd47a34211720e048502377f1/vm_backtrace.c#L890-L914 )
  //
  // One is being pointed to by `RUBY_VM_END_CONTROL_FRAME(ec)`, and so we need to advance to the next one, and
  // reaching it will be used as a condition to break out of the loop below.
  //
  // Note that in `backtrace_each` there's two calls to `RUBY_VM_NEXT_CONTROL_FRAME`, but the loop bounds there
  // are computed in a different way, so the two calls really are equivalent to one here.
  end_cfp = RUBY_VM_NEXT_CONTROL_FRAME(end_cfp);

  // See comment on `record_placeholder_stack_in_native_code` for a full explanation of what this means (and why we don't just return 0)
  if (end_cfp <= cfp) {
    return PLACEHOLDER_STACK_IN_NATIVE_CODE;
  }

  // This is the position just after the top of the stack -- e.g. where a new frame pushed on the stack would end up.
  const rb_control_frame_t *top_sentinel = RUBY_VM_NEXT_CONTROL_FRAME(cfp);

  // We iterate the stack from bottom (beginning of thread) to the top (currently-active frame). This is different
  // from upstream rb_profile_frames, but actually matches what `backtrace_each` does (yes, different Ruby VM APIs
  // iterate in different directions).
  // We do this to better take advantage of the `same_frame` caching mechanism: By starting from the bottom of the
  // stack towards the top, we can usually keep most of the stack intact when the code is only going up and down
  // a few methods at the top. Before this change, the cache was really only useful if between samples the app had
  // not moved from the current stack, as adding or removing one frame would invalidate the existing cache (because
  // every position would shift).
  cfp = RUBY_VM_NEXT_CONTROL_FRAME(end_cfp);

  for (i=0; i<limit && cfp != top_sentinel; cfp = RUBY_VM_NEXT_CONTROL_FRAME(cfp)) {
    frame_info *frame = &stack_buffer[i];
    const VALUE *pc = cfp->pc;
    #ifdef HAVE_ZJIT_FRAME
      const rb_iseq_t *iseq = cfp->_iseq;
    #else
      const rb_iseq_t *iseq = cfp->iseq;
    #endif

    #if defined(HAVE_ZJIT_FRAME) && USE_ZJIT
      // Based on CFP_ZJIT_FRAME, which we currently can't use directly.
      if (CFP_ZJIT_FRAME_P(cfp)) {
        if ((VALUE)cfp->jit_return == ZJIT_JIT_RETURN_C_FRAME) {
          // ZJIT uses this sentinel for C method frames, which have no Ruby ISEQ or bytecode PC.
          // Set both to NULL explicitly because ZJIT leaves those fields untouched, so they may contain stale data.
          iseq = NULL;
          pc = NULL;
        } else {
          const zjit_jit_frame_t *jit_frame = (const zjit_jit_frame_t *)((VALUE *)cfp->jit_return)[-1];
          iseq = jit_frame->iseq;
          pc = jit_frame->pc;
        }
      }
    #endif

    #ifndef NO_T_MOVED
      if (iseq && RB_TYPE_P((VALUE) iseq, T_MOVED)) {
        // The profiler is not supposed to sample during GC compaction, so T_MOVED is not expected here.
        // Yet, crash tracking also uses this walker and may run at any time. For now, we choose to skip these frames.
        continue;
      }
    #endif

    if (iseq && !pc) {
      // Fix: Do nothing -- this frame should not be used
      //
      // rb_profile_frames does not do this check, but `backtrace_each` (`vm_backtrace.c`) does. This frame is not
      // exposed by the Ruby backtrace APIs and for now we want to match its behavior 1:1
    } else if (cfp->ep == NULL) {
      // Do nothing -- this frame should not be used
      //
      // We're not sure this can ever happen, but we've seen a crash inside `VM_FRAME_RUBYFRAME_P` below (which
      // dereferences `cfp->ep`), so "just in case" we're adding this extra sanity check to avoid crashing on a
      // NULL `ep`.
    } else if (VM_FRAME_RUBYFRAME_P(cfp)) {
      if (start > 0) {
        start--;
        continue;
      }

      cme = safe_vm_frame_method_entry(cfp);

      // Upstream (Ruby 4.0) does:
      // if (cme && cme->def->type == VM_METHOD_TYPE_ISEQ) {
      //   buff[i] = (VALUE)cme;
      // } else {
      //   buff[i] = (VALUE)cfp->iseq;
      // }
      // We get both the iseq and CME because we need both to format like Ruby backtraces

      frame->same_frame =
        !miteruby_mode &&
        frame->is_ruby_frame &&
        frame->as.ruby_frame.iseq == iseq &&
        frame->as.ruby_frame.caching_pc == pc &&
        frame->cme == cme;

      if (frame->same_frame) { // Nothing to do, buffer already contains this frame
        i++;
        continue;
      }

      frame->as.ruby_frame.iseq = iseq;
      frame->as.ruby_frame.caching_pc = pc;
      frame->cme = cme;
      frame->cached_name_len = 0;

      // The topmost frame may not have an updated PC because the JIT
      // may not have set one.  The JIT compiler will update the PC
      // before entering a new function (so that `caller` will work),
      // so only the topmost frame could possibly have an out of date PC
      bool unreliable_pc = false;
      #ifndef NO_JIT_RETURN
        unreliable_pc = cfp == top && cfp->jit_return;
      #endif
      if (miteruby_mode) {
        frame->as.ruby_frame.line = unreliable_pc ? -1 : profile_frame_bytecode_pos(iseq, pc);
      } else {
        uint32_t line = unreliable_pc ? 0 : calc_lineno(iseq, pc);
        frame->as.ruby_frame.line = line <= INT_MAX ? (int) line : 0;
      }

      frame->is_ruby_frame = true;
      i++;
    } else {
      cme = get_cfunc_method_entry(cfp);
      if (cme && cme->def->type == VM_METHOD_TYPE_CFUNC) {
        if (start > 0) {
          start--;
          continue;
        }

        frame->same_frame =
          !miteruby_mode &&
          !frame->is_ruby_frame &&
          frame->cme == cme;

        if (frame->same_frame) { // Nothing to do, buffer already contains this frame
          i++;
          continue;
        }

        frame->cme = cme;
        frame->cached_name_len = 0;
        frame->is_ruby_frame = false;
        i++;
      }
    }
  }

  return i;
}

// Taken from upstream include/ruby/backward/2/bool.h at commit 5f10bd634fb6ae8f74a4ea730176233b0ca96954 (March 2022, Ruby 3.2 trunk)
// Copyright (C) Ruby developers <ruby-core@ruby-lang.org>
// to support our custom rb_profile_frames (see above)
// Modifications: None
#ifndef FALSE
  #define FALSE false
#elif FALSE
  #error FALSE must be false
#endif

#ifndef TRUE
  #define TRUE true
#elif ! TRUE
  #error TRUE must be true
#endif

// Taken from upstream vm_insnhelper.c at commit 5f10bd634fb6ae8f74a4ea730176233b0ca96954 (March 2022, Ruby 3.2 trunk)
// Copyright (C) 2007 Koichi Sasada
// to support our custom rb_profile_frames (see above)
// Modifications:
// * Removed debug checks (they were ifdef'd out anyway)
// * Optimized to avoid recursion
static rb_callable_method_entry_t *
check_method_entry(VALUE obj, int can_be_svar) {
  if (obj == Qfalse) {
    return NULL;
  }

  enum imemo_type type = imemo_type(obj);
  if (type == imemo_ment) {
    return (rb_callable_method_entry_t *)obj;
  } else if (can_be_svar && type == imemo_svar) {
    VALUE cref_or_me = ((struct vm_svar *)obj)->cref_or_me;
    if (imemo_type(cref_or_me) == imemo_ment) {
      return (rb_callable_method_entry_t *)cref_or_me;
    }
  }

  return NULL;
}

// Identical to upstream rb_vm_frame_method_entry (vm_insnhelper.c) with two additions:
// 1. FIXNUM_P check on ep[FLAGS] before each iteration to detect torn EPs
// 2. NULL check on ep after VM_ENV_PREV_EP
//
// When the profiler's signal handler interrupts vm_make_env_each (vm.c) mid-escape,
// a child frame's SPECVAL can still point to the parent's old stack EP whose flags
// slot has been overwritten with (VALUE)env for GC marking.
static const rb_callable_method_entry_t *
safe_vm_frame_method_entry(const rb_control_frame_t *cfp) {
  const VALUE *ep = cfp->ep;
  rb_callable_method_entry_t *me;

  // Torn-EP check before VM_ENV_LOCAL_P, check_method_entry, and VM_ENV_PREV_EP
  // dereference ep
  while (FIXNUM_P(ep[VM_ENV_DATA_INDEX_FLAGS]) && !VM_ENV_LOCAL_P(ep)) {
    if ((me = check_method_entry(ep[VM_ENV_DATA_INDEX_ME_CREF], FALSE)) != NULL) {
      return me;
    }
    ep = VM_ENV_PREV_EP(ep);
    if (ep == NULL) {
      return NULL;
    }
  }

  // If we exited because of a torn EP (failed FIXNUM_P), bail out
  if (!FIXNUM_P(ep[VM_ENV_DATA_INDEX_FLAGS])) {
    return NULL;
  }

  return check_method_entry(ep[VM_ENV_DATA_INDEX_ME_CREF], TRUE);
}

// Optimized version of rb_vm_frame_method_entry() for cfunc frames.
// Cfunc frames always have VM_ENV_FLAG_LOCAL set, so ep[-2] is the cme directly
// with no EP chain walk needed. The only complication is cfuncs that set $~ or $_
// (e.g. Regexp#match, String#gsub) which replace ep[-2] with an imemo_svar wrapping
// the cme - in that case svar->cref_or_me is always the cme (never a cref).
static inline const rb_callable_method_entry_t *
get_cfunc_method_entry(const rb_control_frame_t *cfp) {
  return check_method_entry(cfp->ep[VM_ENV_DATA_INDEX_ME_CREF], TRUE);
}

#ifndef NO_RACTORS
// This API and definition are exported as a public symbol by the VM BUT the function header is not defined in any public header, so we
// repeat it here to be able to use in our code.
#ifndef USE_RACTOR_INTERNAL_APIS_DIRECTLY
// Disable fast path for detecting multiple Ractors. Unfortunately this symbol is no longer visible on modern Ruby
// versions, so we need to do a bit more work.
struct rb_ractor_struct *ruby_single_main_ractor = NULL;

// Alternative implementation of rb_ractor_main_p_ that avoids relying on non-public symbols
bool rb_ractor_main_p_(void) {
  // We need to get the main ractor in a bit of a roundabout way, since Ruby >= 3.3 hid `GET_VM()`
  return ddtrace_get_ractor() == thread_struct_from_object(rb_thread_current())->vm->ractor.main_ractor;
}
#else
// Directly access Ruby internal fast path for detecting multiple Ractors.
extern struct rb_ractor_struct *ruby_single_main_ractor;

// Ruby 3.0 to 3.2 directly expose this symbol, we just need to tell the compiler it exists.
bool rb_ractor_main_p_(void);
#endif

// Taken from upstream ractor_core.h at commit d9cf0388599a3234b9f3c06ddd006cd59a58ab8b (November 2022, Ruby 3.2 trunk)
// to allow us to ensure that we're always operating on the main ractor (if Ruby has ractors)
// Modifications:
// * None
bool ddtrace_rb_ractor_main_p(void) {
  if (ruby_single_main_ractor) {
    return true;
  } else {
    return rb_ractor_main_p_();
  }
}
#else
// Simplify callers on older Rubies, instead of having them probe if the VM supports Ractors we just tell them that yes
// they're always on the main Ractor
bool ddtrace_rb_ractor_main_p(void) { return true; }
#endif // NO_RACTORS

// This is a tweaked and inlined version of
// threadptr_invoke_proc_location + rb_proc_location + iseq_location .
//
// It's useful to have here because not all of the methods above are accessible to extensions + to avoid the
// array allocation that iseq_location did to contain its return value.
static const rb_iseq_t *maybe_thread_invoke_proc_iseq(VALUE thread_value) {
  rb_thread_t *thread = thread_struct_from_object(thread_value);

  #ifndef NO_THREAD_INVOKE_ARG // Ruby 2.6+
    if (thread->invoke_type != thread_invoke_type_proc) {
      return NULL;
    }

    VALUE proc = thread->invoke_arg.proc.proc;
  #else
    if (thread->first_func || !thread->first_proc) {
      return NULL;
    }

    VALUE proc = thread->first_proc;
  #endif

  const rb_iseq_t *iseq = rb_proc_get_iseq(proc, 0);
  if (iseq == NULL) {
    return NULL;
  }

  rb_iseq_check(iseq);
  return iseq;
}

VALUE invoke_location_for(VALUE thread, uint32_t *line_location) {
  const rb_iseq_t *iseq = maybe_thread_invoke_proc_iseq(thread);

  if (iseq == NULL) {
    return Qnil;
  }

  int first_line = NUM2INT(rb_iseq_first_lineno(iseq));
  *line_location = first_line > 0 ? (uint32_t) first_line : 0;
  return ddtrace_iseq_path(iseq);
}

void self_test_mn_enabled(void) {
  #ifdef NO_MN_THREADS_AVAILABLE
    return;
  #else
    if (ddtrace_get_ractor()->threads.sched.enable_mn_threads == true) {
      rb_raise(rb_eRuntimeError, "Ruby VM is running with RUBY_MN_THREADS=1. This is not yet supported");
    }
  #endif
}

// Safety: This function assumes the object passed in is of the imemo type. But in the worst case, you'll just get
// a string that doesn't make any sense.
#ifndef NO_IMEMO_NAME
const char *imemo_kind(VALUE imemo) {
  return rb_imemo_name(imemo_type(imemo));
}
#else
const char *imemo_kind(__attribute__((unused)) VALUE imemo) {
  return NULL;
}
#endif

int imemo_mask(void) {
  return IMEMO_MASK;
}

// This is used to workaround a VM bug. See "handle_sampling_signal" in "collectors_cpu_and_wall_time_worker" for details.
#ifdef NO_POSTPONED_TRIGGER
void *objspace_ptr_for_gc_finalize_deferred_workaround(void) {
  return GET_VM()->objspace;
}
#endif

#ifndef HAVE_RUBY_THREAD_STORAGE_API
#include "gvl_profiling_helper.h"

// Hack: In Ruby 3.3+ we attach gvl profiling state to Ruby threads using the
// rb_internal_thread_specific_* APIs. These APIs did not exist on Ruby <= 3.2. On Ruby <= 3.2 we instead store the
// needed data inside the `rb_thread_t` structure, specifically in `stat_insn_usage` as a Ruby FIXNUM.
//
// Why `stat_insn_usage`? We needed some per-thread storage, and while looking at the Ruby VM sources I noticed
// that `stat_insn_usage` has been in `rb_thread_t` for a long time, but is not used anywhere in the VM
// code. There's a comment attached to it "/* statistics data for profiler */" but other than marking this
// field for GC, I could not find any place in the VM commit history or on GitHub where this has ever been used.
//
// Thus, since this hack is only for Ruby <= 3.2, which presumably will never see this field either removed or used
// we... kinda take it for our own usage. It's ugly, I know...
//
// 64-bit pointers actually use 48-bit virtual addresses (https://muxup.com/2023q4/storing-data-in-pointers),
// so we are sure the addresses fit in Fixnums.
per_thread_context *get_per_thread_context(VALUE thread) {
  VALUE current_value = thread_struct_from_object(thread)->stat_insn_usage;
  if (!RB_FIXNUM_P(current_value)) return NULL;

  intptr_t address = FIX2LONG(current_value);
  return (per_thread_context *) address;
}

void set_per_thread_context(VALUE thread, per_thread_context *value) {
  if (!RB_FIXABLE((intptr_t) value)) {
    rb_bug("per_thread_context pointer does not fit in a Fixnum: %p", (void *) value);
  }
  thread_struct_from_object(thread)->stat_insn_usage = value ? LONG2FIX((intptr_t) value) : Qfalse;
}
#endif

// Is the VM smack in the middle of raising an exception?
bool is_raised_flag_set(VALUE thread) { return thread_struct_from_object(thread)->ec->raised_flag > 0; }

#ifndef NO_CURRENT_FIBER_FOR
// The following three declarations are all
// taken from upstream cont.c at commit d97884a58be32e829fd03a80cd521f4733d65c79 (February 2025, master branch)
// (See the Ruby project copyright and license above)
// to enable building `current_fiber_for`.
//
// We needed to copy them because they aren't otherwise exposed in any VM APIs or headers.
// @ivoanjo: I manually checked the Ruby 3.1, 3.2, 3.3 and 3.4 branches + master, and the parts we care about in these
// structures have not changed in many years (in fact, last change I spotted was for 2.7).
enum context_type {
  CONTINUATION_CONTEXT = 0,
  FIBER_CONTEXT = 1
};

typedef struct rb_context_struct { // This declaration is incomplete -- only contains up to `self` which is the part we care about
  enum context_type type;
  int argc;
  int kw_splat;
  VALUE self;
} rb_context_t;

struct rb_fiber_struct { // This declaration is incomplete -- only contains the first entry which is the part we care about
  rb_context_t cont;
};

VALUE current_fiber_for(VALUE thread) {
  VALUE self = thread_struct_from_object(thread)->ec->fiber_ptr->cont.self;
  return self == 0 ? Qnil : self;
}

void self_test_current_fiber_for(void) {
  VALUE expected_current_fiber = current_fiber_for(rb_thread_current());
  VALUE actual_current_fiber = rb_fiber_current();

  if (expected_current_fiber == Qnil) {
    // On purpose above we tried reading before calling `rb_fiber_current()` so the fiber may have not existed yet.
    // But now it should be there.
    expected_current_fiber = current_fiber_for(rb_thread_current());
  }

  if (expected_current_fiber != actual_current_fiber) {
    rb_raise(rb_eRuntimeError, "current_fiber_for() self-test failed");
  }
}
#else
NORETURN(VALUE current_fiber_for(DDTRACE_UNUSED VALUE thread));

VALUE current_fiber_for(DDTRACE_UNUSED VALUE thread) { rb_raise(rb_eRuntimeError, "Not implemented for Ruby < 3.1"); }
void self_test_current_fiber_for(void) { } // Nothing to do
#endif

// Variant of functions related to Thread::Backtrace::Location#label in Ruby 4.0
// (location_label(), rb_gen_method_name(), calculate_iseq_label()),
// but formatting using a C buffer instead of allocating Ruby Strings.
// Also, those functions are static functions in vm_backtrace.c so not reusable.
// There is also AFAIK no reasonable way to create a rb_backtrace_location_t from outside that file.

// RCLASS_SINGLETON_P() is only defined on Ruby 3.4+, so we have a copy for older versions
static bool ddtrace_RCLASS_SINGLETON_P(VALUE klass) {
  return RB_TYPE_P(klass, T_CLASS) && FL_TEST_RAW(klass, FL_SINGLETON);
}

static VALUE get_class_attached_object(VALUE klass) {
#ifndef NO_CLASS_ATTACHED_OBJECT
  return rb_class_attached_object(klass);
#else
  return rb_ivar_get(klass, rb_intern("__attached__"));
#endif
}

static bool is_metaclass(VALUE mod, VALUE* attached) {
  if (ddtrace_RCLASS_SINGLETON_P(mod)) {
    VALUE attached_object = get_class_attached_object(mod);
    if (RB_TYPE_P(attached_object, T_CLASS) || RB_TYPE_P(attached_object, T_MODULE)) {
      *attached = attached_object;
      return true;
    }
  }
  return false;
}

VALUE ddtrace_alloc_free_rb_mod_name(VALUE mod) {
// Reading the field is what rb_mod_name() does (MRI: classname()), minus the cross-library call, which shows up in
// profiles as we do this for every frame. See has_permanent_classpath() below for why RCLASS_EXT_PRIME.
#if defined(RCLASS_EXT_PRIME) // 4.0+
  VALUE name = RCLASSEXT_CLASSPATH(RCLASS_EXT_PRIME(mod));
#elif defined(HAVE_PERMANENT_CLASSPATH) // 3.3 - 3.4
  VALUE name = RCLASS_EXT(mod)->classpath;
#elif defined(NO_ALLOC_FREE_MOD_NAME) // 2.6 and older
  VALUE name = rb_attr_get(mod, rb_intern("__classpath__"));
#else // 2.7 - 3.2
  VALUE name = rb_mod_name(mod);
#endif
  // `classpath` is Qfalse, not Qnil, for a module that has no name.
  // While Module#const_set rejects empty strings,
  // an empty String is possible if `rb_const_set(mod, "", val)` was used
  // but that's not understandable so consider those anonymous too.
  if (name == Qfalse || name == Qnil || RSTRING_LEN(name) == 0) {
    return Qnil;
  } else {
    return name;
  }
}

// Ruby 3.3+ has a `permanent_classpath` flag on rb_classext_struct.
// Checking for '#' in the name is equivalent on older Rubies:
// non-permanent names contain '#' from `#<Module:0x...>` or `#<Class:0x...>` prefixes.
static bool has_permanent_classpath(VALUE mod, VALUE mod_name) {
#if defined(RCLASS_EXT_PRIME) // 4.0+
  // We can't actually use RCLASS_PERMANENT_CLASSPATH_P(mod) because that uses
  // RCLASS_EXT_READABLE() which uses rb_current_box(), which is a private symbol:
  // https://github.com/DataDog/dd-trace-rb/issues/6338
  // Instead we use `RCLASS_EXT_PRIME(mod)->permanent_classpath`, which is equivalent for our usage:
  // the two can only differ for boxable (= core) modules with no permanent name, i.e. metaclasses like
  // String.singleton_class, and is_metaclass() already replaced those with the attached module, so we display
  // `String.foo` and not `#<Class:String>#foo`. Same for the name in ddtrace_alloc_free_rb_mod_name().
  (void) mod_name;
  return RCLASS_EXT_PRIME(mod)->permanent_classpath;
#elif defined(HAVE_PERMANENT_CLASSPATH) // 3.3 - 3.4
  (void) mod_name;
  return RCLASS_EXT(mod)->permanent_classpath;
#else // 3.2 and older
  (void) mod;
  size_t name_len = (size_t) RSTRING_LEN(mod_name);
  return memchr(RSTRING_PTR(mod_name), '#', name_len) == NULL;
#endif
}

VALUE ddtrace_permanent_mod_name(VALUE mod) {
  VALUE name = ddtrace_alloc_free_rb_mod_name(mod);

  if (NIL_P(name) || !has_permanent_classpath(mod, name)) {
    return Qnil;
  } else {
    return name;
  }
}

#define ONLY_METHOD_NAME ((ssize_t) -1)
#define BUFFER_OUT_OF_SPACE ((ssize_t) -2)
#define NO_METHOD_NAME ((ssize_t) -3)

static ssize_t rb_gen_method_name(VALUE owner, VALUE method_name, char *buf, size_t buf_size) {
  if (!(RB_TYPE_P(owner, T_CLASS) || RB_TYPE_P(owner, T_MODULE))) {
    return ONLY_METHOD_NAME;
  }

  VALUE mod = owner;
  char separator = '#';
  if (is_metaclass(owner, &mod)) {
    separator = '.';
  }

  VALUE mod_name = ddtrace_permanent_mod_name(mod);

  // Exclude non-permanent names (e.g. `#<Module:0x0123>::Foo`) which break flamegraph aggregation
  // since they contain addresses that differ across processes/runs.
  if (NIL_P(mod_name)) {
    return ONLY_METHOD_NAME;
  }

  size_t mod_name_len = (size_t) RSTRING_LEN(mod_name);
  size_t method_name_len = (size_t) RSTRING_LEN(method_name);
  size_t total = mod_name_len + 1 + method_name_len;
  if (total <= buf_size) {
    memcpy(buf, RSTRING_PTR(mod_name), mod_name_len);
    buf[mod_name_len] = separator;
    memcpy(buf + mod_name_len + 1, RSTRING_PTR(method_name), method_name_len);
    return (ssize_t) total;
  } else {
    return BUFFER_OUT_OF_SPACE;
  }
}

static ssize_t calculate_iseq_label(VALUE owner, const rb_iseq_t *iseq, char *buf, size_t buf_size, bool allow_allocation) {
  #ifdef __clang__
    #pragma clang diagnostic push
    // Let -Wswitch flag new Ruby ISEQ types so we can choose how to label them.
    #pragma clang diagnostic ignored "-Wswitch-default"
  #endif
  switch (ISEQ_BODY(iseq)->type) {
#ifdef NO_ISEQ_TYPE_PLAIN
    case ISEQ_TYPE_DEFINED_GUARD:
#endif
    case ISEQ_TYPE_TOP:
    case ISEQ_TYPE_CLASS:
    case ISEQ_TYPE_MAIN:
      // Just the method name, not `Object#<top (required)>`
      return ONLY_METHOD_NAME;

    case ISEQ_TYPE_METHOD:
      return rb_gen_method_name(owner, ISEQ_BODY(iseq)->location.label, buf, buf_size);

#ifndef NO_ISEQ_TYPE_PLAIN
    case ISEQ_TYPE_PLAIN:
#endif
    case ISEQ_TYPE_BLOCK: {
      // CRuby uses "block in Foo#bar" and ""block (N levels) in Foo#bar" in backtraces.
      // We use "Foo#bar (block)" because it's much faster and looks better in the UI.
      const rb_iseq_t* method_iseq = ISEQ_LOCAL(iseq);

      static const char suffix[] = DDTRACE_BLOCK_SUFFIX;
      size_t suffix_len = sizeof(suffix) - 1;

      // Only use the result if there is enough space for both parts
      if (buf_size < suffix_len) return BUFFER_OUT_OF_SPACE;
      size_t name_capacity = buf_size - suffix_len;
      ssize_t written = calculate_iseq_label(owner, method_iseq, buf, name_capacity, allow_allocation);
      if (written == ONLY_METHOD_NAME) {
        VALUE method_name = ddtrace_location_base_label(NULL, iseq, allow_allocation);
        written = RSTRING_LEN(method_name);
        if ((size_t) written > name_capacity) return BUFFER_OUT_OF_SPACE;
        memcpy(buf, RSTRING_PTR(method_name), (size_t) written);
      } else if (written <= 0) {
        return BUFFER_OUT_OF_SPACE;
      }

      memcpy(buf + written, suffix, suffix_len);
      return written + (ssize_t) suffix_len;
    }

    case ISEQ_TYPE_RESCUE:
    case ISEQ_TYPE_ENSURE:
    case ISEQ_TYPE_EVAL:
      iseq = ISEQ_PARENT(iseq);
      return calculate_iseq_label(owner, iseq, buf, buf_size, allow_allocation);
  }
  #ifdef __clang__
    #pragma clang diagnostic pop
  #endif

  // Upstream: rb_bug("calculate_iseq_label: unreachable");
  return ONLY_METHOD_NAME;
}

// MRI: location_label()
ssize_t ddtrace_location_label(const rb_callable_method_entry_t *cme, const rb_iseq_t *iseq, char *buf, size_t buf_size, bool allow_allocation) {
  // The upstream `location_label` uses `location_cfunc_p` instead of testing `iseq == NULL`, which checks cme->def->type.
  // Between capturing the stack and naming its frames, a refinement can replace cme->def
  // with a VM_METHOD_TYPE_REFINED definition. The captured frame is still a C frame with
  // no ISEQ, so we use its captured frame kind rather than the method entry's current type.
  //
  // Upstream also names internal Ruby methods like C ones:
  //   case VM_METHOD_TYPE_ISEQ:
  //     return is_internal_location(loc->cme->def->body.iseq.iseqptr);
  // but we don't want that behavior.
  if (iseq == NULL) {
    VALUE method_name = rb_id2str(cme->def->original_id);
    if (method_name == Qfalse) {
      return NO_METHOD_NAME;
    }
    return rb_gen_method_name(cme->owner, method_name, buf, buf_size);
  } else {
    VALUE owner = cme ? cme->owner : Qnil;
    return calculate_iseq_label(owner, iseq, buf, buf_size, allow_allocation);
  }
}

// Returns a String or Qfalse (like rb_id2str())
VALUE ddtrace_location_base_label(const rb_callable_method_entry_t *cme, const rb_iseq_t *iseq, bool allow_allocation) {
  // We test `iseq == NULL` and not `location_cfunc_p` for the same reason as `ddtrace_location_label` above
  if (iseq == NULL) {
    return rb_id2str(cme->def->original_id);
  } else {
    return allow_allocation ? rb_iseq_base_label(iseq) : ddtrace_alloc_free_rb_iseq_base_label(iseq);
  }
}

// Always returns a String
VALUE ddtrace_alloc_free_rb_iseq_base_label(const rb_iseq_t *iseq) {
  #ifndef NO_ISEQ_HELPERS
    // If GC collected the block's local root, local_iseq points to rb_iseq_freed_root.
    // Asking it for its own label ("<top (freed)>") avoids allocating a Ruby string to
    // recover the block's original scope (https://github.com/ruby/ruby/pull/20748).
    const rb_iseq_t *local_iseq = ISEQ_LOCAL(iseq);
    if (local_iseq != NULL) iseq = local_iseq;
  #endif
  return rb_iseq_base_label(iseq);
}

// Always returns a String
// See https://github.com/ruby/ruby/blob/75aeb225b8558ff908ea78bf608dfbba09bdc2f9/iseq.c#L564-L565
VALUE ddtrace_iseq_path(const rb_iseq_t *iseq) {
  return rb_iseq_path(iseq);
}

size_t sizeof_rb_iseq_t(void) {
  return sizeof(rb_iseq_t);
}

size_t sizeof_rb_callable_method_entry_t(void) {
  return sizeof(rb_callable_method_entry_t);
}

native_function_pointer ddtrace_cme_cfunc_func(const rb_callable_method_entry_t *cme) {
  return (native_function_pointer) cme->def->body.cfunc.func;
}

// proc.c keeps this layout private; rb_check_typeddata also handles embedded Method data on newer Rubies.
typedef struct {
  VALUE recv;
  VALUE klass;
  VALUE iclass;
  #ifdef HAVE_METHOD_OWNER
    VALUE owner;
  #endif
  const rb_method_entry_t *me;
} ddtrace_method_data;

method_implementation ddtrace_method_implementation(VALUE method) {
  const ddtrace_method_data *data = rb_check_typeddata(method, private_vm_api_global.method_data_type);
  const rb_method_definition_t *def = data->me->def;

  while (def->type == VM_METHOD_TYPE_ALIAS) def = def->body.alias.original_me->def;

  if (def->type == VM_METHOD_TYPE_ISEQ) {
    return (method_implementation) {.iseq = def->body.iseq.iseqptr};
  } else if (def->type == VM_METHOD_TYPE_CFUNC) {
    return (method_implementation) {.cfunc = (native_function_pointer) def->body.cfunc.func};
  }

  return (method_implementation) {0};
}

const char *ddtrace_cme_original_method_name(const rb_callable_method_entry_t *cme) {
  return rb_id2name(cme->def->original_id);
}

// This function is not present in the VM headers, but is a public symbol that can be invoked.
int rb_objspace_internal_object_p(VALUE obj);

bool ddtrace_is_internal_object_p(VALUE obj) {
  if (RB_SPECIAL_CONST_P(obj)) {
    // Ruby special constants are not internal, except Qundef.
    // See enum ruby_special_consts in CRuby.
    return obj == Qundef;
  } else {
    // rb_objspace_internal_object_p() assumes non-immediate, so check that first above
    return rb_objspace_internal_object_p(obj);
  }
}
