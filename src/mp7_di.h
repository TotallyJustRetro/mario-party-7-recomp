#pragma once

#include <cstdint>

namespace gcrecomp {

struct Memory;
struct PPCContext;

// Game-specific bridge for MP7's native DVD driver. The registers are the
// GameCube DI block at 0xCC006000..0xCC006027.
bool mp7_di_is_register(uint32_t address);
uint32_t mp7_di_read(Memory* mem, uint32_t address, uint32_t size);
void mp7_di_write(Memory* mem, uint32_t address, uint32_t value, uint32_t size);
void mp7_di_poll(PPCContext* ctx, Memory* mem);

} // namespace gcrecomp
