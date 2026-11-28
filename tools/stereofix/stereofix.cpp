#include <windows.h>

#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <memory>
#include <string>
#include <vector>

#include "uevr/Plugin.hpp"

#include "backend_bytes.hpp"

using namespace uevr;

namespace {

constexpr uint32_t BACKEND_SIZE_OF_IMAGE = 0xb2b000;
constexpr uintptr_t SITE_RVA = 0x151d85;
constexpr uintptr_t HANDLER_RVA = 0x151f10;
constexpr uintptr_t CREATE_RVA = 0x25ec80;
constexpr uintptr_t MOVE_RVA = 0x25be70;
constexpr uintptr_t DTOR_RVA = 0x25bde0;
constexpr uintptr_t HOOK_OBJECT_GLOBAL_RVA = 0xaab490;
constexpr uintptr_t FOUND_FUNCTION_GLOBAL_RVA = 0xaabb48;
constexpr uintptr_t HOOK_MEMBER_OFFSET = 0x980;
constexpr uintptr_t HOOK_VALID_A_OFFSET = 0x9a0;
constexpr uintptr_t HOOK_VALID_B_OFFSET = 0x9a8;
constexpr ULONGLONG AUTO_DELAY_MS = 20000;
const char* DEFAULT_TARGET_RVA = "4d23224";
const char* DEFAULT_TARGET_BYTES = "48895c24085556574154415541564157488d6c24d94881ec00010000488b0579";

constexpr int STEREO_PASS_PRIMARY = 1;
constexpr int STEREO_PASS_SECONDARY = 2;
constexpr size_t VIEW_SCAN_BYTES = 0x2000;
constexpr size_t RELOCATED_BYTES = 16;
constexpr size_t FAMILY_VIEWS_OFFSET = 8;

const uint8_t FUNCTION_HEAD[RELOCATED_BYTES] = {
    0x48, 0x89, 0x5c, 0x24, 0x08, 0x55, 0x56, 0x57, 0x41, 0x54, 0x41, 0x55, 0x41, 0x56, 0x41, 0x57,
};

const uint8_t STUB_HEAD[] = {
    0x48, 0x89, 0x5c, 0x24, 0x08, 0x48, 0x89, 0x74, 0x24, 0x10, 0x57, 0x48, 0x83, 0xec, 0x20,
    0x48, 0x83, 0xc4, 0x20, 0x5f, 0x48, 0x8b, 0x5c, 0x24, 0x08, 0x48, 0x8b, 0x74, 0x24, 0x10,
    0x48, 0xb8,
};

using RenderFamiliesFn = void (*)(void* module, void* canvas, void* families);

struct ArrayView {
    void** data;
    int32_t count;
};

struct ViewArray {
    uint8_t** data;
    int32_t count;
    int32_t capacity;
};

RenderFamiliesFn g_original{};
RenderFamiliesFn g_stub{};
int g_calls_in_frame{};
int g_stereo_pass_offset{-1};
bool g_convert{true};
bool g_logged_conversion{};
bool g_logged_layout{};
bool g_logged_first_call{};
bool g_verbose{};

bool readable(const void* address, size_t size) {
    MEMORY_BASIC_INFORMATION info{};

    if (VirtualQuery(address, &info, sizeof(info)) == 0 || info.State != MEM_COMMIT) {
        return false;
    }

    if ((info.Protect & (PAGE_NOACCESS | PAGE_GUARD)) != 0) {
        return false;
    }

    return (uintptr_t)address + size <= (uintptr_t)info.BaseAddress + info.RegionSize;
}

ViewArray* views_of(void* families) {
    const auto view = (ArrayView*)families;

    if (view == nullptr || !readable(view, sizeof(ArrayView)) || view->data == nullptr || view->count < 1 || view->count > 8) {
        return nullptr;
    }

    if (!readable(view->data, sizeof(void*)) || view->data[0] == nullptr || !readable(view->data[0], FAMILY_VIEWS_OFFSET + sizeof(ViewArray))) {
        return nullptr;
    }

    const auto views = (ViewArray*)((uint8_t*)view->data[0] + FAMILY_VIEWS_OFFSET);

    if (views->data == nullptr || views->count < 1 || views->count > 8 || !readable(views->data, sizeof(void*) * views->count)) {
        return nullptr;
    }

    return views;
}

void learn_layout(ViewArray* views) {
    if (g_stereo_pass_offset >= 0 || g_logged_layout || views->count != 2 || views->data == nullptr) {
        return;
    }

    const auto left = views->data[0];
    const auto right = views->data[1];

    if (left == nullptr || right == nullptr || !readable(left, VIEW_SCAN_BYTES) || !readable(right, VIEW_SCAN_BYTES)) {
        return;
    }

    int found = -1;
    int matches = 0;
    int strict_found = -1;
    int strict_matches = 0;

    for (int offset = 0; offset + 12 <= (int)VIEW_SCAN_BYTES; offset += 4) {
        const auto left_pass = *(int32_t*)(left + offset);
        const auto right_pass = *(int32_t*)(right + offset);
        const auto left_index = *(int32_t*)(left + offset + 4);
        const auto right_index = *(int32_t*)(right + offset + 4);

        if (left_pass == STEREO_PASS_PRIMARY && right_pass == STEREO_PASS_SECONDARY && left_index == 0 && right_index == 1) {
            API::get()->log_info("[stereofix] stereo pass candidate at view offset %x, next ints %d %d", offset, *(int32_t*)(left + offset + 8),
                                 *(int32_t*)(right + offset + 8));
            found = offset;
            matches++;

            if (*(int32_t*)(left + offset + 8) == 0 && *(int32_t*)(right + offset + 8) == 0) {
                strict_found = offset;
                strict_matches++;
            }
        }
    }

    g_logged_layout = true;

    if (matches != 1 && strict_matches == 1) {
        found = strict_found;
        matches = 1;
    }

    if (matches == 1) {
        g_stereo_pass_offset = found;
        API::get()->log_info("[stereofix] stereo pass offset %x", found);
    } else {
        API::get()->log_error("[stereofix] %d stereo pass candidates, conversion disabled", matches);
    }
}

void render_body(void* module, void* canvas, void* families) {
    const auto call = ++g_calls_in_frame;
    int32_t* pass = nullptr;

    if (call == 2 && g_convert && g_stereo_pass_offset >= 0) {
        const auto checked = g_verbose ? views_of(families) : nullptr;
        const auto family = (uint8_t*)((ArrayView*)families)->data[0];
        const auto views = g_verbose ? checked : (ViewArray*)(family + FAMILY_VIEWS_OFFSET);

        if (views == nullptr || (g_verbose && !readable(views->data[0], VIEW_SCAN_BYTES))) {
            g_original(module, canvas, families);
            return;
        }

        const auto candidate = (int32_t*)(views->data[0] + g_stereo_pass_offset);

        if (*candidate == STEREO_PASS_SECONDARY) {
            pass = candidate;
            *pass = STEREO_PASS_PRIMARY;

            if (!g_logged_conversion) {
                g_logged_conversion = true;
                API::get()->log_info("[stereofix] second pass view converted to primary");
            }
        }
    }

    g_original(module, canvas, families);

    if (pass != nullptr) {
        *pass = STEREO_PASS_SECONDARY;
    }
}

void render_adapter(void* module, void* canvas, void* families) {
    g_calls_in_frame = 0;

    if ((g_stereo_pass_offset < 0 && !g_logged_layout) || (g_verbose && !g_logged_first_call)) {
        const auto views = views_of(families);

        if (views != nullptr) {
            learn_layout(views);
        }

        if (g_verbose && !g_logged_first_call) {
            g_logged_first_call = true;
            API::get()->log_info("[stereofix] first render call, views %d", views != nullptr ? views->count : -1);
        }
    }

    g_stub(module, canvas, families);
}

void write_absolute_jump(uint8_t* at, void* destination) {
    at[0] = 0xff;
    at[1] = 0x25;
    std::memset(at + 2, 0, 4);
    std::memcpy(at + 6, &destination, sizeof(destination));
}

bool build_detour(uint8_t* function) {
    if (std::memcmp(function, FUNCTION_HEAD, RELOCATED_BYTES) != 0) {
        return false;
    }

    const auto memory = (uint8_t*)VirtualAlloc(nullptr, 0x100, MEM_COMMIT | MEM_RESERVE, PAGE_EXECUTE_READWRITE);

    if (memory == nullptr) {
        return false;
    }

    std::memcpy(memory, function, RELOCATED_BYTES);
    write_absolute_jump(memory + RELOCATED_BYTES, function + RELOCATED_BYTES);
    g_original = (RenderFamiliesFn)memory;

    const auto stub = memory + 0x40;
    const auto body = (void*)&render_body;

    std::memcpy(stub, STUB_HEAD, sizeof(STUB_HEAD));
    std::memcpy(stub + sizeof(STUB_HEAD), &body, sizeof(body));
    stub[sizeof(STUB_HEAD) + 8] = 0xff;
    stub[sizeof(STUB_HEAD) + 9] = 0xe0;
    g_stub = (RenderFamiliesFn)stub;

    return true;
}

bool patch_function(uint8_t* function) {
    DWORD old_protect{};

    if (!VirtualProtect(function, RELOCATED_BYTES, PAGE_EXECUTE_READWRITE, &old_protect)) {
        return false;
    }

    uint8_t patch[RELOCATED_BYTES];
    std::memset(patch, 0x90, sizeof(patch));
    write_absolute_jump(patch, (void*)&render_adapter);
    std::memcpy(function, patch, sizeof(patch));
    VirtualProtect(function, RELOCATED_BYTES, old_protect, &old_protect);
    FlushInstructionCache(GetCurrentProcess(), function, RELOCATED_BYTES);

    return true;
}

using CreateInlineFn = void* (*)(void* result, void* target, void* destination, uint32_t flags);
using MoveAssignFn = void* (*)(void* self, void* other);
using DestroyFn = void (*)(void* self);

bool g_installed{};
ULONGLONG g_first_tick{};
ULONGLONG g_last_attempt{};
int g_attempts{};
bool g_wanted{};
bool g_enabled{};
constexpr ULONGLONG RETRY_MS = 5000;
constexpr int MAX_ATTEMPTS = 12;

struct Target {
    uintptr_t rva{};
    std::vector<uint8_t> bytes{};
};

bool read_target(Target& target) {
    const auto path = API::get()->get_persistent_dir(L"data/stereofix.txt");
    std::ifstream file{path};
    std::string rva_text{};
    std::string bytes_text{};

    if (!file || !(file >> rva_text >> bytes_text) || bytes_text.size() < 16 || bytes_text.size() % 2 != 0) {
        rva_text = DEFAULT_TARGET_RVA;
        bytes_text = DEFAULT_TARGET_BYTES;
    }

    target.rva = (uintptr_t)std::strtoull(rva_text.c_str(), nullptr, 16);
    target.bytes.clear();

    for (size_t i = 0; i < bytes_text.size(); i += 2) {
        target.bytes.push_back((uint8_t)std::strtoul(bytes_text.substr(i, 2).c_str(), nullptr, 16));
    }

    return target.rva != 0;
}

bool backend_matches(uintptr_t backend) {
    const auto dos = (IMAGE_DOS_HEADER*)backend;
    const auto nt = (IMAGE_NT_HEADERS64*)(backend + dos->e_lfanew);

    if (nt->OptionalHeader.SizeOfImage != BACKEND_SIZE_OF_IMAGE) {
        return false;
    }

    return std::memcmp((void*)(backend + SITE_RVA), SITE_BYTES, sizeof(SITE_BYTES)) == 0 &&
           std::memcmp((void*)(backend + HANDLER_RVA), HANDLER_BYTES, sizeof(HANDLER_BYTES)) == 0 &&
           std::memcmp((void*)(backend + CREATE_RVA), CREATE_BYTES, sizeof(CREATE_BYTES)) == 0 &&
           std::memcmp((void*)(backend + MOVE_RVA), MOVE_BYTES, sizeof(MOVE_BYTES)) == 0 &&
           std::memcmp((void*)(backend + DTOR_RVA), DTOR_BYTES, sizeof(DTOR_BYTES)) == 0;
}

void install() {
    if (g_installed) {
        return;
    }

    Target target{};

    if (!read_target(target)) {
        API::get()->log_info("[stereofix] no usable target, nothing installed");
        return;
    }

    const auto backend = (uintptr_t)GetModuleHandleW(L"UEVRBackend.dll");
    const auto game = (uintptr_t)GetModuleHandleW(nullptr);

    if (backend == 0 || game == 0 || !backend_matches(backend)) {
        API::get()->log_error("[stereofix] backend is not the known build, nothing installed");
        return;
    }

    const auto function = (uint8_t*)(game + target.rva);

    if (!readable(function, target.bytes.size()) || std::memcmp(function, target.bytes.data(), target.bytes.size()) != 0) {
        API::get()->log_error("[stereofix] game function bytes at %llx do not match, nothing installed", (unsigned long long)target.rva);
        return;
    }

    const auto hook_object = *(uintptr_t*)(backend + HOOK_OBJECT_GLOBAL_RVA);

    if (hook_object == 0) {
        API::get()->log_error("[stereofix] backend hook object not ready, nothing installed");
        return;
    }

    if (*(void**)(hook_object + HOOK_VALID_A_OFFSET) != nullptr) {
        g_installed = true;
        API::get()->log_info("[stereofix] backend already has its hook, nothing to do");
        return;
    }

    if (!build_detour(function)) {
        API::get()->log_error("[stereofix] could not build the detour, nothing installed");
        return;
    }

    alignas(16) uint8_t temporary[0x200]{};

    ((CreateInlineFn)(backend + CREATE_RVA))(temporary, (void*)g_stub, (void*)(backend + HANDLER_RVA), 0);
    ((MoveAssignFn)(backend + MOVE_RVA))((void*)(hook_object + HOOK_MEMBER_OFFSET), temporary);
    ((DestroyFn)(backend + DTOR_RVA))(temporary);

    if (*(void**)(hook_object + HOOK_VALID_A_OFFSET) == nullptr || *(void**)(hook_object + HOOK_VALID_B_OFFSET) == nullptr) {
        API::get()->log_error("[stereofix] hook creation failed at %llx", (unsigned long long)target.rva);
        return;
    }

    if (!patch_function(function)) {
        API::get()->log_error("[stereofix] could not patch the game function");
        return;
    }

    *(void**)(backend + FOUND_FUNCTION_GLOBAL_RVA) = function;
    g_installed = true;
    API::get()->log_info("[stereofix] hooked game function at %llx for native stereo", (unsigned long long)target.rva);
}

bool read_debug_switch() {
    std::ifstream file{API::get()->get_persistent_dir(L"data/debuglog.txt")};
    int value = 0;

    return file && (file >> value) && value == 1;
}

bool read_wanted() {
    const auto path = API::get()->get_persistent_dir(L"data/stereofix_mode.txt");
    std::ifstream file{path};
    int mode = 0;

    return file && (file >> mode) && mode == 1;
}

void set_enabled(bool enabled) {
    if (enabled) {
        API::VR::set_mod_value<bool>("VR_NativeStereoFixSamePass", false);
    }

    API::VR::set_mod_value<bool>("VR_NativeStereoFix", enabled);
    g_enabled = enabled;
    API::get()->log_info("[stereofix] native stereo %d", enabled ? 1 : 0);

    std::ofstream file{API::get()->get_persistent_dir(L"data/stereofix_status.txt")};

    if (file) {
        file << "enabled " << (enabled ? 1 : 0) << " offset " << g_stereo_pass_offset << std::endl;
    }
}


}

class StereoFixPlugin : public Plugin {
public:
    void on_initialize() override {
        g_wanted = read_wanted();
        g_verbose = read_debug_switch();
        API::get()->log_info("[stereofix] loaded, wanted %d", g_wanted ? 1 : 0);
    }

    void on_pre_engine_tick(API::UGameEngine* engine, float delta) override {
        const auto now = GetTickCount64();

        if (g_first_tick == 0) {
            g_first_tick = now;
            API::VR::set_mod_value<bool>("VR_NativeStereoFix", false);
            return;
        }

        if (!g_wanted) {
            if (g_enabled) {
                set_enabled(false);
            }

            return;
        }

        if (!g_installed) {
            if (now - g_first_tick < AUTO_DELAY_MS || g_attempts >= MAX_ATTEMPTS || now - g_last_attempt < RETRY_MS) {
                return;
            }

            g_last_attempt = now;
            g_attempts++;
            install();
            return;
        }

        if (!g_enabled && g_stereo_pass_offset >= 0) {
            set_enabled(true);
        }
    }

    void on_custom_event(const char* event_name, const char* event_data) override {
        if (event_name == nullptr || event_data == nullptr) {
            return;
        }

        if (std::strcmp(event_name, "debuglog") == 0) {
            g_verbose = std::strcmp(event_data, "1") == 0;
            g_logged_first_call = false;
            return;
        }

        if (std::strcmp(event_name, "stereofix") != 0) {
            return;
        }

        if (std::strcmp(event_data, "convert0") == 0 || std::strcmp(event_data, "convert1") == 0) {
            g_convert = event_data[7] == '1';
            g_logged_conversion = false;
            API::get()->log_info("[stereofix] conversion %d", g_convert ? 1 : 0);
            return;
        }

        if (std::strcmp(event_data, "hook") == 0) {
            install();
            return;
        }

        g_wanted = std::strcmp(event_data, "1") == 0;
        g_attempts = 0;
        API::get()->log_info("[stereofix] wanted %d", g_wanted ? 1 : 0);
    }
};

std::unique_ptr<StereoFixPlugin> g_plugin{new StereoFixPlugin()};
