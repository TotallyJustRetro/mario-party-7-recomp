#pragma once

#include "gcrecomp/runtime.h"

namespace gcrecomp {
void mp7_request_stall_snapshot();
void mp7_service_stall_snapshot(Memory* mem);
} // namespace gcrecomp
