// audio_cfi_shim — keep OHOS audio callbacks inside a linker-registered DSO.
//
// Root cause this fixes (device evidence: build/poc-fullgame-zip/out/device/
// zip-run1, zip-smoke and the platform dumps cppcrash-com.sts2ohos.hslprobe-*):
//
//   *** FATAL SIGNAL 11 (si_code=2 SEGV_ACCERR) addr=0x5b1a70a08e
//       tid=17252 thread=OS_AudioWriteCB
//   #00 pc b5b1c /system/lib/ld-musl-aarch64.so.1(__cfi_slowpath+64)
//   #01 pc 47c98 /system/lib64/ndk/libohaudio.so(OHAudioRendererModeCallback::OnWriteData+412)
//   x1=0x5f211f4ca4 (a callback inside our anonymous libgodot.so / libfmod.so mapping)
//   x5=(x1>>17)&~1=0x2f908e   x8=CFIShadow=0x5b1a411000   x6=CFIShadowSize=0x80000000
//   x8 + x5 = 0x5b1a70a08e  <- exactly the fault address
//
// `__cfi_slowpath(TypeId, Ptr)` loads a 16-bit entry from `CFIShadow[(Ptr >> 17)
// & ~1]`. `init_cfi_shadow()` in ld-musl reserves that 2 GiB table with
// `mmap(NULL, 2 GiB, PROT_NONE, MAP_PRIVATE|MAP_ANON|MAP_NORESERVE)` and
// `map_dso_to_cfi_shadow()` materialises only the slices that belong to DSOs the
// dynamic linker itself loaded. libohaudio is CFI-hardened, so every indirect
// call into an application audio callback is CFI-checked first (the mov/movk
// immediates at libohaudio+0x47c48 / +0x47c84 are the type hashes).
//
// hsl_elf_loader maps libgodot.so / libfmod.so into anonymous memory, so ld-musl has
// never heard of those address ranges: the shadow page is still the PROT_NONE
// reservation and the check itself faults (a *read*, before any of our code
// runs - the platform trace has no engine frame at all). It reports it too:
//
//   [CFI] Invalid shadow value of address:000000001812B54C, lr:00000000C9247C60
//   [CFI] [cfi_slowpath_common_invalid] can not find matched dso of ... !
//
// With a linker-loaded libgodot.so (the production HAP) the same call works,
// because there the shadow slice exists.
//
// The fix: never hand a self-loaded function pointer to a CFI-hardened system
// library. The callbacks registered with libohaudio live in libentry.so - a
// normal, linker-loaded DSO whose shadow entries say "no CFI in this DSO", so
// the check returns immediately - and forward to the engine's real callbacks.
//
// Two registration APIs have to be covered, because two different modules use
// them: libgodot.so uses the typed `SetRendererWriteDataCallback`, libfmod.so
// (the FMOD output backend, which is the renderer that actually runs in Slay the
// Spire 2) uses the deprecated `SetRendererCallback` struct.
#include "audio_cfi_shim.h"

#include <stdio.h>
#include <string.h>

#include <ohaudio/native_audiocapturer.h>
#include <ohaudio/native_audiorenderer.h>
#include <ohaudio/native_audiostreambuilder.h>

namespace {

// Godot creates one renderer builder; FMOD creates another. A small pool keeps
// them independent and cannot allocate on the audio thread.
constexpr int kSlots = 4;

struct WriteSlot {                       // typed API (libgodot.so)
    OH_AudioStreamBuilder *builder = nullptr;
    OH_AudioRenderer_OnWriteDataCallback target = nullptr;
    void *user = nullptr;
};

struct RendererSlot {                    // struct API (libfmod.so)
    OH_AudioStreamBuilder *builder = nullptr;
    OH_AudioRenderer_Callbacks callbacks{};
    void *user = nullptr;
};

struct CapturerSlot {
    OH_AudioStreamBuilder *builder = nullptr;
    OH_AudioCapturer_Callbacks callbacks{};
    void *user = nullptr;
};

WriteSlot g_write[kSlots];
RendererSlot g_renderer[kSlots];
CapturerSlot g_capturer[kSlots];

// One line of evidence in stderr.log: which VMA backs `addr`. The interesting
// case is a bare anonymous mapping - that is the range ld-musl never registered.
void describe_vma(uintptr_t addr, const char *what) {
    FILE *f = fopen("/proc/self/maps", "re");
    if (f == nullptr) {
        return;
    }
    char line[512];
    while (fgets(line, sizeof(line), f) != nullptr) {
        unsigned long lo = 0, hi = 0;
        if (sscanf(line, "%lx-%lx", &lo, &hi) != 2) continue;
        if (addr < lo || addr >= hi) continue;
        char *nl = strchr(line, '\n');
        if (nl != nullptr) *nl = '\0';
        fprintf(stderr, "[hsl-audio] %s %p -> %s (span=%.1f MiB)\n", what, (void *)addr, line,
                (double)(unsigned long long)(hi - lo) / 1048576.0);
        break;
    }
    fclose(f);
}

template <typename Slot>
Slot *slot_for(Slot *slots, OH_AudioStreamBuilder *builder) {
    Slot *free_slot = nullptr;
    for (int i = 0; i < kSlots; i++) {
        if (slots[i].builder == builder) return &slots[i];
        if (free_slot == nullptr && slots[i].builder == nullptr) free_slot = &slots[i];
    }
    if (free_slot != nullptr) free_slot->builder = builder;
    return free_slot;
}

// ---- typed API (OH_AudioRenderer_OnWriteDataCallback) ----------------------
OH_AudioData_Callback_Result write_shim(OH_AudioRenderer *renderer, void *userData,
                                        void *audioData, int32_t audioDataSize) {
    auto *slot = static_cast<WriteSlot *>(userData);
    if (slot == nullptr || slot->target == nullptr) {
        return AUDIO_DATA_CALLBACK_RESULT_INVALID;
    }
    return slot->target(renderer, slot->user, audioData, audioDataSize);
}

// ---- deprecated struct API (OH_AudioRenderer_Callbacks) --------------------
int32_t renderer_write_int_shim(OH_AudioRenderer *renderer, void *userData, void *buffer, int32_t length) {
    auto *slot = static_cast<RendererSlot *>(userData);
    if (slot == nullptr || slot->callbacks.OH_AudioRenderer_OnWriteData == nullptr) {
        return 0;
    }
    return slot->callbacks.OH_AudioRenderer_OnWriteData(renderer, slot->user, buffer, length);
}

int32_t renderer_stream_event_shim(OH_AudioRenderer *renderer, void *userData, OH_AudioStream_Event event) {
    auto *slot = static_cast<RendererSlot *>(userData);
    if (slot == nullptr || slot->callbacks.OH_AudioRenderer_OnStreamEvent == nullptr) {
        return 0;
    }
    return slot->callbacks.OH_AudioRenderer_OnStreamEvent(renderer, slot->user, event);
}

int32_t renderer_interrupt_shim(OH_AudioRenderer *renderer, void *userData,
                                OH_AudioInterrupt_ForceType type, OH_AudioInterrupt_Hint hint) {
    auto *slot = static_cast<RendererSlot *>(userData);
    if (slot == nullptr || slot->callbacks.OH_AudioRenderer_OnInterruptEvent == nullptr) {
        return 0;
    }
    return slot->callbacks.OH_AudioRenderer_OnInterruptEvent(renderer, slot->user, type, hint);
}

int32_t renderer_error_shim(OH_AudioRenderer *renderer, void *userData, OH_AudioStream_Result error) {
    auto *slot = static_cast<RendererSlot *>(userData);
    if (slot == nullptr || slot->callbacks.OH_AudioRenderer_OnError == nullptr) {
        return 0;
    }
    return slot->callbacks.OH_AudioRenderer_OnError(renderer, slot->user, error);
}

// ---- capturer --------------------------------------------------------------
int32_t capturer_read_shim(OH_AudioCapturer *capturer, void *userData, void *buffer, int32_t length) {
    auto *slot = static_cast<CapturerSlot *>(userData);
    if (slot == nullptr || slot->callbacks.OH_AudioCapturer_OnReadData == nullptr) {
        return 0;
    }
    return slot->callbacks.OH_AudioCapturer_OnReadData(capturer, slot->user, buffer, length);
}

int32_t capturer_error_shim(OH_AudioCapturer *capturer, void *userData, OH_AudioStream_Result error) {
    auto *slot = static_cast<CapturerSlot *>(userData);
    if (slot == nullptr || slot->callbacks.OH_AudioCapturer_OnError == nullptr) {
        return 0;
    }
    return slot->callbacks.OH_AudioCapturer_OnError(capturer, slot->user, error);
}

int32_t capturer_interrupt_shim(OH_AudioCapturer *capturer, void *userData,
                                OH_AudioInterrupt_ForceType type, OH_AudioInterrupt_Hint hint) {
    auto *slot = static_cast<CapturerSlot *>(userData);
    if (slot == nullptr || slot->callbacks.OH_AudioCapturer_OnInterruptEvent == nullptr) {
        return 0;
    }
    return slot->callbacks.OH_AudioCapturer_OnInterruptEvent(capturer, slot->user, type, hint);
}

int32_t capturer_stream_event_shim(OH_AudioCapturer *capturer, void *userData,
                                   OH_AudioStream_Event event) {
    auto *slot = static_cast<CapturerSlot *>(userData);
    if (slot == nullptr || slot->callbacks.OH_AudioCapturer_OnStreamEvent == nullptr) {
        return 0;
    }
    return slot->callbacks.OH_AudioCapturer_OnStreamEvent(capturer, slot->user, event);
}

} // namespace

// Reached only by self-loaded objects: hsl_elf_loader's host-export layer answers the
// name before dlsym(RTLD_DEFAULT) is consulted, while libentry's own reference to
// the same name is resolved by ld-musl against libohaudio.so, so no recursion.
extern "C" OH_AudioStream_Result hsl_audio_set_renderer_write_data_callback(
        OH_AudioStreamBuilder *builder, OH_AudioRenderer_OnWriteDataCallback callback, void *userData) {
    if (callback == nullptr) {
        return OH_AudioStreamBuilder_SetRendererWriteDataCallback(builder, nullptr, userData);
    }
    WriteSlot *slot = slot_for(g_write, builder);
    if (slot == nullptr) {
        // Pool exhausted: keep working, just without the shim.
        return OH_AudioStreamBuilder_SetRendererWriteDataCallback(builder, callback, userData);
    }
    slot->target = callback;
    slot->user = userData;
    describe_vma(reinterpret_cast<uintptr_t>(reinterpret_cast<void *>(callback)),
                 "typed write callback (engine)");
    describe_vma(reinterpret_cast<uintptr_t>(reinterpret_cast<void *>(&write_shim)),
                 "typed write callback (libentry shim)");
    return OH_AudioStreamBuilder_SetRendererWriteDataCallback(builder, write_shim, slot);
}

extern "C" OH_AudioStream_Result hsl_audio_set_renderer_callbacks(
        OH_AudioStreamBuilder *builder, OH_AudioRenderer_Callbacks callbacks, void *userData) {
    RendererSlot *slot = slot_for(g_renderer, builder);
    if (slot == nullptr) {
        return OH_AudioStreamBuilder_SetRendererCallback(builder, callbacks, userData);
    }
    slot->callbacks = callbacks;
    slot->user = userData;

    OH_AudioRenderer_Callbacks shim{};
    shim.OH_AudioRenderer_OnWriteData = renderer_write_int_shim;
    shim.OH_AudioRenderer_OnStreamEvent = renderer_stream_event_shim;
    shim.OH_AudioRenderer_OnInterruptEvent = renderer_interrupt_shim;
    shim.OH_AudioRenderer_OnError = renderer_error_shim;

    describe_vma(reinterpret_cast<uintptr_t>(reinterpret_cast<void *>(callbacks.OH_AudioRenderer_OnWriteData)),
                 "struct write callback (FMOD)");
    describe_vma(reinterpret_cast<uintptr_t>(reinterpret_cast<void *>(&renderer_write_int_shim)),
                 "struct write callback (libentry shim)");
    return OH_AudioStreamBuilder_SetRendererCallback(builder, shim, slot);
}

extern "C" OH_AudioStream_Result hsl_audio_set_capturer_callbacks(
        OH_AudioStreamBuilder *builder, OH_AudioCapturer_Callbacks callbacks, void *userData) {
    CapturerSlot *slot = slot_for(g_capturer, builder);
    if (slot == nullptr) {
        return OH_AudioStreamBuilder_SetCapturerCallback(builder, callbacks, userData);
    }
    slot->callbacks = callbacks;
    slot->user = userData;

    OH_AudioCapturer_Callbacks shim{};
    shim.OH_AudioCapturer_OnReadData = capturer_read_shim;
    shim.OH_AudioCapturer_OnError = capturer_error_shim;
    shim.OH_AudioCapturer_OnInterruptEvent = capturer_interrupt_shim;
    shim.OH_AudioCapturer_OnStreamEvent = capturer_stream_event_shim;
    return OH_AudioStreamBuilder_SetCapturerCallback(builder, shim, slot);
}
