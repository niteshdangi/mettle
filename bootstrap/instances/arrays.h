#pragma once

#include "ir/ir.h"

namespace nylon::instances {
void expandArrays(ir::Function &function, const TypeStore &types);
} // namespace nylon::instances
