// Each inclusion instantiates a table from the caller's macros, so this wrapper has no include guard.
#ifdef __clang__
  #pragma clang diagnostic push
  #pragma clang diagnostic ignored "-Wcast-align"
  #pragma clang diagnostic ignored "-Wcast-qual"
  #pragma clang diagnostic ignored "-Wconditional-uninitialized"
  #pragma clang diagnostic ignored "-Wembedded-directive"
  #pragma clang diagnostic ignored "-Wimplicit-int-float-conversion"
  #pragma clang diagnostic ignored "-Wsign-conversion"
#endif

#include "verstable_impl.h"

#ifdef __clang__
  #pragma clang diagnostic pop
#endif
