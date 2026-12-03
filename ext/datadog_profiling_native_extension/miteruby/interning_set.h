// Interning set: an insertion-ordered set where each element's ID is its index in a dense array.
// A Verstable set of IDs indexes the array, like a compact hash table storing only keys.
// https://medium.com/the-toit-take/hash-maps-that-dont-hate-you-1a96150b492a
//
// Instantiate it like Verstable, by defining these macros and including this header (it undefines them):
//   INTERNING_SET_NAME             set type, and prefix of its functions
//   INTERNING_SET_ELEMENT_TY       element type
//   INTERNING_SET_ARRAY_TY         struct with `ELEMENT_TY *entries`, `size_t count` and `size_t capacity`
//   INTERNING_SET_ID_TY            element ID type
//   INTERNING_SET_ID_FROM_INDEX    macro converting an array index into an ID
//   INTERNING_SET_ID_TO_INDEX      macro converting an ID into an array index
//   INTERNING_SET_HASH_FN          uint64_t (ELEMENT_TY)
//   INTERNING_SET_CMPR_FN          bool (ELEMENT_TY, ELEMENT_TY)
//   INTERNING_SET_INDEX_MAX_SIZE   upper bound on the index's bucket allocation, in bytes
//   INTERNING_SET_INDEX_ALLOC_NAME allocator description of the index
//
// The set doesn't allocate the array: callers install `array`, and may take it over to hand it off.
// Only entries[0..count) belong to the set. Lookups use entries[count] as scratch space, so that slot may
// hold an element the set doesn't own, which could become stale: never mark or read it.

#include <stdbool.h>
#include <stdint.h>

#include "allocator.h"

#ifndef MITERUBY_INTERNING_SET_COMMON
#define MITERUBY_INTERNING_SET_COMMON

typedef enum {
  MITERUBY_INTERNING_SET_ADDED,
  MITERUBY_INTERNING_SET_EXISTING,
  MITERUBY_INTERNING_SET_FULL,
} miteruby_interning_set_result_t;

#define MITERUBY_INTERNING_SET_CAT_(a, b) a##b
#define MITERUBY_INTERNING_SET_CAT(a, b) MITERUBY_INTERNING_SET_CAT_(a, b)

#endif

#define INTERNING_SET_FN(suffix) MITERUBY_INTERNING_SET_CAT(INTERNING_SET_NAME, suffix)

// Index hash: hashes the element an ID refers to, since the index stores IDs rather than elements.
static inline uint64_t INTERNING_SET_FN(_index_hash)(INTERNING_SET_ID_TY id, const INTERNING_SET_ARRAY_TY *array) {
  return INTERNING_SET_HASH_FN(array->entries[INTERNING_SET_ID_TO_INDEX(id)]);
}

// Index equality: compares the elements two IDs refer to.
static inline bool INTERNING_SET_FN(_index_equal)(INTERNING_SET_ID_TY left, INTERNING_SET_ID_TY right, const INTERNING_SET_ARRAY_TY *array) {
  return INTERNING_SET_CMPR_FN(array->entries[INTERNING_SET_ID_TO_INDEX(left)], array->entries[INTERNING_SET_ID_TO_INDEX(right)]);
}

// Index bucket allocation; returns NULL above INTERNING_SET_INDEX_MAX_SIZE, which makes index growth fail.
static inline void *INTERNING_SET_FN(_index_alloc)(size_t size) {
  if (size > INTERNING_SET_INDEX_MAX_SIZE) return NULL;
  return miteruby_allocator_alloc(size, INTERNING_SET_INDEX_ALLOC_NAME);
}

#define NAME INTERNING_SET_FN(_index)
#define KEY_TY INTERNING_SET_ID_TY
#define CTX_TY INTERNING_SET_ARRAY_TY *
// Tiny hack: rely on Verstable's internal parameter name `table` to pass per-table context to hash/equality
// without changing Verstable
#define HASH_FN(key) INTERNING_SET_FN(_index_hash)((key), table->ctx)
#define CMPR_FN(left, right) INTERNING_SET_FN(_index_equal)((left), (right), table->ctx)
#define MALLOC_FN(size, ctx) INTERNING_SET_FN(_index_alloc)(size)
#define FREE_FN(ptr, size, ctx) miteruby_allocator_free_sized((ptr), (size))
#include "hashtable/verstable.h"

typedef struct {
  INTERNING_SET_FN(_index) index;
  INTERNING_SET_ARRAY_TY array;
} INTERNING_SET_NAME;

// Initializes an empty index; the caller installs `set->array` separately.
// The index keeps a pointer to `set->array`, so the set must not move afterwards.
static inline void INTERNING_SET_FN(_init)(INTERNING_SET_NAME *set) {
  INTERNING_SET_FN(_index_init)(&set->index, &set->array);
}

// Removes all elements, keeping the array's storage and the index's buckets for reuse.
static inline void INTERNING_SET_FN(_clear)(INTERNING_SET_NAME *set) {
  INTERNING_SET_FN(_index_clear)(&set->index);
  set->array.count = 0;
}

// Looks up an element without adding it. On success, stores its ID in *id and returns true.
// Returns false if the element is absent, or if the array is full (there's no scratch slot to look it up with).
static inline bool INTERNING_SET_FN(_find)(INTERNING_SET_NAME *set, INTERNING_SET_ELEMENT_TY element, INTERNING_SET_ID_TY *id) {
  INTERNING_SET_ARRAY_TY *array = &set->array;
  if (array->count >= array->capacity) return false;

  // The index stores IDs, so it can only hash and compare an element that's in the array.
  array->entries[array->count] = element;
  INTERNING_SET_FN(_index_itr) entry = INTERNING_SET_FN(_index_get)(&set->index, INTERNING_SET_ID_FROM_INDEX(array->count));
  if (INTERNING_SET_FN(_index_is_end)(entry)) return false;
  *id = entry.data->key;
  return true;
}

// Gets the ID of an element, adding the element if absent. Stores the ID in *id unless the result is _FULL.
// Returns _EXISTING or _ADDED; _FULL when the array is full (even if the element is present) or the index can't grow.
static inline miteruby_interning_set_result_t INTERNING_SET_FN(_intern)(
  INTERNING_SET_NAME *set, INTERNING_SET_ELEMENT_TY element, INTERNING_SET_ID_TY *id
) {
  INTERNING_SET_ARRAY_TY *array = &set->array;
  if (array->count >= array->capacity) return MITERUBY_INTERNING_SET_FULL;

  // Like _find; a new element keeps the scratch slot's ID, so advancing count commits the slot.
  array->entries[array->count] = element;
  INTERNING_SET_FN(_index_itr) entry = INTERNING_SET_FN(_index_get_or_insert)(&set->index, INTERNING_SET_ID_FROM_INDEX(array->count));
  if (INTERNING_SET_FN(_index_is_end)(entry)) return MITERUBY_INTERNING_SET_FULL;
  *id = entry.data->key;
  if (INTERNING_SET_ID_TO_INDEX(*id) < array->count) return MITERUBY_INTERNING_SET_EXISTING;
  array->count++;
  return MITERUBY_INTERNING_SET_ADDED;
}

#undef INTERNING_SET_FN
#undef INTERNING_SET_NAME
#undef INTERNING_SET_ELEMENT_TY
#undef INTERNING_SET_ARRAY_TY
#undef INTERNING_SET_ID_TY
#undef INTERNING_SET_ID_FROM_INDEX
#undef INTERNING_SET_ID_TO_INDEX
#undef INTERNING_SET_HASH_FN
#undef INTERNING_SET_CMPR_FN
#undef INTERNING_SET_INDEX_MAX_SIZE
#undef INTERNING_SET_INDEX_ALLOC_NAME
