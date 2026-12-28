#include <ruby.h>
#ifdef __GNUC__
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wunused-parameter"
#endif
#include <ruby/encoding.h>
#ifdef __GNUC__
#pragma GCC diagnostic pop
#endif
#include <ruby/thread.h>
#include <limits.h>
#include <stdbool.h>
#include <string.h>
#include <datadog/data-pipeline.h>
#include <datadog/shared-runtime.h>

#include "datadog_ruby_common.h"
#include "helpers.h"
#include "trace_exporter.h"

/* ========================================================================
 * Forward declarations
 * ======================================================================== */

/* Selects the native model: V04 handles are ddog_TracerSpan, ddog_TracerSpanEvent
 * and ddog_TracerTraceChunks pointers, V1 handles their ddog_*V1 counterparts. */
typedef enum {
  SPAN_FORMAT_V04 = 0,
  SPAN_FORMAT_V1  = 1,
} span_format;

typedef struct {
  void       *span;
  span_format format;
} raw_span_owner;

/* 128-bit trace ID split into two 64-bit halves */
typedef struct {
  uint64_t low;
  uint64_t high;
} trace_id_t;

/* Internal: convert a Ruby Span into the supplied raw Rust span owner.
 * V1 spans carry no trace ID, so +chunk_trace_id+ is required to check them. */
static void convert_ruby_span_to_rust(VALUE span, VALUE native_events_supported, raw_span_owner *owner,
                                      const trace_id_t *chunk_trace_id);

/* TracerSpan methods */
static VALUE _native_from_span(VALUE klass, VALUE span);

/* TraceExporter methods */
static VALUE _native_exporter_new(int argc, VALUE *argv, VALUE klass);
static VALUE _native_close(VALUE self);
static VALUE _native_send_traces(VALUE self, VALUE traces, VALUE native_events_supported);
static VALUE _native_send_traces_v1(VALUE self, VALUE traces, VALUE native_events_supported);
static VALUE _native_before_fork(VALUE self);
static VALUE _native_after_fork_in_parent(VALUE self);
static VALUE _native_after_fork_in_child(VALUE self);

/* Response helpers */
static VALUE create_ok_response(long trace_count, VALUE payload);
static VALUE create_error_response(ddog_TraceExporterErrorCode code,
                                    long trace_count);

/* GC / TypedData */
static void tracer_span_dfree(void *ptr);
static void trace_exporter_dfree(void *ptr);

/* ========================================================================
 * Cached Ruby intern IDs
 * ======================================================================== */

/* Instance variable IDs on Datadog::Tracing::Span */
static ID at_name_id;
static ID at_service_id;
static ID at_resource_id;
static ID at_type_id;
static ID at_id_id;
static ID at_parent_id_id;
static ID at_trace_id_id;
static ID at_start_time_id;
static ID at_duration_id;
static ID at_status_id;
static ID at_meta_id;
static ID at_metrics_id;
static ID at_events_id;
static ID at_links_id;
static ID at_metastruct_id;

/* Method IDs for time / integer operations */
static ID id_duration_method;
static ID id_to_a;
static ID id_to_native_format;
static ID id_to_hash;
static ID id_to_h;
static ID id_negative_p;

/* SpanEvent native-format hash keys */
static VALUE event_name_key             = Qnil;
static VALUE event_time_key             = Qnil;
static VALUE event_attributes_key       = Qnil;

/* Span meta keys promoted to dedicated V1 span fields */
static VALUE meta_env_key               = Qnil;
static VALUE meta_version_key           = Qnil;
static VALUE meta_component_key         = Qnil;
static VALUE meta_span_kind_key         = Qnil;
static ID event_type_id;
static ID event_string_value_id;
static ID event_bool_value_id;
static ID event_int_value_id;
static ID event_double_value_id;
static ID event_array_value_id;
static ID event_values_id;

/* Canonical SpanLink#to_hash field IDs */
static ID link_trace_id_id;
static ID link_trace_id_high_id;
static ID link_span_id_id;
static ID link_attributes_id;
static ID link_tracestate_id;
static ID link_flags_id;

/* Resolved lazily because AppSec may load after this extension. */
static VALUE serializable_backtrace_class = Qnil;

/* Response class (loaded from Ruby) */
static VALUE response_class       = Qnil;
static ID id_new;
static ID id_handle_interrupt;
static VALUE observation_interrupt_mask = Qnil;

/* Response keyword-argument IDs, cached to avoid re-interning per send */
static ID kw_ok;
static ID kw_internal_error;
static ID kw_server_error;
static ID kw_client_error;
static ID kw_trace_count;
static ID kw_payload;

/* ========================================================================
 * Ruby class references (marked as GC roots)
 * ======================================================================== */

static VALUE tracer_span_class    = Qnil;
static VALUE trace_exporter_class = Qnil;

/* ========================================================================
 * TypedData definitions
 * ======================================================================== */

static const rb_data_type_t tracer_span_typed_data = {
  .wrap_struct_name = "Datadog::Tracing::Transport::Native::TracerSpan",
  .function = {
    .dmark = NULL,
    .dfree = tracer_span_dfree,
    .dsize = NULL,
  },
  .flags = RUBY_TYPED_FREE_IMMEDIATELY
};

static void tracer_span_dfree(void *ptr) {
  if (ptr != NULL) {
    ddog_tracer_span_free((ddog_TracerSpan *)ptr);
  }
}

/*
 * The TraceExporter wrapper owns both the Rust exporter and the SharedRuntime
 * that drives its background workers.  Fork-safety hooks operate on the
 * runtime, while send/receive operate on the exporter.
 */
typedef struct {
  ddog_TraceExporter       *exporter;
  const ddog_ForkSafeRuntime *runtime;
} trace_exporter_t;

static const rb_data_type_t trace_exporter_typed_data = {
  .wrap_struct_name = "Datadog::Tracing::Transport::Native::TraceExporter",
  .function = {
    .dmark = NULL,
    .dfree = trace_exporter_dfree,
    .dsize = NULL,
  },
  .flags = RUBY_TYPED_FREE_IMMEDIATELY
};

static void trace_exporter_dfree(void *ptr) {
  if (ptr != NULL) {
    trace_exporter_t *wrapper = (trace_exporter_t *)ptr;
    if (wrapper->exporter != NULL) {
      ddog_trace_exporter_free(wrapper->exporter);
    }
    if (wrapper->runtime != NULL) {
      ddog_shared_runtime_free(wrapper->runtime);
    }
    ruby_xfree(wrapper);
  }
}

/* ========================================================================
 * Error handling
 * ======================================================================== */

/*
 * If +err+ is non-NULL, copies the message, frees the error struct, and
 * raises a Ruby RuntimeError.  Does not return on error.
 */
static inline void check_exporter_error(const char *context,
                                        ddog_TraceExporterError *err) {
  if (err == NULL) return;

  char buf[MAX_RAISE_MESSAGE_SIZE];
  if (err->msg != NULL) {
    snprintf(buf, sizeof(buf), "%s: %s", context, err->msg);
  } else {
    snprintf(buf, sizeof(buf), "%s: (unknown error)", context);
  }
  ddog_trace_exporter_error_free(err);
  raise_error(rb_eRuntimeError, "%s", buf);
}

/*
 * If +err+ is non-NULL, copies the message, frees the error struct, and
 * raises a Ruby RuntimeError.  Does not return on error.
 */
static inline void check_shared_runtime_error(const char *context,
                                              ddog_SharedRuntimeFFIError *err) {
  if (err == NULL) return;

  char buf[MAX_RAISE_MESSAGE_SIZE];
  if (err->msg != NULL) {
    snprintf(buf, sizeof(buf), "%s: %s", context, err->msg);
  } else {
    snprintf(buf, sizeof(buf), "%s: (unknown error)", context);
  }
  ddog_shared_runtime_error_free(err);
  raise_error(rb_eRuntimeError, "%s", buf);
}

/* ========================================================================
 * Config helpers
 * ======================================================================== */

typedef struct ddog_TraceExporterBuilder_ForkSafeRuntime exporter_builder_t;

typedef ddog_TraceExporterError *(*builder_setter_fn)(
    exporter_builder_t *, ddog_CharSlice);

/* ddog_trace_exporter_builder_free does not accept NULL: callers pass a live,
 * unbuilt builder, which is freed before raising. */
static inline void check_builder_error(exporter_builder_t *builder,
                                       const char *context,
                                       ddog_TraceExporterError *err) {
  if (err == NULL) return;
  ddog_trace_exporter_builder_free(builder);
  check_exporter_error(context, err);
}

/*
 * Set a single string-valued builder field. `rb_val` MUST be a Ruby String
 * (or nil, which is skipped), already type-checked so that building the
 * slice cannot raise while the builder is live.
 */
static inline void set_builder_field(
    exporter_builder_t *builder,
    builder_setter_fn setter,
    VALUE rb_val,
    const char *label) {
  if (rb_val == Qnil) return;
  check_builder_error(builder, label, setter(builder, char_slice_from_ruby_string(rb_val)));
}

/* ========================================================================
 * Conversion helpers (Ruby -> C, require the GVL)
 * ======================================================================== */

/* Nullable Ruby String -> ddog_CharSlice (nil -> empty slice) */
static inline ddog_CharSlice nullable_char_slice(VALUE str) {
  if (str == Qnil) {
    return (ddog_CharSlice){.ptr = "", .len = 0};
  }
  return char_slice_from_ruby_string(str);
}

/* Ruby Time -> int64_t nanoseconds since Unix epoch */
static inline int64_t time_to_nanos(VALUE time) {
  struct timespec ts = rb_time_timespec(time);
  return (int64_t)ts.tv_sec * 1000000000LL + (int64_t)ts.tv_nsec;
}

enum span_event_attribute_type {
  SPAN_EVENT_STRING  = 0,
  SPAN_EVENT_BOOL    = 1,
  SPAN_EVENT_INT     = 2,
  SPAN_EVENT_DOUBLE  = 3,
  SPAN_EVENT_ARRAY   = 4,
};

static inline VALUE event_hash_value(VALUE hash, ID key) {
  return rb_hash_fetch(hash, ID2SYM(key));
}

/* Validate one scalar native attribute in place, proving integer values fit
 * the libdatadog wire type before any Rust allocation. */
static void validate_event_scalar(VALUE key, VALUE attribute, int type) {
  ENFORCE_TYPE(attribute, T_HASH);

  switch (type) {
    case SPAN_EVENT_STRING:
      ENFORCE_TYPE(event_hash_value(attribute, event_string_value_id), T_STRING);
      break;
    case SPAN_EVENT_BOOL: {
      VALUE value = event_hash_value(attribute, event_bool_value_id);
      if (value != Qtrue && value != Qfalse) {
        private_raise_exception(
          rb_exc_new_str(rb_eTypeError, rb_sprintf(
            "span event attribute '%"PRIsVALUE"' must be true or false, got %s",
            key, rb_obj_classname(value))),
          "span event attribute has invalid boolean value");
      }
      break;
    }
    case SPAN_EVENT_INT:
      NUM2LL(event_hash_value(attribute, event_int_value_id));
      break;
    case SPAN_EVENT_DOUBLE:
      NUM2DBL(event_hash_value(attribute, event_double_value_id));
      break;
    default:
      rb_raise(rb_eArgError, "unsupported span event attribute type: %d", type);
  }
}

/*
 * Build a validated, Ruby-owned snapshot of a span's events for the native
 * exporter. Each SpanEvent is converted via to_native_format, its attributes
 * flattened to [key, hash] pairs, and every scalar/array value type- and
 * range-checked here so a validation failure raises before any Rust
 * allocation. Returns an array of [name, time, pairs] triples consumed by
 * build_native_events; *max_array_length is set to the largest array
 * attribute length, for sizing the conversion scratch buffer.
 */
static VALUE normalize_span_events(VALUE span, size_t *max_array_length) {
  VALUE events = rb_ivar_get(span, at_events_id);
  ENFORCE_TYPE(events, T_ARRAY);

  long event_count = RARRAY_LEN(events);
  VALUE normalized = rb_ary_new_capa(event_count);

  for (long i = 0; i < event_count; i++) {
    VALUE event = rb_ary_entry(events, i);
    VALUE hash = rb_funcall(event, id_to_native_format, 0);
    ENFORCE_TYPE(hash, T_HASH);

    VALUE name = rb_hash_fetch(hash, event_name_key);
    VALUE time = rb_hash_fetch(hash, event_time_key);
    ENFORCE_TYPE(name, T_STRING);
    NUM2ULL(time);

    VALUE attributes = rb_hash_aref(hash, event_attributes_key);
    VALUE pairs = rb_ary_new();
    if (attributes != Qnil) {
      ENFORCE_TYPE(attributes, T_HASH);
      pairs = rb_funcall(attributes, id_to_a, 0);

      for (long j = 0; j < RARRAY_LEN(pairs); j++) {
        VALUE pair = rb_ary_entry(pairs, j);
        ENFORCE_TYPE(pair, T_ARRAY);
        VALUE key = rb_ary_entry(pair, 0);
        VALUE attribute = rb_ary_entry(pair, 1);
        ENFORCE_TYPE(key, T_STRING);
        ENFORCE_TYPE(attribute, T_HASH);

        int type = NUM2INT(event_hash_value(attribute, event_type_id));
        if (type != SPAN_EVENT_ARRAY) {
          validate_event_scalar(key, attribute, type);
          continue;
        }

        VALUE array_value = event_hash_value(attribute, event_array_value_id);
        ENFORCE_TYPE(array_value, T_HASH);
        VALUE values = event_hash_value(array_value, event_values_id);
        ENFORCE_TYPE(values, T_ARRAY);
        long length = RARRAY_LEN(values);
        if ((size_t)length > *max_array_length) *max_array_length = (size_t)length;

        int element_type = SPAN_EVENT_STRING;
        if (length > 0) {
          VALUE first = rb_ary_entry(values, 0);
          ENFORCE_TYPE(first, T_HASH);
          element_type = NUM2INT(event_hash_value(first, event_type_id));
        }
        if (element_type == SPAN_EVENT_ARRAY) rb_raise(rb_eArgError, "nested span event arrays are not supported");

        for (long k = 0; k < length; k++) {
          VALUE value = rb_ary_entry(values, k);
          ENFORCE_TYPE(value, T_HASH);
          int value_type = NUM2INT(event_hash_value(value, event_type_id));
          if (value_type != element_type) rb_raise(rb_eArgError, "span event arrays must be homogeneous");
          validate_event_scalar(key, value, value_type);
        }
      }
    }

    rb_ary_push(normalized, rb_ary_new_from_args(3, name, time, pairs));
  }

  return normalized;
}

/* Ruby 128-bit Integer -> trace_id_t */
static inline trace_id_t split_trace_id(VALUE trace_id) {
  /* Fast path: Fixnum fits in 63 bits, no high half */
  if (FIXNUM_P(trace_id)) {
    return (trace_id_t){
      .low  = (uint64_t)FIX2LONG(trace_id),
      .high = 0,
    };
  }

  /* Bignum path: extract raw bytes into two 64-bit words */
  unsigned long words[2] = {0, 0};
  rb_big_pack(trace_id, words, 2);
  return (trace_id_t){
    .low  = (uint64_t)words[0],
    .high = (uint64_t)words[1],
  };
}

/* ========================================================================
 * Hash iteration callbacks for meta / metrics
 *
 * The libdatadog setters return owned errors rather than raising. Stash the
 * first error in a context struct and stop iteration with ST_STOP so the
 * caller can free the still-unowned Rust span before turning the error into
 * a Ruby exception. (This is about span ownership, not hash iteration: MRI
 * restores rb_hash_foreach's iteration state via rb_ensure if a callback
 * exits non-locally.)
 * ======================================================================== */

/* Meta entries that a V1 span carries in dedicated fields instead of
 * attributes, matching libdatadog's v0.4 -> V1 converter. */
typedef struct {
  bool env;
  bool version;
  bool component;
  bool span_kind;
} v1_promoted_meta;

typedef struct {
  void                   *span;
  span_format             format;
  v1_promoted_meta        promoted; /* V1 only */
  ddog_TraceExporterError *error;  /* first error, if any */
  long                    skipped; /* entries skipped due to wrong type */
} hash_iter_ctx;

static inline bool ruby_string_equals(VALUE string, const char *literal, size_t len) {
  return (size_t)RSTRING_LEN(string) == len && memcmp(RSTRING_PTR(string), literal, len) == 0;
}

#define RUBY_STRING_EQUALS_LITERAL(string, literal) \
  ruby_string_equals(string, literal, sizeof(literal) - 1)

/* `_dd.p.tid` is always dropped on V1: the chunk carries the full 128-bit ID. */
static bool is_v1_promoted_meta_key(VALUE key, const v1_promoted_meta *promoted) {
  return (promoted->env && RUBY_STRING_EQUALS_LITERAL(key, "env")) ||
      (promoted->version && RUBY_STRING_EQUALS_LITERAL(key, "version")) ||
      (promoted->component && RUBY_STRING_EQUALS_LITERAL(key, "component")) ||
      (promoted->span_kind && RUBY_STRING_EQUALS_LITERAL(key, "span.kind")) ||
      RUBY_STRING_EQUALS_LITERAL(key, "_dd.p.tid");
}

static int meta_iter_cb(VALUE key, VALUE value, VALUE arg) {
  hash_iter_ctx *ctx = (hash_iter_ctx *)arg;

  /*
   * The types are checked below, so build the ddog_CharSlice directly instead
   * of repeating char_slice_from_ruby_string()'s ENFORCE_TYPE check.
   * libdatadog copies both slices before the FFI call returns and retains no
   * pointer into the Ruby-owned string storage.
   */
  if (!RB_TYPE_P(key, T_STRING) || !RB_TYPE_P(value, T_STRING)) {
    ctx->skipped++;
    return ST_CONTINUE;
  }
  if (ctx->format == SPAN_FORMAT_V1 && is_v1_promoted_meta_key(key, &ctx->promoted)) {
    return ST_CONTINUE;
  }

  ddog_CharSlice ks = {.ptr = RSTRING_PTR(key),   .len = RSTRING_LEN(key)};
  ddog_CharSlice vs = {.ptr = RSTRING_PTR(value), .len = RSTRING_LEN(value)};

  ddog_TraceExporterError *err = ctx->format == SPAN_FORMAT_V1
      ? ddog_tracer_span_v1_set_attr_string((ddog_TracerSpanV1 *)ctx->span, ks, vs)
      : ddog_tracer_span_set_meta((ddog_TracerSpan *)ctx->span, ks, vs);
  if (err != NULL) {
    ctx->error = err;
    return ST_STOP;
  }

  return ST_CONTINUE;
}

static int metrics_iter_cb(VALUE key, VALUE value, VALUE arg) {
  hash_iter_ctx *ctx = (hash_iter_ctx *)arg;

  if (!RB_TYPE_P(key, T_STRING) ||
      (!RB_TYPE_P(value, T_FLOAT) && !RB_TYPE_P(value, T_FIXNUM) &&
       !RB_TYPE_P(value, T_BIGNUM))) {
    ctx->skipped++;
    return ST_CONTINUE;
  }

  /* See meta_iter_cb: the key type is checked above, so build the slice
   * directly. */
  ddog_CharSlice ks = {.ptr = RSTRING_PTR(key), .len = RSTRING_LEN(key)};

  double metric = NUM2DBL(value);
  ddog_TraceExporterError *err = ctx->format == SPAN_FORMAT_V1
      ? ddog_tracer_span_v1_set_attr_double((ddog_TracerSpanV1 *)ctx->span, ks, metric)
      : ddog_tracer_span_set_metric((ddog_TracerSpan *)ctx->span, ks, metric);
  if (err != NULL) {
    ctx->error = err;
    return ST_STOP;
  }

  return ST_CONTINUE;
}

typedef struct {
  VALUE span;
  VALUE normalized_events;
  raw_span_owner *owner;
  const trace_id_t *chunk_trace_id; /* V1 only */
  void *allocation;
  void *array_scratch;
  void **events; /* event handles of owner->format */
  long event_count;
  size_t max_array_length;
} span_conversion_ctx;

static void free_native_event(span_format format, void *event) {
  if (format == SPAN_FORMAT_V1) {
    ddog_tracer_span_event_v1_free((ddog_TracerSpanEventV1 *)event);
  } else {
    ddog_tracer_span_event_free((ddog_TracerSpanEvent *)event);
  }
}

static ddog_TraceExporterError *new_native_event(
    span_format format, void **out, ddog_CharSlice name, uint64_t time_unix_nano) {
  if (format == SPAN_FORMAT_V1) {
    ddog_TracerSpanEventV1 *event = NULL;
    ddog_TraceExporterError *err = ddog_tracer_span_event_v1_new(&event, name, time_unix_nano);
    *out = event;
    return err;
  }
  ddog_TracerSpanEvent *event = NULL;
  ddog_TraceExporterError *err = ddog_tracer_span_event_new(&event, name, time_unix_nano);
  *out = event;
  return err;
}

/* The v0.4 and V1 event setters share their signatures except for the handle type. */
#define DEFINE_NATIVE_EVENT_SETTER(suffix, value_type)                                   \
  static ddog_TraceExporterError *set_native_event_##suffix(                              \
      span_format format, void *event, ddog_CharSlice key, value_type value) {            \
    return format == SPAN_FORMAT_V1                                                       \
        ? ddog_tracer_span_event_v1_set_##suffix((ddog_TracerSpanEventV1 *)event, key, value) \
        : ddog_tracer_span_event_set_##suffix((ddog_TracerSpanEvent *)event, key, value);  \
  }

DEFINE_NATIVE_EVENT_SETTER(string, ddog_CharSlice)
DEFINE_NATIVE_EVENT_SETTER(bool, bool)
DEFINE_NATIVE_EVENT_SETTER(int, int64_t)
DEFINE_NATIVE_EVENT_SETTER(double, double)
DEFINE_NATIVE_EVENT_SETTER(string_array, struct ddog_Slice_CharSlice)
DEFINE_NATIVE_EVENT_SETTER(bool_array, struct ddog_Slice_Bool)
DEFINE_NATIVE_EVENT_SETTER(int_array, struct ddog_Slice_I64)
DEFINE_NATIVE_EVENT_SETTER(double_array, struct ddog_Slice_F64)

#undef DEFINE_NATIVE_EVENT_SETTER

typedef union {
  ddog_CharSlice string;
  bool boolean;
  int64_t integer;
  double double_value;
} span_event_array_scratch;

typedef struct {
  char padding;
  span_event_array_scratch value;
} span_event_array_scratch_alignment;

/* Free event resources that the conversion context still owns at cleanup
 * time. build_native_events allocates each event into ctx->events[i];
 * build_rust_span transfers ownership to the Rust span via add_event and
 * NULLs the slot. Events left non-NULL here were never attached (an
 * exception interrupted build_rust_span) and are freed now. The raw span
 * itself is owned by the caller's separate ensure handler. */
static VALUE free_span_conversion(VALUE arg) {
  span_conversion_ctx *ctx = (span_conversion_ctx *)arg;
  if (ctx->events != NULL) {
    for (long i = 0; i < ctx->event_count; i++) {
      if (ctx->events[i] != NULL) {
        free_native_event(ctx->owner->format, ctx->events[i]);
        ctx->events[i] = NULL;
      }
    }
  }
  if (ctx->allocation != NULL) {
    ruby_xfree(ctx->allocation);
    ctx->allocation = NULL;
    ctx->events = NULL;
    ctx->array_scratch = NULL;
  }
  return Qnil;
}

/* Attach one normalized Ruby attribute to an event. Unknown type codes are
 * unreachable because normalize_span_events already rejected them. */
static ddog_TraceExporterError *set_native_event_attribute(
    span_format format,
    void *event,
    VALUE key,
    VALUE attribute,
    void *scratch) {
  ddog_CharSlice key_slice = char_slice_from_ruby_string(key);
  int type = NUM2INT(event_hash_value(attribute, event_type_id));

  switch (type) {
    case SPAN_EVENT_STRING:
      return set_native_event_string(
          format, event, key_slice,
          char_slice_from_ruby_string(event_hash_value(attribute, event_string_value_id)));
    case SPAN_EVENT_BOOL:
      return set_native_event_bool(
          format, event, key_slice,
          event_hash_value(attribute, event_bool_value_id) == Qtrue);
    case SPAN_EVENT_INT:
      return set_native_event_int(
          format, event, key_slice,
          NUM2LL(event_hash_value(attribute, event_int_value_id)));
    case SPAN_EVENT_DOUBLE:
      return set_native_event_double(
          format, event, key_slice,
          NUM2DBL(event_hash_value(attribute, event_double_value_id)));
    case SPAN_EVENT_ARRAY:
      break;
    default:
      return NULL;
  }

  VALUE array_value = event_hash_value(attribute, event_array_value_id);
  VALUE values = event_hash_value(array_value, event_values_id);
  long length = RARRAY_LEN(values);
  int element_type = SPAN_EVENT_STRING;
  if (length > 0) {
    element_type = NUM2INT(event_hash_value(rb_ary_entry(values, 0), event_type_id));
  }

  switch (element_type) {
    case SPAN_EVENT_STRING: {
      ddog_CharSlice *out = (ddog_CharSlice *)scratch;
      for (long i = 0; i < length; i++) {
        VALUE value = event_hash_value(rb_ary_entry(values, i), event_string_value_id);
        out[i] = char_slice_from_ruby_string(value);
      }
      return set_native_event_string_array(
          format, event, key_slice,
          (struct ddog_Slice_CharSlice){.ptr = out, .len = (uintptr_t)length});
    }
    case SPAN_EVENT_BOOL: {
      bool *out = (bool *)scratch;
      for (long i = 0; i < length; i++) {
        out[i] = event_hash_value(rb_ary_entry(values, i), event_bool_value_id) == Qtrue;
      }
      return set_native_event_bool_array(
          format, event, key_slice,
          (struct ddog_Slice_Bool){.ptr = out, .len = (uintptr_t)length});
    }
    case SPAN_EVENT_INT: {
      int64_t *out = (int64_t *)scratch;
      for (long i = 0; i < length; i++) {
        out[i] = NUM2LL(event_hash_value(rb_ary_entry(values, i), event_int_value_id));
      }
      return set_native_event_int_array(
          format, event, key_slice,
          (struct ddog_Slice_I64){.ptr = out, .len = (uintptr_t)length});
    }
    case SPAN_EVENT_DOUBLE: {
      double *out = (double *)scratch;
      for (long i = 0; i < length; i++) {
        out[i] = NUM2DBL(event_hash_value(rb_ary_entry(values, i), event_double_value_id));
      }
      return set_native_event_double_array(
          format, event, key_slice,
          (struct ddog_Slice_F64){.ptr = out, .len = (uintptr_t)length});
    }
    default:
      return NULL;
  }
}

/* Build every normalized event before constructing its owning span. The
 * conversion context retains each event until add_event consumes it. */
static void build_native_events(span_conversion_ctx *ctx) {
  for (long i = 0; i < ctx->event_count; i++) {
    VALUE source = rb_ary_entry(ctx->normalized_events, i);
    ddog_TraceExporterError *err = new_native_event(
        ctx->owner->format,
        &ctx->events[i],
        char_slice_from_ruby_string(rb_ary_entry(source, 0)),
        NUM2ULL(rb_ary_entry(source, 1)));
    check_exporter_error("Failed to create span event", err);

    VALUE pairs = rb_ary_entry(source, 2);
    for (long j = 0; j < RARRAY_LEN(pairs); j++) {
      VALUE pair = rb_ary_entry(pairs, j);
      err = set_native_event_attribute(
          ctx->owner->format, ctx->events[i], rb_ary_entry(pair, 0), rb_ary_entry(pair, 1), ctx->array_scratch);
      check_exporter_error("Failed to set span event attribute", err);
    }
  }
}

typedef struct {
  char  *ptr;
  size_t len;
} owned_link_string;

typedef struct {
  owned_link_string key;
  owned_link_string value;
} owned_link_attribute;

typedef struct {
  uint64_t              trace_id_low;
  uint64_t              trace_id_high;
  uint64_t              span_id;
  owned_link_attribute *attributes;
  size_t                attribute_count;
  owned_link_string     tracestate;
  uint32_t              flags;
} owned_span_link;

typedef struct {
  VALUE            rb_links;
  owned_span_link *links;
  size_t           link_count;
  size_t           attribute_count;
  void            *ffi_storage;
  ddog_TracerSpanLink *ffi_links;
} span_links_snapshot;

typedef struct {
  owned_link_attribute *attributes;
  size_t                 offset;
  size_t                 capacity;
} snapshot_attribute_ctx;

/* SpanLink#to_hash stringifies attribute values and yields tracestate as a
 * String; enforce T_STRING here so a non-String surfaces as a type error at
 * the boundary. */
static void snapshot_link_string(VALUE string, owned_link_string *snapshot) {
  ENFORCE_TYPE(string, T_STRING);
  snapshot->len = (size_t)RSTRING_LEN(string);
  snapshot->ptr = ruby_xmalloc(snapshot->len == 0 ? 1 : snapshot->len);
  if (snapshot->len > 0) {
    memcpy(snapshot->ptr, RSTRING_PTR(string), snapshot->len);
  }
}

static int snapshot_link_attribute_cb(VALUE key, VALUE value, VALUE arg) {
  snapshot_attribute_ctx *ctx = (snapshot_attribute_ctx *)arg;
  if (ctx->offset >= ctx->capacity) {
    raise_error(rb_eRuntimeError, "Span link attributes changed during snapshot");
  }
  owned_link_attribute *attribute = &ctx->attributes[ctx->offset++];
  snapshot_link_string(key, &attribute->key);
  snapshot_link_string(value, &attribute->value);
  return ST_CONTINUE;
}

static ddog_CharSlice snapshot_char_slice(const owned_link_string *snapshot) {
  return (ddog_CharSlice){
    .ptr = snapshot->ptr == NULL ? "" : snapshot->ptr,
    .len = snapshot->len,
  };
}

static void free_owned_link_string(owned_link_string *snapshot) {
  if (snapshot->ptr != NULL) {
    ruby_xfree(snapshot->ptr);
    snapshot->ptr = NULL;
  }
}

static void free_span_links_snapshot(span_links_snapshot *snapshot) {
  if (snapshot->ffi_storage != NULL) {
    ruby_xfree(snapshot->ffi_storage);
  }
  snapshot->ffi_storage = NULL;
  snapshot->ffi_links = NULL;

  if (snapshot->links != NULL) {
    for (size_t i = 0; i < snapshot->link_count; i++) {
      owned_span_link *link = &snapshot->links[i];
      if (link->attributes != NULL) {
        for (size_t j = 0; j < link->attribute_count; j++) {
          free_owned_link_string(&link->attributes[j].key);
          free_owned_link_string(&link->attributes[j].value);
        }
        ruby_xfree(link->attributes);
      }
      free_owned_link_string(&link->tracestate);
    }
    ruby_xfree(snapshot->links);
    snapshot->links = NULL;
  }
}

static VALUE prepare_span_links_snapshot(VALUE arg) {
  span_links_snapshot *snapshot = (span_links_snapshot *)arg;
  snapshot->link_count = (size_t)RARRAY_LEN(snapshot->rb_links);
  if (snapshot->link_count > SIZE_MAX / sizeof(owned_span_link)) {
    raise_error(rb_eArgError, "Span link count is too large");
  }
  if (snapshot->link_count > 0) {
    snapshot->links = ruby_xcalloc(snapshot->link_count, sizeof(owned_span_link));
  }

  for (size_t i = 0; i < snapshot->link_count; i++) {
    VALUE canonical = rb_funcall(rb_ary_entry(snapshot->rb_links, (long)i), id_to_hash, 0);
    ENFORCE_TYPE(canonical, T_HASH);

    /* Fetch each canonical field exactly once. Hash default procs may be
     * stateful, so every value must be captured before Rust allocation/FFI. */
    owned_span_link *link = &snapshot->links[i];
    VALUE trace_id = rb_hash_aref(canonical, ID2SYM(link_trace_id_id));
    link->trace_id_low = NUM2ULL(trace_id);

    VALUE trace_id_high = rb_hash_aref(canonical, ID2SYM(link_trace_id_high_id));
    link->trace_id_high = trace_id_high == Qnil ? 0 : NUM2ULL(trace_id_high);

    VALUE span_id = rb_hash_aref(canonical, ID2SYM(link_span_id_id));
    link->span_id = NUM2ULL(span_id);

    VALUE attributes = rb_hash_aref(canonical, ID2SYM(link_attributes_id));
    if (attributes != Qnil) {
      ENFORCE_TYPE(attributes, T_HASH);
      link->attribute_count = (size_t)RHASH_SIZE(attributes);
      if (link->attribute_count > SIZE_MAX - snapshot->attribute_count) {
        raise_error(rb_eArgError, "Span link attribute count is too large");
      }
      snapshot->attribute_count += link->attribute_count;
      if (link->attribute_count > 0) {
        link->attributes = ruby_xcalloc(link->attribute_count, sizeof(owned_link_attribute));
        snapshot_attribute_ctx ctx = {
          .attributes = link->attributes,
          .offset = 0,
          .capacity = link->attribute_count,
        };
        rb_hash_foreach(attributes, snapshot_link_attribute_cb, (VALUE)&ctx);
      }
    }

    VALUE tracestate = rb_hash_aref(canonical, ID2SYM(link_tracestate_id));
    if (tracestate != Qnil) {
      snapshot_link_string(tracestate, &link->tracestate);
    }

    VALUE flags = rb_hash_aref(canonical, ID2SYM(link_flags_id));
    link->flags = NUM2UINT(flags);
  }

  if (snapshot->attribute_count > SIZE_MAX / sizeof(ddog_TracerSpanLinkAttribute)) {
    raise_error(rb_eArgError, "Span link attribute count is too large");
  }
  size_t attributes_size =
      snapshot->attribute_count * sizeof(ddog_TracerSpanLinkAttribute);
  if (snapshot->link_count > (SIZE_MAX - attributes_size) /
      sizeof(ddog_TracerSpanLink)) {
    raise_error(rb_eArgError, "Span link count is too large");
  }
  size_t links_size = snapshot->link_count * sizeof(ddog_TracerSpanLink);
  size_t storage_size = links_size + attributes_size;
  snapshot->ffi_storage = ruby_xcalloc(1, storage_size == 0 ? 1 : storage_size);
  snapshot->ffi_links = (ddog_TracerSpanLink *)snapshot->ffi_storage;
  ddog_TracerSpanLinkAttribute *ffi_attributes =
      (ddog_TracerSpanLinkAttribute *)((char *)snapshot->ffi_storage + links_size);
  size_t attribute_offset = 0;

  for (size_t i = 0; i < snapshot->link_count; i++) {
    owned_span_link *link = &snapshot->links[i];
    size_t first_attribute = attribute_offset;
    for (size_t j = 0; j < link->attribute_count; j++) {
      owned_link_attribute *attribute = &link->attributes[j];
      ffi_attributes[attribute_offset++] = (ddog_TracerSpanLinkAttribute){
        .key = snapshot_char_slice(&attribute->key),
        .value = snapshot_char_slice(&attribute->value),
      };
    }
    snapshot->ffi_links[i] = (ddog_TracerSpanLink){
      .trace_id_low = link->trace_id_low,
      .trace_id_high = link->trace_id_high,
      .span_id = link->span_id,
      .attributes = {
        .ptr = ffi_attributes + first_attribute,
        .len = link->attribute_count,
      },
      .tracestate = snapshot_char_slice(&link->tracestate),
      .flags = link->flags,
    };
  }

  return Qnil;
}

typedef struct {
  ddog_TracerValueToken *tokens;
  size_t len;
  size_t capacity;
  st_table *active;
  uint8_t **scratch;
  size_t scratch_len;
  size_t scratch_capacity;
} structured_value_ctx;

static ddog_TracerValueToken *append_structured_value_token(
    structured_value_ctx *ctx, uint8_t kind) {
  if (ctx->len == ctx->capacity) {
    size_t capacity = ctx->capacity == 0 ? 16 : ctx->capacity * 2;
    if (capacity < ctx->capacity || capacity > SIZE_MAX / sizeof(*ctx->tokens)) {
      rb_raise(rb_eNoMemError, "meta_struct token buffer is too large");
    }
    REALLOC_N(ctx->tokens, ddog_TracerValueToken, capacity);
    ctx->capacity = capacity;
  }

  ddog_TracerValueToken *token = &ctx->tokens[ctx->len++];
  *token = (ddog_TracerValueToken){0};
  token->kind = kind;
  return token;
}

static const uint8_t *copy_structured_value_bytes(
    structured_value_ctx *ctx, VALUE string, size_t len) {
  if (len == 0) return (const uint8_t *)"";

  if (ctx->scratch_len == ctx->scratch_capacity) {
    size_t capacity = ctx->scratch_capacity == 0 ? 8 : ctx->scratch_capacity * 2;
    if (capacity < ctx->scratch_capacity || capacity > SIZE_MAX / sizeof(*ctx->scratch)) {
      rb_raise(rb_eNoMemError, "meta_struct scratch buffer is too large");
    }
    REALLOC_N(ctx->scratch, uint8_t *, capacity);
    ctx->scratch_capacity = capacity;
  }

  uint8_t *copy = ruby_xmalloc(len);
  ctx->scratch[ctx->scratch_len++] = copy;
  /* ruby_xmalloc may trigger GC, so retrieve the Ruby buffer only after it
   * returns and do not call Ruby again before the copy completes. */
  memcpy(copy, RSTRING_PTR(string), len);
  return copy;
}

static void free_structured_value_ctx(structured_value_ctx *ctx) {
  if (ctx->active != NULL) st_free_table(ctx->active);
  for (size_t i = 0; i < ctx->scratch_len; i++) {
    ruby_xfree(ctx->scratch[i]);
  }
  ruby_xfree(ctx->scratch);
  ruby_xfree(ctx->tokens);
}

static VALUE resolve_serializable_backtrace_class(void) {
  if (serializable_backtrace_class != Qnil) return serializable_backtrace_class;

  ID datadog_id = rb_intern("Datadog");
  ID appsec_id = rb_intern("AppSec");
  ID actions_handler_id = rb_intern("ActionsHandler");
  ID backtrace_id = rb_intern("SerializableBacktrace");
  if (!rb_const_defined(rb_cObject, datadog_id)) return Qnil;
  VALUE datadog = rb_const_get(rb_cObject, datadog_id);
  if (!rb_const_defined(datadog, appsec_id)) return Qnil;
  VALUE appsec = rb_const_get(datadog, appsec_id);
  if (!rb_const_defined(appsec, actions_handler_id)) return Qnil;
  VALUE actions_handler = rb_const_get(appsec, actions_handler_id);
  if (!rb_const_defined(actions_handler, backtrace_id)) return Qnil;

  serializable_backtrace_class = rb_const_get(actions_handler, backtrace_id);
  rb_global_variable(&serializable_backtrace_class);
  return serializable_backtrace_class;
}

static void append_structured_value(VALUE value, unsigned int depth,
                                    structured_value_ctx *ctx);

typedef struct {
  structured_value_ctx *ctx;
  unsigned int depth;
} structured_hash_ctx;

static int append_structured_hash_entry(VALUE key, VALUE value, VALUE arg) {
  structured_hash_ctx *hash_ctx = (structured_hash_ctx *)arg;
  append_structured_value(key, hash_ctx->depth, hash_ctx->ctx);
  append_structured_value(value, hash_ctx->depth, hash_ctx->ctx);
  return ST_CONTINUE;
}

static VALUE utf8_string(VALUE value) {
  VALUE string = RB_TYPE_P(value, T_SYMBOL) ? rb_sym2str(value) : value;
  string = rb_str_export_to_enc(string, rb_utf8_encoding());
  if (rb_enc_str_coderange(string) == ENC_CODERANGE_BROKEN) {
    rb_raise(rb_eEncodingError, "meta_struct string is not valid UTF-8");
  }
  return string;
}

static void append_structured_value(VALUE value, unsigned int depth,
                                    structured_value_ctx *ctx) {
  if (value == Qnil) {
    append_structured_value_token(ctx, DDOG_TRACER_VALUE_NIL);
    return;
  }
  if (value == Qtrue || value == Qfalse) {
    ddog_TracerValueToken *token =
        append_structured_value_token(ctx, DDOG_TRACER_VALUE_BOOL);
    token->bool_value = value == Qtrue ? 1 : 0;
    return;
  }
  if (RB_TYPE_P(value, T_FIXNUM) || RB_TYPE_P(value, T_BIGNUM)) {
    if (RTEST(rb_funcall(value, id_negative_p, 0))) {
      ddog_TracerValueToken *token =
          append_structured_value_token(ctx, DDOG_TRACER_VALUE_I64);
      token->i64_value = NUM2LL(value);
    } else {
      ddog_TracerValueToken *token =
          append_structured_value_token(ctx, DDOG_TRACER_VALUE_U64);
      token->u64_value = NUM2ULL(value);
    }
    return;
  }
  if (RB_TYPE_P(value, T_FLOAT)) {
    ddog_TracerValueToken *token =
        append_structured_value_token(ctx, DDOG_TRACER_VALUE_F64);
    token->f64_value = RFLOAT_VALUE(value);
    return;
  }
  if (RB_TYPE_P(value, T_STRING) || RB_TYPE_P(value, T_SYMBOL)) {
    bool binary = RB_TYPE_P(value, T_STRING) &&
        rb_enc_get_index(value) == rb_ascii8bit_encindex();
    VALUE string = binary ? value : utf8_string(value);
    size_t len = (size_t)RSTRING_LEN(string);
    ddog_TracerValueToken *token = append_structured_value_token(
        ctx, binary ? DDOG_TRACER_VALUE_BINARY : DDOG_TRACER_VALUE_STRING);
    token->bytes = (ddog_ByteSlice){
      .ptr = copy_structured_value_bytes(ctx, string, len),
      .len = len,
    };
    return;
  }

  VALUE backtrace_class = resolve_serializable_backtrace_class();
  if (backtrace_class != Qnil && rb_obj_is_kind_of(value, backtrace_class)) {
    append_structured_value(rb_funcall(value, id_to_h, 0), depth, ctx);
    return;
  }

  if (!RB_TYPE_P(value, T_ARRAY) && !RB_TYPE_P(value, T_HASH)) {
    rb_raise(rb_eTypeError, "unsupported meta_struct value type: %s",
             rb_obj_classname(value));
  }
  if (depth >= 64) {
    rb_raise(rb_eArgError, "meta_struct value exceeds maximum depth of 64");
  }
  if (st_lookup(ctx->active, (st_data_t)value, NULL)) {
    rb_raise(rb_eArgError, "meta_struct value contains a cycle");
  }
  st_insert(ctx->active, (st_data_t)value, 1);

  size_t length = RB_TYPE_P(value, T_ARRAY) ? (size_t)RARRAY_LEN(value) : RHASH_SIZE(value);
  if (length > UINT32_MAX) {
    rb_raise(rb_eArgError, "meta_struct container exceeds u32::MAX entries");
  }
  ddog_TracerValueToken *token = append_structured_value_token(
      ctx, RB_TYPE_P(value, T_ARRAY) ? DDOG_TRACER_VALUE_ARRAY : DDOG_TRACER_VALUE_MAP);
  token->child_count = (uint32_t)length;

  if (RB_TYPE_P(value, T_ARRAY)) {
    for (size_t i = 0; i < length; i++) {
      append_structured_value(rb_ary_entry(value, (long)i), depth + 1, ctx);
    }
  } else {
    structured_hash_ctx hash_ctx = {.ctx = ctx, .depth = depth + 1};
    rb_hash_foreach(value, append_structured_hash_entry, (VALUE)&hash_ctx);
  }
  st_delete(ctx->active, (st_data_t *)&value, NULL);
}

typedef struct {
  const uint8_t *key;
  size_t key_len;
  structured_value_ctx value;
} prepared_metastruct_entry;

typedef struct {
  prepared_metastruct_entry *entries;
  size_t len;
  size_t capacity;
} prepared_metastruct;

static void free_prepared_metastruct(prepared_metastruct *prepared) {
  for (size_t i = 0; i < prepared->len; i++) {
    free_structured_value_ctx(&prepared->entries[i].value);
  }
  ruby_xfree(prepared->entries);
  *prepared = (prepared_metastruct){0};
}

static prepared_metastruct_entry *append_prepared_metastruct_entry(
    prepared_metastruct *prepared) {
  if (prepared->len == prepared->capacity) {
    size_t capacity = prepared->capacity == 0 ? 4 : prepared->capacity * 2;
    if (capacity < prepared->capacity || capacity > SIZE_MAX / sizeof(*prepared->entries)) {
      rb_raise(rb_eNoMemError, "meta_struct entry buffer is too large");
    }
    REALLOC_N(prepared->entries, prepared_metastruct_entry, capacity);
    prepared->capacity = capacity;
  }

  prepared_metastruct_entry *entry = &prepared->entries[prepared->len++];
  *entry = (prepared_metastruct_entry){0};
  entry->value.active = st_init_numtable();
  return entry;
}

typedef struct {
  prepared_metastruct *prepared;
  long skipped;
} metastruct_prepare_ctx;

static int prepare_metastruct_iter_cb(VALUE key, VALUE value, VALUE arg) {
  metastruct_prepare_ctx *ctx = (metastruct_prepare_ctx *)arg;

  /* The agent meta_struct contract requires string keys. Accept symbols as a
   * Ruby convenience, but do not encode other key types differently from the
   * native tracer implementations. */
  if (RB_TYPE_P(key, T_SYMBOL)) {
    key = rb_sym2str(key);
  } else if (!RB_TYPE_P(key, T_STRING)) {
    ctx->skipped++;
    return ST_CONTINUE;
  }

  key = utf8_string(key);
  prepared_metastruct_entry *entry =
      append_prepared_metastruct_entry(ctx->prepared);
  entry->key_len = (size_t)RSTRING_LEN(key);
  entry->key = copy_structured_value_bytes(
      &entry->value, key, entry->key_len);
  append_structured_value(value, 0, &entry->value);

  return ST_CONTINUE;
}

typedef struct {
  VALUE span;
  prepared_metastruct *prepared;
} prepare_metastruct_call;

static VALUE prepare_metastruct_body(VALUE arg) {
  prepare_metastruct_call *call = (prepare_metastruct_call *)arg;
  VALUE metastruct = rb_ivar_get(call->span, at_metastruct_id);
  if (metastruct == Qnil) return Qnil;

  VALUE values = rb_funcall(metastruct, id_to_h, 0);
  Check_Type(values, T_HASH);
  if (RHASH_SIZE(values) == 0) return Qnil;

  metastruct_prepare_ctx ctx = {.prepared = call->prepared, .skipped = 0};
  rb_hash_foreach(values, prepare_metastruct_iter_cb, (VALUE)&ctx);
  if (ctx.skipped > 0) {
    log_warning(rb_sprintf(
        "Native trace exporter: skipped %ld meta_struct entries with non-string keys",
        ctx.skipped));
  }
  return Qnil;
}

/* Prepare stable token storage before allocating the Rust span. Any Ruby
 * callback or non-local exit is contained here, where deterministic cleanup
 * does not need to account for Rust span ownership. */
static void prepare_metastruct(VALUE span, prepared_metastruct *prepared) {
  prepare_metastruct_call call = {.span = span, .prepared = prepared};
  int state = 0;
  rb_protect(prepare_metastruct_body, (VALUE)&call, &state);
  if (state) {
    free_prepared_metastruct(prepared);
    rb_jump_tag(state);
  }
}

static void set_prepared_metastruct(
    const raw_span_owner *owner, prepared_metastruct *prepared) {
  for (size_t i = 0; i < prepared->len; i++) {
    prepared_metastruct_entry *entry = &prepared->entries[i];
    ddog_Slice_TracerValueToken tokens = {
      .ptr = entry->value.tokens,
      .len = entry->value.len,
    };
    ddog_CharSlice key = {
      .ptr = (const char *)entry->key,
      .len = entry->key_len,
    };
    ddog_TraceExporterError *err = owner->format == SPAN_FORMAT_V1
        ? ddog_tracer_span_v1_set_attr_structured((ddog_TracerSpanV1 *)owner->span, key, tokens)
        : ddog_tracer_span_set_meta_struct((ddog_TracerSpan *)owner->span, key, tokens);
    if (err != NULL) {
      free_prepared_metastruct(prepared);
      check_exporter_error("Failed to set span meta_struct", err);
    }
  }
  free_prepared_metastruct(prepared);
}

/* OpenTelemetry SpanKind wire values used by ddog_TracerSpanV1Fields. */
enum {
  V1_SPAN_KIND_UNSPECIFIED = 0,
  V1_SPAN_KIND_INTERNAL    = 1,
  V1_SPAN_KIND_SERVER      = 2,
  V1_SPAN_KIND_CLIENT      = 3,
  V1_SPAN_KIND_PRODUCER    = 4,
  V1_SPAN_KIND_CONSUMER    = 5,
};

/* An unknown kind stays unspecified so its `span.kind` string survives as an attribute. */
static uint32_t v1_span_kind(VALUE kind) {
  if (!RB_TYPE_P(kind, T_STRING)) return V1_SPAN_KIND_UNSPECIFIED;
  if (RUBY_STRING_EQUALS_LITERAL(kind, "internal")) return V1_SPAN_KIND_INTERNAL;
  if (RUBY_STRING_EQUALS_LITERAL(kind, "server")) return V1_SPAN_KIND_SERVER;
  if (RUBY_STRING_EQUALS_LITERAL(kind, "client")) return V1_SPAN_KIND_CLIENT;
  if (RUBY_STRING_EQUALS_LITERAL(kind, "producer")) return V1_SPAN_KIND_PRODUCER;
  if (RUBY_STRING_EQUALS_LITERAL(kind, "consumer")) return V1_SPAN_KIND_CONSUMER;
  return V1_SPAN_KIND_UNSPECIFIED;
}

/* rb_hash_lookup neither runs a default proc nor Ruby-level key comparison for
 * String keys, so pointers borrowed before it stay valid. Empty values are not
 * promoted: libdatadog treats an empty field as unset. */
static VALUE promotable_meta_string(VALUE meta, VALUE key) {
  if (!RB_TYPE_P(meta, T_HASH)) return Qnil;
  VALUE value = rb_hash_lookup(meta, key);
  return (RB_TYPE_P(value, T_STRING) && RSTRING_LEN(value) > 0) ? value : Qnil;
}

static ddog_TraceExporterError *add_native_event(const raw_span_owner *owner, void *event) {
  return owner->format == SPAN_FORMAT_V1
      ? ddog_tracer_span_v1_add_event((ddog_TracerSpanV1 *)owner->span, (ddog_TracerSpanEventV1 *)event)
      : ddog_tracer_span_add_event((ddog_TracerSpan *)owner->span, (ddog_TracerSpanEvent *)event);
}

static ddog_TraceExporterError *set_native_links(const raw_span_owner *owner, ddog_Slice_TracerSpanLink links) {
  return owner->format == SPAN_FORMAT_V1
      ? ddog_tracer_span_v1_set_links((ddog_TracerSpanV1 *)owner->span, links)
      : ddog_tracer_span_set_links((ddog_TracerSpan *)owner->span, links);
}

/* ========================================================================
 * Internal: convert a Ruby Span into a raw_span_owner
 *
 * The caller keeps its ensure handler active until the span is either wrapped
 * in TypedData or consumed by a trace chunk.
 * ======================================================================== */

/* rb_ensure body for span conversion. Event resources are owned by the inner
 * ensure, while the raw span is owned by the caller's outer ensure. */
static VALUE build_rust_span(VALUE arg) {
  span_conversion_ctx *conversion = (span_conversion_ctx *)arg;
  VALUE span = conversion->span;
  raw_span_owner *owner = conversion->owner;

  if ((size_t)conversion->event_count > SIZE_MAX / sizeof(void *)) {
    rb_raise(rb_eNoMemError, "span event conversion allocation is too large");
  }
  size_t event_pointers_size = (size_t)conversion->event_count * sizeof(void *);
  size_t scratch_alignment = offsetof(span_event_array_scratch_alignment, value);
  if (event_pointers_size > SIZE_MAX - (scratch_alignment - 1)) {
    rb_raise(rb_eNoMemError, "span event conversion allocation is too large");
  }
  size_t scratch_offset = event_pointers_size == 0
      ? 0
      : ((event_pointers_size + scratch_alignment - 1) / scratch_alignment) * scratch_alignment;
  if (conversion->max_array_length > (SIZE_MAX - scratch_offset) / sizeof(span_event_array_scratch)) {
    rb_raise(rb_eNoMemError, "span event conversion allocation is too large");
  }
  /* One allocation means no second Ruby allocation can non-locally exit and
   * strand the first. rb_ensure owns it from the moment this call returns. */
  size_t allocation_size = scratch_offset + conversion->max_array_length * sizeof(span_event_array_scratch);
  if (allocation_size > 0) {
    conversion->allocation = ruby_xcalloc(1, allocation_size);
    conversion->events = (void **)conversion->allocation;
    conversion->array_scratch = (char *)conversion->allocation + scratch_offset;
  }

  build_native_events(conversion);
  /* Read Ruby ivars */
  VALUE rb_name      = rb_ivar_get(span, at_name_id);
  VALUE rb_service   = rb_ivar_get(span, at_service_id);
  VALUE rb_resource  = rb_ivar_get(span, at_resource_id);
  VALUE rb_type      = rb_ivar_get(span, at_type_id);
  VALUE rb_span_id   = rb_ivar_get(span, at_id_id);
  VALUE rb_parent_id = rb_ivar_get(span, at_parent_id_id);
  VALUE rb_trace_id  = rb_ivar_get(span, at_trace_id_id);
  VALUE rb_status    = rb_ivar_get(span, at_status_id);

  /* Validate scalar strings without borrowing their pointers. Link and
   * meta_struct normalization below can call arbitrary Ruby code that mutates
   * these strings and invalidates any prior RSTRING_PTR. */
  ENFORCE_TYPE(rb_name, T_STRING);
  if (rb_service != Qnil) ENFORCE_TYPE(rb_service, T_STRING);
  if (rb_resource != Qnil) ENFORCE_TYPE(rb_resource, T_STRING);
  if (rb_type != Qnil) ENFORCE_TYPE(rb_type, T_STRING);

  /* Convert scalars that may call Ruby. */
  uint64_t span_id   = NUM2ULL(rb_span_id);
  uint64_t parent_id = NUM2ULL(rb_parent_id);
  int32_t  error_val = NUM2INT(rb_status);

  trace_id_t trace_id = split_trace_id(rb_trace_id);
  if (owner->format == SPAN_FORMAT_V1 &&
      (trace_id.low != conversion->chunk_trace_id->low || trace_id.high != conversion->chunk_trace_id->high)) {
    rb_raise(rb_eArgError, "span trace_id does not match the trace_id of its V1 trace chunk");
  }

  /* start (ns) */
  int64_t start_ns = 0;
  VALUE rb_start_time = rb_ivar_get(span, at_start_time_id);
  if (rb_start_time != Qnil) {
    start_ns = time_to_nanos(rb_start_time);
  }

  /* duration (ns) */
  int64_t duration_ns = 0;
  VALUE rb_duration_ivar = rb_ivar_get(span, at_duration_id);
  if (rb_duration_ivar != Qnil) {
    duration_ns = (int64_t)(NUM2DBL(rb_duration_ivar) * 1e9);
  } else {
    VALUE dur = rb_funcall(span, id_duration_method, 0);
    if (dur != Qnil) duration_ns = (int64_t)(NUM2DBL(dur) * 1e9);
  }

  /* Structured-value and link normalization can call Ruby code. Prepare both
   * before borrowing scalar string pointers or allocating the Rust span. */
  prepared_metastruct metastruct = {0};
  prepare_metastruct(span, &metastruct);

  /* Snapshot canonical links and all string bytes before allocating Rust
   * state. rb_protect guarantees partial C-owned snapshots are reclaimed if a
   * default proc, to_hash, validation, or allocation raises. */
  VALUE rb_links = rb_ivar_get(span, at_links_id);
  if (RB_UNLIKELY(!RB_TYPE_P(rb_links, T_ARRAY))) {
    /* Read @links after prepare_metastruct so a meta_struct callback that
     * reassigns it is honoured. That ordering means this raise happens with
     * C-owned metastruct storage already allocated, which the caller's
     * free_raw_span ensure handler does not reclaim. */
    free_prepared_metastruct(&metastruct);
    ENFORCE_TYPE(rb_links, T_ARRAY);
  }
  span_links_snapshot links_snapshot = {
    .rb_links = rb_links,
  };
  if (RARRAY_LEN(rb_links) > 0) {
    int snapshot_state = 0;
    rb_protect(prepare_span_links_snapshot, (VALUE)&links_snapshot, &snapshot_state);
    if (snapshot_state) {
      free_span_links_snapshot(&links_snapshot);
      free_prepared_metastruct(&metastruct);
      rb_jump_tag(snapshot_state);
    }
  }

  VALUE rb_meta = rb_ivar_get(span, at_meta_id);
  hash_iter_ctx ctx = {.format = owner->format, .error = NULL, .skipped = 0};

  /* No Ruby callbacks occur between borrowing these pointers and the FFI call. */
  ddog_CharSlice name_s     = char_slice_from_ruby_string(rb_name);
  ddog_CharSlice service_s  = nullable_char_slice(rb_service);
  ddog_CharSlice resource_s = nullable_char_slice(rb_resource);
  ddog_CharSlice type_s     = nullable_char_slice(rb_type);

  /* Create Rust span and immediately consume the stable prepared values. */
  ddog_TraceExporterError *err;
  if (owner->format == SPAN_FORMAT_V1) {
    VALUE rb_env       = promotable_meta_string(rb_meta, meta_env_key);
    VALUE rb_version   = promotable_meta_string(rb_meta, meta_version_key);
    VALUE rb_component = promotable_meta_string(rb_meta, meta_component_key);
    uint32_t span_kind = v1_span_kind(promotable_meta_string(rb_meta, meta_span_kind_key));
    ctx.promoted = (v1_promoted_meta){
      .env       = rb_env != Qnil,
      .version   = rb_version != Qnil,
      .component = rb_component != Qnil,
      .span_kind = span_kind != V1_SPAN_KIND_UNSPECIFIED,
    };

    ddog_TracerSpanV1Fields fields = {
      .service   = service_s,
      .name      = name_s,
      .resource  = resource_s,
      .span_type = type_s,
      .env       = nullable_char_slice(rb_env),
      .version   = nullable_char_slice(rb_version),
      .component = nullable_char_slice(rb_component),
      .span_id   = span_id,
      .parent_id = parent_id,
      .start     = start_ns,
      .duration  = duration_ns,
      .error     = error_val != 0,
      .span_kind = span_kind,
    };
    ddog_TracerSpanV1 *native_span = NULL;
    err = ddog_tracer_span_v1_new(&native_span, &fields);
    owner->span = native_span;
  } else {
    ddog_TracerSpanFields fields = {
      .service        = service_s,
      .name           = name_s,
      .resource       = resource_s,
      .span_type      = type_s,
      .trace_id_low   = trace_id.low,
      .trace_id_high  = trace_id.high,
      .span_id        = span_id,
      .parent_id      = parent_id,
      .start          = start_ns,
      .duration       = duration_ns,
      .error          = error_val,
    };
    ddog_TracerSpan *native_span = NULL;
    err = ddog_tracer_span_new(&native_span, &fields);
    owner->span = native_span;
  }
  if (err != NULL) {
    free_span_links_snapshot(&links_snapshot);
    free_prepared_metastruct(&metastruct);
  }
  check_exporter_error("Failed to create TracerSpan", err);

  if (links_snapshot.link_count > 0) {
    ddog_Slice_TracerSpanLink links_slice = {
      .ptr = links_snapshot.ffi_links,
      .len = links_snapshot.link_count,
    };
    /* libdatadog validates link strings as UTF-8, matching the native meta
     * setters. A validation error rejects this span conversion and therefore the
     * complete batch; send_traces reports it as an InternalErrorResponse. */
    err = set_native_links(owner, links_slice);
    free_span_links_snapshot(&links_snapshot);
    if (err != NULL) free_prepared_metastruct(&metastruct);
    check_exporter_error("Failed to set span links", err);
  }
  set_prepared_metastruct(owner, &metastruct);

  for (long i = 0; i < conversion->event_count; i++) {
    err = add_native_event(owner, conversion->events[i]);
    conversion->events[i] = NULL; /* add_event consumes the event on every path. */
    check_exporter_error("Failed to attach span event", err);
  }

  ctx.span = owner->span;

  if (RB_TYPE_P(rb_meta, T_HASH) && RHASH_SIZE(rb_meta) > 0) {
    rb_hash_foreach(rb_meta, meta_iter_cb, (VALUE)&ctx);
    check_exporter_error("Failed to set span meta", ctx.error);
    if (ctx.skipped > 0) {
      log_warning(rb_sprintf(
          "Native trace exporter: skipped %ld non-string meta entries",
          ctx.skipped));
      ctx.skipped = 0;
    }
  }

  VALUE rb_metrics = rb_ivar_get(span, at_metrics_id);
  if (RB_TYPE_P(rb_metrics, T_HASH) && RHASH_SIZE(rb_metrics) > 0) {
    rb_hash_foreach(rb_metrics, metrics_iter_cb, (VALUE)&ctx);
    check_exporter_error("Failed to set span metric", ctx.error);
    if (ctx.skipped > 0) {
      log_warning(rb_sprintf(
          "Native trace exporter: skipped %ld non-numeric metrics entries",
          ctx.skipped));
    }
  }

  return Qnil;
}

static void convert_ruby_span_to_rust(VALUE span, VALUE native_events_supported, raw_span_owner *owner,
                                      const trace_id_t *chunk_trace_id) {
  span_conversion_ctx ctx = {
    .span = span,
    .normalized_events = Qnil,
    .owner = owner,
    .chunk_trace_id = chunk_trace_id,
  };
  if (native_events_supported == Qtrue) {
    ctx.normalized_events = normalize_span_events(span, &ctx.max_array_length);
    ctx.event_count = RARRAY_LEN(ctx.normalized_events);
  }

  rb_ensure(
      build_rust_span, (VALUE)&ctx,
      free_span_conversion, (VALUE)&ctx);
  RB_GC_GUARD(ctx.normalized_events);
}

static VALUE free_raw_span(VALUE arg) {
  raw_span_owner *owner = (raw_span_owner *)arg;
  if (owner->span != NULL) {
    if (owner->format == SPAN_FORMAT_V1) {
      ddog_tracer_span_v1_free((ddog_TracerSpanV1 *)owner->span);
    } else {
      ddog_tracer_span_free((ddog_TracerSpan *)owner->span);
    }
    owner->span = NULL;
  }
  return Qnil;
}

/* ========================================================================
 * TracerSpan._native_from_span
 * ======================================================================== */

typedef struct {
  VALUE span;
  raw_span_owner owner;
} wrap_span_ctx;

static VALUE convert_and_wrap_span(VALUE arg) {
  wrap_span_ctx *ctx = (wrap_span_ctx *)arg;
  convert_ruby_span_to_rust(ctx->span, Qtrue, &ctx->owner, NULL);

  VALUE wrapped = TypedData_Wrap_Struct(
      tracer_span_class, &tracer_span_typed_data, ctx->owner.span);
  ctx->owner.span = NULL;
  return wrapped;
}

static VALUE _native_from_span(DDTRACE_UNUSED VALUE klass, VALUE span) {
  wrap_span_ctx ctx = {.span = span, .owner = {.span = NULL, .format = SPAN_FORMAT_V04}};
  return rb_ensure(
      convert_and_wrap_span, (VALUE)&ctx,
      free_raw_span, (VALUE)&ctx.owner);
}

/* ========================================================================
 * Response class helpers
 * ======================================================================== */

/*
 * Build an error response, classifying the error code into the
 * Transport::Response categories:
 *
 *   HTTP_CLIENT  -> client_error? (4xx family)
 *   HTTP_SERVER  -> server_error? (5xx family)
 *   everything else -> internal_error?
 */
static VALUE create_error_response(ddog_TraceExporterErrorCode code,
                                    long trace_count) {
  VALUE kwargs = rb_hash_new();
  rb_hash_aset(kwargs, ID2SYM(kw_ok),             Qfalse);
  rb_hash_aset(kwargs, ID2SYM(kw_internal_error), (code != DDOG_TRACE_EXPORTER_ERROR_CODE_HTTP_CLIENT &&
                                                   code != DDOG_TRACE_EXPORTER_ERROR_CODE_HTTP_SERVER) ? Qtrue : Qfalse);
  rb_hash_aset(kwargs, ID2SYM(kw_server_error),   code == DDOG_TRACE_EXPORTER_ERROR_CODE_HTTP_SERVER ? Qtrue : Qfalse);
  rb_hash_aset(kwargs, ID2SYM(kw_client_error),   code == DDOG_TRACE_EXPORTER_ERROR_CODE_HTTP_CLIENT ? Qtrue : Qfalse);
  rb_hash_aset(kwargs, ID2SYM(kw_trace_count),    LONG2NUM(trace_count));
  return rb_funcallv_kw(response_class, id_new, 1, &kwargs, RB_PASS_KEYWORDS);
}

/*
 * Build a success response, optionally carrying the agent's response body
 * as +payload+.
 *
 * +payload+ is the raw HTTP response body returned by the Datadog Agent
 * (typically JSON containing +rate_by_service+).  It is surfaced here so
 * that callers matching the +Datadog::Core::Transport::Response+ interface
 * can parse service sampling rates, just as the Net::HTTP transport does.
 */
static VALUE create_ok_response(long trace_count, VALUE payload) {
  VALUE kwargs = rb_hash_new();
  rb_hash_aset(kwargs, ID2SYM(kw_ok),          Qtrue);
  rb_hash_aset(kwargs, ID2SYM(kw_trace_count), LONG2NUM(trace_count));
  rb_hash_aset(kwargs, ID2SYM(kw_payload),     payload);
  return rb_funcallv_kw(response_class, id_new, 1, &kwargs, RB_PASS_KEYWORDS);
}

/* ========================================================================
 * TraceExporter._native_new
 *
 * Creates a Rust TraceExporter with the given configuration.
 *
 * Ruby signature:
 *   TraceExporter._native_new(
 *     url:, tracer_version: nil, language: nil, language_version: nil,
 *     language_interpreter: nil, hostname: nil, env: nil,
 *     service: nil, version: nil, client_computed_stats: false,
 *     timeout_milliseconds: nil, v1_protocol: false) -> TraceExporter
 *
 * +url+ is required (String). Metadata arguments may be nil.
 * ======================================================================== */

static VALUE _native_exporter_new(
    int argc, VALUE *argv, DDTRACE_UNUSED VALUE klass
) {
  VALUE options;
  rb_scan_args(argc, argv, "0:", &options);
  if (options == Qnil) options = rb_hash_new();

  VALUE rb_url                  = rb_hash_fetch(options, ID2SYM(rb_intern("url")));
  VALUE rb_tracer_version       = rb_hash_fetch(options, ID2SYM(rb_intern("tracer_version")));
  VALUE rb_language             = rb_hash_fetch(options, ID2SYM(rb_intern("language")));
  VALUE rb_language_version     = rb_hash_fetch(options, ID2SYM(rb_intern("language_version")));
  VALUE rb_language_interpreter = rb_hash_fetch(options, ID2SYM(rb_intern("language_interpreter")));
  VALUE rb_hostname             = rb_hash_fetch(options, ID2SYM(rb_intern("hostname")));
  VALUE rb_env                  = rb_hash_fetch(options, ID2SYM(rb_intern("env")));
  VALUE rb_service              = rb_hash_fetch(options, ID2SYM(rb_intern("service")));
  VALUE rb_version              = rb_hash_fetch(options, ID2SYM(rb_intern("version")));
  VALUE rb_client_computed_stats = rb_hash_lookup2(options, ID2SYM(rb_intern("client_computed_stats")), Qfalse);
  VALUE rb_timeout_milliseconds = rb_hash_lookup2(options, ID2SYM(rb_intern("timeout_milliseconds")), Qnil);
  VALUE rb_v1_protocol          = rb_hash_lookup2(options, ID2SYM(rb_intern("v1_protocol")), Qfalse);

  /* Phase 1: validate types (may raise, no Rust resources yet) */
  ENFORCE_TYPE(rb_url, T_STRING);
  if (rb_tracer_version       != Qnil) ENFORCE_TYPE(rb_tracer_version,       T_STRING);
  if (rb_language             != Qnil) ENFORCE_TYPE(rb_language,             T_STRING);
  if (rb_language_version     != Qnil) ENFORCE_TYPE(rb_language_version,     T_STRING);
  if (rb_language_interpreter != Qnil) ENFORCE_TYPE(rb_language_interpreter, T_STRING);
  if (rb_hostname             != Qnil) ENFORCE_TYPE(rb_hostname,             T_STRING);
  if (rb_env                  != Qnil) ENFORCE_TYPE(rb_env,                  T_STRING);
  if (rb_service              != Qnil) ENFORCE_TYPE(rb_service,              T_STRING);
  if (rb_version              != Qnil) ENFORCE_TYPE(rb_version,              T_STRING);
  if (rb_client_computed_stats != Qtrue && rb_client_computed_stats != Qfalse) {
    rb_raise(rb_eTypeError, "client_computed_stats must be true or false");
  }
  if (rb_v1_protocol != Qtrue && rb_v1_protocol != Qfalse) {
    rb_raise(rb_eTypeError, "v1_protocol must be true or false");
  }

  long long timeout_milliseconds = 0;
  if (rb_timeout_milliseconds != Qnil) {
    if (!RB_TYPE_P(rb_timeout_milliseconds, T_FIXNUM) && !RB_TYPE_P(rb_timeout_milliseconds, T_BIGNUM)) {
      rb_raise(rb_eTypeError, "timeout_milliseconds must be an Integer or nil");
    }
    timeout_milliseconds = NUM2LL(rb_timeout_milliseconds);
    if (timeout_milliseconds < 0) {
      rb_raise(rb_eRangeError, "timeout_milliseconds must be non-negative");
    }
  }

  /* Phase 2: configure before creating the separately-owned runtime. Every
   * value below is already type-checked, so only libdatadog errors can raise
   * while the builder is live. */
  exporter_builder_t *builder = NULL;
  ddog_trace_exporter_builder_new(&builder);
  if (builder == NULL) {
    raise_error(rb_eRuntimeError, "Failed to create TraceExporter builder");
  }

  check_builder_error(builder, "Failed to select exporter observations",
                      ddog_trace_exporter_builder_enable_observations(builder));

  set_builder_field(builder, ddog_trace_exporter_builder_set_url,                  rb_url,                   "url");
  set_builder_field(builder, ddog_trace_exporter_builder_set_tracer_version,       rb_tracer_version,        "tracer_version");
  set_builder_field(builder, ddog_trace_exporter_builder_set_language,             rb_language,              "language");
  set_builder_field(builder, ddog_trace_exporter_builder_set_language_version,     rb_language_version,      "language_version");
  set_builder_field(builder, ddog_trace_exporter_builder_set_language_interpreter, rb_language_interpreter,  "language_interpreter");
  set_builder_field(builder, ddog_trace_exporter_builder_set_hostname,             rb_hostname,              "hostname");
  set_builder_field(builder, ddog_trace_exporter_builder_set_env,                  rb_env,                   "env");
  set_builder_field(builder, ddog_trace_exporter_builder_set_service,              rb_service,               "service");
  set_builder_field(builder, ddog_trace_exporter_builder_set_app_version,          rb_version,               "version");

  if (rb_timeout_milliseconds != Qnil) {
    check_builder_error(builder, "Failed to configure native transport timeout",
                        ddog_trace_exporter_builder_set_connection_timeout(builder, (uint64_t)timeout_milliseconds));
  }

  if (rb_client_computed_stats == Qtrue) {
    check_builder_error(builder, "Failed to configure client-computed stats",
                        ddog_trace_exporter_builder_set_client_computed_stats(builder));
  }

  /*
   * Adds the `Datadog-Client-Computed-Top-Level` header to trace requests, so the
   * Agent uses the tracer's `_dd.top_level` metric instead of recomputing
   * top-level spans per received chunk, which marks partially flushed children
   * whose parent is in another chunk as service entry spans.
   */
  check_builder_error(builder, "Failed to configure client-computed top-level",
                      ddog_trace_exporter_builder_set_client_computed_top_level(builder));

  /* libdatadog still negotiates V1 through the Agent's /info and downgrades
   * to v0.4 at serialization time when the Agent lacks /v1.0/traces. */
  if (rb_v1_protocol == Qtrue) {
    check_builder_error(builder, "Failed to enable the V1 trace protocol",
                        ddog_trace_exporter_builder_enable_v1_protocol(builder));
  }

  /*
   * Create a SharedRuntime and attach it to the builder before building the
   * exporter.  The exporter holds a clone of the runtime's Arc; we keep our
   * own handle in the wrapper to drive fork-safety hooks and to free it when
   * the exporter is collected.
   */
  const ddog_ForkSafeRuntime *runtime = NULL;
  ddog_SharedRuntimeFFIError *rt_err = ddog_shared_runtime_new(&runtime);
  if (rt_err != NULL) {
    ddog_trace_exporter_builder_free(builder);
    check_shared_runtime_error("Failed to create SharedRuntime", rt_err);
  }

  /*
   * Const asymmetry: ddog_shared_runtime_new yields a `const ddog_ForkSafeRuntime *`
   * but the setter takes a non-const pointer.  The setter only clones the Arc,
   * so casting away const here is safe.
   */
  ddog_TraceExporterError *attach_err = ddog_trace_exporter_builder_set_shared_runtime(
      builder, (ddog_ForkSafeRuntime *)runtime);
  if (attach_err != NULL) {
    ddog_shared_runtime_free(runtime);
    check_builder_error(builder, "Failed to attach SharedRuntime to builder", attach_err);
  }

  /* Phase 3: build consumes the builder on every path, including failure. */
  ddog_TraceExporter *exporter = NULL;
  ddog_TraceExporterError *err = ddog_trace_exporter_builder_build(builder, &exporter);
  builder = NULL;

  if (err) {
    ddog_shared_runtime_free(runtime);
    check_exporter_error("Failed to create TraceExporter", err);
  }

  trace_exporter_t *wrapper = ruby_xmalloc(sizeof(trace_exporter_t));
  wrapper->exporter = exporter;
  wrapper->runtime  = runtime;

  return TypedData_Wrap_Struct(trace_exporter_class, &trace_exporter_typed_data,
                               wrapper);
}

/* ========================================================================
 * Fork safety hooks
 *
 * These coordinate the tokio runtime lifecycle around process forks
 * (Puma, Unicorn, Passenger).
 * ======================================================================== */

static void *close_exporter_without_gvl(void *ptr) {
  trace_exporter_t *resources = ptr;
  if (resources->exporter != NULL) {
    ddog_trace_exporter_free(resources->exporter);
    resources->exporter = NULL;
  }
  if (resources->runtime != NULL) {
    ddog_shared_runtime_free(resources->runtime);
    resources->runtime = NULL;
  }
  return NULL;
}

static VALUE close_exporter_body(VALUE ptr) {
  rb_thread_call_without_gvl(close_exporter_without_gvl, (void *)ptr, NULL, NULL);
  return Qnil;
}

static VALUE close_exporter_ensure(VALUE ptr) {
  /* An interrupt may arrive before the no-GVL call starts. */
  close_exporter_without_gvl((void *)ptr);
  return Qnil;
}

static VALUE _native_close(VALUE self) {
  trace_exporter_t *wrapper;
  TypedData_Get_Struct(self, trace_exporter_t, &trace_exporter_typed_data, wrapper);
  if (wrapper == NULL) return Qnil;

  trace_exporter_t resources = *wrapper;
  wrapper->exporter = NULL;
  wrapper->runtime = NULL;
  rb_ensure(close_exporter_body, (VALUE)&resources, close_exporter_ensure, (VALUE)&resources);
  RB_GC_GUARD(self);
  return Qnil;
}

static VALUE _native_before_fork(VALUE self) {
  trace_exporter_t *wrapper;
  TypedData_Get_Struct(self, trace_exporter_t, &trace_exporter_typed_data, wrapper);
  if (wrapper == NULL || wrapper->runtime == NULL) return Qnil;
  ddog_SharedRuntimeFFIError *err = ddog_shared_runtime_before_fork(wrapper->runtime);
  check_shared_runtime_error("Failed to prepare for fork", err);
  return Qnil;
}

static VALUE _native_after_fork_in_parent(VALUE self) {
  trace_exporter_t *wrapper;
  TypedData_Get_Struct(self, trace_exporter_t, &trace_exporter_typed_data, wrapper);
  if (wrapper == NULL || wrapper->runtime == NULL) return Qnil;
  ddog_SharedRuntimeFFIError *err = ddog_shared_runtime_after_fork_parent(wrapper->runtime);
  check_shared_runtime_error("Failed to restore after fork in parent", err);
  return Qnil;
}

static VALUE _native_after_fork_in_child(VALUE self) {
  trace_exporter_t *wrapper;
  TypedData_Get_Struct(self, trace_exporter_t, &trace_exporter_typed_data, wrapper);
  if (wrapper == NULL || wrapper->runtime == NULL) return Qnil;
  ddog_SharedRuntimeFFIError *err = ddog_shared_runtime_after_fork_child(wrapper->runtime);
  check_shared_runtime_error("Failed to restore after fork in child", err);
  return Qnil;
}

/* ========================================================================
 * GVL-release helper for ddog_trace_exporter_send_trace_chunks
 *
 * The send call performs blocking network I/O.  Releasing the GVL lets
 * other Ruby threads (application code, test mock servers, etc.) run
 * while we wait for the agent's response.
 * ======================================================================== */

typedef struct {
  const ddog_TraceExporter       *exporter;
  void                           *chunks;  /* trace chunks of +format+ */
  span_format                     format;
  ddog_TraceExporterResponse     *response;
  ddog_TraceExporterObservations  observations;
  ddog_TraceExporterCancelToken  *cancel_token;  /* borrowed, not owned */
  ddog_TraceExporterErrorCode     error_code;
  bool                            failed;
  bool                            send_ran;
} send_chunks_args_t;

static void *send_chunks_without_gvl(void *data) {
  send_chunks_args_t *args = (send_chunks_args_t *)data;
  ddog_TraceExporterError *err = args->format == SPAN_FORMAT_V1
      ? ddog_trace_exporter_send_trace_chunks_v1_observed(
          args->exporter, (ddog_TracerTraceChunksV1 *)args->chunks, &args->response, &args->observations,
          args->cancel_token)
      : ddog_trace_exporter_send_trace_chunks_observed(
          args->exporter, (ddog_TracerTraceChunks *)args->chunks, &args->response, &args->observations,
          args->cancel_token);
  if (err != NULL) {
    args->error_code = err->code;
    args->failed = true;
    ddog_trace_exporter_error_free(err);
  }
  args->send_ran = true;
  return NULL;
}

/*
 * Unblock function: cooperatively cancel an in-flight send.
 *
 * Called by Ruby when an interrupt (Thread#kill, shutdown) fires while
 * the thread is inside rb_thread_call_without_gvl2.  Cancelling the
 * token causes the Rust HTTP pipeline to abort the in-flight request
 * and return promptly, which is not possible with RUBY_UBF_IO's
 * signal-based approach.
 */
static void interrupt_exporter_call(void *cancel_token) {
  ddog_trace_exporter_cancel_token_cancel(
      (const ddog_TraceExporterCancelToken *)cancel_token);
}

/*
 * Check for a pending Ruby exception without raising it.
 * Mirrors the profiling extension's check_if_pending_exception().
 */
static VALUE process_pending_interruptions(DDTRACE_UNUSED VALUE _) {
  rb_thread_check_ints();
  return Qnil;
}

__attribute__((warn_unused_result))
static int check_if_pending_exception(void) {
  int pending_exception;
  rb_protect(process_pending_interruptions, Qnil, &pending_exception);
  return pending_exception;
}

/* ========================================================================
 * TraceExporter#_native_send_traces
 *
 * Ruby signature:
 *   exporter._native_send_traces(traces, native_events_supported) -> Array[Response]
 *
 * +traces+ is an Array of Arrays of Spans:
 *   [[span, span, ...], [span, ...], ...]
 *
 * Each inner array maps to one trace chunk (Vec<Span> in Rust).
 *
 * exporter._native_send_traces_v1(traces, native_events_supported) builds
 * native V1 chunks instead. Each entry of +traces+ is
 *   [spans, sampling_priority, origin, sampling_mechanism]
 * where the last three are the chunk's dedicated V1 fields (nil when unset).
 *
 * On success returns [Response(ok: true, trace_count: N)].
 * On error returns [Response(ok: false, ...)].
 *
 * The optional block receives one observation Hash: the native report, or
 * cancelled drops when an interrupt prevented the native send from running.
 *
 * The chunk-building loop calls into Ruby (ENFORCE_TYPE,
 * convert_ruby_span_to_rust) which may raise.  We use rb_ensure so
 * that the Rust-allocated chunks are freed if an exception fires
 * before the send consumes them.
 * ======================================================================== */

/* Context shared between the body and ensure callbacks. */
typedef struct {
  const ddog_TraceExporter *exporter;
  VALUE                     traces;
  VALUE                     native_events_supported;
  long                      trace_count;
  size_t                    span_count;
  raw_span_owner            span_owner;  /* span_owner.format selects the model */
  void                     *chunks;  /* NULL after send consumes it */
  ddog_TraceExporterResponse *response;
} send_traces_ctx;

typedef struct {
  const ddog_TraceExporterObservations *report;  /* NULL when the send never ran */
  size_t cancelled_chunks;
  size_t cancelled_spans;
} send_outcome;

typedef struct {
  const send_outcome *outcome;
  VALUE block;
} observations_callback_args;

/* Only for chunks never handed to an HTTP attempt: a cancelled in-flight
 * request may still have been received, so it must not be reported here. */
static void add_cancelled_drop(VALUE values, size_t chunks, size_t spans) {
  if (chunks == 0) return;
  rb_hash_aset(values, ID2SYM(rb_intern_const("chunks_dropped_cancelled")), SIZET2NUM(chunks));
  if (spans == 0) return;
  rb_hash_aset(values, ID2SYM(rb_intern_const("spans_dropped_cancelled")), SIZET2NUM(spans));
  VALUE enqueued = ID2SYM(rb_intern_const("spans_enqueued_for_serialization"));
  rb_hash_aset(values, enqueued, ULL2NUM(NUM2ULL(rb_hash_lookup2(values, enqueued, INT2FIX(0))) + spans));
}

static VALUE yield_observations(VALUE arg) {
  observations_callback_args *callback = (observations_callback_args *)arg;
  const ddog_TraceExporterObservations *report = callback->outcome->report;
  VALUE values = rb_hash_new();
#define ADD_OBSERVATION(field) if (report != NULL && report->field > 0) rb_hash_aset(values, ID2SYM(rb_intern_const(#field)), ULL2NUM(report->field))
  ADD_OBSERVATION(requests_count);
  ADD_OBSERVATION(errors_network);
  ADD_OBSERVATION(errors_timeout);
  ADD_OBSERVATION(errors_status_code);
  ADD_OBSERVATION(bytes_sent);
  ADD_OBSERVATION(chunks_sent);
  ADD_OBSERVATION(chunks_dropped_serialization_error);
  ADD_OBSERVATION(chunks_dropped_send_failure);
  ADD_OBSERVATION(spans_enqueued_for_serialization);
  ADD_OBSERVATION(spans_dropped_serialization_error);
  ADD_OBSERVATION(spans_dropped_api_error);
  ADD_OBSERVATION(responses_count);
  ADD_OBSERVATION(status_code);
#undef ADD_OBSERVATION
  add_cancelled_drop(values, callback->outcome->cancelled_chunks, callback->outcome->cancelled_spans);
  return rb_proc_call_with_block(callback->block, 1, &values, Qnil);
}

static VALUE ignore_observation_error(DDTRACE_UNUSED VALUE arg, DDTRACE_UNUSED VALUE error) {
  return Qnil;
}

static VALUE protected_observations(RB_BLOCK_CALL_FUNC_ARGLIST(yielded, arg)) {
  (void)yielded;
  (void)argc;
  (void)argv;
  (void)blockarg;
  return rb_rescue2(yield_observations, arg, ignore_observation_error, Qnil,
      rb_eStandardError, (VALUE)0);
}

static VALUE forward_observations(VALUE arg) {
  observations_callback_args callback = {
    .outcome = (const send_outcome *)arg,
    .block = rb_block_proc(),
  };
  /* Deliver fresh interrupts after the callback's StandardError rescue has ended. */
  VALUE result = rb_block_call(rb_cThread, id_handle_interrupt, 1, &observation_interrupt_mask,
      protected_observations, (VALUE)&callback);
  RB_GC_GUARD(callback.block);
  return result;
}

static VALUE ensure_observations(VALUE arg) {
  int ignored_state = 0;
  /* The original interruption wins over any callback failure or non-local exit. */
  rb_protect(forward_observations, arg, &ignored_state);
  return Qnil;
}

static VALUE rethrow_interrupt(VALUE tag) {
  rb_jump_tag(FIX2INT(tag));
  return Qnil;
}

static void build_v04_chunks(send_traces_ctx *ctx) {
  ddog_TracerTraceChunks *chunks = (ddog_TracerTraceChunks *)ctx->chunks;

  for (long i = 0; i < ctx->trace_count; i++) {
    VALUE chunk_spans = rb_ary_entry(ctx->traces, i);
    ENFORCE_TYPE(chunk_spans, T_ARRAY);

    long span_count = RARRAY_LEN(chunk_spans);
    ctx->span_count += (size_t)span_count;
    /* Propagate a begin_chunk failure instead of swallowing it: continuing
     * would build an incomplete payload and still report success. rb_ensure
     * frees chunks on the raise. Today this only fails for an absurd
     * span_count, but a future libdatadog change (e.g. a fallible allocator)
     * could make it reachable. */
    ddog_TraceExporterError *begin_err =
        ddog_tracer_trace_chunks_begin_chunk(chunks, (size_t)span_count);
    check_exporter_error("Failed to begin trace chunk", begin_err);
    for (long j = 0; j < span_count; j++) {
      convert_ruby_span_to_rust(
          rb_ary_entry(chunk_spans, j), ctx->native_events_supported, &ctx->span_owner, NULL);

      ddog_TraceExporterError *push_err =
          ddog_tracer_trace_chunks_push_span(chunks, (ddog_TracerSpan *)ctx->span_owner.span);
      /* push_span consumes the span on every path. */
      ctx->span_owner.span = NULL;
      check_exporter_error("Failed to push span into trace chunk", push_err);
    }
  }
}

static long long fixnum_in_range(VALUE value, long long min, long long max, const char *name) {
  ENFORCE_TYPE(value, T_FIXNUM);
  long long number = (long long)FIX2LONG(value);
  if (number < min || number > max) {
    rb_raise(rb_eRangeError, "%s is out of range: %lld", name, number);
  }
  return number;
}

static void build_v1_chunks(send_traces_ctx *ctx) {
  ddog_TracerTraceChunksV1 *chunks = (ddog_TracerTraceChunksV1 *)ctx->chunks;

  for (long i = 0; i < ctx->trace_count; i++) {
    VALUE entry = rb_ary_entry(ctx->traces, i);
    ENFORCE_TYPE(entry, T_ARRAY);
    if (RARRAY_LEN(entry) != 4) {
      rb_raise(rb_eArgError, "V1 trace entries must be [spans, priority, origin, sampling_mechanism]");
    }
    VALUE chunk_spans  = rb_ary_entry(entry, 0);
    VALUE rb_priority  = rb_ary_entry(entry, 1);
    VALUE rb_origin    = rb_ary_entry(entry, 2);
    VALUE rb_mechanism = rb_ary_entry(entry, 3);
    ENFORCE_TYPE(chunk_spans, T_ARRAY);
    if (rb_origin != Qnil) ENFORCE_TYPE(rb_origin, T_STRING);
    long long priority = rb_priority == Qnil
        ? 0 : fixnum_in_range(rb_priority, INT32_MIN, INT32_MAX, "sampling priority");
    long long mechanism = rb_mechanism == Qnil
        ? 0 : fixnum_in_range(rb_mechanism, 0, UINT32_MAX, "sampling mechanism");

    long span_count = RARRAY_LEN(chunk_spans);
    ctx->span_count += (size_t)span_count;
    trace_id_t trace_id = {0, 0};
    if (span_count > 0) {
      trace_id = split_trace_id(rb_ivar_get(rb_ary_entry(chunk_spans, 0), at_trace_id_id));
    }

    /* No Ruby callbacks occur between borrowing the origin and begin_chunk copying it. */
    ddog_TracerTraceChunkV1Fields fields = {
      .trace_id_low           = trace_id.low,
      .trace_id_high          = trace_id.high,
      .priority               = (int32_t)priority,
      .has_priority           = rb_priority != Qnil,
      .origin                 = nullable_char_slice(rb_origin),
      .sampling_mechanism     = (uint32_t)mechanism,
      .has_sampling_mechanism = rb_mechanism != Qnil,
      .span_capacity          = (uintptr_t)span_count,
    };
    check_exporter_error("Failed to begin trace chunk",
                         ddog_tracer_trace_chunks_v1_begin_chunk(chunks, &fields));

    for (long j = 0; j < span_count; j++) {
      convert_ruby_span_to_rust(
          rb_ary_entry(chunk_spans, j), ctx->native_events_supported, &ctx->span_owner, &trace_id);

      ddog_TraceExporterError *push_err =
          ddog_tracer_trace_chunks_v1_push_span(chunks, (ddog_TracerSpanV1 *)ctx->span_owner.span);
      /* push_span consumes the span on every path. */
      ctx->span_owner.span = NULL;
      check_exporter_error("Failed to push span into trace chunk", push_err);
    }
  }
}

/*
 * Body: build trace chunks from Ruby spans, then send them.
 * Passed to rb_ensure as the "try" block.
 */
static VALUE build_and_send_traces(VALUE arg) {
  send_traces_ctx *ctx = (send_traces_ctx *)arg;

  if (ctx->span_owner.format == SPAN_FORMAT_V1) {
    build_v1_chunks(ctx);
  } else {
    build_v04_chunks(ctx);
  }

  /*
   * Send with the GVL released so other Ruby threads run during I/O.
   *
   * Custom behaviour of this call site:
   *  - We use the gvl2 variant precisely because it does NOT auto-raise a
   *    pending interrupt on return: the send consumes chunks and allocates
   *    a Rust response, so we must inspect/free those before letting any
   *    exception propagate (otherwise they leak).
   *  - The unblock function cancels a per-send cancellation token, which
   *    cooperatively aborts the in-flight Rust HTTP request (RUBY_UBF_IO
   *    could not cancel the Rust pipeline).
   *  - An interrupt can make gvl2 return before send_chunks_without_gvl
   *    runs, so we loop until the send actually executes or an exception
   *    is pending.
   */
  ddog_TraceExporterCancelToken *cancel_token =
      ddog_trace_exporter_cancel_token_new();

  send_chunks_args_t args = {
    .exporter     = ctx->exporter,
    .chunks       = ctx->chunks,
    .format       = ctx->span_owner.format,
    .response     = NULL,
    .cancel_token = cancel_token,
    .failed       = false,
    .send_ran     = false,
  };

  int pending_exception = 0;
  while (!args.send_ran && !pending_exception) {
    rb_thread_call_without_gvl2(
        send_chunks_without_gvl, &args,
        interrupt_exporter_call, cancel_token);

    if (!args.send_ran) {
      pending_exception = check_if_pending_exception();
    }
  }

  ddog_trace_exporter_cancel_token_drop(cancel_token);
  /* Only null chunks when the send actually ran and consumed them.
   * If an interrupt fired before the send executed, chunks are still
   * live and the ensure handler must free them. */
  if (args.send_ran) {
    ctx->chunks = NULL;
  }
  ctx->response = args.response;

  /* A completed send can race with cancellation; retain its report while unwinding. */
  if (!pending_exception) {
    pending_exception = check_if_pending_exception();
  }
  if (rb_block_given_p()) {
    /* A send that never ran left only an interrupt, and the chunks are freed unsent. */
    send_outcome outcome = args.send_ran
        ? (send_outcome){.report = &args.observations}
        : (send_outcome){.cancelled_chunks = (size_t)ctx->trace_count, .cancelled_spans = ctx->span_count};
    if (pending_exception) {
      /* rb_ensure preserves Thread#kill's fatal sentinel, which rb_set_errinfo cannot restore. */
      rb_ensure(rethrow_interrupt, INT2FIX(pending_exception),
          ensure_observations, (VALUE)&outcome);
    } else {
      forward_observations((VALUE)&outcome);
    }
  }
  if (pending_exception) {
    rb_jump_tag(pending_exception);
  }

  /* Extract the response body as a Ruby string before freeing. */
  VALUE payload = Qnil;
  if (args.response != NULL) {
    ddog_ByteSlice body = ddog_trace_exporter_response_get_body(args.response);
    if (body.len > 0) {
      payload = rb_str_new((const char *)body.ptr, (long)body.len);
    }
    ddog_trace_exporter_response_free(args.response);
    ctx->response = NULL;
    args.response = NULL;
  }

  if (args.failed) {
    VALUE err_resp = create_error_response(args.error_code, ctx->trace_count);
    return rb_ary_new_from_args(1, err_resp);
  }

  VALUE ok_resp = create_ok_response(ctx->trace_count, payload);
  return rb_ary_new_from_args(1, ok_resp);
}

/*
 * Ensure: free the current raw span and any chunks not consumed by the send.
 * This runs whether build_and_send_traces returned normally or raised.
 */
static VALUE free_send_resources(VALUE arg) {
  send_traces_ctx *ctx = (send_traces_ctx *)arg;
  free_raw_span((VALUE)&ctx->span_owner);
  if (ctx->response != NULL) {
    ddog_trace_exporter_response_free(ctx->response);
    ctx->response = NULL;
  }
  if (ctx->chunks != NULL) {
    if (ctx->span_owner.format == SPAN_FORMAT_V1) {
      ddog_tracer_trace_chunks_v1_free((ddog_TracerTraceChunksV1 *)ctx->chunks);
    } else {
      ddog_tracer_trace_chunks_free((ddog_TracerTraceChunks *)ctx->chunks);
    }
    ctx->chunks = NULL;
  }
  return Qnil;
}

static VALUE send_traces(VALUE self, VALUE traces, VALUE native_events_supported, span_format format) {
  ENFORCE_TYPE(traces, T_ARRAY);
  if (native_events_supported != Qtrue && native_events_supported != Qfalse) {
    rb_raise(rb_eTypeError, "native_events_supported must be true or false");
  }

  trace_exporter_t *wrapper;
  TypedData_Get_Struct(self, trace_exporter_t, &trace_exporter_typed_data,
                       wrapper);
  if (wrapper == NULL || wrapper->exporter == NULL) {
    raise_error(rb_eRuntimeError,
                "TraceExporter has not been initialized or was already freed");
  }

  long trace_count = RARRAY_LEN(traces);

  /* Empty batch -> empty response (matches existing transport behaviour) */
  if (trace_count == 0) {
    return rb_ary_new();
  }

  /* Allocate trace chunks */
  void *chunks = NULL;
  ddog_TraceExporterError *chunks_err;
  if (format == SPAN_FORMAT_V1) {
    ddog_TracerTraceChunksV1 *v1_chunks = NULL;
    chunks_err = ddog_tracer_trace_chunks_v1_new((size_t)trace_count, &v1_chunks);
    chunks = v1_chunks;
  } else {
    ddog_TracerTraceChunks *v04_chunks = NULL;
    chunks_err = ddog_tracer_trace_chunks_new((size_t)trace_count, &v04_chunks);
    chunks = v04_chunks;
  }
  if (chunks_err != NULL) {
    ddog_trace_exporter_error_free(chunks_err);
    raise_error(rb_eRuntimeError, "Failed to allocate trace chunks");
  }

  send_traces_ctx ctx = {
    .exporter    = wrapper->exporter,
    .traces      = traces,
    .native_events_supported = native_events_supported,
    .trace_count = trace_count,
    .span_owner  = {.span = NULL, .format = format},
    .chunks      = chunks,
  };

  return rb_ensure(
      build_and_send_traces, (VALUE)&ctx,
      free_send_resources, (VALUE)&ctx);
}

static VALUE _native_send_traces(VALUE self, VALUE traces, VALUE native_events_supported) {
  return send_traces(self, traces, native_events_supported, SPAN_FORMAT_V04);
}

static VALUE _native_send_traces_v1(VALUE self, VALUE traces, VALUE native_events_supported) {
  return send_traces(self, traces, native_events_supported, SPAN_FORMAT_V1);
}

/* ========================================================================
 * Initialization
 * ======================================================================== */

void trace_exporter_init(VALUE tracing_module) {
  id_handle_interrupt = rb_intern("handle_interrupt");
  observation_interrupt_mask = rb_hash_new();
  rb_hash_aset(observation_interrupt_mask, rb_cObject, ID2SYM(rb_intern("never")));
  rb_obj_freeze(observation_interrupt_mask);
  rb_global_variable(&observation_interrupt_mask);

  /* -- Module hierarchy -- */
  VALUE transport_module = rb_define_module_under(tracing_module, "Transport");
  VALUE native_module =
      rb_define_module_under(transport_module, "Native");

  /* ----------------------------------------------------------------
   * TracerSpan class
   * ---------------------------------------------------------------- */
  tracer_span_class =
      rb_define_class_under(native_module, "TracerSpan", rb_cObject);
  rb_undef_alloc_func(tracer_span_class);

  /* Factory */
  rb_define_singleton_method(tracer_span_class, "_native_from_span",
                             _native_from_span, 1);

  /* ----------------------------------------------------------------
   * TraceExporter class
   * ---------------------------------------------------------------- */
  trace_exporter_class =
      rb_define_class_under(native_module, "TraceExporter", rb_cObject);
  rb_undef_alloc_func(trace_exporter_class);

  /* Factory: _native_new(url:, tracer_version:, ...) */
  rb_define_singleton_method(trace_exporter_class, "_native_new",
                             _native_exporter_new, -1);

  /* Instance: _native_send_traces(traces, native_events_supported) -> Array[Response] */
  rb_define_method(trace_exporter_class, "_native_send_traces",
                   _native_send_traces, 2);
  /* Instance: _native_send_traces_v1(traces, native_events_supported) -> Array[Response] */
  rb_define_method(trace_exporter_class, "_native_send_traces_v1",
                   _native_send_traces_v1, 2);
  rb_define_method(trace_exporter_class, "_native_close", _native_close, 0);

  /* Instance: fork safety hooks */
  rb_define_method(trace_exporter_class, "_native_before_fork",
                   _native_before_fork, 0);
  rb_define_method(trace_exporter_class, "_native_after_fork_in_parent",
                   _native_after_fork_in_parent, 0);
  rb_define_method(trace_exporter_class, "_native_after_fork_in_child",
                   _native_after_fork_in_child, 0);

  /* ----------------------------------------------------------------
   * Response class (defined in Ruby, loaded lazily)
   *
   * We resolve it here so create_ok_response / create_error_response
   * can call Response.new without repeated const lookups.
   * ---------------------------------------------------------------- */
  rb_require("datadog/tracing/transport/native/response");
  response_class =
      rb_const_get(native_module, rb_intern("Response"));
  rb_global_variable(&response_class);

  /* ----------------------------------------------------------------
   * Cache Ruby intern IDs
   * ---------------------------------------------------------------- */

  /* Span ivars */
  at_name_id       = rb_intern("@name");
  at_service_id    = rb_intern("@service");
  at_resource_id   = rb_intern("@resource");
  at_type_id       = rb_intern("@type");
  at_id_id         = rb_intern("@id");
  at_parent_id_id  = rb_intern("@parent_id");
  at_trace_id_id   = rb_intern("@trace_id");
  at_start_time_id = rb_intern("@start_time");
  at_duration_id   = rb_intern("@duration");
  at_status_id     = rb_intern("@status");
  at_meta_id       = rb_intern("@meta");
  at_metrics_id    = rb_intern("@metrics");
  at_events_id     = rb_intern("@events");
  at_links_id      = rb_intern("@links");
  at_metastruct_id = rb_intern("@metastruct");

  /* Methods */
  id_duration_method = rb_intern("duration");
  id_to_a             = rb_intern("to_a");
  id_to_native_format = rb_intern("to_native_format");
  id_to_hash          = rb_intern("to_hash");
  id_to_h             = rb_intern("to_h");
  id_negative_p       = rb_intern("negative?");

  event_name_key = rb_str_new_cstr("name");
  event_time_key = rb_str_new_cstr("time_unix_nano");
  event_attributes_key = rb_str_new_cstr("attributes");
  rb_global_variable(&event_name_key);
  rb_global_variable(&event_time_key);
  rb_global_variable(&event_attributes_key);

  rb_global_variable(&meta_env_key);
  rb_global_variable(&meta_version_key);
  rb_global_variable(&meta_component_key);
  rb_global_variable(&meta_span_kind_key);
  meta_env_key = rb_obj_freeze(rb_str_new_cstr("env"));
  meta_version_key = rb_obj_freeze(rb_str_new_cstr("version"));
  meta_component_key = rb_obj_freeze(rb_str_new_cstr("component"));
  meta_span_kind_key = rb_obj_freeze(rb_str_new_cstr("span.kind"));
  event_type_id = rb_intern("type");
  event_string_value_id = rb_intern("string_value");
  event_bool_value_id = rb_intern("bool_value");
  event_int_value_id = rb_intern("int_value");
  event_double_value_id = rb_intern("double_value");
  event_array_value_id = rb_intern("array_value");
  event_values_id = rb_intern("values");

  /* SpanLink#to_hash fields */
  link_trace_id_id      = rb_intern("trace_id");
  link_trace_id_high_id = rb_intern("trace_id_high");
  link_span_id_id       = rb_intern("span_id");
  link_attributes_id    = rb_intern("attributes");
  link_tracestate_id    = rb_intern("tracestate");
  link_flags_id         = rb_intern("flags");

  /* Response.new */
  id_new = rb_intern("new");

  /* Response keyword-argument IDs */
  kw_ok             = rb_intern("ok");
  kw_internal_error = rb_intern("internal_error");
  kw_server_error   = rb_intern("server_error");
  kw_client_error   = rb_intern("client_error");
  kw_trace_count    = rb_intern("trace_count");
  kw_payload        = rb_intern("payload");
}
