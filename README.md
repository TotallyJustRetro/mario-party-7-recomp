# Mario Party 7 Recompiled

Cruise Navigator is a native Windows PC build of Mario Party 7 (GameCube, USA — GP7E01). It uses the [gcrecomp runtime](https://github.com/To-Recomp/gcrecomp) and pre-generated MP7 recompilation source files.

**No game disc image or extracted game files are included in this public repository or its build artifact.** The player supplies their own raw GP7E01 ISO/GCM when launching the application.

## GitHub Actions setup

The ISO is no longer downloaded during CI. GitHub Actions only needs the generated C++ source bundle to compile the executable; the actual disc image stays with the player and is selected locally at runtime.

Keep the generated MP7 source bundle private:

1. Create a separate **private** GitHub repository named `TotallyJustRetro/mp7-recomp-private-sources`.
2. Add the supplied `mp7-gcrecomp-output.zip` file to the root of that private repository. Do not add it to this public repository.
3. Create a fine-grained personal access token limited to that private repository, with **Contents: Read-only** permission.
4. In this repository, open **Settings → Secrets and variables → Actions** and add a repository secret named `MP7_RECOMP_SOURCE_TOKEN` containing that token.
5. Push to `main`, open a pull request, or manually run the **Build** workflow. It checks out the private bundle, compiles `CruiseNavigator.exe`, and uploads the `CruiseNavigator-windows` artifact.

The token only allows Actions to read the private source repository. It is not a disc-image URL and is not used to download anyone's game disc. When the secret is not configured, the Windows build job is skipped with a notice instead of attempting a Dropbox download. The independent synthetic disc-extractor test still runs on every push and pull request.

## Local build (Windows)

Requirements: Visual Studio 2022 with the Desktop development with C++ workload, CMake 3.29+, Ninja, LLVM's `lld-link`, and the [SDL2 2.32.10 Visual C development package](https://www.libsdl.org/release/SDL2-devel-2.32.10-VC.zip) (x64). Extract the SDL2 and LLVM packages somewhere local.

```powershell
git clone https://github.com/TotallyJustRetro/mario-party-7-recomp.git
cd mario-party-7-recomp

# Clone the private source bundle using your normal GitHub sign-in.
git clone https://github.com/TotallyJustRetro/mp7-recomp-private-sources.git private-mp7-sources
Expand-Archive .\private-mp7-sources\mp7-gcrecomp-output.zip -DestinationPath .

cmake -S . -B build -G Ninja `
  -DCMAKE_BUILD_TYPE=Release `
  -DMP7_RECOMP_DIR="$PWD\mp7-gcrecomp-out" `
  -DSDL2_DIR="C:\Libraries\SDL2-2.32.10\cmake" `
  -DCMAKE_LINKER_TYPE=LLD `
  -DCMAKE_C_USING_LINKER_LLD="C:\Program Files\LLVM\bin\lld-link.exe" `
  -DCMAKE_CXX_USING_LINKER_LLD="C:\Program Files\LLVM\bin\lld-link.exe" `
  -DCMAKE_C_USING_LINKER_MODE=TOOL `
  -DCMAKE_CXX_USING_LINKER_MODE=TOOL
# Build the runtime libraries first, then generated game objects, then the app.
cmake --build build --target gcrecomp_runtime gcrecomp_gx gcrecomp_audio gcrecomp_input --parallel 2
cmake --build build --target mp7_recompiled_game --parallel 2
cmake --build build --target CruiseNavigator --parallel 2
```

CMake fetches the pinned gcrecomp revision, uses the supplied prebuilt SDL2 package, selects LLVM's `lld-link` for the final Windows link, and invokes MSVC directly for C/C++ compilation while the sccache wrapper is temporarily disabled during CI isolation testing. The GitHub Actions workflow downloads the official SDL2 Visual C asset from the SDL project's GitHub release first, verifies its published byte size, retries transient network failures, and falls back to the official libsdl.org host. The build copies `SDL2.dll` beside `CruiseNavigator.exe`. The generated MP7 source is consumed from `mp7-gcrecomp-out`; it is not copied into the public repository.

The generated MP7 sources and launcher are standard C++20 translation units, not C++20 modules. CMake's module dependency scanning is disabled on those targets to avoid an unnecessary scan action for every source file.

## First launch

1. Start `CruiseNavigator.exe` and select your own **raw `.iso` or `.gcm`** image for the USA release (GP7E01).
2. On first launch, Cruise Navigator extracts the disc's file system to `%LOCALAPPDATA%\TotallyJustRetro\CruiseNavigator\MP7\game_files`. This is required because the current DVD HLE reads game files from a local directory. The extracted files remain on the PC and are not uploaded.
3. Later launches reuse the extracted files unless the selected image changes.

Compressed `.rvz` and `.ciso` images are not supported by this build's raw disc reader. Convert them to a raw ISO/GCM locally before selecting them. The executable itself contains no disc image.

## Cruise Navigator and diagnostics

On Windows, the desktop executable opens the native Cruise Navigator disc picker before starting the game. It remembers the selected disc path and diagnostic folder in `cruise_navigator.cfg` beside the executable. Passing a disc path directly on the command line bypasses the picker.

The launcher redirects runtime output to `runtime.log` in the selected diagnostics folder. Launcher fatal messages are also written to `crash_log.txt`. The **Change Folder** control lets you choose a writable location; the choice is saved and reused on subsequent launches. Before a custom folder is selected, diagnostics go to a `crash` folder beside `CruiseNavigator.exe`, with a temporary-folder fallback if needed.

## Important status note

A successful CI build confirms that the generated code, runtime, launcher, and native executable link together. It does not guarantee that every guest function or game subsystem is already implemented correctly; runtime crashes or missing behavior still need to be diagnosed against the gcrecomp runtime.
