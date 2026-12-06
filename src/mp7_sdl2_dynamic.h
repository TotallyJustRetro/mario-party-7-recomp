#pragma once

// SDL2 is used only by the Cruise Navigator launcher UI. The game's renderer
// links SDL3, whose exports overlap SDL2's names. Load SDL2 from the app-local
// DLL instead of linking SDL2.lib, keeping the two runtimes isolated.

#include <SDL.h>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

namespace mp7_sdl2 {
inline HMODULE module() {
    static HMODULE loaded = []() -> HMODULE {
        std::vector<wchar_t> path(32768);
        const DWORD length = GetModuleFileNameW(nullptr, path.data(), static_cast<DWORD>(path.size()));
        if (length == 0 || length >= path.size()) return nullptr;
        std::wstring full_path(path.data(), length);
        const size_t slash = full_path.find_last_of(L"\\/");
        if (slash != std::wstring::npos) full_path.resize(slash + 1);
        full_path += L"SDL2.dll";
        return LoadLibraryW(full_path.c_str());
    }();
    return loaded;
}

template <typename Fn>
class DynamicFunction {
public:
    explicit constexpr DynamicFunction(const char* name) : name_(name) {}
    template <typename... Args>
    decltype(auto) operator()(Args&&... args) const {
        const HMODULE lib = module();
        const auto fn = lib ? reinterpret_cast<Fn>(GetProcAddress(lib, name_)) : nullptr;
        if (!fn) throw std::runtime_error(std::string("Could not load SDL2.dll function: ") + name_);
        return fn(std::forward<Args>(args)...);
    }
private:
    const char* name_;
};

#define MP7_SDL2_FUNCTION(name) inline constexpr DynamicFunction<decltype(&::name)> name{#name}
MP7_SDL2_FUNCTION(SDL_CreateRGBSurfaceWithFormat);
MP7_SDL2_FUNCTION(SDL_CreateRenderer);
MP7_SDL2_FUNCTION(SDL_CreateTextureFromSurface);
MP7_SDL2_FUNCTION(SDL_CreateWindow);
MP7_SDL2_FUNCTION(SDL_Delay);
MP7_SDL2_FUNCTION(SDL_DestroyRenderer);
MP7_SDL2_FUNCTION(SDL_DestroyTexture);
MP7_SDL2_FUNCTION(SDL_DestroyWindow);
MP7_SDL2_FUNCTION(SDL_FillRect);
MP7_SDL2_FUNCTION(SDL_FreeSurface);
MP7_SDL2_FUNCTION(SDL_GetError);
MP7_SDL2_FUNCTION(SDL_GetMouseState);
MP7_SDL2_FUNCTION(SDL_GetTicks);
MP7_SDL2_FUNCTION(SDL_Init);
MP7_SDL2_FUNCTION(SDL_PollEvent);
MP7_SDL2_FUNCTION(SDL_QuitSubSystem);
MP7_SDL2_FUNCTION(SDL_RaiseWindow);
MP7_SDL2_FUNCTION(SDL_RenderCopy);
MP7_SDL2_FUNCTION(SDL_RenderDrawLine);
MP7_SDL2_FUNCTION(SDL_RenderDrawPoint);
MP7_SDL2_FUNCTION(SDL_RenderDrawRect);
MP7_SDL2_FUNCTION(SDL_RenderFillRect);
MP7_SDL2_FUNCTION(SDL_RenderPresent);
MP7_SDL2_FUNCTION(SDL_RestoreWindow);
MP7_SDL2_FUNCTION(SDL_SetMainReady);
MP7_SDL2_FUNCTION(SDL_SetRenderDrawBlendMode);
MP7_SDL2_FUNCTION(SDL_SetRenderDrawColor);
MP7_SDL2_FUNCTION(SDL_SetTextureAlphaMod);
MP7_SDL2_FUNCTION(SDL_SetTextureBlendMode);
MP7_SDL2_FUNCTION(SDL_SetTextureColorMod);
MP7_SDL2_FUNCTION(SDL_SetWindowTitle);
MP7_SDL2_FUNCTION(SDL_ShowWindow);
MP7_SDL2_FUNCTION(SDL_NumJoysticks);
MP7_SDL2_FUNCTION(SDL_IsGameController);
MP7_SDL2_FUNCTION(SDL_GameControllerOpen);
MP7_SDL2_FUNCTION(SDL_GameControllerClose);
MP7_SDL2_FUNCTION(SDL_GameControllerName);
MP7_SDL2_FUNCTION(SDL_GameControllerGetAttached);
MP7_SDL2_FUNCTION(SDL_GameControllerGetJoystick);
MP7_SDL2_FUNCTION(SDL_JoystickInstanceID);
MP7_SDL2_FUNCTION(SDL_GameControllerEventState);
MP7_SDL2_FUNCTION(SDL_GetScancodeName);
#undef MP7_SDL2_FUNCTION
} // namespace mp7_sdl2

#define SDL_CreateRGBSurfaceWithFormat (::mp7_sdl2::SDL_CreateRGBSurfaceWithFormat)
#define SDL_CreateRenderer (::mp7_sdl2::SDL_CreateRenderer)
#define SDL_CreateTextureFromSurface (::mp7_sdl2::SDL_CreateTextureFromSurface)
#define SDL_CreateWindow (::mp7_sdl2::SDL_CreateWindow)
#define SDL_Delay (::mp7_sdl2::SDL_Delay)
#define SDL_DestroyRenderer (::mp7_sdl2::SDL_DestroyRenderer)
#define SDL_DestroyTexture (::mp7_sdl2::SDL_DestroyTexture)
#define SDL_DestroyWindow (::mp7_sdl2::SDL_DestroyWindow)
#define SDL_FillRect (::mp7_sdl2::SDL_FillRect)
#define SDL_FreeSurface (::mp7_sdl2::SDL_FreeSurface)
#define SDL_GetError (::mp7_sdl2::SDL_GetError)
#define SDL_GetMouseState (::mp7_sdl2::SDL_GetMouseState)
#define SDL_GetTicks (::mp7_sdl2::SDL_GetTicks)
#define SDL_Init (::mp7_sdl2::SDL_Init)
#define SDL_PollEvent (::mp7_sdl2::SDL_PollEvent)
#define SDL_QuitSubSystem (::mp7_sdl2::SDL_QuitSubSystem)
#define SDL_RaiseWindow (::mp7_sdl2::SDL_RaiseWindow)
#define SDL_RenderCopy (::mp7_sdl2::SDL_RenderCopy)
#define SDL_RenderDrawLine (::mp7_sdl2::SDL_RenderDrawLine)
#define SDL_RenderDrawPoint (::mp7_sdl2::SDL_RenderDrawPoint)
#define SDL_RenderDrawRect (::mp7_sdl2::SDL_RenderDrawRect)
#define SDL_RenderFillRect (::mp7_sdl2::SDL_RenderFillRect)
#define SDL_RenderPresent (::mp7_sdl2::SDL_RenderPresent)
#define SDL_RestoreWindow (::mp7_sdl2::SDL_RestoreWindow)
#define SDL_SetMainReady (::mp7_sdl2::SDL_SetMainReady)
#define SDL_SetRenderDrawBlendMode (::mp7_sdl2::SDL_SetRenderDrawBlendMode)
#define SDL_SetRenderDrawColor (::mp7_sdl2::SDL_SetRenderDrawColor)
#define SDL_SetTextureAlphaMod (::mp7_sdl2::SDL_SetTextureAlphaMod)
#define SDL_SetTextureBlendMode (::mp7_sdl2::SDL_SetTextureBlendMode)
#define SDL_SetTextureColorMod (::mp7_sdl2::SDL_SetTextureColorMod)
#define SDL_SetWindowTitle (::mp7_sdl2::SDL_SetWindowTitle)
#define SDL_ShowWindow (::mp7_sdl2::SDL_ShowWindow)
#define SDL_NumJoysticks (::mp7_sdl2::SDL_NumJoysticks)
#define SDL_IsGameController (::mp7_sdl2::SDL_IsGameController)
#define SDL_GameControllerOpen (::mp7_sdl2::SDL_GameControllerOpen)
#define SDL_GameControllerClose (::mp7_sdl2::SDL_GameControllerClose)
#define SDL_GameControllerName (::mp7_sdl2::SDL_GameControllerName)
#define SDL_GameControllerGetAttached (::mp7_sdl2::SDL_GameControllerGetAttached)
#define SDL_GameControllerGetJoystick (::mp7_sdl2::SDL_GameControllerGetJoystick)
#define SDL_JoystickInstanceID (::mp7_sdl2::SDL_JoystickInstanceID)
#define SDL_GameControllerEventState (::mp7_sdl2::SDL_GameControllerEventState)
#define SDL_GetScancodeName (::mp7_sdl2::SDL_GetScancodeName)
