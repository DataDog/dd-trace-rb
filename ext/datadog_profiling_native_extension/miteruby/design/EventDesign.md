# MITERUBY event design

Miteruby records stack samples and GC steps. Producers write events to the raw queue. The consumer
reads them in order and writes their interned representations to a batch for the serializer.

## Structures

The raw stack sample has packed fields and 8-byte record alignment. Sizes below assume 64-bit pointers,
`long`, `size_t`, and `VALUE`, with 8-byte pointer alignment.

### value_thread_t

```c
typedef struct {
  VALUE value;
} value_thread_t; // 8 bytes
```

- `value`: wrapped Ruby thread `VALUE`, visible to GC marking.

### cpu_time_t

```c
typedef struct {
  long ns;
} cpu_time_t;

#define INVALID_CPU_TIME ((cpu_time_t) {.ns = -1})
```

- 8-byte wrapper for cumulative thread CPU time in nanoseconds from `CLOCK_THREAD_CPUTIME_ID`.
- `INVALID_CPU_TIME` represents an unavailable reading.

### monotonic_time_t

```c
typedef struct {
  long ns;
} monotonic_time_t;
```

- 8-byte wrapper for a monotonic observation timestamp in nanoseconds from `CLOCK_MONOTONIC` on Linux
  or `CLOCK_MONOTONIC_RAW` on macOS, not a Unix-epoch timestamp.

### miteruby_interned_event_header_t (interned samples)

```c
typedef struct {
  uint16_t size_bytes;
  uint16_t frame_count;
  uint8_t stack_truncated : 1;
  uint8_t kind;
  monotonic_time_t timestamp;
  cpu_time_t cpu_time;
} miteruby_interned_event_header_t; // 24 bytes
```

- `size_bytes`: entire record including padding, a multiple of 8, at most 65,528 bytes.
  Advance to the next event by this many bytes.
- `frame_count`: number of captured frames; preserved when the sample is interned.
- `stack_truncated`: set when the captured stack exceeded `MAX_FRAMES_LIMIT`.
  An unavailable stack is represented by `frame_count == 0`.
- `timestamp`: monotonic observation time, before stack capture.
- `cpu_time`: cumulative CPU time of the sampled thread at publication, or `INVALID_CPU_TIME` when unavailable.

### miteruby_function_t

```c
typedef struct {
  const rb_callable_method_entry_t *cme;
  const rb_iseq_t *iseq;
} miteruby_function_t; // 16 bytes
```

- `cme`: callable method entry, where available; identifies C-method frames.
- `iseq == NULL`: C-method frame. Capture must explicitly clear `iseq` for C frames.

Why store both when `rb_profile_frames` (used by StackProf and Vernier) returns only one? Ruby's
`Thread::Backtrace::Location` also stores both, since Ruby 3.4: the CME supplies the method owner for
class-qualified names, while the executing ISEQ supplies source locations and block identity. For a block
or `eval`, the CME can point to the enclosing method, whose ISEQ differs from the executing one.

`rb_profile_frames` prefers the CME when it describes a Ruby method, losing that distinction: blocks can
look like ordinary method frames, and eval frames can report the enclosing method's filename alongside
the eval's line number. The [upstream commit introducing this representation](https://github.com/ruby/ruby/commit/02d5868962417298cf041ce723d406e16a635693)
explicitly acknowledged the loss of block labels. These limitations remain in Ruby 4.0; storing both
preserves the information needed for accurate locations and qualified block labels on modern Rubies too.

### miteruby_bytecode_pos_t

```c
typedef struct {
  uint16_t value;
} miteruby_bytecode_pos_t; // 2 bytes
```

- `value`: adjusted index into the ISEQ's encoded `VALUE` slots, including operands.
  [`profile_frame_bytecode_pos`](../../private_vm_api_access.c) applies bounds checks and the `n > 0 ? n - 1 : 0` adjustment.
  The shared walker stores this position in `frame_info.as.ruby_frame.line`, with `-1` for unknown or unrepresentable
  positions; the publisher in `sample_event.c` checks the 16-bit range before narrowing.
  `UINT16_MAX` means no usable position stored: unknown, unreliable, or above 65,534. Check before narrowing;
  never truncate or wrap. Skip line lookup for this sentinel, retaining method/file identity with an unknown line.
  C frames use zero. Resolve usable Ruby positions later with `safe_rb_iseq_line_no(iseq, value)`.

### miteruby_event_stack_sample_t

```c
typedef struct __attribute__((packed)) {
  uint8_t kind;
  uint32_t size_words : MITERUBY_SIZE_WORDS_BITS;
  uint32_t frame_count : MITERUBY_FRAME_COUNT_BITS;
  uint32_t stack_truncated : 1;
  monotonic_time_t timestamp;
  cpu_time_t cpu_time;
  value_thread_t thread;
} miteruby_event_header_t;

typedef struct {
  miteruby_event_header_t header;
  miteruby_function_t frames[];
} miteruby_event_stack_sample_t; // 32 bytes + 18 * frame_count bytes + 0–6 padding bytes
```

```text
packed fields | clocks | thread | padding | frames[N] | bytecode_positions[N] | tail padding
       4          16        8        4         16*N              2*N               0–6      bytes
```

- `kind`: `MITERUBY_KIND_STACK_SAMPLE` (zero).
- `header.thread`: sampled Ruby thread; `header.thread.value` is the GC-visible `VALUE`.
- Complete captured stack, inline: `N = header.frame_count` reference pairs followed by `N` positions.
  Matching indices form a frame; no `same_frame` dependency on earlier events.
  C declares only the first array; the bytecode positions begin immediately after its `N` entries.
- Frames are ordered oldest/root first, newest last. For a nonempty,
  untruncated stack, index `N - 1` is the currently active frame.
  Truncation retains the oldest frames and omits the newest ones.
- Producers set `size_words = round_up_to_8(32 + 18 * frame_count) / 8`.
  The compiler adds four bytes after the header to align the frame pointers.

The producer captures into a local `frame_info` array with `MAX_FRAMES_LIMIT + 1` entries;
the extra entry distinguishes a complete stack from a truncated one. Once the stored frame count is known,
it converts frames and bytecode positions directly into their final locations in the event buffer.
The consumer reads positions at byte offset
`offsetof(miteruby_event_stack_sample_t, frames) + header.frame_count * sizeof(miteruby_function_t)` from the event.

### miteruby_event_deduped_sample_t

```c
typedef struct {
  uint32_t offset;
} miteruby_stack_dedup_offset_t;

typedef struct __attribute__((packed)) {
  uint16_t frame_count;
  uint16_t ids_size;
  uint8_t ids[];
} miteruby_stored_stack_t;

typedef struct {
  miteruby_interned_event_header_t header;
  miteruby_thread_id_t thread_id;
  miteruby_stack_dedup_offset_t stack_offset;
  miteruby_stored_stack_t stack;
} miteruby_event_deduped_sample_t;
```

- Consumer-only format, stored in `interned_events_queue`; producers still publish inline stack samples.
- Frame count, truncation status, timestamps, CPU time, and thread are preserved for each sample.
  The thread is stored as its index in the batch's interned threads array, which the serializer uses to find the
  thread's context without a hash lookup.
- A new stack stores its frame count, encoded length, and delta-encoded location IDs inline at the end of the sample.
  (The compressed deltas encoding starts from a previous ID of 0 for each stack).
- A known stack stores its `stack_offset` with a zeroed inline stack header and no encoded IDs.
- `header.size_bytes` includes padding to align the next sample to 8 bytes. Known-stack samples occupy 40 bytes;
  new-stack samples occupy `round_up(36 + stack.ids_size, 8)` bytes. Padding is ignored.
- `stack_offset.offset` is the byte offset of the first sample containing the stack in `interned_events_queue`.
  0 is a valid offset. Stack lookup, reservation, and commit live in `stack_dedup.c`, which borrows the consumer's queue.
- Stack offsets refer to the queue that owns them. Export preparation clears the consumer's stack map before transferring
  that queue to the serializer; subsequent samples use a fresh queue and map. Reset also clears the map.

### miteruby_gc_event_t and miteruby_gc_step_t

On GC_EXIT the worker publishes one raw event for the completed step. Its header holds the collecting
thread and the exit clocks. The payload holds the enter clocks and the GC metadata observed at exit.
The consumer stores the thread ID, exit timestamp, CPU and wall durations, and metadata in the interned
step.

The serializer deducts the step’s CPU time from the collecting thread’s next measured CPU delta.
For the GC timeline it sums step durations and uses the last exit’s timestamp and labels. It emits a
sample at the 10 ms threshold, when a major collection finishes, or at the end of the profile.

## Export ownership and GC lifetime

- Under the GVL and consumer mutex, preparation clears the consumer's write position and lookup sets, allocates a fresh
  queue, and transfers ownership of the previous queue to the serializer. The function/location/thread arrays remain
  available while the serializer resolves Ruby metadata and emits the strings and locations that depend on it.
- The preparation ensure handler clears the lookup sets and array counts and releases the mutex on both success and failure.
  Failed preparation discards the batch; it does not restore it for retry. If ownership was transferred, the serializer
  retains responsibility for freeing the queue, including after an exception.
- On success, the serializer finishes emission and compression without the GVL while the consumer fills its new queue.
  The old queue's thread `VALUE`s and the serializer's thread-context keys are used only as opaque identifiers;
  they may no longer refer to live or pinned Ruby objects and must never be dereferenced.
- The serializer frees the old queue after the no-GVL call returns normally. If an exception bypasses that cleanup,
  the next preparation, fork reset, or serializer destruction frees it.

## Rejected writes

The raw queue reports rejected write attempts out of band through `miteruby_raw_events_queue_record_t.rejected_count`.
These reports carry no timestamp or position among accepted events. The consumer currently ignores them; reporting
sample loss remains unfinished. There is no timestamped overflow event in the event format.

## Caveats / open decisions

- **Event size:** miteruby captures at most `MAX_FRAMES_LIMIT` (600) frames, giving a maximum raw event size of
  10,832 bytes. It uses the regular profiler's upper bound rather than its configured frame limit.
  The 10-bit raw frame count can represent up to 1,023 frames.
- **16-bit positions:** we support 65,535 positions (0–65,534). Beyond that, we skip recording the line.
- **Alignment:** event storage must be 8-byte aligned. Record sizes are multiples of 8,
  preserving alignment between consecutive events.
- **JIT:** the top frame's PC can be stale. Preserve the current unknown-line behavior by emitting an unknown
  position and skipping line lookup for it.
- **GC:** raw events remain marked and pinned until their references are retained by the consumer. Export preparation
  ends the consumer's GC protection as described above; the serializer must not access Ruby objects afterward.
