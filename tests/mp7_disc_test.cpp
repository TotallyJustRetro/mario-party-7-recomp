#include "mp7_disc.h"

#include <array>
#include <chrono>
#include <cstdint>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <string>
#include <vector>

namespace fs = std::filesystem;

namespace {

void write_be32(uint8_t* destination, uint32_t value) {
    destination[0] = static_cast<uint8_t>(value >> 24);
    destination[1] = static_cast<uint8_t>(value >> 16);
    destination[2] = static_cast<uint8_t>(value >> 8);
    destination[3] = static_cast<uint8_t>(value);
}

bool make_test_image(const fs::path& path, const char* disc_id) {
    constexpr uint32_t fst_offset = 0x500;
    constexpr uint32_t data_offset_a = 0x800;
    constexpr uint32_t data_offset_b = 0x900;
    constexpr uint32_t entry_count = 4;
    constexpr uint32_t entry_table_size = entry_count * 12;

    std::string names(1, '\0');
    const uint32_t directory_name = static_cast<uint32_t>(names.size());
    names += "DIR";
    names.push_back('\0');
    const uint32_t nested_file_name = static_cast<uint32_t>(names.size());
    names += "inside.bin";
    names.push_back('\0');
    const uint32_t root_file_name = static_cast<uint32_t>(names.size());
    names += "root.txt";
    names.push_back('\0');

    const uint32_t fst_size = entry_table_size + static_cast<uint32_t>(names.size());
    std::vector<uint8_t> image(0x1000, 0);
    std::memcpy(image.data(), disc_id, 6);
    write_be32(image.data() + 0x424, fst_offset);
    write_be32(image.data() + 0x428, fst_size);

    uint8_t* fst = image.data() + fst_offset;
    // Root directory: its subtree runs through entry_count.
    write_be32(fst + 0, 0x01000000u);
    write_be32(fst + 4, 0);
    write_be32(fst + 8, entry_count);

    // Nested DIR directory: entries [1, 3) belong to it.
    write_be32(fst + 12, 0x01000000u | directory_name);
    write_be32(fst + 16, 0);
    write_be32(fst + 20, 3);

    // File inside DIR.
    write_be32(fst + 24, nested_file_name);
    write_be32(fst + 28, data_offset_a);
    write_be32(fst + 32, 5);

    // File at the disc root.
    write_be32(fst + 36, root_file_name);
    write_be32(fst + 40, data_offset_b);
    write_be32(fst + 44, 4);
    std::memcpy(fst + entry_table_size, names.data(), names.size());
    std::memcpy(image.data() + data_offset_a, "Hello", 5);
    std::memcpy(image.data() + data_offset_b, "Root", 4);

    std::ofstream output(path, std::ios::binary | std::ios::trunc);
    output.write(reinterpret_cast<const char*>(image.data()),
                 static_cast<std::streamsize>(image.size()));
    return output.good();
}

bool file_equals(const fs::path& path, const std::string& expected) {
    std::ifstream input(path, std::ios::binary);
    const std::string actual((std::istreambuf_iterator<char>(input)),
                             std::istreambuf_iterator<char>());
    return input.good() || input.eof() ? actual == expected : false;
}

}  // namespace

int main() {
    const auto nonce = std::chrono::steady_clock::now().time_since_epoch().count();
    const fs::path workspace = fs::temp_directory_path() /
        ("mp7-disc-test-" + std::to_string(nonce));
    const fs::path image_path = workspace / "test.iso";
    const fs::path bad_image_path = workspace / "wrong-game.iso";
    const fs::path game_root = workspace / "game_files";

    std::error_code ec;
    fs::create_directories(workspace, ec);
    if (ec || !make_test_image(image_path, "GP7E01")) {
        std::cerr << "Could not create the synthetic GameCube test image.\n";
        return 1;
    }

    bool extracted_now = false;
    std::string error;
    if (!mp7_prepare_disc_files(image_path, game_root, &extracted_now, &error) || !extracted_now) {
        std::cerr << "First extraction failed: " << error << '\n';
        fs::remove_all(workspace, ec);
        return 1;
    }
    if (!file_equals(game_root / "DIR" / "inside.bin", "Hello") ||
        !file_equals(game_root / "root.txt", "Root")) {
        std::cerr << "Extracted file contents or directory paths were incorrect.\n";
        fs::remove_all(workspace, ec);
        return 1;
    }
    if (!mp7_disc_cache_is_current(image_path, game_root)) {
        std::cerr << "The completed extraction was not recognized by the cache.\n";
        fs::remove_all(workspace, ec);
        return 1;
    }

    extracted_now = true;
    if (!mp7_prepare_disc_files(image_path, game_root, &extracted_now, &error) || extracted_now) {
        std::cerr << "A second launch did not reuse the extracted game-data cache: " << error << '\n';
        fs::remove_all(workspace, ec);
        return 1;
    }

    if (!make_test_image(bad_image_path, "XXXXXX") ||
        mp7_prepare_disc_files(bad_image_path, workspace / "bad_game", nullptr, &error)) {
        std::cerr << "A non-GP7E01 disc image was not rejected.\n";
        fs::remove_all(workspace, ec);
        return 1;
    }

    fs::remove_all(workspace, ec);
    std::cout << "MP7 disc extraction test passed.\n";
    return 0;
}
