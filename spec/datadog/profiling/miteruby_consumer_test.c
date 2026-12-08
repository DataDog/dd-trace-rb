#define _GNU_SOURCE 1
#include <ruby.h>

static void test_mark_locations(const VALUE *start, const VALUE *end);
#define rb_gc_mark_locations test_mark_locations
#include "miteruby_test_support.h"
#undef rb_gc_mark_locations
#include "../../../ext/datadog_profiling_native_extension/miteruby/pprof/pprof_fragments.pb.c"
#include <string.h>
#include <unistd.h>

void setup_signal_handler_init(VALUE profiling_module);

static const char *failed_allocation_name;
static void assert_consumer_storage_full(void);
static void assert_function_storage_full(void);

static void *test_allocator_alloc(size_t size, const char *name) {
  if (failed_allocation_name != NULL && strcmp(name, failed_allocation_name) == 0) return NULL;
  return miteruby_allocator_alloc(size, name);
}

#define miteruby_allocator_alloc test_allocator_alloc
#include "../../../ext/datadog_profiling_native_extension/miteruby/stack_dedup.c"
#include "../../../ext/datadog_profiling_native_extension/miteruby/consumer.c"
#undef miteruby_allocator_alloc

#include "../../../ext/datadog_profiling_native_extension/miteruby/pprof/zstd.c"
#include "../../../ext/datadog_profiling_native_extension/miteruby/serializer.c"

#undef NDEBUG
#include <assert.h>
#include "c_test_helpers.h"
#include <stdio.h>

static bool testing_consumer_mark;
static const VALUE *marked_start;
static const VALUE *marked_end;

static void test_mark_locations(const VALUE *start, const VALUE *end) {
  if (!testing_consumer_mark) {
    rb_gc_mark_locations(start, end);
    return;
  }
  marked_start = start;
  marked_end = end;
}

static void miteruby_raw_events_queue_mark(miteruby_raw_events_queue_t *raw_events_queue) {
  assert(testing_consumer_mark && raw_events_queue == consumer_state.raw_events_queue);
}

typedef union {
  miteruby_event_stack_sample_t event;
  uint64_t words[16];
} sample_storage;

static miteruby_event_deduped_sample_t *event_at(size_t index) {
  size_t pos = 0;
  while (index-- > 0) {
    miteruby_event_deduped_sample_t *event = (miteruby_event_deduped_sample_t *)(consumer_state.interned_events_queue->data + pos);
    assert(event->header.size_bytes >= sizeof(*event));
    pos += event->header.size_bytes;
  }
  return (miteruby_event_deduped_sample_t *)(consumer_state.interned_events_queue->data + pos);
}

static size_t interned_event_count(void) {
  size_t count = 0;
  for (size_t pos = 0; pos < consumer_state.interned_events_queue->pos; count++) {
    miteruby_event_deduped_sample_t *event = (miteruby_event_deduped_sample_t *)(consumer_state.interned_events_queue->data + pos);
    assert(event->header.size_bytes >= sizeof(*event));
    pos += event->header.size_bytes;
  }
  return count;
}

static miteruby_stack_t get_stack(miteruby_stack_dedup_offset_t stack_offset) {
  return miteruby_stack_dedup_get(consumer_state.interned_events_queue, stack_offset);
}

static miteruby_stack_dedup_result_t reserve_stack(uint16_t frame_count, miteruby_stack_hash_t hash) {
  return miteruby_stack_dedup_get_or_reserve(
    MITERUBY_KIND_STACK_SAMPLE, frame_count, hash, consumer_state.interned_events_queue
  );
}

static bool commit_stack(miteruby_stack_dedup_offset_t stack_offset, miteruby_stack_hash_t hash, const uint8_t *end) {
  if (!miteruby_stack_dedup_commit(consumer_state.interned_events_queue, stack_offset, hash, end)) return false;
  miteruby_event_deduped_sample_t *event = (miteruby_event_deduped_sample_t *)(consumer_state.interned_events_queue->data + stack_offset.offset);
  event->stack_offset = stack_offset;
  consumer_state.interned_events_queue->pos += event->header.size_bytes;
  return true;
}

static void reset_stacks(void) {
  miteruby_stack_dedup_reset();
  consumer_state.interned_events_queue->pos = 0;
}

static miteruby_bytecode_pos_t *bytecode_positions_for(miteruby_event_stack_sample_t *event) {
  return (miteruby_bytecode_pos_t *)&event->frames[event->header.frame_count];
}

static miteruby_location_id_t stack_location_id(miteruby_stack_t stack, uint16_t index) {
  assert(index < stack.frame_count);
  const uint8_t *cursor = stack.ids;
  miteruby_location_id_t id = {0};
  for (uint16_t i = 0; i <= index; i++) {
    assert(miteruby_compressed_deltas_read(id.value, &id.value, &cursor, stack.end));
  }
  if (index + 1 == stack.frame_count) assert(cursor == stack.end);
  return id;
}

static const uint8_t *fill_max_size_ids(miteruby_stack_t stack) {
  uint8_t *cursor = stack.ids;
  uint20_t previous = {0};
  for (uint16_t i = 0; i < stack.frame_count; i++) {
    uint20_t current = {.value = i % 2 == 0 ? UINT20_MAX : 0};
    assert(miteruby_compressed_deltas_write(previous, current, &cursor, stack.end));
    previous = current;
  }
  assert(cursor == stack.end);
  return cursor;
}

static size_t mapped_allocation_size(const void *allocation) {
  if (allocation == NULL) return 0;
  size_t size = miteruby_allocator_alloc_size(allocation) + 16;
  size_t page_size = (size_t)sysconf(_SC_PAGESIZE);
  return ((size + page_size - 1) / page_size) * page_size;
}

static void assert_allocation_accounting(void) {
  assert(consumer_state.interned_threads.array.count == interned_threads_set_index_size(&consumer_state.interned_threads.index));
  assert(consumer_state.interned_locations.array.count == interned_locations_set_index_size(&consumer_state.interned_locations.index));
  assert(consumer_state.interned_functions.array.count == interned_functions_set_index_size(&consumer_state.interned_functions.index));
  assert(miteruby_allocator_currently_allocated_bytes_stat() ==
    mapped_allocation_size(consumer_state.raw_events_queue) +
    mapped_allocation_size(consumer_state.interned_threads.index.buckets) +
    mapped_allocation_size(consumer_state.interned_threads.array.entries) +
    mapped_allocation_size(consumer_state.interned_functions.index.buckets) +
    mapped_allocation_size(consumer_state.interned_functions.array.entries) +
    mapped_allocation_size(consumer_state.interned_locations.index.buckets) +
    mapped_allocation_size(consumer_state.interned_locations.array.entries) +
    mapped_allocation_size(stack_dedup_state.unique_stacks.buckets) +
    mapped_allocation_size(consumer_state.interned_events_queue));
  assert(consumer_size(&consumer_state) == sizeof(consumer_state) + sizeof(stack_dedup_state.unique_stacks) +
    miteruby_allocator_alloc_size(consumer_state.raw_events_queue) +
    miteruby_allocator_alloc_size(consumer_state.interned_threads.index.buckets) +
    miteruby_allocator_alloc_size(consumer_state.interned_threads.array.entries) +
    miteruby_allocator_alloc_size(consumer_state.interned_functions.index.buckets) +
    miteruby_allocator_alloc_size(consumer_state.interned_functions.array.entries) +
    miteruby_allocator_alloc_size(consumer_state.interned_locations.index.buckets) +
    miteruby_allocator_alloc_size(consumer_state.interned_locations.array.entries) +
    miteruby_allocator_alloc_size(stack_dedup_state.unique_stacks.buckets) +
    miteruby_allocator_alloc_size(consumer_state.interned_events_queue));
}

static VALUE initialize_consumer(DDTRACE_UNUSED VALUE unused) {
  miteruby_consumer_init();
  return Qnil;
}

static VALUE reset_consumer(DDTRACE_UNUSED VALUE unused) {
  miteruby_consumer_reset();
  return Qnil;
}

static void assert_runtime_error(VALUE (*operation)(VALUE), const char *message) {
  int status = 0;
  rb_protect(operation, Qnil, &status);
  assert(status != 0);
  VALUE error = rb_errinfo();
  assert(rb_obj_is_kind_of(error, rb_eRuntimeError));
  VALUE actual_message = rb_funcall(error, rb_intern("message"), 0);
  assert(strcmp(StringValueCStr(actual_message), message) == 0);
  rb_set_errinfo(Qnil);
}

static void *check_consumer_mutex_unlocked(DDTRACE_UNUSED void *unused) {
  assert(pthread_mutex_trylock(&consumer_state.mutex) == 0);
  assert(pthread_mutex_unlock(&consumer_state.mutex) == 0);
  return NULL;
}

static void test_consumer_mutex_recursive(void) {
  mutex_lock(&consumer_state.mutex);
  assert(pthread_mutex_trylock(&consumer_state.mutex) == 0);
  mutex_unlock(&consumer_state.mutex);
  mutex_unlock(&consumer_state.mutex);

  pthread_t thread;
  assert(pthread_create(&thread, NULL, check_consumer_mutex_unlocked, NULL) == 0);
  assert(pthread_join(thread, NULL) == 0);
}

static void test_reset_failure(const char *allocation, const char *message) {
  miteruby_consumer_reset();
  sample_storage storage = {0};
  storage.event.header.frame_count = 1;
  storage.event.header.thread.value = Qnil;
  storage.event.frames[0].cme = (const rb_callable_method_entry_t *)&storage.words[14];
  storage.event.frames[0].iseq = (const rb_iseq_t *)&storage.words[15];
  assert(intern_event(&storage.event.header) == MITERUBY_CONSUMER_OK);

  miteruby_location_t *locations = consumer_state.interned_locations.array.entries;
  miteruby_interned_events_queue_t *queue = consumer_state.interned_events_queue;
  miteruby_interned_functions_array_t *array = &consumer_state.interned_functions.array;
  miteruby_function_t *entries = array->entries;
  size_t events_count = interned_event_count();
  size_t capacity = consumer_state.interned_events_queue->capacity;
  size_t function_count = interned_functions_set_index_size(&consumer_state.interned_functions.index);
  size_t threads_count = consumer_state.interned_threads.array.count;
  size_t stacks_count = verstable_unique_stacks_map_size(&stack_dedup_state.unique_stacks);
  size_t pos = consumer_state.interned_events_queue->pos;
  size_t allocated_bytes = miteruby_allocator_currently_allocated_bytes_stat();
  assert(events_count > 0 && stacks_count > 0 && threads_count > 0 && function_count > 0);

  failed_allocation_name = allocation;
  assert_runtime_error(reset_consumer, message);
  failed_allocation_name = NULL;

  assert(consumer_state.interned_locations.array.entries == locations && consumer_state.interned_locations.array.count == 1);
  assert(consumer_state.interned_locations.array.capacity == INTERNED_LOCATIONS_ARRAY_CAPACITY);
  assert(consumer_state.interned_locations.index.ctx == &consumer_state.interned_locations.array);
  assert(consumer_state.interned_events_queue == queue);
  assert(array->entries == entries && array->count == 1);
  assert(array->capacity == INTERNED_FUNCTIONS_ARRAY_CAPACITY);
  assert(array->entries[0].cme == storage.event.frames[0].cme && array->entries[0].iseq == storage.event.frames[0].iseq);
  // A failed reset leaves the consumer untouched.
  assert(interned_event_count() == events_count);
  assert(consumer_state.interned_events_queue->capacity == capacity);
  assert(consumer_state.interned_threads.array.count == threads_count);
  assert(interned_functions_set_index_size(&consumer_state.interned_functions.index) == function_count);
  assert(consumer_state.interned_events_queue->pos == pos);
  assert(verstable_unique_stacks_map_size(&stack_dedup_state.unique_stacks) == stacks_count);
  assert(miteruby_allocator_currently_allocated_bytes_stat() == allocated_bytes);
  assert_allocation_accounting();

  pthread_t thread;
  assert(pthread_create(&thread, NULL, check_consumer_mutex_unlocked, NULL) == 0);
  assert(pthread_join(thread, NULL) == 0);

  assert(intern_event(&storage.event.header) == MITERUBY_CONSUMER_OK);
  assert(interned_event_count() == events_count + 1);
  miteruby_stack_t stack = get_stack(event_at(events_count)->stack_offset);
  assert(stack.frame_count == 1);
  miteruby_location_t location = consumer_state.interned_locations.array.entries[stack_location_id(stack, 0).value.value];
  miteruby_function_t function = consumer_state.interned_functions.array.entries[location.function_id.value];
  assert(function.cme == storage.event.frames[0].cme && function.iseq == storage.event.frames[0].iseq);
  assert(location.bytecode_pos.value == bytecode_positions_for(&storage.event)[0].value);

  miteruby_consumer_reset();
  assert(interned_event_count() == 0);
  assert(array->count == 0 && array->capacity == INTERNED_FUNCTIONS_ARRAY_CAPACITY);
  assert(verstable_unique_stacks_map_size(&stack_dedup_state.unique_stacks) == 0);
  assert(consumer_state.interned_threads.array.count == 0);
  assert(interned_functions_set_index_size(&consumer_state.interned_functions.index) == 0);
  assert_allocation_accounting();
}

static miteruby_stack_dedup_offset_t assert_dedup(const miteruby_event_stack_sample_t *event, bool inserted) {
  miteruby_stack_hash_t stack_hash = miteruby_stack_hash(event);
  size_t pos = consumer_state.interned_events_queue->pos;
  size_t count = verstable_unique_stacks_map_size(&stack_dedup_state.unique_stacks);
  miteruby_stack_dedup_result_t result = reserve_stack(event->header.frame_count, stack_hash);
  assert(!result.error_storage_full);
  assert(result.ok.reserved == inserted);
  assert(consumer_state.interned_events_queue->pos == pos);
  assert(verstable_unique_stacks_map_size(&stack_dedup_state.unique_stacks) == count);
  if (inserted) {
    assert(result.ok.stack.ids != NULL);
    const miteruby_bytecode_pos_t *bytecode_positions = (const miteruby_bytecode_pos_t *)&event->frames[event->header.frame_count];
    uint8_t *cursor = result.ok.stack.ids;
    uint20_t previous = {0};
    for (uint16_t i = 0; i < event->header.frame_count; i++) {
      uint20_t current = {.value = bytecode_positions[i].value + i};
      assert(miteruby_compressed_deltas_write(previous, current, &cursor, result.ok.stack.end));
      previous = current;
    }
    assert(commit_stack(result.ok.stack_offset, stack_hash, cursor));
  } else {
    assert(result.ok.stack.ids == NULL);
  }
  verstable_unique_stacks_map_itr entry = verstable_unique_stacks_map_get(
    &stack_dedup_state.unique_stacks, stack_hash
  );
  assert(!verstable_unique_stacks_map_is_end(entry));
  assert(entry.data->val.offset == result.ok.stack_offset.offset);
  return result.ok.stack_offset;
}

static void test_empty_stack_before_nonempty(void) {
  sample_storage storage = {0};
  miteruby_event_stack_sample_t *event = &storage.event;
  assert(assert_dedup(&(miteruby_event_stack_sample_t) {0}, true).offset == 0);
  assert(assert_dedup(&(miteruby_event_stack_sample_t) {0}, false).offset == 0);
  assert(consumer_state.interned_events_queue->pos == 40);
  assert(get_stack((miteruby_stack_dedup_offset_t) {.offset = 0}).frame_count == 0);

  event->header.frame_count = 1;
  bytecode_positions_for(event)[0].value = 7;
  assert(assert_dedup(event, true).offset == 40);
  assert(consumer_state.interned_events_queue->pos == 80);
  miteruby_stack_t stored = get_stack((miteruby_stack_dedup_offset_t) {.offset = 40});
  assert(stored.frame_count == 1);
  assert(stack_location_id(stored, 0).value.value == 7);
  assert(assert_dedup(&(miteruby_event_stack_sample_t) {0}, false).offset == 0);
  assert(get_stack((miteruby_stack_dedup_offset_t) {.offset = 0}).frame_count == 0);
  assert(assert_dedup(event, false).offset == 40);
  assert(consumer_state.interned_events_queue->pos == 80);
  assert(verstable_unique_stacks_map_size(&stack_dedup_state.unique_stacks) == 2);
  event->header.frame_count = 2;
  bytecode_positions_for(event)[0].value = 9;
  bytecode_positions_for(event)[1].value = 8;
  assert(assert_dedup(event, true).offset == 80);
  stored = get_stack((miteruby_stack_dedup_offset_t) {.offset = 80});
  assert(stack_location_id(stored, 0).value.value == 9 && stack_location_id(stored, 1).value.value == 9);
  assert(consumer_state.interned_events_queue->pos == 120);
  reset_stacks();
}

static void test_stack_identity(void) {
  sample_storage storage = {0};
  miteruby_event_stack_sample_t *event = &storage.event;
  event->header.frame_count = 2;
  event->header.size_words = 72 / 8;
  event->frames[0].cme = (const rb_callable_method_entry_t *)&storage.words[14];
  event->frames[0].iseq = (const rb_iseq_t *)&storage.words[15];
  bytecode_positions_for(event)[0].value = 12;
  bytecode_positions_for(event)[1].value = UINT16_MAX;

  miteruby_stack_dedup_offset_t first = assert_dedup(event, true);
  assert(first.offset == 0);
  size_t used = consumer_state.interned_events_queue->pos;
  assert(used == 40);
  size_t data_size = 2 * (sizeof(miteruby_function_t) + sizeof(miteruby_bytecode_pos_t));
  assert(stack_location_id(get_stack(first), 0).value.value == 12 && stack_location_id(get_stack(first), 1).value.value == UINT16_MAX + 1U);
  sample_storage duplicate = storage;
  duplicate.event.header.timestamp.ns = 123;
  duplicate.event.header.cpu_time.ns = 456;
  duplicate.event.header.stack_truncated = true;
  duplicate.event.header.thread.value = Qtrue;
  memset((char *)duplicate.event.frames + data_size, 0xff, 4);
  assert(assert_dedup(&duplicate.event, false).offset == first.offset);
  assert(consumer_state.interned_events_queue->pos == used);

  miteruby_function_t first_function = duplicate.event.frames[0];
  duplicate.event.frames[0] = duplicate.event.frames[1];
  duplicate.event.frames[1] = first_function;
  bytecode_positions_for(&duplicate.event)[0].value = UINT16_MAX;
  bytecode_positions_for(&duplicate.event)[1].value = 12;
  assert(assert_dedup(&duplicate.event, true).offset != first.offset);

  bytecode_positions_for(event)[0].value++;
  miteruby_stack_dedup_offset_t other_bytecode_pos = assert_dedup(event, true);
  assert(other_bytecode_pos.offset != first.offset);
  event->frames[0].cme = NULL;
  miteruby_stack_dedup_offset_t other_cme = assert_dedup(event, true);
  assert(other_cme.offset != other_bytecode_pos.offset);
  event->frames[0].iseq = NULL;
  assert(assert_dedup(event, true).offset != other_cme.offset);
  event->header.frame_count = 1;
  assert(assert_dedup(event, true).offset != first.offset);

  event->header.frame_count = 0;
  used = consumer_state.interned_events_queue->pos;
  miteruby_stack_dedup_offset_t empty = assert_dedup(event, true);
  assert(empty.offset == used);
  assert(assert_dedup(event, false).offset == empty.offset);
  assert(consumer_state.interned_events_queue->pos == used + 40);
  assert(get_stack(empty).frame_count == 0);
  assert(get_stack(first).frame_count == 2);
}

static void test_hash_collision_reuses_first_stack(void) {
  reset_stacks();
  sample_storage storage = {0};
  storage.event.header.frame_count = 1;
  bytecode_positions_for(&storage.event)[0].value = 12;
  miteruby_stack_hash_t stack_hash = miteruby_stack_hash(&storage.event);
  miteruby_stack_dedup_offset_t first = assert_dedup(&storage.event, true);
  size_t used = consumer_state.interned_events_queue->pos;

  bytecode_positions_for(&storage.event)[0].value = 13;
  // Supply the first stack's hash to simulate a collision with different stack contents.
  miteruby_stack_dedup_result_t result = reserve_stack(storage.event.header.frame_count, stack_hash);
  assert(!result.error_storage_full);
  assert(!result.ok.reserved);
  assert(result.ok.stack_offset.offset == first.offset);
  assert(consumer_state.interned_events_queue->pos == used);
  assert(verstable_unique_stacks_map_size(&stack_dedup_state.unique_stacks) == 1);
  assert(stack_location_id(get_stack(first), 0).value.value == 12);
  reset_stacks();
}

static void test_fills_reserved_stack(void) {
  sample_storage storage = {0};
  miteruby_event_stack_sample_t *event = &storage.event;
  event->header.frame_count = 2;
  event->frames[0].cme = (const rb_callable_method_entry_t *)&storage.words[14];
  event->frames[1].iseq = (const rb_iseq_t *)&storage.words[15];
  bytecode_positions_for(event)[0].value = 19;
  bytecode_positions_for(event)[1].value = 27;
  miteruby_stack_dedup_offset_t stack_offset = assert_dedup(event, true);
  miteruby_stack_t stored = get_stack(stack_offset);
  assert(stored.frame_count == 2);
  assert(stack_location_id(stored, 0).value.value == 19 && stack_location_id(stored, 1).value.value == 28);

  bytecode_positions_for(event)[0].value++;
  event->frames[0].cme = NULL;
  assert(stack_location_id(stored, 0).value.value == 19);
  assert(assert_dedup(event, true).offset != stack_offset.offset);
  bytecode_positions_for(event)[0].value--;
  event->frames[0].cme = (const rb_callable_method_entry_t *)&storage.words[14];
  assert(assert_dedup(event, false).offset == stack_offset.offset);
}

static void test_map_growth_and_stable_storage(void) {
  sample_storage storage = {0};
  miteruby_event_stack_sample_t *event = &storage.event;
  event->header.frame_count = 3;
  uint8_t *array = consumer_state.interned_events_queue->data;
  miteruby_stack_dedup_offset_t offsets[20000];
  for (uint16_t i = 0; i < 20000; i++) {
    bytecode_positions_for(event)[0].value = i;
    offsets[i] = assert_dedup(event, true);
    assert(get_stack(offsets[i]).end <= array + consumer_state.interned_events_queue->pos);
    assert(array + consumer_state.interned_events_queue->pos - get_stack(offsets[i]).end < 8);
  }
  assert(miteruby_allocator_alloc_size(consumer_state.interned_events_queue) == INTERNED_EVENTS_QUEUE_ALLOC_SIZE);
  assert(consumer_state.interned_events_queue->data == array);
  assert(miteruby_allocator_alloc_size(stack_dedup_state.unique_stacks.buckets) > 0);
  assert_allocation_accounting();

  size_t used = consumer_state.interned_events_queue->pos;
  for (uint16_t i = 0; i < 20000; i++) {
    bytecode_positions_for(event)[0].value = i;
    assert(assert_dedup(event, false).offset == offsets[i].offset);
    miteruby_stack_t stored = get_stack(offsets[i]);
    assert(stored.frame_count == 3);
    assert(stack_location_id(stored, 0).value.value == i && stack_location_id(stored, 1).value.value == 1 && stack_location_id(stored, 2).value.value == 2);
  }
  assert(consumer_state.interned_events_queue->pos == used);
  miteruby_stack_dedup_offset_t empty = assert_dedup(&(miteruby_event_stack_sample_t) {0}, false);
  assert(get_stack(empty).frame_count == 0);
  for (
    verstable_unique_stacks_map_itr entry = verstable_unique_stacks_map_first(&stack_dedup_state.unique_stacks);
    !verstable_unique_stacks_map_is_end(entry);
    entry = verstable_unique_stacks_map_next(entry)
  ) {
    assert(entry.data->val.offset < used);
  }
}

static void assert_failed_dedup(const miteruby_event_stack_sample_t *event) {
  size_t count = verstable_unique_stacks_map_size(&stack_dedup_state.unique_stacks);
  size_t pos = consumer_state.interned_events_queue->pos;
  uint8_t *array = consumer_state.interned_events_queue->data;
  miteruby_stack_hash_t stack_hash = miteruby_stack_hash(event);
  miteruby_stack_dedup_result_t result = reserve_stack(event->header.frame_count, stack_hash);
  if (!result.error_storage_full) {
    assert(result.ok.reserved);
    memset(result.ok.stack.ids, 0, event->header.frame_count * sizeof(*result.ok.stack.ids));
    assert(!commit_stack(result.ok.stack_offset, stack_hash, result.ok.stack.ids + event->header.frame_count));
  }
  assert(verstable_unique_stacks_map_size(&stack_dedup_state.unique_stacks) == count);
  assert(consumer_state.interned_events_queue->pos == pos);
  assert(consumer_state.interned_events_queue->data == array);
  for (
    verstable_unique_stacks_map_itr entry = verstable_unique_stacks_map_first(&stack_dedup_state.unique_stacks);
    !verstable_unique_stacks_map_is_end(entry);
    entry = verstable_unique_stacks_map_next(entry)
  ) {
    assert(entry.data->val.offset < pos);
  }
}

static void test_dedup_errors(void) {
  reset_stacks();
  verstable_unique_stacks_map_cleanup(&stack_dedup_state.unique_stacks);
  verstable_unique_stacks_map_init(&stack_dedup_state.unique_stacks);
  sample_storage storage = {0};
  miteruby_event_stack_sample_t *event = &storage.event;
  event->header.frame_count = 1;

  failed_allocation_name = "unique_stacks_map";
  assert_failed_dedup(event);
  failed_allocation_name = NULL;
  assert(assert_dedup(event, true).offset == 0);
  for (uint16_t i = 1; i < 7; i++) {
    bytecode_positions_for(event)[0].value = i;
    assert_dedup(event, true);
  }
  bytecode_positions_for(event)[0].value = 7;
  failed_allocation_name = "unique_stacks_map";
  assert_failed_dedup(event);
  event->frames[0].cme = (const rb_callable_method_entry_t *)&storage.words[14];
  size_t events_count = interned_event_count();
  size_t stacks_pos = consumer_state.interned_events_queue->pos;
  assert(intern_event(&event->header) == MITERUBY_CONSUMER_DEDUP_STORAGE_FULL);
  assert(interned_event_count() == events_count);
  assert(consumer_state.interned_events_queue->pos == stacks_pos);
  assert(verstable_unique_stacks_map_size(&stack_dedup_state.unique_stacks) == 7);
  size_t retained_count = consumer_state.interned_functions.array.count;
  miteruby_function_id_t retained_id;
  assert(retain_function(event->frames[0], &retained_id, &(bool) {0}) == MITERUBY_CONSUMER_OK);
  assert(consumer_state.interned_functions.array.count == retained_count);
  failed_allocation_name = NULL;
  assert(intern_event(&event->header) == MITERUBY_CONSUMER_OK);
  miteruby_stack_dedup_offset_t stack_offset = event_at(events_count)->stack_offset;
  assert(stack_offset.offset == stacks_pos);
  miteruby_stack_t stack = get_stack(stack_offset);
  miteruby_location_t location = consumer_state.interned_locations.array.entries[stack_location_id(stack, 0).value.value];
  assert(location.function_id.value == retained_id.value);
  assert(location.bytecode_pos.value == 7);
  assert(verstable_unique_stacks_map_size(&stack_dedup_state.unique_stacks) == 8);
  failed_allocation_name = "unique_stacks_map";
  event->frames[0].cme = NULL;
  bytecode_positions_for(event)[0].value = 0;
  assert(assert_dedup(event, false).offset == 0);
  failed_allocation_name = NULL;
  assert_allocation_accounting();
}

static void test_unique_stacks_map_capacity(void) {
  reset_stacks();
  size_t count = 0;
  size_t upper_bound = UNIQUE_STACKS_MAP_MAX_SIZE / sizeof(*stack_dedup_state.unique_stacks.buckets);
  for (; count < upper_bound; count++) {
    verstable_unique_stacks_map_itr entry = verstable_unique_stacks_map_get_or_insert(
      &stack_dedup_state.unique_stacks, (miteruby_stack_hash_t) {.hash = count}, (miteruby_stack_dedup_offset_t) {.offset = count}
    );
    if (verstable_unique_stacks_map_is_end(entry)) break;
  }
  assert(count > 20000 && count < upper_bound);
  assert(verstable_unique_stacks_map_size(&stack_dedup_state.unique_stacks) == count);
  assert(miteruby_allocator_alloc_size(stack_dedup_state.unique_stacks.buckets) <= UNIQUE_STACKS_MAP_MAX_SIZE);
  miteruby_stack_dedup_result_t existing = reserve_stack(1, (miteruby_stack_hash_t) {.hash = 0});
  assert(!existing.error_storage_full && !existing.ok.reserved && existing.ok.stack_offset.offset == 0);
  assert_allocation_accounting();
}

static void test_fixed_array_capacity(void) {
  miteruby_consumer_reset();
  uint8_t *array = consumer_state.interned_events_queue->data;
  enum { frame_count = 600 };
  union {
    miteruby_event_stack_sample_t event;
    uint64_t words[MITERUBY_ROUND_UP_TO_8_BYTES(
      sizeof(miteruby_event_stack_sample_t) + frame_count * (sizeof(miteruby_function_t) + sizeof(miteruby_bytecode_pos_t))
    ) / sizeof(uint64_t)];
  } full_storage = {0};
  miteruby_event_stack_sample_t *event = &full_storage.event;
  event->header.frame_count = frame_count;
  miteruby_bytecode_pos_t *bytecode_positions = bytecode_positions_for(event);
  size_t compact_stack_size = 1840;
  uint16_t bytecode_pos = 0;
  while (consumer_state.interned_events_queue->capacity - consumer_state.interned_events_queue->pos >= compact_stack_size) {
    bytecode_positions[0].value = bytecode_pos++;
    miteruby_stack_hash_t hash = miteruby_stack_hash(event);
    miteruby_stack_dedup_result_t result = reserve_stack(event->header.frame_count, hash);
    assert(!result.error_storage_full && result.ok.reserved);
    const uint8_t *end = fill_max_size_ids(result.ok.stack);
    assert(commit_stack(result.ok.stack_offset, hash, end));
  }

  bytecode_positions[0].value = bytecode_pos;
  assert_failed_dedup(event);
  size_t remaining = consumer_state.interned_events_queue->capacity - consumer_state.interned_events_queue->pos;
  assert(remaining < compact_stack_size);
  assert(consumer_state.interned_events_queue->capacity == 16U * 1024U * 1024U);
  assert(consumer_state.interned_events_queue->data == array);
  if (remaining >= sizeof(miteruby_event_deduped_sample_t)) {
    miteruby_stack_dedup_result_t last = reserve_stack(
      (uint16_t) ((remaining - offsetof(miteruby_event_deduped_sample_t, stack.ids)) / 3), (miteruby_stack_hash_t) {.hash = UINT64_MAX}
    );
    assert(!last.error_storage_full && last.ok.reserved);
    const uint8_t *end = fill_max_size_ids(last.ok.stack);
    assert(commit_stack(last.ok.stack_offset, (miteruby_stack_hash_t) {.hash = UINT64_MAX}, end));
  }
  assert(consumer_state.interned_events_queue->capacity - consumer_state.interned_events_queue->pos < sizeof(miteruby_event_deduped_sample_t));
  assert_failed_dedup(&(miteruby_event_stack_sample_t) {0});
  bytecode_positions[0].value = 0;
  assert(reserve_stack(event->header.frame_count, miteruby_stack_hash(event)).error_storage_full);

  sample_storage storage = {0};
  storage.event.header.thread.value = Qtrue;
  size_t previous_events_count = interned_event_count();
  size_t previous_function_count = interned_functions_set_index_size(&consumer_state.interned_functions.index);
  size_t previous_threads_count = consumer_state.interned_threads.array.count;
  assert(intern_event(&storage.event.header) == MITERUBY_CONSUMER_INTERNED_EVENTS_QUEUE_FULL);
  assert(interned_event_count() == previous_events_count);
  assert(consumer_state.interned_threads.array.count == previous_threads_count);
  assert(interned_functions_set_index_size(&consumer_state.interned_functions.index) == previous_function_count);
  assert_allocation_accounting();
  assert_consumer_storage_full();

  reset_stacks();
  assert(assert_dedup(event, true).offset == 0);
  assert_allocation_accounting();
}

static void test_compact_events_and_reset(void) {
  miteruby_consumer_reset();
  assert_allocation_accounting();
  sample_storage storage = {0};
  miteruby_event_stack_sample_t *event = &storage.event;
  event->header = (miteruby_event_header_t) {
    .size_words = 72 / 8,
    .frame_count = 2,
    .stack_truncated = true,
    .timestamp.ns = 123,
    .cpu_time.ns = 456,
  };
  event->header.thread.value = Qnil;
  event->frames[0].cme = (const rb_callable_method_entry_t *)&storage.words[14];
  event->frames[0].iseq = (const rb_iseq_t *)&storage.words[15];
  event->frames[1] = event->frames[0];
  miteruby_location_t *locations = consumer_state.interned_locations.array.entries;
  miteruby_interned_events_queue_t *queue = consumer_state.interned_events_queue;
  size_t capacity = consumer_state.interned_events_queue->capacity / sizeof(miteruby_event_deduped_sample_t);
  assert(capacity == (16U * 1024U * 1024U) / sizeof(miteruby_event_deduped_sample_t));
  for (size_t i = 0; i < capacity; i++) {
    event->header.timestamp.ns = 123 + i;
    assert(intern_event(&event->header) == MITERUBY_CONSUMER_OK);
  }
  assert(verstable_unique_stacks_map_size(&stack_dedup_state.unique_stacks) == 1);
  assert(consumer_state.interned_threads.array.count == 1);
  assert(interned_functions_set_index_size(&consumer_state.interned_functions.index) == 1);
  assert(interned_event_count() == capacity);
  assert(consumer_state.interned_events_queue->capacity == INTERNED_EVENTS_QUEUE_MAX_SIZE);
  assert(consumer_state.interned_locations.array.entries == locations && consumer_state.interned_locations.array.count == 1);
  assert(consumer_state.interned_locations.array.capacity == INTERNED_LOCATIONS_ARRAY_CAPACITY);
  assert(consumer_state.interned_locations.index.ctx == &consumer_state.interned_locations.array);
  assert(consumer_state.interned_events_queue == queue);
  assert(miteruby_allocator_alloc_size(consumer_state.interned_threads.index.buckets) > 0);
  assert_allocation_accounting();
  size_t allocated_bytes = miteruby_allocator_currently_allocated_bytes_stat();
  size_t stacks_pos = consumer_state.interned_events_queue->pos;
  event->header.thread.value = Qtrue;
  bytecode_positions_for(event)[0].value++;
  assert(intern_event(&event->header) == MITERUBY_CONSUMER_INTERNED_EVENTS_QUEUE_FULL);
  assert(interned_event_count() == capacity);
  assert(consumer_state.interned_events_queue->capacity == INTERNED_EVENTS_QUEUE_MAX_SIZE);
  assert(consumer_state.interned_locations.array.entries == locations && consumer_state.interned_locations.array.count == 1);
  assert(consumer_state.interned_locations.array.capacity == INTERNED_LOCATIONS_ARRAY_CAPACITY);
  assert(consumer_state.interned_locations.index.ctx == &consumer_state.interned_locations.array);
  assert(consumer_state.interned_events_queue == queue);
  assert(verstable_unique_stacks_map_size(&stack_dedup_state.unique_stacks) == 1);
  assert(consumer_state.interned_events_queue->pos == stacks_pos);
  assert(consumer_state.interned_threads.array.count == 1);
  assert(interned_functions_set_index_size(&consumer_state.interned_functions.index) == 1);
  assert(miteruby_allocator_currently_allocated_bytes_stat() == allocated_bytes);
  bytecode_positions_for(event)[0].value--;

  for (size_t i = 0, pos = 0; i < capacity; i++) {
    const miteruby_event_deduped_sample_t *deduped = (const miteruby_event_deduped_sample_t *)(queue->data + pos);
    pos += deduped->header.size_bytes;
    assert(deduped->stack.frame_count == (i == 0 ? 2 : 0));
    assert(deduped->stack.ids_size == (i == 0 ? 2 : 0));
    assert(deduped->header.size_bytes == 40);
    assert(deduped->header.frame_count == 2);
    assert(deduped->header.stack_truncated == event->header.stack_truncated);
    assert(deduped->header.timestamp.ns == (long)(123 + i));
    assert(deduped->header.cpu_time.ns == 456);
    assert(deduped->thread_id.value == 0 && deduped->stack_offset.offset == 0);
  }

  reset_stacks();
  event->header.thread.value = Qtrue;
  assert(intern_event(&event->header) == MITERUBY_CONSUMER_OK);
  assert(verstable_unique_stacks_map_size(&stack_dedup_state.unique_stacks) == 1);
  assert(consumer_state.interned_threads.array.count == 2);
  assert(interned_functions_set_index_size(&consumer_state.interned_functions.index) == 1);

  miteruby_consumer_reset();
  assert_allocation_accounting();
  assert(interned_event_count() == 0 && consumer_state.interned_events_queue->pos == 0);
  assert(miteruby_allocator_alloc_size(consumer_state.interned_events_queue) == INTERNED_EVENTS_QUEUE_ALLOC_SIZE && consumer_state.interned_events_queue != NULL);
  assert(consumer_state.interned_functions.array.entries != NULL);
  assert(consumer_state.interned_functions.array.count == 0);
  assert(consumer_state.interned_functions.array.capacity == UINT16_MAX);
  assert(miteruby_allocator_alloc_size(consumer_state.interned_functions.array.entries) ==
    consumer_state.interned_functions.array.capacity * sizeof(miteruby_function_t));
  assert(verstable_unique_stacks_map_size(&stack_dedup_state.unique_stacks) == 0);
  assert(consumer_state.interned_threads.array.count == 0);
  assert(interned_functions_set_index_size(&consumer_state.interned_functions.index) == 0);
  assert(intern_event(&event->header) == MITERUBY_CONSUMER_OK);
  assert(verstable_unique_stacks_map_size(&stack_dedup_state.unique_stacks) == 1);
  assert(event_at(0)->stack_offset.offset == 0);
}

static void assert_allocator_limit(void *(*allocate)(size_t), void (*release)(void *, size_t), size_t limit) {
  size_t allocated_bytes = miteruby_allocator_currently_allocated_bytes_stat();
  void *allocation = allocate(limit);
  assert(allocation != NULL);
  release(allocation, limit);
  assert(allocate(limit + 1) == NULL);
  assert(miteruby_allocator_currently_allocated_bytes_stat() == allocated_bytes);
}

static void assert_function_id(miteruby_function_t function, uint32_t expected_id) {
  miteruby_function_id_t id = {.value = (uint16_t) expected_id};
  interned_functions_set_index_itr entry = interned_functions_set_index_get(&consumer_state.interned_functions.index, id);
  assert(!interned_functions_set_index_is_end(entry));
  assert(entry.data->key.value == expected_id);
  miteruby_function_t resolved = consumer_state.interned_functions.array.entries[id.value];
  assert(resolved.cme == function.cme && resolved.iseq == function.iseq);
}

static void assert_location_id(miteruby_function_t function, miteruby_bytecode_pos_t bytecode_pos, uint32_t expected_id) {
  size_t retained_count = consumer_state.interned_functions.array.count;
  miteruby_function_id_t function_id;
  assert(retain_function(function, &function_id, &(bool) {0}) == MITERUBY_CONSUMER_OK);
  assert(consumer_state.interned_functions.array.count == retained_count);
  miteruby_location_id_t id = {.value = {.value = expected_id}};
  interned_locations_set_index_itr entry = interned_locations_set_index_get(&consumer_state.interned_locations.index, id);
  assert(!interned_locations_set_index_is_end(entry));
  assert(entry.data->key.value.value == expected_id);
  miteruby_location_t location = consumer_state.interned_locations.array.entries[id.value.value];
  assert(location.function_id.value == function_id.value);
  assert(location.bytecode_pos.value == bytecode_pos.value);
}

static void test_function_identity(void) {
  miteruby_consumer_reset();
  sample_storage storage = {0};
  miteruby_event_stack_sample_t *event = &storage.event;
  event->header.frame_count = 1;
  event->header.thread.value = Qnil;
  const rb_callable_method_entry_t *cme = (const rb_callable_method_entry_t *)&storage.words[12];
  const rb_iseq_t *iseq = (const rb_iseq_t *)&storage.words[13];
  miteruby_function_t pairs[] = {
    {.cme = cme, .iseq = iseq},
    {.cme = cme, .iseq = (const rb_iseq_t *)&storage.words[14]},
    {.cme = (const rb_callable_method_entry_t *)&storage.words[15], .iseq = iseq},
    {.cme = cme, .iseq = NULL},
    {.cme = NULL, .iseq = iseq},
  };
  size_t count = sizeof(pairs) / sizeof(*pairs);
  for (size_t i = 0; i < count; i++) {
    event->frames[0] = pairs[i];
    assert(intern_event(&event->header) == MITERUBY_CONSUMER_OK);
    assert(interned_functions_set_index_size(&consumer_state.interned_functions.index) == i + 1);
    assert_function_id(pairs[i], i);
    assert_location_id(pairs[i], bytecode_positions_for(event)[0], i);
    miteruby_stack_t stack = get_stack(event_at(i)->stack_offset);
    assert(stack.frame_count == 1 && stack_location_id(stack, 0).value.value == i);
  }

  bytecode_positions_for(event)[0].value++;
  for (size_t i = 0; i < count; i++) {
    event->frames[0] = pairs[i];
    assert(intern_event(&event->header) == MITERUBY_CONSUMER_OK);
    assert(interned_functions_set_index_size(&consumer_state.interned_functions.index) == count);
    assert_location_id(pairs[i], bytecode_positions_for(event)[0], count + i);
    miteruby_stack_t stack = get_stack(event_at(count + i)->stack_offset);
    assert(stack.frame_count == 1 && stack_location_id(stack, 0).value.value == count + i);
  }

  assert(interned_locations_set_index_size(&consumer_state.interned_locations.index) == count * 2);
  assert(intern_event(&event->header) == MITERUBY_CONSUMER_OK);
  event->header.frame_count = 2;
  event->frames[1] = event->frames[0];
  bytecode_positions_for(event)[0].value = 1;
  bytecode_positions_for(event)[1].value = 1;
  assert(intern_event(&event->header) == MITERUBY_CONSUMER_OK);
  assert(interned_locations_set_index_size(&consumer_state.interned_locations.index) == count * 2);
  assert_location_id(event->frames[0], bytecode_positions_for(event)[0], count * 2 - 1);
  miteruby_stack_t repeated = get_stack(event_at(interned_event_count() - 1)->stack_offset);
  assert(repeated.frame_count == 2);
  assert(stack_location_id(repeated, 0).value.value == count * 2 - 1 && stack_location_id(repeated, 1).value.value == count * 2 - 1);
  event->header.frame_count = 1;

  event->frames[0] = (miteruby_function_t) {0};
  assert(intern_event(&event->header) == MITERUBY_CONSUMER_INVALID_FUNCTION);
  assert(interned_functions_set_index_size(&consumer_state.interned_functions.index) == count);
  for (size_t i = 0; i < count; i++) {
    assert_function_id(pairs[i], i);
  }

  miteruby_consumer_reset();
  event->frames[0] = pairs[count - 1];
  assert(intern_event(&event->header) == MITERUBY_CONSUMER_OK);
  assert_function_id(event->frames[0], 0);
  assert_location_id(event->frames[0], bytecode_positions_for(event)[0], 0);
  assert(interned_locations_set_index_size(&consumer_state.interned_locations.index) == 1);
}

static void test_function_context(void) {
  miteruby_function_t first_entries[] = {
    {.cme = (const rb_callable_method_entry_t *)1},
    {.cme = (const rb_callable_method_entry_t *)2},
    {.cme = (const rb_callable_method_entry_t *)1},
  };
  miteruby_function_t second_entries[] = {first_entries[1], first_entries[0], first_entries[1]};
  miteruby_interned_functions_array_t arrays[] = {
    {.entries = first_entries, .capacity = 3},
    {.entries = second_entries, .capacity = 3},
  };
  assert(sizeof(interned_functions_set_index_bucket) == 2);
  for (size_t i = 0; i < 2; i++) {
    interned_functions_set_index set;
    interned_functions_set_index_init(&set, &arrays[i]);
    interned_functions_set_index_itr entry = interned_functions_set_index_get_or_insert(&set, (miteruby_function_id_t) {.value = 0});
    assert(!interned_functions_set_index_is_end(entry) && entry.data->key.value == 0);
    assert(interned_functions_set_index_is_end(interned_functions_set_index_get(&set, (miteruby_function_id_t) {.value = 1})));
    assert(interned_functions_set_index_reserve(&set, 32));
    assert(set.ctx == &arrays[i]);
    entry = interned_functions_set_index_get_or_insert(&set, (miteruby_function_id_t) {.value = 2});
    assert(!interned_functions_set_index_is_end(entry) && entry.data->key.value == 0);
    assert(interned_functions_set_index_size(&set) == 1);
    interned_functions_set_index_cleanup(&set);
  }
  assert_allocation_accounting();
}

static void test_function_bulk_marking(void) {
  miteruby_consumer_reset();
  miteruby_interned_functions_array_t *array = &consumer_state.interned_functions.array;
  marked_start = marked_end = NULL;
  testing_consumer_mark = true;
  consumer_mark(&consumer_state);
  assert(marked_start == NULL && marked_end == NULL);

  miteruby_function_id_t id;
  miteruby_function_t function = {.cme = (const rb_callable_method_entry_t *)1, .iseq = (const rb_iseq_t *)2};
  assert(retain_function(function, &id, &(bool) {0}) == MITERUBY_CONSUMER_OK && id.value == 0);
  assert(retain_function(function, &id, &(bool) {0}) == MITERUBY_CONSUMER_OK && id.value == 0);
  assert(array->count == 1);
  assert(array->entries[1].cme == function.cme && array->entries[1].iseq == function.iseq);
  consumer_mark(&consumer_state);
  assert(marked_start == (const VALUE *)array->entries);
  assert(marked_end == (const VALUE *)&array->entries[1]);

  miteruby_consumer_reset();
  marked_start = marked_end = NULL;
  consumer_mark(&consumer_state);
  assert(marked_start == NULL && marked_end == NULL);
  testing_consumer_mark = false;
  assert_allocation_accounting();
}

static void test_retention_failure(bool fail_threads, size_t retained_objects, uint16_t frame_count) {
  miteruby_consumer_reset();
  interned_threads_set_index_cleanup(&consumer_state.interned_threads.index);
  interned_functions_set_index_cleanup(&consumer_state.interned_functions.index);
  sample_storage storage = {0};
  miteruby_event_stack_sample_t *event = &storage.event;
  event->header.thread.value = Qnil;
  assert(intern_event(&event->header) == MITERUBY_CONSUMER_OK);
  if (fail_threads) {
    for (size_t i = 0; i < retained_objects - 1; i++) assert(retain_thread(LONG2FIX(i), &(miteruby_thread_id_t) {0}) == MITERUBY_CONSUMER_OK);
  } else {
    for (size_t i = 0; i < retained_objects; i++) {
      assert(retain_function((miteruby_function_t) {.cme = (const rb_callable_method_entry_t *)LONG2FIX(i)}, &(miteruby_function_id_t) {0}, &(bool) {0}) == MITERUBY_CONSUMER_OK);
    }
  }
  size_t stacks_pos = consumer_state.interned_events_queue->pos;

  event->header.thread.value = LONG2FIX(100);
  event->header.frame_count = frame_count;
  event->frames[0].cme = (const rb_callable_method_entry_t *)&storage.words[14];
  event->frames[0].iseq = (const rb_iseq_t *)&storage.words[15];
  if (frame_count > 1) event->frames[1].cme = event->frames[0].cme;
  failed_allocation_name = fail_threads ? "interned_threads.index" : "interned_functions.index";
  assert(intern_event(&event->header) ==
    (fail_threads ? MITERUBY_CONSUMER_INTERNED_THREADS_FULL : MITERUBY_CONSUMER_INTERNED_FUNCTIONS_FULL));
  failed_allocation_name = NULL;

  assert(interned_event_count() == 1);
  assert(event_at(0)->thread_id.value == 0);
  assert(verstable_unique_stacks_map_size(&stack_dedup_state.unique_stacks) == 1);
  assert(consumer_state.interned_events_queue->pos == stacks_pos);
  assert(consumer_state.interned_threads.array.count == (fail_threads ? 7U : 2U));
  assert(interned_functions_set_index_size(&consumer_state.interned_functions.index) == (fail_threads ? 0U : 7U));
  assert_allocation_accounting();
  assert(assert_dedup(&(miteruby_event_stack_sample_t) {0}, false).offset == 0);
  pthread_t thread;
  assert(pthread_create(&thread, NULL, check_consumer_mutex_unlocked, NULL) == 0);
  assert(pthread_join(thread, NULL) == 0);

  assert(intern_event(&event->header) == MITERUBY_CONSUMER_OK);
  assert(interned_event_count() == 2);
  assert(verstable_unique_stacks_map_size(&stack_dedup_state.unique_stacks) == (frame_count ? 2U : 1U));
  miteruby_thread_id_t thread_id;
  assert(interned_threads_set_find(&consumer_state.interned_threads, event->header.thread.value, &thread_id));
  assert(event_at(1)->thread_id.value == thread_id.value);
  for (uint16_t i = 0; i < frame_count; i++) {
    assert_function_id(event->frames[i], (fail_threads ? 0 : retained_objects) + i);
    miteruby_stack_t stack = get_stack(event_at(1)->stack_offset);
    assert(stack_location_id(stack, i).value.value == i);
    miteruby_location_t location = consumer_state.interned_locations.array.entries[stack_location_id(stack, i).value.value];
    assert(location.function_id.value == (fail_threads ? 0 : retained_objects) + i);
    assert(location.bytecode_pos.value == bytecode_positions_for(event)[i].value);
  }
  assert_allocation_accounting();
}

static void test_interned_threads_capacity(void) {
  size_t initial_size = miteruby_allocator_alloc_size(consumer_state.interned_threads.index.buckets);
  size_t count = 0;
  size_t upper_bound = INTERNED_THREADS_ARRAY_CAPACITY + 1;
  while (count < upper_bound && retain_thread((VALUE)count, &(miteruby_thread_id_t) {0}) == MITERUBY_CONSUMER_OK) count++;
  assert(count == INTERNED_THREADS_ARRAY_CAPACITY);
  assert(miteruby_allocator_alloc_size(consumer_state.interned_threads.index.buckets) > initial_size);
  assert(miteruby_allocator_alloc_size(consumer_state.interned_threads.index.buckets) <= INTERNED_THREADS_INDEX_MAX_SIZE);
  assert(consumer_state.interned_threads.array.count == count);
  assert_allocation_accounting();
  size_t allocated_bytes = miteruby_allocator_currently_allocated_bytes_stat();
  for (size_t i = 0; i < count; i++) {
    miteruby_thread_id_t id = {.value = 123};
    assert(retain_thread((VALUE)i, &id) == MITERUBY_CONSUMER_INTERNED_THREADS_FULL);
    assert(id.value == 123);
  }
  assert(miteruby_allocator_currently_allocated_bytes_stat() == allocated_bytes);
}

static void test_function_capacity(void) {
  size_t initial_size = miteruby_allocator_alloc_size(consumer_state.interned_functions.index.buckets);
  size_t count = 0;
  size_t upper_bound = (size_t) UINT16_MAX + 2;
  while (count < upper_bound && retain_function((miteruby_function_t) {.cme = (const rb_callable_method_entry_t *)(count + 1)}, &(miteruby_function_id_t) {0}, &(bool) {0}) == MITERUBY_CONSUMER_OK) count++;
  assert(count == INTERNED_FUNCTIONS_ARRAY_CAPACITY);
  assert(miteruby_allocator_alloc_size(consumer_state.interned_functions.index.buckets) > initial_size);
  assert(miteruby_allocator_alloc_size(consumer_state.interned_functions.index.buckets) <= INTERNED_FUNCTIONS_INDEX_MAX_SIZE);
  assert(interned_functions_set_index_size(&consumer_state.interned_functions.index) == count);
  assert_allocation_accounting();
  size_t allocated_bytes = miteruby_allocator_currently_allocated_bytes_stat();
  for (size_t i = 0; i < count; i++) {
    miteruby_function_t function = {.cme = (const rb_callable_method_entry_t *)(i + 1)};
    miteruby_function_id_t id = {.value = 123};
    assert(retain_function(function, &id, &(bool) {0}) == MITERUBY_CONSUMER_INTERNED_FUNCTIONS_FULL);
    assert(id.value == 123);
    assert_function_id(function, i);
  }
  assert(miteruby_allocator_currently_allocated_bytes_stat() == allocated_bytes);

  sample_storage storage = {0};
  storage.event.header.frame_count = 1;
  storage.event.header.thread.value = Qnil;
  storage.event.frames[0].cme = (const rb_callable_method_entry_t *)(count + 1);
  assert(intern_event(&storage.event.header) == MITERUBY_CONSUMER_INTERNED_FUNCTIONS_FULL);
  assert(interned_event_count() == 0);
  assert(verstable_unique_stacks_map_size(&stack_dedup_state.unique_stacks) == 0);
  assert(consumer_state.interned_events_queue->pos == 0);
  assert(interned_functions_set_index_size(&consumer_state.interned_functions.index) == count);

  storage.event.frames[0].cme = (const rb_callable_method_entry_t *)count;
  bytecode_positions_for(&storage.event)[0].value = UINT16_MAX;
  assert(intern_event(&storage.event.header) == MITERUBY_CONSUMER_INTERNED_FUNCTIONS_FULL);
  assert(interned_event_count() == 0);
  assert_function_storage_full();
}

static miteruby_raw_events_queue_t invalid_raw_events_queue;

static VALUE consume_invalid_raw_events_queue(DDTRACE_UNUSED VALUE unused) {
  miteruby_consumer_consume_loop(&invalid_raw_events_queue);
  return Qnil;
}

static void assert_function_storage_full(void) {
  sample_storage storage = {0};
  storage.event.header = (miteruby_event_header_t) {.frame_count = 1, .size_words = 56 / 8};
  storage.event.header.thread.value = Qnil;
  storage.event.frames[0].cme = (const rb_callable_method_entry_t *)1;
  assert(miteruby_raw_events_queue_init(&invalid_raw_events_queue) == 0);
  assert(miteruby_raw_events_queue_try_write(&invalid_raw_events_queue, storage.words, storage.event.header.size_words, NULL));
  assert_runtime_error(consume_invalid_raw_events_queue, "Miteruby interned_functions storage is full");
  sigset_t mask;
  assert(pthread_sigmask(SIG_BLOCK, NULL, &mask) == 0);
  assert(sigismember(&mask, SIGPROF) == 0);
  miteruby_raw_events_queue_destroy(&invalid_raw_events_queue);
}

static void assert_consumer_storage_full(void) {
  sample_storage storage = {0};
  storage.event.header.size_words = sizeof(miteruby_event_stack_sample_t) / 8;
  storage.event.header.thread.value = Qnil;
  assert(miteruby_raw_events_queue_init(&invalid_raw_events_queue) == 0);
  assert(miteruby_raw_events_queue_try_write(&invalid_raw_events_queue, storage.words, storage.event.header.size_words, NULL));
  assert_runtime_error(consume_invalid_raw_events_queue, "Miteruby interned events queue is full");
  sigset_t mask;
  assert(pthread_sigmask(SIG_BLOCK, NULL, &mask) == 0);
  assert(sigismember(&mask, SIGPROF) == 0);
  miteruby_raw_events_queue_destroy(&invalid_raw_events_queue);
}

static void test_raw_events_queue_internal_error(void) {
  assert(miteruby_raw_events_queue_init(&invalid_raw_events_queue) == 0);
  invalid_raw_events_queue.data[0] = 2;
  atomic_store(&invalid_raw_events_queue.write_state, 1);
  sigset_t original_mask, current_mask;
  assert(pthread_sigmask(SIG_UNBLOCK, sigprof_signal_mask, &original_mask) == 0);
  assert_runtime_error(consume_invalid_raw_events_queue, "Miteruby raw events queue internal error");
  assert(pthread_sigmask(SIG_BLOCK, NULL, &current_mask) == 0);
  assert(sigismember(&current_mask, SIGPROF) == 0);
  assert(pthread_sigmask(SIG_SETMASK, &original_mask, NULL) == 0);
  miteruby_raw_events_queue_destroy(&invalid_raw_events_queue);
}

static void test_invalid_function(void) {
  miteruby_consumer_reset();
  sample_storage storage = {0};
  storage.event.header = (miteruby_event_header_t) {
    .size_words = 72 / 8, .frame_count = 2,
  };
  storage.event.header.thread.value = Qnil;
  storage.event.frames[0].cme = (const rb_callable_method_entry_t *)&storage.words[14];
  assert(intern_event(&storage.event.header) == MITERUBY_CONSUMER_INVALID_FUNCTION);
  assert(consumer_state.interned_events_queue->pos == 0);
  assert(verstable_unique_stacks_map_size(&stack_dedup_state.unique_stacks) == 0);
  assert(interned_functions_set_index_size(&consumer_state.interned_functions.index) == 1);
  assert_function_id(storage.event.frames[0], 0);
  assert(consumer_state.interned_threads.array.count == 1);
  assert(interned_event_count() == 0);

  storage.event.frames[1].cme = (const rb_callable_method_entry_t *)&storage.words[15];
  assert(intern_event(&storage.event.header) == MITERUBY_CONSUMER_OK);
  assert(event_at(0)->stack_offset.offset == 0);
  assert_function_id(storage.event.frames[0], 0);
  assert_function_id(storage.event.frames[1], 1);
  storage.event.frames[1].cme = NULL;
  miteruby_consumer_reset();

  assert(miteruby_raw_events_queue_init(&invalid_raw_events_queue) == 0);
  assert(miteruby_raw_events_queue_try_write(&invalid_raw_events_queue, storage.words, 9, NULL));
  assert_runtime_error(consume_invalid_raw_events_queue, "Miteruby invalid function: both CME and ISEQ are NULL");
  assert(interned_event_count() == 0);
  assert(consumer_state.interned_events_queue->pos == 0);
  miteruby_raw_events_queue_destroy(&invalid_raw_events_queue);
  miteruby_consumer_reset();
}

static void test_interned_locations(void) {
  miteruby_consumer_reset();
  interned_locations_set_index *set = &consumer_state.interned_locations.index;
  miteruby_interned_locations_array_t *array = &consumer_state.interned_locations.array;
  assert(interned_locations_set_index_size(set) == 0 && array->count == 0);
  assert(sizeof(*set->buckets) == 4);
  assert(sizeof(*array->entries) == 4);
  assert(set->ctx == array);
  miteruby_location_t location = {.function_id = {.value = UINT16_MAX}, .bytecode_pos = {.value = UINT16_MAX}};
  miteruby_location_id_t id;
  assert(intern_location(location, true, &id) == MITERUBY_CONSUMER_OK && id.value.value == 0);
  miteruby_location_t resolved = consumer_state.interned_locations.array.entries[id.value.value];
  assert(resolved.function_id.value == UINT16_MAX && resolved.bytecode_pos.value == UINT16_MAX);

  assert(intern_location(location, true, &id) == MITERUBY_CONSUMER_OK && id.value.value == 0);
  assert(array->count == 1 && interned_locations_set_index_size(set) == 1);
  location.bytecode_pos.value--;
  assert(intern_location(location, true, &id) == MITERUBY_CONSUMER_OK && id.value.value == 1);
  location.bytecode_pos.value++;
  location.function_id.value--;
  assert(intern_location(location, true, &id) == MITERUBY_CONSUMER_OK && id.value.value == 2);
  assert(array->count == 3);
  assert(interned_locations_set_index_reserve(set, 1024));
  assert(set->ctx == array);
  for (unsigned int i = 0; i < array->count; i++) {
    assert(intern_location(array->entries[i], true, &id) == MITERUBY_CONSUMER_OK && id.value.value == i);
  }
  assert_allocation_accounting();

  miteruby_consumer_reset();
  assert(interned_locations_set_index_size(set) == 0 && array->count == 0);
  assert(set->ctx == array);
  assert(intern_location(location, true, &id) == MITERUBY_CONSUMER_OK && id.value.value == 0);
  assert_allocation_accounting();
}

static void test_location_interning_failure(void) {
  miteruby_consumer_reset();
  interned_locations_set_index_cleanup(&consumer_state.interned_locations.index);
  sample_storage storage = {0};
  miteruby_event_stack_sample_t *event = &storage.event;
  event->header.frame_count = 1;
  event->header.thread.value = Qnil;
  event->frames[0].iseq = (const rb_iseq_t *)&storage.words[15];
  failed_allocation_name = "interned_locations.index";
  assert(intern_event(&event->header) == MITERUBY_CONSUMER_INTERNED_LOCATIONS_FULL);
  assert(interned_event_count() == 0);
  assert(consumer_state.interned_events_queue->pos == 0);
  assert(verstable_unique_stacks_map_size(&stack_dedup_state.unique_stacks) == 0);
  assert_function_id(event->frames[0], 0);
  assert(interned_locations_set_index_size(&consumer_state.interned_locations.index) == 0 && consumer_state.interned_locations.array.count == 0);
  failed_allocation_name = NULL;

  for (uint16_t i = 0; i < 6; i++) {
    bytecode_positions_for(event)[0].value = i;
    assert(intern_event(&event->header) == MITERUBY_CONSUMER_OK);
    assert_location_id(event->frames[0], bytecode_positions_for(event)[0], i);
  }
  size_t stacks_pos = consumer_state.interned_events_queue->pos;
  event->header.frame_count = 2;
  event->frames[1] = event->frames[0];
  bytecode_positions_for(event)[0].value = 6;
  bytecode_positions_for(event)[1].value = 7;
  failed_allocation_name = "interned_locations.index";
  assert(intern_event(&event->header) == MITERUBY_CONSUMER_INTERNED_LOCATIONS_FULL);
  assert(interned_event_count() == 6);
  assert(consumer_state.interned_events_queue->pos == stacks_pos);
  assert(verstable_unique_stacks_map_size(&stack_dedup_state.unique_stacks) == 6);
  assert(interned_locations_set_index_size(&consumer_state.interned_locations.index) == 7 && consumer_state.interned_locations.array.count == 7);
  assert_location_id(event->frames[0], bytecode_positions_for(event)[0], 6);

  bytecode_positions_for(event)[1].value = 6;
  assert(intern_event(&event->header) == MITERUBY_CONSUMER_OK);
  assert(interned_locations_set_index_size(&consumer_state.interned_locations.index) == 7 && consumer_state.interned_locations.array.count == 7);
  failed_allocation_name = NULL;
  bytecode_positions_for(event)[1].value = 7;
  assert(intern_event(&event->header) == MITERUBY_CONSUMER_OK);
  assert_location_id(event->frames[1], bytecode_positions_for(event)[1], 7);
  assert_allocation_accounting();
  miteruby_consumer_reset();
}

static void test_interned_locations_array_capacity(void) {
  miteruby_consumer_reset();
  miteruby_interned_locations_array_t *array = &consumer_state.interned_locations.array;
  for (unsigned int i = 0; i < INTERNED_LOCATIONS_ARRAY_CAPACITY; i++) {
    miteruby_location_t location = {
      .function_id = {.value = (uint16_t) i},
      .bytecode_pos = {.value = (uint16_t) (i >> 16)},
    };
    miteruby_location_id_t id = {.value = {.value = UINT20_MAX}};
    assert(intern_location(location, true, &id) == MITERUBY_CONSUMER_OK && id.value.value == i);
  }
  assert(array->count == INTERNED_LOCATIONS_ARRAY_CAPACITY);
  assert(interned_locations_set_index_size(&consumer_state.interned_locations.index) == array->count);
  assert(miteruby_allocator_alloc_size(consumer_state.interned_locations.index.buckets) <= INTERNED_LOCATIONS_INDEX_MAX_SIZE);
  for (unsigned int i = 0; i < array->count; i++) {
    miteruby_location_id_t id = {.value = {.value = i}};
    miteruby_location_t location = consumer_state.interned_locations.array.entries[id.value.value];
    assert(location.function_id.value == (uint16_t) i && location.bytecode_pos.value == (uint16_t) (i >> 16));
    interned_locations_set_index_itr entry = interned_locations_set_index_get(&consumer_state.interned_locations.index, id);
    assert(!interned_locations_set_index_is_end(entry) && entry.data->key.value.value == i);
  }
  miteruby_location_id_t id = {.value = {.value = UINT20_MAX}};
  assert(intern_location((miteruby_location_t) {0}, true, &id) == MITERUBY_CONSUMER_INTERNED_LOCATIONS_FULL);
  assert(id.value.value == UINT20_MAX);
  assert(intern_location((miteruby_location_t) {.bytecode_pos = {.value = UINT16_MAX}}, true, &id) == MITERUBY_CONSUMER_INTERNED_LOCATIONS_FULL);
  assert(id.value.value == UINT20_MAX && array->count == INTERNED_LOCATIONS_ARRAY_CAPACITY);

  sample_storage storage = {0};
  storage.event.header = (miteruby_event_header_t) {.frame_count = 1, .size_words = 56 / 8};
  storage.event.header.thread.value = Qnil;
  storage.event.frames[0].cme = (const rb_callable_method_entry_t *)1;
  assert(miteruby_raw_events_queue_init(&invalid_raw_events_queue) == 0);
  assert(miteruby_raw_events_queue_try_write(&invalid_raw_events_queue, storage.words, storage.event.header.size_words, NULL));
  assert_runtime_error(consume_invalid_raw_events_queue, "Miteruby interned_locations storage is full");
  sigset_t mask;
  assert(pthread_sigmask(SIG_BLOCK, NULL, &mask) == 0);
  assert(sigismember(&mask, SIGPROF) == 0);
  miteruby_raw_events_queue_destroy(&invalid_raw_events_queue);
  assert(interned_event_count() == 0);
  assert_allocation_accounting();
  miteruby_consumer_reset();
}

static void test_compressed_stack_storage(void) {
  reset_stacks();
  uint20_t values[] = {{.value = 0}, {.value = 0}, {.value = UINT20_MAX}, {.value = 0}, {.value = 64}, {.value = 63}, {.value = 8192}};
  const uint8_t expected[] = {0, 0, 0xfe, 0xff, 0x7f, 0xfd, 0xff, 0x7f, 0x80, 1, 1, 0x82, 0x7f};
  miteruby_stack_hash_t hash = {.hash = 1};
  miteruby_stack_dedup_result_t result = reserve_stack(7, hash);
  assert(!result.error_storage_full && result.ok.reserved);
  assert(result.ok.stack.end - result.ok.stack.ids == 21);
  uint8_t *cursor = result.ok.stack.ids;
  uint20_t previous = {0};
  for (size_t i = 0; i < 7; i++) {
    assert(miteruby_compressed_deltas_write(previous, values[i], &cursor, result.ok.stack.end));
    previous = values[i];
  }
  assert(commit_stack(result.ok.stack_offset, hash, cursor));
  miteruby_stack_t stored = get_stack(result.ok.stack_offset);
  assert((size_t) (stored.end - stored.ids) == sizeof(expected));
  assert(memcmp(stored.ids, expected, sizeof(expected)) == 0);
  assert(consumer_state.interned_events_queue->pos == 56);
  for (uint16_t i = 0; i < 7; i++) assert(stack_location_id(stored, i).value.value == values[i].value);

  hash.hash++;
  result = reserve_stack(1, hash);
  assert(!result.error_storage_full && result.ok.reserved && result.ok.stack_offset.offset == 56);
  cursor = result.ok.stack.ids;
  assert(miteruby_compressed_deltas_write((uint20_t) {0}, (uint20_t) {.value = 1}, &cursor, result.ok.stack.end));
  assert(commit_stack(result.ok.stack_offset, hash, cursor));
  assert(stack_location_id(get_stack(result.ok.stack_offset), 0).value.value == 1);
  assert(consumer_state.interned_events_queue->pos == 96);
  assert(stack_location_id(stored, 6).value.value == 8192);
  size_t pos = consumer_state.interned_events_queue->pos;
  size_t capacity = consumer_state.interned_events_queue->capacity;
  consumer_state.interned_events_queue->capacity = pos + sizeof(miteruby_event_deduped_sample_t);
  result = miteruby_stack_dedup_get_or_reserve(MITERUBY_KIND_STACK_SAMPLE, 7, (miteruby_stack_hash_t) {.hash = 3}, consumer_state.interned_events_queue);
  assert(result.error_storage_full);
  result = miteruby_stack_dedup_get_or_reserve(MITERUBY_KIND_STACK_SAMPLE, 7, (miteruby_stack_hash_t) {.hash = 1}, consumer_state.interned_events_queue);
  assert(!result.error_storage_full && !result.ok.reserved && result.ok.stack_offset.offset == 0);
  consumer_state.interned_events_queue->capacity = capacity;
  miteruby_event_deduped_sample_t *duplicate = (miteruby_event_deduped_sample_t *)(consumer_state.interned_events_queue->data + pos);
  assert(duplicate->header.size_bytes == 40 && duplicate->stack.frame_count == 0 && duplicate->stack.ids_size == 0);
  assert(stack_location_id(get_stack(result.ok.stack_offset), 6).value.value == 8192);
  reset_stacks();
}

C_TEST_MAIN(miteruby_consumer_test) {
  miteruby_allocator_init();
  setup_signal_handler_init(rb_module_new());
  test_raw_events_queue_internal_error();
  initialize_consumer(Qnil);
  test_consumer_mutex_recursive();
  miteruby_consumer_reset();
  assert(miteruby_allocator_alloc_size(consumer_state.interned_events_queue) == INTERNED_EVENTS_QUEUE_ALLOC_SIZE && consumer_state.interned_events_queue != NULL);
  assert_allocation_accounting();
  test_invalid_function();
  test_hash_collision_reuses_first_stack();
  test_compressed_stack_storage();
  test_empty_stack_before_nonempty();
  test_stack_identity();
  test_fills_reserved_stack();
  test_map_growth_and_stable_storage();
  miteruby_consumer_reset();
  test_dedup_errors();
  test_unique_stacks_map_capacity();
  test_fixed_array_capacity();
  test_compact_events_and_reset();
  test_function_identity();
  test_function_context();
  test_function_bulk_marking();
  test_interned_locations();
  test_location_interning_failure();
  test_interned_locations_array_capacity();
  test_reset_failure("interned_events_queue", "Failed to allocate miteruby.interned_events_queue");
  test_reset_failure("interned_functions.array", "Failed to allocate miteruby.interned_functions.array");
  test_reset_failure("interned_locations.array", "Failed to allocate miteruby.interned_locations.array");
  test_reset_failure("interned_threads.array", "Failed to allocate miteruby.interned_threads.array");
  assert_allocator_limit(interned_threads_set_index_alloc, miteruby_allocator_free_sized, INTERNED_THREADS_INDEX_MAX_SIZE);
  assert_allocator_limit(interned_functions_set_index_alloc, miteruby_allocator_free_sized, INTERNED_FUNCTIONS_INDEX_MAX_SIZE);
  assert_allocator_limit(interned_locations_set_index_alloc, miteruby_allocator_free_sized, INTERNED_LOCATIONS_INDEX_MAX_SIZE);
  assert_allocator_limit(unique_stacks_calloc, miteruby_allocator_free_sized, UNIQUE_STACKS_MAP_MAX_SIZE);
  test_retention_failure(true, 7, 0);
  test_retention_failure(true, 7, 1);
  test_retention_failure(false, 7, 1);
  test_retention_failure(false, 6, 2);
  miteruby_consumer_reset();
  assert(interned_event_count() == 0);
  assert(consumer_state.interned_events_queue->pos == 0);
  test_interned_threads_capacity();
  // A full threads array rejects every thread, so start the function capacity test from an empty one.
  miteruby_consumer_reset();
  test_function_capacity();
  verstable_unique_stacks_map_cleanup(&stack_dedup_state.unique_stacks);
  interned_threads_set_index_cleanup(&consumer_state.interned_threads.index);
  interned_functions_set_index_cleanup(&consumer_state.interned_functions.index);
  interned_locations_set_index_cleanup(&consumer_state.interned_locations.index);
  assert(miteruby_allocator_alloc_size(stack_dedup_state.unique_stacks.buckets) == 0);
  assert(miteruby_allocator_alloc_size(consumer_state.interned_threads.index.buckets) == 0);
  assert(miteruby_allocator_alloc_size(consumer_state.interned_functions.index.buckets) == 0);
  miteruby_allocator_free(consumer_state.interned_events_queue);
  miteruby_allocator_free(consumer_state.interned_functions.array.entries);
  miteruby_allocator_free(consumer_state.interned_locations.array.entries);
  miteruby_allocator_free(consumer_state.interned_threads.array.entries);
  miteruby_raw_events_queue_destroy(consumer_state.raw_events_queue);
  miteruby_allocator_free(consumer_state.raw_events_queue);
  assert(miteruby_allocator_currently_allocated_bytes_stat() == 0);
  assert(pthread_mutex_destroy(&consumer_state.mutex) == 0);
  puts("Miteruby consumer tests passed");
}
