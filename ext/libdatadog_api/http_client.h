#pragma once

#include "datadog_ruby_common.h"

// Defines `Datadog::Core::Transport::HTTP::Adapters::Native::Client`. No-op without the libdatadog `http-client` feature.
void http_client_init(VALUE core_module);
