#pragma once

#include <cstdint>

namespace gcrecomp {

struct Memory;
struct PPCContext;

// MP7's GP parser raises PE Token/Finish events after completing the relevant
// BP command. The guest OS handlers acknowledge those events through
// PE_CONTROL @ 0xCC00100A.
bool mp7_pe_is_control_register(uint32_t address);
void mp7_pe_write16(Memory* mem, uint32_t address, uint16_t value);
void mp7_pe_raise(Memory* mem, uint32_t interrupt_id);
void mp7_pe_poll(PPCContext* ctx, Memory* mem);

} // namespace gcrecomp
