#pragma once

#include <stdbool.h>
#include <stdint.h>

#include <ruby/thread_native.h> // for rb_nativethread_id_t
typedef struct rb_callable_method_entry_struct rb_callable_method_entry_t;
typedef struct rb_iseq_struct rb_iseq_t;

#include "extconf.h"

typedef void (*native_function_pointer)(void);

// Contains the current gvl owner, and a flag to indicate if it is valid
typedef struct {
  bool valid;
  rb_nativethread_id_t owner;
} current_gvl_owner;

// If a sample is kept around for later use, some of its fields need marking. Remember to
// update the marking code in `sampling_buffer_mark` if new fields are added.
// This is very similar to rb_backtrace_location_t (cme, iseq, pc) on purpose:
// we want to show frames like Ruby backtraces,
// not like rb_profile_frame_qualified_method_name() which differs in some cases.
typedef struct {
  const rb_callable_method_entry_t* cme; // Needs marking, kept alive by sampling_buffer
  struct {
    struct {
      const rb_iseq_t* iseq; // Needs marking, kept alive by sampling_buffer
      const void *caching_pc; // For caching validation/invalidation only (does not need marking)
      int line; // In miteruby mode: bytecode position, or -1 if unknown or unrepresentable.
    } ruby_frame;
  } as;
  // Length of the frame name cached for this slot in `sampling_buffer`, or 0 when there's none.
  // ddtrace_rb_profile_frames() clears it when it replaces this frame, so a non-zero length always describes the
  // cme and iseq currently here.
  uint8_t cached_name_len;
  bool is_ruby_frame : 1;
  bool same_frame : 1;
} frame_info;

typedef struct {
  const rb_iseq_t *iseq;
  native_function_pointer cfunc;
} method_implementation;

method_implementation ddtrace_method_implementation(VALUE method);

rb_nativethread_id_t pthread_id_for(VALUE thread);
// Must be called from the main ractor while holding the GVL
void private_vm_api_access_init(void);
void private_vm_api_access_self_test(void);
current_gvl_owner main_ractor_gvl_owner(void);
bool is_current_thread_in_main_ractor_and_holding_the_gvl(void);
uint64_t native_thread_id_for(VALUE thread);
void ddtrace_thread_list(VALUE result_array);
bool is_thread_alive(VALUE thread);
VALUE thread_name_for(VALUE thread);
void self_test_thread_struct(void);

int ddtrace_rb_profile_frames(VALUE thread, int start, int limit, frame_info *stack_buffer, bool miteruby_mode);

size_t sizeof_rb_iseq_t(void);
size_t sizeof_rb_callable_method_entry_t(void);
VALUE ddtrace_alloc_free_rb_iseq_base_label(const rb_iseq_t *iseq);
VALUE ddtrace_iseq_path(const rb_iseq_t *iseq);
uint32_t safe_rb_iseq_line_no(const rb_iseq_t *iseq, size_t pos);

// Returns true if the current thread belongs to the main Ractor or if Ruby has no Ractor support
bool ddtrace_rb_ractor_main_p(void);

// See comment on `record_placeholder_stack_in_native_code` for a full explanation of what this means (and why we don't just return 0)
#define PLACEHOLDER_STACK_IN_NATIVE_CODE -1

// This method provides the file and line of the "invoke location" of a thread (first file:line of the block used to
// start the thread), if any.
// This is what Ruby shows in `Thread#to_s`.
// The file is returned directly, and the line is recorded onto *line_location.
VALUE invoke_location_for(VALUE thread, uint32_t *line_location);

// Check if RUBY_MN_THREADS is enabled (aka main Ractor is not doing 1:1 threads)
void self_test_mn_enabled(void);

// Provides more specific information on what kind an imemo is
const char *imemo_kind(VALUE imemo);

int imemo_mask(void);

#ifdef NO_POSTPONED_TRIGGER
  void *objspace_ptr_for_gc_finalize_deferred_workaround(void);
#endif

#define ENFORCE_THREAD(value) \
  do { \
    if (RB_UNLIKELY(!rb_typeddata_is_kind_of(value, RTYPEDDATA_TYPE(rb_thread_current())))) raise_unexpected_type(value, ADD_QUOTES(value), "Thread", __FILE__, __LINE__, __func__); \
  } while (0)

bool is_raised_flag_set(VALUE thread);

// Can be nil if `rb_fiber_current()` or similar has not been called (gets allocated lazily)
// Only implemented for Ruby 3.1+
VALUE current_fiber_for(VALUE thread);

void self_test_current_fiber_for(void);

// Returns the module name without allocating, or nil if the module is anonymous (i.e., Module#name is nil).
// Never returns an empty String (returns nil instead if it the name would be empty).
// Also consider ddtrace_permanent_mod_name().
//
// Use this instead of rb_class2name() or rb_mod_name() which can trigger allocations
VALUE ddtrace_alloc_free_rb_mod_name(VALUE mod);
// Same as `ddtrace_alloc_free_rb_mod_name` but additionally returns nil (filters out)
// if the module does not have a permanent name (e.g. `#<Module:0x0123>::Foo`).
VALUE ddtrace_permanent_mod_name(VALUE mod);

// Suffix ddtrace_location_label() adds to blocks, e.g. "Foo#bar (block)"
#define DDTRACE_BLOCK_SUFFIX " (block)"

// Ruby 4.1 may allocate to recover a block's original scope after GC.
// Set allow_allocation to true when it's safe to allocate (e.g. in the miteruby serializer).
// The existing profiler should use false.
ssize_t ddtrace_location_label(const rb_callable_method_entry_t *cme, const rb_iseq_t *iseq, char *buf, size_t buf_size, bool allow_allocation);
VALUE ddtrace_location_base_label(const rb_callable_method_entry_t *cme, const rb_iseq_t *iseq, bool allow_allocation);
native_function_pointer ddtrace_cme_cfunc_func(const rb_callable_method_entry_t *cme);
const char *ddtrace_cme_original_method_name(const rb_callable_method_entry_t *cme);

// Returns true for internal objects (like T_IMEMO/T_ICLASS/etc) and "hidden" objects (rb_class_of(obj) == 0)
bool ddtrace_is_internal_object_p(VALUE obj);
