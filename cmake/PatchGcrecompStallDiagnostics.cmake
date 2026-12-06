# Install a bounded, guest-thread-safe startup stall snapshot.
# The UI thread requests it atomically; guest RAM is read only at a guest poll point.

set(_mp7_stall_header "\${CMAKE_CURRENT_SOURCE_DIR}/src/mp7_stall_diagnostics.h")
set(_mp7_stall_source "\${CMAKE_CURRENT_SOURCE_DIR}/src/mp7_stall_diagnostics.cpp")
if(NOT EXISTS "\${_mp7_stall_header}" OR NOT EXISTS "\${_mp7_stall_source}")
    message(FATAL_ERROR "MP7 stall diagnostic source/header is missing.")
endif()
target_sources(gcrecomp_runtime PRIVATE "\${_mp7_stall_source}")
target_include_directories(gcrecomp_runtime PRIVATE "\${CMAKE_CURRENT_SOURCE_DIR}/src")

set(_mp7_threads_header "\${gcrecomp_SOURCE_DIR}/include/gcrecomp/threads.h")
set(_mp7_threads_source "\${gcrecomp_SOURCE_DIR}/src/os/threads.cpp")
if(NOT EXISTS "\${_mp7_threads_header}" OR NOT EXISTS "\${_mp7_threads_source}")
    message(FATAL_ERROR "Cannot install MP7 scheduler snapshot: gcrecomp thread files are missing.")
endif()

file(READ "\${_mp7_threads_header}" _mp7_threads_header_text)
if(NOT _mp7_threads_header_text MATCHES "MP7_SCHEDULER_DIAGNOSTIC_SNAPSHOT")
    string(REPLACE "#include <cstdint>" "#include <cstdint>\n#include <cstdio>"
        _mp7_threads_header_text "\${_mp7_threads_header_text}")
    set(_mp7_threads_decl_needle "uint64_t idle_ns();")
    string(FIND "\${_mp7_threads_header_text}" "\${_mp7_threads_decl_needle}" _mp7_threads_decl_pos)
    if(_mp7_threads_decl_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 scheduler snapshot declaration.")
    endif()
    string(REPLACE "\${_mp7_threads_decl_needle}"
        "uint64_t idle_ns();\n// MP7_SCHEDULER_DIAGNOSTIC_SNAPSHOT: bounded read-only scheduler/TCB report.\nvoid write_diagnostic_snapshot(std::FILE* out);"
        _mp7_threads_header_text "\${_mp7_threads_header_text}")
    file(WRITE "\${_mp7_threads_header}" "\${_mp7_threads_header_text}")
endif()

file(READ "\${_mp7_threads_source}" _mp7_threads_source_text)
if(NOT _mp7_threads_source_text MATCHES "MP7_SCHEDULER_DIAGNOSTIC_SNAPSHOT")
    set(_mp7_thread_count_needle [=[
size_t thread_count() {
    Lock lk(S().m);
    return S().threads.size();
}
]=])
    string(FIND "\${_mp7_threads_source_text}" "\${_mp7_thread_count_needle}" _mp7_thread_count_pos)
    if(_mp7_thread_count_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 scheduler snapshot: thread_count() anchor was not found.")
    endif()
    set(_mp7_thread_count_replacement [=[
size_t thread_count() {
    Lock lk(S().m);
    return S().threads.size();
}

// MP7_SCHEDULER_DIAGNOSTIC_SNAPSHOT: invoked at a guest poll point.
void write_diagnostic_snapshot(std::FILE* out) {
    if (!out) return;
    State& s = S();
    Lock lk(s.m);
    Memory* mem = s.mem;
    const uint32_t current = mem ? mem->read32(hw::OS_CURRENT_THREAD) : 0;
    std::fprintf(out,
        "[stall scheduler] count=%zu cur=0x%08X scheduler_disabled=%d irq_depth=%d retrace_armed=%u alarms=%zu live_hosts=%d deadlock_reported=%u next_seq=%llu\n",
        s.threads.size(), s.cur ? s.cur->addr : 0,
        s.scheduler_disabled, s.irq_depth, s.retrace_armed ? 1u : 0u,
        s.alarms.size(), s.live_hosts, s.deadlock_reported ? 1u : 0u,
        static_cast<unsigned long long>(s.next_seq));
    if (mem) {
        std::fprintf(out, "[stall scheduler] OS_CURRENT_THREAD=0x%08X\n", current);
        for (const auto& [addr, thread] : s.threads) {
            const bool valid = addr >= Memory::MAIN_RAM_BASE &&
                uint64_t(addr) + OSThread::SIZE <= mem->ram_end;
            if (!valid) {
                std::fprintf(out,
                    "[stall thread] tcb=0x%08X valid=0 host_current=%u waiting=%u exited=%u killed=%u main=%u seq=%llu\n",
                    addr, thread.get() == s.cur ? 1u : 0u,
                    thread->waiting ? 1u : 0u, thread->exited ? 1u : 0u,
                    thread->killed ? 1u : 0u, thread->is_main ? 1u : 0u,
                    static_cast<unsigned long long>(thread->seq));
                continue;
            }
            const uint32_t state = mem->read16(addr + thread_off::STATE);
            const uint32_t suspend = mem->read32(addr + thread_off::SUSPEND_COUNT);
            const uint32_t priority = mem->read32(addr + thread_off::PRIORITY);
            const uint32_t base_priority = mem->read32(addr + thread_off::BASE_PRIORITY);
            const uint32_t queue = mem->read32(addr + thread_off::QUEUE);
            const uint32_t mutex = mem->read32(addr + thread_off::MUTEX);
            const uint32_t stack_base = mem->read32(addr + thread_off::STACK_BASE);
            const uint32_t stack_end = mem->read32(addr + thread_off::STACK_END);
            const uint32_t saved_pc = mem->read32(addr + ctx_off::SRR0);
            const uint32_t saved_lr = mem->read32(addr + ctx_off::LR);
            const uint32_t saved_r1 = mem->read32(addr + ctx_off::GPR_BASE + 4);
            const uint32_t saved_r13 = mem->read32(addr + ctx_off::GPR_BASE + 13 * 4);
            uint32_t queue_head = 0, queue_tail = 0;
            if (queue >= Memory::MAIN_RAM_BASE && uint64_t(queue) + 8 <= mem->ram_end) {
                queue_head = mem->read32(queue);
                queue_tail = mem->read32(queue + 4);
            }
            std::fprintf(out,
                "[stall thread] tcb=0x%08X valid=1 host_current=%u waiting=%u exited=%u killed=%u main=%u has_ctx=%u seq=%llu guest_state=%u suspend=%u priority=%u base_priority=%u queue=0x%08X queue_head=0x%08X queue_tail=0x%08X mutex=0x%08X stack=[0x%08X,0x%08X] saved_pc=0x%08X saved_lr=0x%08X saved_r1=0x%08X saved_r13=0x%08X\n",
                addr, thread.get() == s.cur ? 1u : 0u,
                thread->waiting ? 1u : 0u, thread->exited ? 1u : 0u,
                thread->killed ? 1u : 0u, thread->is_main ? 1u : 0u,
                thread->ctx ? 1u : 0u, static_cast<unsigned long long>(thread->seq),
                state, suspend, priority, base_priority, queue,
                queue_head, queue_tail, mutex, stack_end, stack_base,
                saved_pc, saved_lr, saved_r1, saved_r13);
        }
    }
    for (size_t i = 0; i < s.alarms.size() && i < 16; ++i) {
        const AlarmRec& alarm = s.alarms[i];
        std::fprintf(out,
            "[stall alarm] index=%zu addr=0x%08X fire=%llu period=%llu handler=0x%08X\n",
            i, alarm.addr, static_cast<unsigned long long>(alarm.fire),
            static_cast<unsigned long long>(alarm.period), alarm.handler);
    }
    std::fflush(out);
}
]=])
    string(REPLACE "\${_mp7_thread_count_needle}" "\${_mp7_thread_count_replacement}"
        _mp7_threads_source_text "\${_mp7_threads_source_text}")
    file(WRITE "\${_mp7_threads_source}" "\${_mp7_threads_source_text}")
endif()

set(_mp7_memory_source "\${gcrecomp_SOURCE_DIR}/src/runtime/memory.cpp")
if(NOT EXISTS "\${_mp7_memory_source}")
    message(FATAL_ERROR "Cannot install MP7 stall snapshot hook: gcrecomp memory.cpp is missing.")
endif()
file(READ "\${_mp7_memory_source}" _mp7_memory_text)
if(NOT _mp7_memory_text MATCHES "MP7_STALL_DIAGNOSTICS_HOOK")
    set(_mp7_memory_include_needle "#include \"mp7_ai.h\" // MP7_AI_RUNTIME_PATCH")
    string(FIND "\${_mp7_memory_text}" "\${_mp7_memory_include_needle}" _mp7_memory_include_pos)
    if(_mp7_memory_include_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 stall snapshot hook: AI runtime include anchor was not found.")
    endif()
    string(REPLACE "\${_mp7_memory_include_needle}"
        "\${_mp7_memory_include_needle}\n#include \"mp7_stall_diagnostics.h\" // MP7_STALL_DIAGNOSTICS_HOOK"
        _mp7_memory_text "\${_mp7_memory_text}")
    set(_mp7_memory_poll_needle "        mp7_ai_poll(self);")
    string(FIND "\${_mp7_memory_text}" "\${_mp7_memory_poll_needle}" _mp7_memory_poll_pos)
    if(_mp7_memory_poll_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 stall snapshot hook: guest memory poll anchor was not found.")
    endif()
    string(REPLACE "\${_mp7_memory_poll_needle}"
        "\${_mp7_memory_poll_needle}\n        mp7_service_stall_snapshot(self);"
        _mp7_memory_text "\${_mp7_memory_text}")
    if(NOT _mp7_memory_text MATCHES "mp7_service_stall_snapshot\\(self\\)")
        message(FATAL_ERROR "MP7 stall snapshot hook was not installed in Memory::tick_slow.")
    endif()
    file(WRITE "\${_mp7_memory_source}" "\${_mp7_memory_text}")
endif()

message(STATUS "MP7 guest-thread-safe startup stall snapshot diagnostics installed.")
