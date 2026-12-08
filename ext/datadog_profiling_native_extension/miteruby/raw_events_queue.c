#include "raw_events_queue.h"

#include <ruby.h>
#include <errno.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <string.h>

#define MITERUBY_RAW_EVENTS_QUEUE_CAPACITY_WORDS    (MITERUBY_RAW_EVENTS_QUEUE_CAPACITY_BYTES / sizeof(uint64_t))
#define MITERUBY_RAW_EVENTS_QUEUE_CONSUMER_SLEEPING (UINT64_C(1) << 32)
#define MITERUBY_RAW_EVENTS_QUEUE_EXTRA_PENDING     (UINT64_C(1) << 33)

__extension__ _Static_assert(__atomic_always_lock_free(sizeof(uint32_t), 0), "queue requires always-lock-free uint32_t atomics");
__extension__ _Static_assert(__atomic_always_lock_free(sizeof(uint64_t), 0), "queue requires always-lock-free uint64_t atomics");
__extension__ _Static_assert(__atomic_always_lock_free(sizeof(bool), 0), "queue requires always-lock-free bool atomics");

static void miteruby_raw_events_queue_producer_lock_internal(miteruby_raw_events_queue_t *raw_events_queue, const sigset_t *signal_mask) {
  uint32_t expected_lock_state = 0;
  while (!atomic_compare_exchange_weak(&raw_events_queue->producer_lock, &expected_lock_state, 1)) {
    // CAS replaces expected_lock_state on failure; each attempt tests for 0.
    expected_lock_state = 0;
    // Like Go's cpuProfile.add: only producers wait, never the consumer.
    // Handler use targets Linux/glibc, which documents sched_yield AS-safe.
    // The handler mask or lock_mask must already block producing signals.
    sched_yield();
  }
  raw_events_queue->locked_signal_mask = signal_mask;
}

static void miteruby_raw_events_queue_producer_lock_sighandler(miteruby_raw_events_queue_t *raw_events_queue) {
  miteruby_raw_events_queue_producer_lock_internal(raw_events_queue, NULL);
}

static void miteruby_raw_events_queue_producer_lock_mask(miteruby_raw_events_queue_t *raw_events_queue, const sigset_t *signal_mask) {
  int error = pthread_sigmask(SIG_BLOCK, signal_mask, NULL);
  if (error != 0)
    rb_bug("Failed to block signals for miteruby raw events queue producer lock (error=%d)", error);
  miteruby_raw_events_queue_producer_lock_internal(raw_events_queue, signal_mask);
}

static void miteruby_raw_events_queue_producer_unlock(miteruby_raw_events_queue_t *raw_events_queue) {
  // Snapshot before release: another producer can immediately replace this
  // pointer. The caller keeps the pointed-to set valid until we return.
  const sigset_t *signal_mask = raw_events_queue->locked_signal_mask;
  // A pending handler may run inside pthread_sigmask, so release first.
  atomic_store(&raw_events_queue->producer_lock, 0);
  if (signal_mask != NULL) {
    int error = pthread_sigmask(SIG_UNBLOCK, signal_mask, NULL);
    if (error != 0)
      rb_bug("Failed to unblock signals after miteruby raw events queue producer unlock (error=%d)", error);
  }
}

static uint32_t miteruby_raw_events_queue_position_from_state(uint64_t state) {
  return (uint32_t)state;
}

static uint32_t miteruby_raw_events_queue_advance_position(uint32_t position, uint32_t word_count) {
  // Wrap at 32 bits before widening into write_state, keeping flags separate.
  return position + word_count;
}

static uint32_t miteruby_raw_events_queue_unread_count(uint32_t write_position, uint32_t read_position) {
  // Unsigned subtraction also works when the write position has wrapped.
  return write_position - read_position;
}

// Unlike a condition-variable signal, a semaphore remembers a wakeup that
// arrives between the consumer setting its sleeping flag and waiting.
// macOS has no unnamed POSIX semaphores, so it uses a Mach semaphore: signaling one is a single kernel trap, with no
// user-space state that a signal handler could find half-updated (unlike dispatch_semaphore_signal, which can
// create the semaphore lazily from a per-thread cache).
#ifdef __APPLE__
static int consumer_wakeup_init(miteruby_raw_events_queue_t *raw_events_queue) {
  kern_return_t result = semaphore_create(mach_task_self(), &raw_events_queue->consumer_wakeup, SYNC_POLICY_FIFO, 0);
  if (result == KERN_SUCCESS) return 0;
  errno = result == KERN_RESOURCE_SHORTAGE ? ENOMEM : EINVAL;
  return -1;
}

static void consumer_wakeup_destroy(miteruby_raw_events_queue_t *raw_events_queue) {
  kern_return_t result = semaphore_destroy(mach_task_self(), raw_events_queue->consumer_wakeup);
  if (result != KERN_SUCCESS) rb_bug("Failed to destroy miteruby raw events queue semaphore (kern_return_t=%d)", result);
}

void miteruby_raw_events_queue_wake_consumer(miteruby_raw_events_queue_t *raw_events_queue) {
  kern_return_t result = semaphore_signal(raw_events_queue->consumer_wakeup);
  if (result != KERN_SUCCESS) rb_bug("Failed to wake miteruby raw events queue consumer (kern_return_t=%d)", result);
}

// False on failure, other than being interrupted.
static bool consumer_wakeup_wait(miteruby_raw_events_queue_t *raw_events_queue) {
  kern_return_t result = semaphore_wait(raw_events_queue->consumer_wakeup);
  return result == KERN_SUCCESS || result == KERN_ABORTED;
}
#else
static int consumer_wakeup_init(miteruby_raw_events_queue_t *raw_events_queue) {
  return sem_init(&raw_events_queue->consumer_wakeup, 0, 0);
}

static void consumer_wakeup_destroy(miteruby_raw_events_queue_t *raw_events_queue) {
  if (sem_destroy(&raw_events_queue->consumer_wakeup) != 0)
    rb_bug("Failed to destroy miteruby raw events queue semaphore (errno=%d)", errno);
}

void miteruby_raw_events_queue_wake_consumer(miteruby_raw_events_queue_t *raw_events_queue) {
  if (sem_post(&raw_events_queue->consumer_wakeup) != 0)
    rb_bug("Failed to wake miteruby raw events queue consumer (errno=%d)", errno);
}

// False on failure, other than being interrupted.
static bool consumer_wakeup_wait(miteruby_raw_events_queue_t *raw_events_queue) {
  return sem_wait(&raw_events_queue->consumer_wakeup) == 0 || errno == EINTR;
}
#endif

static void miteruby_raw_events_queue_notify_extra(miteruby_raw_events_queue_t *raw_events_queue) {
  uint64_t current_write_state = atomic_load(&raw_events_queue->write_state);
  for (;;) {
    uint64_t next_write_state =
      (current_write_state | MITERUBY_RAW_EVENTS_QUEUE_EXTRA_PENDING) & ~MITERUBY_RAW_EVENTS_QUEUE_CONSUMER_SLEEPING;
    if (atomic_compare_exchange_weak(&raw_events_queue->write_state, &current_write_state,
      next_write_state)) {
      if (current_write_state & MITERUBY_RAW_EVENTS_QUEUE_CONSUMER_SLEEPING)
        miteruby_raw_events_queue_wake_consumer(raw_events_queue);
      return;
    }
  }
}

int miteruby_raw_events_queue_init(miteruby_raw_events_queue_t *raw_events_queue) {
  atomic_init(&raw_events_queue->producer_lock, 0);
  raw_events_queue->locked_signal_mask = NULL;
  atomic_init(&raw_events_queue->read_position, 0);
  atomic_init(&raw_events_queue->write_state, 0);
  atomic_init(&raw_events_queue->rejected_count, 0);
  atomic_init(&raw_events_queue->closed, false);
  raw_events_queue->next_read_position = 0;
  return consumer_wakeup_init(raw_events_queue);
}

void miteruby_raw_events_queue_destroy(miteruby_raw_events_queue_t *raw_events_queue) {
  consumer_wakeup_destroy(raw_events_queue);
}

int miteruby_raw_events_queue_reset_after_fork(miteruby_raw_events_queue_t *raw_events_queue) {
#ifndef __APPLE__
  miteruby_raw_events_queue_destroy(raw_events_queue);
#endif
  // A forked child doesn't inherit Mach ports, so on macOS the old semaphore's name may even belong to another port now.
  return miteruby_raw_events_queue_init(raw_events_queue);
}

MITERUBY_INTERNAL bool miteruby_raw_events_queue_try_write(miteruby_raw_events_queue_t *raw_events_queue, const uint64_t *data, uint16_t length_words,
  const sigset_t *signal_mask) {
  // Hold through publication AND wakeup, including the full-queue path.
  if (signal_mask != NULL)
    miteruby_raw_events_queue_producer_lock_mask(raw_events_queue, signal_mask);
  else
    miteruby_raw_events_queue_producer_lock_sighandler(raw_events_queue);
  uint64_t current_write_state = atomic_load(&raw_events_queue->write_state);
  uint32_t write_position = miteruby_raw_events_queue_position_from_state(current_write_state);
  uint32_t read_position = miteruby_raw_events_queue_position_from_state(atomic_load(&raw_events_queue->read_position));
  uint32_t free_words = MITERUBY_RAW_EVENTS_QUEUE_CAPACITY_WORDS -
    miteruby_raw_events_queue_unread_count(write_position, read_position);
  uint32_t record_length = 1U + length_words;
  uint32_t offset = write_position % MITERUBY_RAW_EVENTS_QUEUE_CAPACITY_WORDS;
  uint32_t tail_words = MITERUBY_RAW_EVENTS_QUEUE_CAPACITY_WORDS - offset;
  uint32_t skipped_words = record_length > tail_words ? tail_words : 0;
  if ((length_words != 0 && data == NULL) ||
    skipped_words + record_length > free_words) {
    atomic_fetch_add(&raw_events_queue->rejected_count, 1);
    miteruby_raw_events_queue_notify_extra(raw_events_queue);
    miteruby_raw_events_queue_producer_unlock(raw_events_queue);
    return false;
  }

  // Check space before writing anything, including the rewind marker.
  if (skipped_words != 0) {
    raw_events_queue->data[offset] = 0;
    offset = 0;
  }
  raw_events_queue->data[offset] = record_length;
  if (length_words != 0)
    memcpy(&raw_events_queue->data[offset + 1], data, (size_t)length_words * sizeof(uint64_t));
  for (;;) {
    // Advancing the position clears both flags.
    uint64_t next_write_state = miteruby_raw_events_queue_advance_position(
      write_position, skipped_words + record_length);
    uint32_t unread_count = miteruby_raw_events_queue_unread_count(
      miteruby_raw_events_queue_position_from_state(next_write_state),
      miteruby_raw_events_queue_position_from_state(atomic_load(&raw_events_queue->read_position)));
    if (unread_count < MITERUBY_RAW_EVENTS_QUEUE_CAPACITY_WORDS / 2)
      next_write_state |= current_write_state & MITERUBY_RAW_EVENTS_QUEUE_CONSUMER_SLEEPING;

    // Publish the skipped tail, prefix and payload with one position update,
    // racing only with the reader's flag changes. Partial items stay hidden.
    // C11's default seq_cst ordering deliberately matches Go's atomics.
    if (atomic_compare_exchange_weak(&raw_events_queue->write_state, &current_write_state,
      next_write_state)) {
      if (unread_count >= MITERUBY_RAW_EVENTS_QUEUE_CAPACITY_WORDS / 2 &&
        (current_write_state & MITERUBY_RAW_EVENTS_QUEUE_CONSUMER_SLEEPING))
        miteruby_raw_events_queue_wake_consumer(raw_events_queue);
      miteruby_raw_events_queue_producer_unlock(raw_events_queue);
      return true;
    }
  }
}

/* @ivoanjo: Not sure if we need this, so let's keep it around for a bit longer.
void miteruby_raw_events_queue_close(miteruby_raw_events_queue_t *raw_events_queue, const sigset_t *signal_mask) {
  if (signal_mask != NULL)
    miteruby_raw_events_queue_producer_lock_mask(raw_events_queue, signal_mask);
  else
    miteruby_raw_events_queue_producer_lock_sighandler(raw_events_queue);
  atomic_store(&raw_events_queue->closed, true);
  miteruby_raw_events_queue_notify_extra(raw_events_queue);
  miteruby_raw_events_queue_producer_unlock(raw_events_queue);
}
*/

// The worker needs an exported reader; the consumer inlines the same body in the unity build.
#ifdef __clang__
  #pragma clang diagnostic push
  #pragma clang diagnostic ignored "-Wstatic-in-inline"
#endif
extern inline __attribute__((always_inline)) miteruby_raw_events_queue_record_t miteruby_raw_events_queue_read(
  miteruby_raw_events_queue_t *raw_events_queue, atomic_bool *interrupted) {
  uint32_t read_position = raw_events_queue->next_read_position;
  // The caller has finished using the last item. Only now may producers
  // reuse its words; this store orders the caller's reads before reuse.
  atomic_store(&raw_events_queue->read_position, read_position);

  for (;;) {
    if (interrupted != NULL && atomic_load(interrupted))
      return (miteruby_raw_events_queue_record_t){.interrupted = true};
    uint64_t write_state = atomic_load(&raw_events_queue->write_state);
    uint32_t available_count = miteruby_raw_events_queue_unread_count(
      miteruby_raw_events_queue_position_from_state(write_state), read_position);
    if (available_count != 0) {
      uint32_t offset = read_position % MITERUBY_RAW_EVENTS_QUEUE_CAPACITY_WORDS;
      uint64_t record_length = raw_events_queue->data[offset];
      if (record_length == 0) {
        uint32_t skipped_words = MITERUBY_RAW_EVENTS_QUEUE_CAPACITY_WORDS - offset;
        // The writer publishes a rewind together with a complete record.
        if (skipped_words >= available_count)
          return (miteruby_raw_events_queue_record_t){.internal_error = true};
        read_position = miteruby_raw_events_queue_advance_position(read_position, skipped_words);
        available_count -= skipped_words;
        offset = 0;
        record_length = raw_events_queue->data[offset];
      }
      if (record_length == 0 || record_length > UINT16_MAX + 1U ||
        record_length > available_count || record_length > MITERUBY_RAW_EVENTS_QUEUE_CAPACITY_WORDS - offset)
        return (miteruby_raw_events_queue_record_t){.internal_error = true};
      raw_events_queue->next_read_position = miteruby_raw_events_queue_advance_position(
        read_position, (uint32_t)record_length);
      return (miteruby_raw_events_queue_record_t){
        .data = &raw_events_queue->data[offset + 1], .length = (uint16_t)(record_length - 1)};
    }

    // This port needs no timestamped overflow record. Only the reader
    // clears this counter, so exchange suffices; Go's two-sided overflow
    // flushing and generation counter are intentionally omitted.
    uint64_t rejected_count = atomic_exchange(&raw_events_queue->rejected_count, 0);
    if (rejected_count != 0)
      return (miteruby_raw_events_queue_record_t){.rejected_count = rejected_count};

    if (atomic_load(&raw_events_queue->closed)) {
      // Close may have raced with the earlier empty snapshot. Recheck
      // after observing EOF so we don't skip the producer's final data.
      if (miteruby_raw_events_queue_position_from_state(atomic_load(&raw_events_queue->write_state)) != read_position ||
        atomic_load(&raw_events_queue->rejected_count) != 0)
        continue;
      return (miteruby_raw_events_queue_record_t){.end_of_stream = true};
    }
    if (write_state & MITERUBY_RAW_EVENTS_QUEUE_EXTRA_PENDING) {
      atomic_compare_exchange_strong(&raw_events_queue->write_state, &write_state,
        write_state & ~MITERUBY_RAW_EVENTS_QUEUE_EXTRA_PENDING);
      continue;
    }
    if (interrupted == NULL)
      return (miteruby_raw_events_queue_record_t){0};

    // If the producer publishes data/EOF/rejections first, this CAS fails
    // and we look again. If we win, the producer inherits the obligation
    // to wake us at the half-full threshold, on rejection, or on close.
    if (!atomic_compare_exchange_strong(&raw_events_queue->write_state, &write_state,
      write_state | MITERUBY_RAW_EVENTS_QUEUE_CONSUMER_SLEEPING))
      continue;
    if (atomic_load(interrupted))
      return (miteruby_raw_events_queue_record_t){.interrupted = true};
    if (!consumer_wakeup_wait(raw_events_queue))
      return (miteruby_raw_events_queue_record_t){.internal_error = true};
  }
}

#ifdef __clang__
  #pragma clang diagnostic pop
#endif

MITERUBY_INTERNAL uint32_t miteruby_raw_events_queue_write_position(miteruby_raw_events_queue_t *raw_events_queue) {
  return miteruby_raw_events_queue_position_from_state(atomic_load(&raw_events_queue->write_state));
}

MITERUBY_INTERNAL void miteruby_raw_events_queue_visit(miteruby_raw_events_queue_t *raw_events_queue, miteruby_raw_events_queue_visitor_t visit, const sigset_t *signal_mask) {
  miteruby_raw_events_queue_producer_lock_mask(raw_events_queue, signal_mask);

  uint32_t position = (uint32_t)atomic_load(&raw_events_queue->read_position);
  uint32_t remaining = miteruby_raw_events_queue_unread_count(
    miteruby_raw_events_queue_position_from_state(atomic_load(&raw_events_queue->write_state)), position);

  while (remaining != 0) {
    uint32_t offset = position % MITERUBY_RAW_EVENTS_QUEUE_CAPACITY_WORDS;
    uint64_t record_length = raw_events_queue->data[offset];
    if (record_length == 0) {
      uint32_t skipped_words = MITERUBY_RAW_EVENTS_QUEUE_CAPACITY_WORDS - offset;
      position = miteruby_raw_events_queue_advance_position(position, skipped_words);
      remaining -= skipped_words;
      continue;
    }

    visit(&raw_events_queue->data[offset + 1]);
    position = miteruby_raw_events_queue_advance_position(position, (uint32_t)record_length);
    remaining -= (uint32_t)record_length;
  }

  miteruby_raw_events_queue_producer_unlock(raw_events_queue);
}
