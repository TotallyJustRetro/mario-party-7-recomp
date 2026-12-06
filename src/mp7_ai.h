#pragma once

#include <cstdint>

namespace gcrecomp {

class Memory;

bool mp7_ai_is_register(uint32_t address);
uint32_t mp7_ai_read32(Memory* mem, uint32_t address);
void mp7_ai_write32(Memory* mem, uint32_t address, uint32_t value);
void mp7_ai_poll(Memory* mem);

} // namespace gcrecomp
