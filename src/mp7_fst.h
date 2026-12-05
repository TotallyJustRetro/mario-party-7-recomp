#pragma once

#include "gcrecomp/runtime.h"

namespace gcrecomp {

// Native index for MP7's internal DVD FST path resolver.
// Called from generated fn_800A94CC / fn_800A94D4 HLE entry points.
RecompiledFunc mp7_fst_lookup(const char* name);

} // namespace gcrecomp
