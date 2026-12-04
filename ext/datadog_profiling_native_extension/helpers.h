#pragma once

#include <stdbool.h>
#include <stdint.h>
#include <string.h>

// Use this on a parameter when the function returns a pointer into the storage it was given.
#ifdef __clang__
  #if __has_warning("-Wlifetime-safety-intra-tu-suggestions")
    #define DDTRACE_LIFETIMEBOUND __attribute__((lifetimebound))
  #endif
#endif
#ifndef DDTRACE_LIFETIMEBOUND
  #define DDTRACE_LIFETIMEBOUND
#endif

// Type inference for local variables, like C23's auto (which C23 compilers already provide).
#if !defined(__STDC_VERSION__) || __STDC_VERSION__ < 202311L
  #define auto __auto_type
#endif

#define KiB_AS_BYTES(value) ((value) * 1024ULL)
#define MiB_AS_BYTES(value) ((value) * 1024ULL * 1024ULL)

// @ivoanjo: After trying to read through https://stackoverflow.com/questions/3437404/min-and-max-in-c I decided I
// don't like C and I just implemented this as a function.
static inline uint64_t uint64_max_of(uint64_t a, uint64_t b) { return a > b ? a : b; }
static inline uint64_t uint64_min_of(uint64_t a, uint64_t b) { return a > b ? b : a; }
static inline long long_max_of(long a, long b) { return a > b ? a : b; }
static inline long long_min_of(long a, long b) { return a > b ? b : a; }
static inline double double_max_of(double a, double b) { return a > b ? a : b; }
static inline double double_min_of(double a, double b) { return a > b ? b : a; }

static inline bool string_ends_with(const char *string, size_t length, const char *suffix) {
  size_t suffix_length = strlen(suffix);
  if (suffix_length == 0) return true;
  return length >= suffix_length && memcmp(string + (length - suffix_length), suffix, suffix_length) == 0;
}
