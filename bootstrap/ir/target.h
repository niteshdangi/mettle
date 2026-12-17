#pragma once

#include "diagnostics/diagnostics.h"
#include "ir/ir.h"

namespace nylon::ir {
bool verifyTarget(const Program &program, Diagnostics &diagnostics);
}
