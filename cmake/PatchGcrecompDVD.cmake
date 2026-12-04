# Patch the pinned gcrecomp DVD HLE for an ISO-backed virtual drive.
# The game's SDK DVDReadDiskID / DVDReset routines otherwise try to drive the
# physical DI hardware, while DVDGetDriveStatus reports an idle virtual drive.
set(_mp7_gcrecomp_dvd_source "${gcrecomp_SOURCE_DIR}/src/os/dvd_funcs.cpp")
if(NOT EXISTS "${_mp7_gcrecomp_dvd_source}")
    message(FATAL_ERROR "Cannot patch gcrecomp DVD HLE: ${_mp7_gcrecomp_dvd_source} is missing.")
endif()

file(READ "${_mp7_gcrecomp_dvd_source}" _mp7_dvd_source)
if(NOT _mp7_dvd_source MATCHES "MP7_DVD_ID_HLE_PATCH")
    set(_mp7_dvd_hle [=[
 // MP7_DVD_ID_HLE_PATCH
 // The game uses DVDReadDiskID during its very early boot path. With an ISO
 // mounted by the host, complete that command from byte zero of the image
 // rather than enqueueing work for a physical DI interrupt that cannot arrive.
 void dvd_read_disk_id(PPCContext* ctx, Memory* mem) {
     const uint32_t block = ctx->r[3];
     const uint32_t id_addr = ctx->r[4];
     const uint32_t callback = ctx->r[5];
     uint8_t id[kDiskIdBytes]{};
     const size_t bytes = disc_read(0, id, sizeof(id));
     if (bytes != sizeof(id) || id_addr == 0 || block == 0) {
         if (block) mem->write32(block + kBlockState, 4);
         std::printf("[DVD] DVDReadDiskID failed: mounted disc ID unavailable\n");
         ctx->r[3] = 0;
         return;
     }

     // Publish the raw 32-byte DVDDiskID to both the caller's buffer and the
     // conventional low-memory copy used by later SDK disc-change routines.
     for (uint32_t i = 0; i < kDiskIdBytes; ++i) {
         mem->write8(id_addr + i, id[i]);
         mem->write8(kDiskIdAddr + i, id[i]);
     }

     // Mirror the SDK command-block fields, but mark the request complete
     // before returning so the game's immediate DVDGetDriveStatus poll sees
     // the same result as an already-completed drive command.
     mem->write32(block + 8, 5);                  // DVD command: read disk ID
     mem->write32(block + kBlockState, kStateEnd);
     mem->write32(block + 16, 0);                 // disc offset
     mem->write32(block + 20, kDiskIdBytes);      // transfer length
     mem->write32(block + 24, id_addr);           // destination buffer
     mem->write32(block + 32, 0);
     mem->write32(block + 40, callback);

     // Callback values that name actual recompiled functions can use the
     // runtime's normal deferred callback queue. Some SDK call sites pass an
     // interior continuation label instead; those callers continue naturally
     // after this synchronous host-backed completion and must not be re-entered.
     if (callback && g_func_table.lookup(callback)) {
         std::lock_guard<std::mutex> lk(g_mu);
         g_pending.push_back({callback, 0, block});
     }
     ctx->r[3] = 1;  // request accepted and completed successfully
 }

 // A mounted ISO is already ready; skip the physical-drive-only DVDLowReset,
 // while preserving DVDReset's DI status acknowledgement and OS flag clears.
 void dvd_reset(PPCContext* ctx, Memory* mem) {
     mem->write32(0xCC006000, 0x2A);
     const uint32_t cover_status = mem->read32(0xCC006004);
     mem->write32(0xCC006004, cover_status);
     mem->write32(ctx->r[13] - 28168u, 0);
     mem->write32(ctx->r[13] - 28184u, 0);
     ctx->r[3] = cover_status;
 }
]=])

    set(_mp7_dvd_marker "struct Entry {")
    string(FIND "${_mp7_dvd_source}" "${_mp7_dvd_marker}" _mp7_dvd_struct_pos)
    if(_mp7_dvd_struct_pos EQUAL -1)
        message(FATAL_ERROR "Cannot patch gcrecomp DVD HLE: Entry table marker was not found.")
    endif()
    string(REPLACE "${_mp7_dvd_marker}" "${_mp7_dvd_hle}\n${_mp7_dvd_marker}"
        _mp7_dvd_source "${_mp7_dvd_source}")

    set(_mp7_dvd_table_marker "    {nullptr, nullptr},")
    set(_mp7_dvd_table_entries "    {\"DVDReadDiskID\", dvd_read_disk_id},\n    {\"DVDReset\", dvd_reset},\n${_mp7_dvd_table_marker}")
    string(FIND "${_mp7_dvd_source}" "${_mp7_dvd_table_marker}" _mp7_dvd_table_pos)
    if(_mp7_dvd_table_pos EQUAL -1)
        message(FATAL_ERROR "Cannot patch gcrecomp DVD HLE: DVD function table terminator was not found.")
    endif()
    string(REPLACE "${_mp7_dvd_table_marker}" "${_mp7_dvd_table_entries}"
        _mp7_dvd_source "${_mp7_dvd_source}")
    file(WRITE "${_mp7_gcrecomp_dvd_source}" "${_mp7_dvd_source}")
endif()
