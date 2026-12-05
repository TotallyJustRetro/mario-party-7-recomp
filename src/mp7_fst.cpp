#include "mp7_fst.h"

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

namespace gcrecomp {
namespace {

constexpr uint32_t kFstPointerOffset = 0x80000038u;
constexpr uint32_t kFstMaxLengthOffset = 0x8000003Cu;
constexpr uint32_t kEntryStride = 12u;
constexpr uint32_t kMaxFstEntries = 1'000'000u;
constexpr uint32_t kMaxNameBytes = 1024u;
constexpr uint32_t kCurrentDirSdaOffset = 28240u;
constexpr uint32_t kFstSdaOffset = 28252u;
constexpr uint32_t kFstStringBaseSdaOffset = 28248u;
constexpr uint32_t kFstEntryCountSdaOffset = 28244u;

struct DirectoryRange {
    uint32_t entry;
    uint32_t end;
};

struct FstIndex {
    Memory* memory = nullptr;
    uint32_t fst_base = 0;
    uint32_t string_base = 0;
    uint32_t entry_count = 0;
    uint32_t fst_end = 0;
    bool valid = false;
    bool trace = false;
    std::vector<uint8_t> is_directory;
    std::vector<uint32_t> parent;
    std::vector<std::unordered_map<std::string, uint32_t>> children;
};

FstIndex& index_state() {
    static FstIndex index;
    return index;
}

bool trace_enabled() {
    static const bool enabled = [] {
        const char* value = std::getenv("MP7_FST_TRACE");
        return value && value[0] == '1';
    }();
    return enabled;
}

std::string fold_ascii(const std::string& value) {
    std::string folded;
    folded.reserve(value.size());
    for (unsigned char c : value) {
        if (c >= 'A' && c <= 'Z') c = static_cast<unsigned char>(c + ('a' - 'A'));
        folded.push_back(static_cast<char>(c));
    }
    return folded;
}

bool is_mem1_range(const Memory* mem, uint32_t address, uint64_t length) {
    if (!mem || length == 0) return false;
    const uint64_t end = static_cast<uint64_t>(address) + length;
    if (address >= Memory::MAIN_RAM_BASE && end <= mem->ram_end) return true;
    if (address < mem->ram_size && end <= mem->ram_size) return true;
    if (address >= Memory::UNCACHED_BASE &&
        end <= static_cast<uint64_t>(Memory::UNCACHED_BASE) + mem->ram_size) return true;
    return false;
}

bool read_fst_name(Memory* mem, uint32_t address, uint32_t fst_end, std::string& name) {
    name.clear();
    if (address >= fst_end) return false;
    for (uint32_t i = 0; i < kMaxNameBytes && address + i < fst_end; ++i) {
        const char c = static_cast<char>(mem->read8(address + i));
        if (c == '\0') return true;
        name.push_back(c);
    }
    return false;
}

bool build_index(Memory* mem, uint32_t fst_base, uint32_t string_base,
                 uint32_t entry_count, uint32_t fst_end, FstIndex& out) {
    if (entry_count < 1 || entry_count > kMaxFstEntries) return false;

    const uint64_t table_bytes = static_cast<uint64_t>(entry_count) * kEntryStride;
    if (!is_mem1_range(mem, fst_base, table_bytes)) return false;
    if (string_base < fst_base || string_base > fst_end) return false;
    if (!is_mem1_range(mem, string_base, static_cast<uint64_t>(fst_end) - string_base))
        return false;

    const uint32_t root_word = mem->read32(fst_base);
    const uint32_t root_end = mem->read32(fst_base + 8);
    if ((root_word & 0xFF000000u) == 0 || root_end != entry_count)
        return false;

    out.memory = mem;
    out.fst_base = fst_base;
    out.string_base = string_base;
    out.entry_count = entry_count;
    out.fst_end = fst_end;
    out.trace = trace_enabled();
    out.is_directory.assign(entry_count, 0);
    out.parent.assign(entry_count, 0);
    out.children.clear();
    out.children.resize(entry_count);

    out.is_directory[0] = 1;
    out.parent[0] = 0;

    std::vector<DirectoryRange> stack;
    stack.reserve(64);
    stack.push_back({0, entry_count});

    for (uint32_t entry = 1; entry < entry_count; ++entry) {
        while (stack.size() > 1 && entry >= stack.back().end) stack.pop_back();
        if (stack.empty()) return false;

        const uint32_t parent = stack.back().entry;
        const uint32_t entry_address = fst_base + entry * kEntryStride;
        const uint32_t name_word = mem->read32(entry_address);
        const bool directory = (name_word & 0xFF000000u) != 0;
        const uint32_t name_offset = name_word & 0x00FFFFFFu;

        const uint64_t name_address_64 = static_cast<uint64_t>(string_base) + name_offset;
        if (name_address_64 > UINT32_MAX) return false;
        std::string name;
        if (!read_fst_name(mem, static_cast<uint32_t>(name_address_64), fst_end, name))
            return false;

        out.parent[entry] = parent;
        out.is_directory[entry] = directory ? 1 : 0;
        // The original PowerPC helper scans entries in FST order. try_emplace
        // preserves the first entry when names collide after case folding.
        out.children[parent].try_emplace(fold_ascii(name), entry);

        if (directory) {
            const uint32_t subtree_end = mem->read32(entry_address + 8);
            if (subtree_end <= entry || subtree_end > entry_count) return false;
            stack.push_back({entry, subtree_end});
        }
    }

    out.valid = true;
    if (out.trace) {
        size_t directory_count = 0;
        for (uint8_t value : out.is_directory) directory_count += value != 0;
        std::printf("[MP7 FST] Indexed %u entries (%zu directories), fst=0x%08X strings=0x%08X\n",
                    entry_count, directory_count, fst_base, string_base);
        std::fflush(stdout);
    }
    return true;
}

bool ensure_index(PPCContext* ctx, Memory* mem) {
    if (!ctx || !mem || ctx->r[13] < kFstEntryCountSdaOffset) return false;
    const uint32_t sda = ctx->r[13];
    const uint32_t fst_base = mem->read32(sda - kFstSdaOffset);
    const uint32_t string_base = mem->read32(sda - kFstStringBaseSdaOffset);
    const uint32_t entry_count = mem->read32(sda - kFstEntryCountSdaOffset);
    const uint32_t max_length = mem->read32(kFstMaxLengthOffset);

    if (!fst_base || !string_base || !entry_count || !is_mem1_range(mem, fst_base, 12))
        return false;

    uint64_t end64 = max_length
        ? static_cast<uint64_t>(fst_base) + max_length
        : static_cast<uint64_t>(mem->ram_end);
    if (end64 > UINT32_MAX || end64 <= fst_base) return false;
    const uint32_t fst_end = static_cast<uint32_t>(end64);

    FstIndex& index = index_state();
    if (index.valid && index.memory == mem && index.fst_base == fst_base &&
        index.string_base == string_base && index.entry_count == entry_count &&
        index.fst_end == fst_end) {
        return true;
    }

    index = FstIndex{};
    return build_index(mem, fst_base, string_base, entry_count, fst_end, index);
}

std::string read_guest_path(Memory* mem, uint32_t address) {
    std::string path;
    path.reserve(64);
    for (uint32_t i = 0; i < 255; ++i) {
        const char c = static_cast<char>(mem->read8(address + i));
        if (c == '\0') break;
        path.push_back(c);
    }
    return path;
}

uint32_t resolve_fst_path(const std::string& path, uint32_t current_directory,
                          const FstIndex& index) {
    if (current_directory >= index.entry_count ||
        !index.is_directory[current_directory]) {
        return UINT32_MAX;
    }

    uint32_t directory = current_directory;
    size_t cursor = 0;

    // A leading slash restarts lookup at the root, matching the guest routine.
    if (!path.empty() && path.front() == '/') directory = 0;

    while (cursor < path.size()) {
        while (cursor < path.size() && path[cursor] == '/') ++cursor;
        if (cursor >= path.size()) break;

        const size_t slash = path.find('/', cursor);
        const size_t end = slash == std::string::npos ? path.size() : slash;
        const std::string component = path.substr(cursor, end - cursor);
        cursor = end;

        if (component.empty() || component == ".") continue;
        if (component == "..") {
            directory = index.parent[directory];
            continue;
        }

        if (directory >= index.entry_count || !index.is_directory[directory])
            return UINT32_MAX;

        const auto it = index.children[directory].find(fold_ascii(component));
        if (it == index.children[directory].end()) return UINT32_MAX;

        const uint32_t entry = it->second;
        if (slash != std::string::npos) {
            // There is another component (possibly "." or ".."), so the
            // matched entry must be a directory before descending further.
            size_t next = slash + 1;
            while (next < path.size() && path[next] == '/') ++next;
            if (next < path.size() && !index.is_directory[entry]) return UINT32_MAX;
        }
        directory = entry;
    }

    return directory;
}

void mp7_fst_path_to_entrynum(PPCContext* ctx, Memory* mem) {
    if (!ensure_index(ctx, mem)) {
        ctx->r[3] = UINT32_MAX;
        return;
    }

    FstIndex& index = index_state();
    const std::string path = read_guest_path(mem, ctx->r[3]);
    const uint32_t current_directory = mem->read32(ctx->r[13] - kCurrentDirSdaOffset);
    const uint32_t result = resolve_fst_path(path, current_directory, index);
    ctx->r[3] = result;

    if (index.trace && result == UINT32_MAX) {
        std::printf("[MP7 FST] Path not found: '%s' (cwd=%u)\n",
                    path.c_str(), current_directory);
        std::fflush(stdout);
    }
}

} // namespace

RecompiledFunc mp7_fst_lookup(const char* name) {
    if (!name) return nullptr;
    if (std::strcmp(name, "fn_800a94cc") == 0 ||
        std::strcmp(name, "fn_800a94d4") == 0) {
        return mp7_fst_path_to_entrynum;
    }
    return nullptr;
}

} // namespace gcrecomp
