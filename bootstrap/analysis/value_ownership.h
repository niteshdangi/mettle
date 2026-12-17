#pragma once

#include "diagnostics/diagnostics.h"
#include "ir/ir.h"

namespace nylon::analysis {
void valueOwnership(const ir::Function &function, const TypeStore &types,
                    Diagnostics &diagnostics);
}
