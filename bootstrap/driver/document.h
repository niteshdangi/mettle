#pragma once

#include "driver/options.h"

namespace nylon::driver {
// `nylon doc [PATH...] [-o DIR] [--private]`: writes the static HTML
// documentation of the .ny files under the paths.
int document(const Options &options);
} // namespace nylon::driver
