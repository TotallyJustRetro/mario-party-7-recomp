#include "mp7_disc.h"

#include <algorithm>
#include <array>
#include <cctype>
#include <cstdint>
#include <cstdio>
#include <fstream>
#include <limits>
#include <sstream>
#include <iterator>
#include <system_error>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace fs = std::filesystem;

namespace {

constexpr uint64_t kDiscHeaderBytes = 0x440;
constexpr uint64_t kFstOffsetField = 0x424;
constexpr uint64_t kFstSizeField = 0x428;
constexpr uint32_t kMaxFstBytes = 2u * 1024u * 1024u;
constexpr size_t kFstEntryBytes = 12;
constexpr size_t kCopyBufferBytes = 1024u * 1024u;
constexpr const char* kExpectedDiscId = "GP7E01";

uint32_t read_be32(const uint8_t* p) {
    return (static_cast<uint32_t>(p[0]) << 24) |
           (static_cast<uint32_t>(p[1]) << 16) |
           (static_cast<uint32_t>(p[2]) << 8) |
            static_cast<uint32_t>(p[3]);
}

bool read_at(std::ifstream& file, uint64_t offset, void* destination, size_t count) {
    if (offset > static_cast<uint64_t>(std::numeric_limits<std::streamoff>::max())) return false;
    file.clear();
    file.seekg(static_cast<std::streamoff>(offset), std::ios::beg);
    if (!file) return false;
    file.read(static_cast<char*>(destination), static_cast<std::streamsize>(count));
    return file.good() || (file.eof() && static_cast<size_t>(file.gcount()) == count);
}

std::string cache_signature(const std::string& disc_id,
                            uint64_t image_size,
                            int64_t modified_ticks,
                            uint32_t fst_offset,
                            uint32_t fst_size) {
    std::ostringstream out;
    out << disc_id << '\n' << image_size << '\n' << modified_ticks << '\n'
        << fst_offset << '\n' << fst_size << '\n';
    return out.str();
}

std::string sanitize_component(const std::string& input) {
    std::string value;
    value.reserve(input.size() + 2);
    for (unsigned char ch : input) {
        const bool forbidden = ch < 32 || ch == '<' || ch == '>' || ch == ':' ||
                               ch == '"' || ch == '/' || ch == '\\' || ch == '|' ||
                               ch == '?' || ch == '*' || ch == '\t';
        value.push_back(forbidden ? '_' : static_cast<char>(ch));
    }
    while (!value.empty() && (value.back() == '.' || value.back() == ' ')) value.pop_back();
    if (value.empty() || value == "." || value == "..") value = "_";

    std::string stem = value.substr(0, value.find('.'));
    std::transform(stem.begin(), stem.end(), stem.begin(), [](unsigned char c) {
        return static_cast<char>(std::toupper(c));
    });
    const bool reserved = stem == "CON" || stem == "PRN" || stem == "AUX" || stem == "NUL" ||
        (stem.size() == 4 && (stem.rfind("COM", 0) == 0 || stem.rfind("LPT", 0) == 0) &&
         stem[3] >= '1' && stem[3] <= '9');
    if (reserved) value.insert(value.begin(), '_');
    return value;
}

std::string unique_component(const std::string& parent_key,
                             const std::string& raw_name,
                             std::unordered_map<std::string, std::unordered_set<std::string>>& used) {
    std::string candidate = sanitize_component(raw_name);
    auto& siblings = used[parent_key];
    if (siblings.insert(candidate).second) return candidate;

    const size_t dot = candidate.find_last_of('.');
    const std::string base = dot == std::string::npos ? candidate : candidate.substr(0, dot);
    const std::string extension = dot == std::string::npos ? std::string{} : candidate.substr(dot);
    for (unsigned suffix = 1; suffix < 100000; ++suffix) {
        std::string alternate = base + "_" + std::to_string(suffix) + extension;
        if (siblings.insert(alternate).second) return alternate;
    }
    return candidate + "_duplicate";
}

bool get_fst_name(const std::vector<uint8_t>& fst,
                  size_t names_begin,
                  uint32_t name_offset,
                  std::string& name) {
    const size_t start = names_begin + static_cast<size_t>(name_offset);
    if (start < names_begin || start >= fst.size()) return false;
    const auto begin = fst.begin() + static_cast<std::ptrdiff_t>(start);
    const auto end = std::find(begin, fst.end(), static_cast<uint8_t>(0));
    if (end == fst.end()) return false;
    name.assign(begin, end);
    return !name.empty();
}


struct DiscProgressState {
    Mp7DiscProgressCallback callback = nullptr;
    void* user_data = nullptr;
    uint64_t bytes_completed = 0;
    uint64_t bytes_total = 0;
    size_t files_completed = 0;
    size_t files_total = 0;
};

void report_progress(DiscProgressState* progress,
                     const char* stage,
                     const char* current_file) {
    if (!progress || !progress->callback) return;
    progress->callback(progress->user_data, stage,
                       progress->bytes_completed, progress->bytes_total,
                       progress->files_completed, progress->files_total,
                       current_file ? current_file : "");
}

bool copy_disc_file(std::ifstream& image,
                    uint64_t image_size,
                    uint32_t source_offset,
                    uint32_t length,
                    const fs::path& destination,
                    std::string& error,
                    DiscProgressState* progress,
                    const std::string& disc_path) {
    const uint64_t start = source_offset;
    const uint64_t end = start + static_cast<uint64_t>(length);
    if (end < start || end > image_size) {
        error = "The disc file table contains a file range outside the selected image.";
        return false;
    }

    std::error_code ec;
    fs::create_directories(destination.parent_path(), ec);
    if (ec) {
        error = "Could not create a game-data directory: " + ec.message();
        return false;
    }

    std::ofstream output(destination, std::ios::binary | std::ios::trunc);
    if (!output) {
        error = "Could not create extracted file: " + destination.string();
        return false;
    }

    std::array<char, kCopyBufferBytes> buffer{};
    const uint64_t file_base_bytes = progress ? progress->bytes_completed : 0;
    uint64_t remaining = length;
    uint64_t position = start;
    while (remaining) {
        const size_t chunk = static_cast<size_t>(std::min<uint64_t>(remaining, buffer.size()));
        image.clear();
        image.seekg(static_cast<std::streamoff>(position), std::ios::beg);
        if (!image) {
            error = "Could not seek to a file's data inside the selected disc image.";
            return false;
        }
        image.read(buffer.data(), static_cast<std::streamsize>(chunk));
        if (static_cast<size_t>(image.gcount()) != chunk) {
            error = "The selected disc image ended while extracting a file.";
            return false;
        }
        output.write(buffer.data(), static_cast<std::streamsize>(chunk));
        if (!output) {
            error = "Could not write extracted file: " + destination.string();
            return false;
        }
        position += chunk;
        remaining -= chunk;
        if (progress) {
            progress->bytes_completed = file_base_bytes + (static_cast<uint64_t>(length) - remaining);
            report_progress(progress, "Extracting game files", disc_path.c_str());
        }
    }
    if (progress) {
        progress->bytes_completed = file_base_bytes + static_cast<uint64_t>(length);
        ++progress->files_completed;
        report_progress(progress, "Extracting game files", disc_path.c_str());
    }
    return true;
}

}  // namespace

bool mp7_disc_cache_is_current(const fs::path& image_path, const fs::path& game_root) {
    std::error_code ec;
    const uint64_t image_size = fs::file_size(image_path, ec);
    if (ec || image_size < kDiscHeaderBytes) return false;

    int64_t modified_ticks = 0;
    const auto modified = fs::last_write_time(image_path, ec);
    if (!ec) modified_ticks = static_cast<int64_t>(modified.time_since_epoch().count());

    std::ifstream image(image_path, std::ios::binary);
    std::array<uint8_t, kDiscHeaderBytes> header{};
    if (!image || !read_at(image, 0, header.data(), header.size())) return false;
    const std::string disc_id(reinterpret_cast<const char*>(header.data()), 6);
    if (disc_id != kExpectedDiscId) return false;

    const uint32_t fst_offset = read_be32(header.data() + kFstOffsetField);
    const uint32_t fst_size = read_be32(header.data() + kFstSizeField);
    if (fst_size < kFstEntryBytes || fst_size > kMaxFstBytes ||
        static_cast<uint64_t>(fst_offset) + fst_size > image_size) return false;

    const std::string signature = cache_signature(disc_id, image_size, modified_ticks, fst_offset, fst_size);
    const fs::path marker_path = game_root.parent_path() / "mp7-extraction.info";
    const fs::path map_path = game_root.parent_path() / "paths.tsv";
    std::ifstream marker(marker_path, std::ios::binary);
    std::string existing((std::istreambuf_iterator<char>(marker)), std::istreambuf_iterator<char>());
    return existing == signature && fs::exists(game_root, ec) && !ec && fs::exists(map_path, ec) && !ec;
}

bool mp7_prepare_disc_files(const fs::path& image_path,
                            const fs::path& game_root,
                            bool* extracted_now,
                            std::string* error_out,
                            Mp7DiscProgressCallback progress_callback,
                            void* progress_user_data) {
    if (extracted_now) *extracted_now = false;
    if (error_out) error_out->clear();
    auto fail = [&](const std::string& message) {
        if (error_out) *error_out = message;
        if (progress_callback) {
            progress_callback(progress_user_data, "Preparation failed", 0, 0, 0, 0, message.c_str());
        }
        return false;
    };
    if (progress_callback) {
        const std::string image_name = image_path.string();
        progress_callback(progress_user_data, "Validating disc image", 0, 0, 0, 0, image_name.c_str());
    }

    std::error_code ec;
    const uint64_t image_size = fs::file_size(image_path, ec);
    if (ec || image_size < kDiscHeaderBytes) {
        return fail("The selected file is not a readable full-size GameCube ISO/GCM image.");
    }

    int64_t modified_ticks = 0;
    const auto modified = fs::last_write_time(image_path, ec);
    if (!ec) modified_ticks = static_cast<int64_t>(modified.time_since_epoch().count());
    ec.clear();

    std::ifstream image(image_path, std::ios::binary);
    if (!image) return fail("Could not open the selected disc image.");

    std::array<uint8_t, kDiscHeaderBytes> header{};
    if (!read_at(image, 0, header.data(), header.size())) {
        return fail("Could not read the selected disc image header.");
    }

    const std::string disc_id(reinterpret_cast<const char*>(header.data()), 6);
    if (disc_id != kExpectedDiscId) {
        return fail("This build currently supports the Mario Party 7 USA disc (GP7E01). The selected image reports " + disc_id + ".");
    }

    const uint32_t fst_offset = read_be32(header.data() + kFstOffsetField);
    const uint32_t fst_size = read_be32(header.data() + kFstSizeField);
    if (fst_size < kFstEntryBytes || fst_size > kMaxFstBytes ||
        static_cast<uint64_t>(fst_offset) + fst_size > image_size) {
        return fail("The selected disc has an invalid file-system table.");
    }

    const std::string signature = cache_signature(disc_id, image_size, modified_ticks, fst_offset, fst_size);
    const fs::path marker_path = game_root.parent_path() / "mp7-extraction.info";
    if (mp7_disc_cache_is_current(image_path, game_root)) {
        if (progress_callback) progress_callback(progress_user_data, "Game files already prepared", 1, 1, 1, 1, game_root.string().c_str());
        return true;
    }

    std::vector<uint8_t> fst(fst_size);
    if (!read_at(image, fst_offset, fst.data(), fst.size())) {
        return fail("Could not read the disc file-system table.");
    }

    const uint32_t entry_count = read_be32(fst.data() + 8);
    const uint64_t entries_bytes = static_cast<uint64_t>(entry_count) * kFstEntryBytes;
    if (entry_count < 1 || entry_count > 200000 || entries_bytes > fst.size() ||
        fst[0] != 1 || entry_count != read_be32(fst.data() + 8)) {
        return fail("The disc file-system table has an invalid root directory.");
    }

    const fs::path temp_root = game_root.parent_path() / (game_root.filename().string() + ".extracting");
    const fs::path map_path = game_root.parent_path() / "paths.tsv";
    const fs::path temp_map = game_root.parent_path() / "paths.tsv.extracting";
    fs::remove_all(temp_root, ec);
    ec.clear();
    fs::remove(temp_map, ec);
    ec.clear();
    fs::create_directories(temp_root, ec);
    if (ec) return fail("Could not create the game-data cache directory: " + ec.message());

    std::ofstream path_map(temp_map, std::ios::binary | std::ios::trunc);
    if (!path_map) {
        fs::remove_all(temp_root, ec);
        return fail("Could not create the game-data path map.");
    }

    struct DirectoryFrame {
        uint32_t end_index;
        std::string disc_path;
        fs::path host_path;
    };
    std::vector<DirectoryFrame> directories;
    directories.push_back({entry_count, "", fs::path{}});
    std::unordered_map<std::string, std::unordered_set<std::string>> used_names;
    size_t files_total = 0;
    uint64_t total_bytes = 0;

    // Count regular files and their sizes so progress measures actual copied bytes.
    for (uint32_t i = 1; i < entry_count; ++i) {
        const uint8_t* entry = fst.data() + static_cast<size_t>(i) * kFstEntryBytes;
        const uint32_t type_and_name = read_be32(entry);
        if ((type_and_name >> 24) == 0) {
            ++files_total;
            total_bytes += read_be32(entry + 8);
        }
    }
    DiscProgressState progress{progress_callback, progress_user_data, 0, total_bytes, 0, files_total};
    report_progress(&progress, "Preparing extraction", "Creating temporary game-data folder");

    for (uint32_t i = 1; i < entry_count; ++i) {
        while (directories.size() > 1 && i >= directories.back().end_index) directories.pop_back();
        if (directories.empty()) {
            path_map.close();
            fs::remove_all(temp_root, ec);
            fs::remove(temp_map, ec);
            return fail("The disc file-system directory tree is malformed.");
        }

        const uint8_t* entry = fst.data() + static_cast<size_t>(i) * kFstEntryBytes;
        const uint32_t type_and_name = read_be32(entry);
        const uint32_t type = type_and_name >> 24;
        const uint32_t name_offset = type_and_name & 0x00FFFFFFu;
        if (type > 1) {
            path_map.close();
            fs::remove_all(temp_root, ec);
            fs::remove(temp_map, ec);
            return fail("The disc file-system table contains an unsupported entry type.");
        }

        std::string name;
        if (!get_fst_name(fst, static_cast<size_t>(entries_bytes), name_offset, name) ||
            name.find('\t') != std::string::npos || name.find('\n') != std::string::npos ||
            name.find('\r') != std::string::npos) {
            path_map.close();
            fs::remove_all(temp_root, ec);
            fs::remove(temp_map, ec);
            return fail("The disc contains an invalid file name in its file-system table.");
        }

        const DirectoryFrame& parent = directories.back();
        const std::string disc_path = parent.disc_path.empty() ? name : parent.disc_path + "/" + name;
        const std::string parent_key = parent.host_path.generic_string();
        const std::string host_name = unique_component(parent_key, name, used_names);
        const fs::path host_relative = parent.host_path / fs::path(host_name);
        const fs::path destination = temp_root / host_relative;

        if (type == 1) {
            const uint32_t next_index = read_be32(entry + 8);
            if (next_index <= i || next_index > entry_count) {
                path_map.close();
                fs::remove_all(temp_root, ec);
                fs::remove(temp_map, ec);
                return fail("The disc file-system table has an invalid directory boundary.");
            }
            fs::create_directories(destination, ec);
            if (ec) {
                path_map.close();
                fs::remove_all(temp_root, ec);
                fs::remove(temp_map, ec);
                return fail("Could not create an extracted game-data directory: " + ec.message());
            }
            directories.push_back({next_index, disc_path, host_relative});
        } else {
            const uint32_t data_offset = read_be32(entry + 4);
            const uint32_t data_size = read_be32(entry + 8);
            std::string copy_error;
            if (!copy_disc_file(image, image_size, data_offset, data_size, destination, copy_error,
                                &progress, disc_path)) {
                path_map.close();
                fs::remove_all(temp_root, ec);
                fs::remove(temp_map, ec);
                return fail(copy_error);
            }
            path_map << disc_path << '\t' << host_relative.generic_string() << '\n';
            if (!path_map) {
                path_map.close();
                fs::remove_all(temp_root, ec);
                fs::remove(temp_map, ec);
                return fail("Could not write the game-data path map.");
            }
        }
    }

    report_progress(&progress, "Finalizing game-data cache", nullptr);
    path_map.close();
    if (!path_map) {
        fs::remove_all(temp_root, ec);
        fs::remove(temp_map, ec);
        return fail("The game-data path map could not be finalized.");
    }

    fs::remove_all(game_root, ec);
    ec.clear();
    fs::rename(temp_root, game_root, ec);
    if (ec) {
        fs::remove_all(temp_root, ec);
        fs::remove(temp_map, ec);
        return fail("Could not activate the extracted game-data folder: " + ec.message());
    }

    fs::remove(map_path, ec);
    ec.clear();
    fs::rename(temp_map, map_path, ec);
    if (ec) {
        fs::remove_all(game_root, ec);
        return fail("Could not activate the game-data path map: " + ec.message());
    }

    const fs::path temp_marker = marker_path.string() + ".tmp";
    {
        std::ofstream marker(temp_marker, std::ios::binary | std::ios::trunc);
        marker << signature;
        if (!marker) {
            fs::remove_all(game_root, ec);
            fs::remove(map_path, ec);
            fs::remove(temp_marker, ec);
            return fail("Could not write the game-data cache marker.");
        }
    }
    fs::remove(marker_path, ec);
    ec.clear();
    fs::rename(temp_marker, marker_path, ec);
    if (ec) {
        fs::remove_all(game_root, ec);
        fs::remove(map_path, ec);
        fs::remove(temp_marker, ec);
        return fail("Could not finalize the game-data cache marker: " + ec.message());
    }

    if (extracted_now) *extracted_now = true;
    report_progress(&progress, "Preparation complete", game_root.string().c_str());
    std::fprintf(stderr, "[disc] Extracted %zu game files to %s\n", progress.files_completed, game_root.string().c_str());
    return true;
}
