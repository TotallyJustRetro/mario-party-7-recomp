#pragma once

#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <string>

using Mp7DiscProgressCallback = void (*)(void* user_data,
                                         const char* stage,
                                         uint64_t completed_bytes,
                                         uint64_t total_bytes,
                                         size_t completed_files,
                                         size_t total_files,
                                         const char* current_file);

bool mp7_disc_cache_is_current(const std::filesystem::path& image_path,
                               const std::filesystem::path& game_root);

// Extracts the file system from a raw GameCube ISO/GCM image into a user-writable
// cache directory. The generated game code's DVD HLE reads files from this tree.
// No disc contents are shipped with the application or repository.
bool mp7_prepare_disc_files(const std::filesystem::path& image_path,
                            const std::filesystem::path& game_root,
                            bool* extracted_now,
                            std::string* error,
                            Mp7DiscProgressCallback progress_callback = nullptr,
                            void* progress_user_data = nullptr);
