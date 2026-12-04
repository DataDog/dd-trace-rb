#include <ruby.h>
#include <datadog/profiling.h>

#include "collectors_gc_profiling_helper.h"
#include "ruby_helpers.h"

// This helper is used by the Datadog::Profiling::Collectors::ThreadContext to profile garbage collection.
// It's tested through that class' interfaces.
// ---

// Used when retrieving GC information from the VM.
//  All these are symbols, but we don't need to mark them since we ask for them to be interned (and thus live forever)
static VALUE state_sym;
static VALUE marking_sym;
static VALUE sweeping_sym;
static VALUE none_sym;
static VALUE gc_by_sym;
static VALUE newobj_sym;
static VALUE malloc_sym;
static VALUE method_sym;
static VALUE capi_sym;
static VALUE stress_sym;
static VALUE major_by_sym;
static VALUE nofree_sym;
static VALUE oldgen_sym;
static VALUE shady_sym;
static VALUE force_sym;
static VALUE oldmalloc_sym;

static uint8_t major_gc_reason_id(VALUE major_gc_reason);
static uint8_t gc_cause_id(VALUE gc_cause);
static uint8_t gc_type_id(VALUE major_gc_reason, VALUE gc_state);

const ddog_CharSlice gc_profile_strings[GC_PROFILE_STRING_COUNT] = {
  [GC_PROFILE_UNKNOWN] = DDOG_CHARSLICE_C("unknown"),
  [GC_PROFILE_MINOR] = DDOG_CHARSLICE_C("minor"),
  [GC_PROFILE_MAJOR] = DDOG_CHARSLICE_C("major"),
  [GC_PROFILE_MARKING] = DDOG_CHARSLICE_C("major (ongoing, marking)"),
  [GC_PROFILE_SWEEPING] = DDOG_CHARSLICE_C("major (ongoing, sweeping)"),
  [GC_PROFILE_NOFREE] = DDOG_CHARSLICE_C("not enough free slots (NOFREE)"),
  [GC_PROFILE_OLDGEN] = DDOG_CHARSLICE_C("old generation full (OLDGEN)"),
  [GC_PROFILE_SHADY] = DDOG_CHARSLICE_C("too many objects without write barriers (SHADY)"),
  [GC_PROFILE_FORCE] = DDOG_CHARSLICE_C("requested (FORCE)"),
  [GC_PROFILE_OLDMALLOC] = DDOG_CHARSLICE_C("heap bytes allocated threshold (OLDMALLOC)"),
  [GC_PROFILE_NEWOBJ] = DDOG_CHARSLICE_C("object allocation"),
  [GC_PROFILE_MALLOC] = DDOG_CHARSLICE_C("malloc()"),
  [GC_PROFILE_METHOD] = DDOG_CHARSLICE_C("GC.start()"),
  [GC_PROFILE_CAPI] = DDOG_CHARSLICE_C("rb_gc()"),
  [GC_PROFILE_STRESS] = DDOG_CHARSLICE_C("stress"),
};

void gc_profiling_init(void) {
  // This function lazy-interns a few constants, which may trigger allocations. Since we want to call it during GC as
  // well, when allocations are not allowed, we call it once here so that the constants get defined ahead of time.
  rb_gc_latest_gc_info(rb_hash_new());

  // Used to query and look up the results of GC information
  state_sym     = ID2SYM(rb_intern_const("state"));
  marking_sym   = ID2SYM(rb_intern_const("marking"));
  sweeping_sym  = ID2SYM(rb_intern_const("sweeping"));
  none_sym      = ID2SYM(rb_intern_const("none"));
  gc_by_sym     = ID2SYM(rb_intern_const("gc_by"));
  newobj_sym    = ID2SYM(rb_intern_const("newobj"));
  malloc_sym    = ID2SYM(rb_intern_const("malloc"));
  method_sym    = ID2SYM(rb_intern_const("method"));
  capi_sym      = ID2SYM(rb_intern_const("capi"));
  stress_sym    = ID2SYM(rb_intern_const("stress"));
  major_by_sym  = ID2SYM(rb_intern_const("major_by"));
  nofree_sym    = ID2SYM(rb_intern_const("nofree"));
  oldgen_sym    = ID2SYM(rb_intern_const("oldgen"));
  shady_sym     = ID2SYM(rb_intern_const("shady"));
  force_sym     = ID2SYM(rb_intern_const("force"));
  oldmalloc_sym = ID2SYM(rb_intern_const("oldmalloc"));
}

bool gc_profiling_has_major_gc_finished(void) {
  return rb_gc_latest_gc_info(state_sym) == none_sym && rb_gc_latest_gc_info(major_by_sym) != Qnil;
}

gc_profile_metadata gc_profiling_snapshot(void) {
  VALUE major_by = rb_gc_latest_gc_info(major_by_sym);
  VALUE state = rb_gc_latest_gc_info(state_sym);
  return (gc_profile_metadata) {
    .cause = gc_cause_id(rb_gc_latest_gc_info(gc_by_sym)),
    .reason = major_gc_reason_id(major_by),
    .type = gc_type_id(major_by, state),
    .major_finished = major_by != Qnil && state == none_sym,
  };
}

uint8_t gc_profiling_set_metadata(ddog_prof_Label labels[static GC_SAMPLE_MAX_LABELS]) {
  uint8_t label_pos = 0;

  labels[label_pos++] = (ddog_prof_Label) {
    .key = DDOG_CHARSLICE_C("thread id"),
    .str = DDOG_CHARSLICE_C("GC"),
    .num = 0, // This shouldn't be needed but the tracer-2.7 docker image ships a buggy gcc that complains about this
  };

  labels[label_pos++] = (ddog_prof_Label) {
    .key = DDOG_CHARSLICE_C("thread name"),
    .str = DDOG_CHARSLICE_C("Garbage Collection"),
    .num = 0, // Workaround, same as above
  };

  labels[label_pos++] = (ddog_prof_Label) {
    .key = DDOG_CHARSLICE_C("state"),
    .str = DDOG_CHARSLICE_C("had cpu"),
    .num = 0, // Workaround, same as above
  };

  labels[label_pos++] = (ddog_prof_Label) {
    .key = DDOG_CHARSLICE_C("event"),
    .str = DDOG_CHARSLICE_C("gc"),
    .num = 0, // Workaround, same as above
  };

  gc_profile_metadata metadata = gc_profiling_snapshot();
  if (metadata.type != GC_PROFILE_MINOR) {
    labels[label_pos++] = (ddog_prof_Label) {
      .key = DDOG_CHARSLICE_C("gc reason"),
      .str = gc_profile_strings[metadata.reason],
    };
  }

  labels[label_pos++] = (ddog_prof_Label) {
    .key = DDOG_CHARSLICE_C("gc cause"),
    .str = gc_profile_strings[metadata.cause],
  };

  labels[label_pos++] = (ddog_prof_Label) {
    .key = DDOG_CHARSLICE_C("gc type"),
    .str = gc_profile_strings[metadata.type],
  };

  if (label_pos > GC_SAMPLE_MAX_LABELS) {
    raise_error(rb_eRuntimeError, "BUG: gc_profiling_set_metadata unexpected label_pos (%d) > max_label_count (%d)", label_pos, GC_SAMPLE_MAX_LABELS);
  }

  return label_pos;
}

static uint8_t major_gc_reason_id(VALUE major_gc_reason) {
  if (major_gc_reason == nofree_sym   ) return GC_PROFILE_NOFREE;
  if (major_gc_reason == oldgen_sym   ) return GC_PROFILE_OLDGEN;
  if (major_gc_reason == shady_sym    ) return GC_PROFILE_SHADY;
  if (major_gc_reason == force_sym    ) return GC_PROFILE_FORCE;
  if (major_gc_reason == oldmalloc_sym) return GC_PROFILE_OLDMALLOC;
  return GC_PROFILE_UNKNOWN;
}

static uint8_t gc_cause_id(VALUE gc_cause) {
  if (gc_cause == newobj_sym) return GC_PROFILE_NEWOBJ;
  if (gc_cause == malloc_sym) return GC_PROFILE_MALLOC;
  if (gc_cause == method_sym) return GC_PROFILE_METHOD;
  if (gc_cause == capi_sym  ) return GC_PROFILE_CAPI;
  if (gc_cause == stress_sym) return GC_PROFILE_STRESS;
  return GC_PROFILE_UNKNOWN;
}

static uint8_t gc_type_id(VALUE major_gc_reason, VALUE gc_state) {
  if (major_gc_reason != Qnil) {
    if (gc_state == marking_sym ) return GC_PROFILE_MARKING;
    if (gc_state == sweeping_sym) return GC_PROFILE_SWEEPING;
    return GC_PROFILE_MAJOR;
  } else {
    // As we delay flushing events when a minor GC finishes, it's not relevant to include the observed state of the
    // minor GC, as we often won't record a marking -> sweeping -> done cycle, as it happens too quickly.
    return GC_PROFILE_MINOR;
  }
}
