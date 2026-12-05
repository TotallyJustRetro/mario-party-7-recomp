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


# Instrument the host-side DVD path service and validate the first startup sound
# file after loading the extraction map. This is diagnostic-only: it does not
# change file resolution or guest return values.
set(_mp7_os_funcs_source "${gcrecomp_SOURCE_DIR}/src/os/os_funcs.cpp")
if(NOT EXISTS "${_mp7_os_funcs_source}")
    message(FATAL_ERROR "Cannot add MP7 DVD path diagnostics: ${_mp7_os_funcs_source} is missing.")
endif()
file(READ "${_mp7_os_funcs_source}" _mp7_os_funcs)
string(FIND "${_mp7_os_funcs}" "MP7_DVD_PATH_TRACE_CONVERT" _mp7_convert_trace_marker)
if(_mp7_convert_trace_marker EQUAL -1)
    set(_mp7_convert_old [=[
static void dvd_convert_path_to_entrynum(PPCContext* ctx, Memory* mem) {
    const std::string path = read_guest_path(mem, ctx->r[3]);
    if (resolve_disc_path(g_game_root, path).empty()) {
        ctx->r[3] = (uint32_t)-1;
        return;
    }
    for (size_t i = 0; i < g_dvd_entries.size(); ++i) {
        if (g_dvd_entries[i] == path) {
            ctx->r[3] = (uint32_t)(i + 1);
            return;
        }
    }
    g_dvd_entries.push_back(path);
    ctx->r[3] = (uint32_t)g_dvd_entries.size();
}
]=])
    set(_mp7_convert_new [=[
static void dvd_convert_path_to_entrynum(PPCContext* ctx, Memory* mem) {
    // MP7_DVD_PATH_TRACE_CONVERT
    const std::string path = read_guest_path(mem, ctx->r[3]);
    const std::string resolved = resolve_disc_path(g_game_root, path);
    std::fprintf(stderr, "[MP7 DVD path trace] convert path='%s' root='%s' resolved='%s' map_entries=%zu\n",
                path.c_str(), g_game_root.c_str(), resolved.c_str(), g_path_map.size());
    std::fflush(stderr);
    if (resolved.empty()) {
        std::fprintf(stderr, "[MP7 DVD path trace] convert result=-1\n");
        std::fflush(stderr);
        ctx->r[3] = (uint32_t)-1;
        return;
    }
    for (size_t i = 0; i < g_dvd_entries.size(); ++i) {
        if (g_dvd_entries[i] == path) {
            ctx->r[3] = (uint32_t)(i + 1);
            std::fprintf(stderr, "[MP7 DVD path trace] convert result=%u\n", ctx->r[3]);
            std::fflush(stderr);
            return;
        }
    }
    g_dvd_entries.push_back(path);
    ctx->r[3] = (uint32_t)g_dvd_entries.size();
    std::fprintf(stderr, "[MP7 DVD path trace] convert result=%u\n", ctx->r[3]);
    std::fflush(stderr);
}
]=])
    string(FIND "${_mp7_os_funcs}" "${_mp7_convert_old}" _mp7_convert_old_pos)
    if(_mp7_convert_old_pos EQUAL -1)
        message(FATAL_ERROR "Cannot add MP7 DVD path trace: dvd_convert_path_to_entrynum body was not found.")
    endif()
    string(REPLACE "${_mp7_convert_old}" "${_mp7_convert_new}" _mp7_os_funcs "${_mp7_os_funcs}")
endif()

string(FIND "${_mp7_os_funcs}" "MP7_DVD_PATH_TRACE_ROOT" _mp7_root_trace_marker)
if(_mp7_root_trace_marker EQUAL -1)
    set(_mp7_root_old [=[
void set_game_root(const std::string& path) {
    g_game_root = path;
    load_path_map(path);
    printf("[OS] Game root set to: %s\n", path.c_str());
}
]=])
    set(_mp7_root_new [=[
void set_game_root(const std::string& path) {
    g_game_root = path;
    load_path_map(path);
    // MP7_DVD_PATH_TRACE_ROOT
    const std::string probe = resolve_disc_path(path, "/sound/MP7_SND.msm");
    std::error_code probe_error;
    const bool exists = !probe.empty() && std::filesystem::is_regular_file(probe, probe_error);
    std::fprintf(stderr, "[MP7 DVD path trace] root='%s' map_entries=%zu probe='/sound/MP7_SND.msm' resolved='%s' exists=%d\n",
                path.c_str(), g_path_map.size(), probe.c_str(), exists ? 1 : 0);
    std::fflush(stderr);
}
]=])
    string(FIND "${_mp7_os_funcs}" "${_mp7_root_old}" _mp7_root_old_pos)
    if(_mp7_root_old_pos EQUAL -1)
        message(FATAL_ERROR "Cannot add MP7 DVD root trace: set_game_root body was not found.")
    endif()
    string(REPLACE "${_mp7_root_old}" "${_mp7_root_new}" _mp7_os_funcs "${_mp7_os_funcs}")
endif()

# DVDInit is a real game routine, not a harmless no-op. It calls __DVDFSInit,
# which reads the relocated FST pointer from low memory and fills the DVD/FST
# globals used by MP7's native fn_800a94cc path walker. Leaving gcrecomp's
# generic dvd_init_stub registered skips all of that guest-side initialization.
set(_mp7_dvd_init_hle_entry [=[
    { "DVDInit",                dvd_init_stub },
]=])
string(FIND "${_mp7_os_funcs}" "${_mp7_dvd_init_hle_entry}" _mp7_dvd_init_hle_pos)
if(_mp7_dvd_init_hle_pos EQUAL -1)
    message(FATAL_ERROR "Cannot restore native MP7 DVDInit: gcrecomp DVDInit HLE entry was not found.")
endif()
string(REPLACE "${_mp7_dvd_init_hle_entry}" "" _mp7_os_funcs "${_mp7_os_funcs}")

file(WRITE "${_mp7_os_funcs_source}" "${_mp7_os_funcs}")
