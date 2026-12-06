// audio_cfi_shim.h — see audio_cfi_shim.cpp for the root cause this works around.
//
// These are registered in hsl_elf_loader.cpp's host-export layer under the *libohaudio*
// names, so a self-loaded libgodot.so / libfmod.so binds its
// `OH_AudioStreamBuilder_Set*Callback` relocations to libentry.so instead of to
// the platform library.
#pragma once

#include <ohaudio/native_audiocapturer.h>
#include <ohaudio/native_audiorenderer.h>
#include <ohaudio/native_audiostreambuilder.h>

extern "C" {

OH_AudioStream_Result hsl_audio_set_renderer_write_data_callback(
        OH_AudioStreamBuilder *builder, OH_AudioRenderer_OnWriteDataCallback callback, void *userData);

OH_AudioStream_Result hsl_audio_set_renderer_callbacks(
        OH_AudioStreamBuilder *builder, OH_AudioRenderer_Callbacks callbacks, void *userData);

OH_AudioStream_Result hsl_audio_set_capturer_callbacks(
        OH_AudioStreamBuilder *builder, OH_AudioCapturer_Callbacks callbacks, void *userData);

} // extern "C"
