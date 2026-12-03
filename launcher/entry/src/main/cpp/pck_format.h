/**************************************************************************/
/*  pck_format.h                                                          */
/*                                                                        */
/*  Fast, read-only Godot PCK texture-format probe (Plan D).              */
/*                                                                        */
/*  The Launcher must tell an ASTC-optimised diet pack apart from a raw    */
/*  Steam pack WITHOUT reading gigabytes: a raw PCK stores desktop BC7/    */
/*  S3TC/PNG textures, which the Maleoon GPU cannot sample and Godot then  */
/*  transcodes to RGBA8 on the CPU at first draw (visible stutter, ~4x     */
/*  VRAM). Only the 112-byte header, the directory and ~16 `.ctex` headers */
/*  are touched, so even a 1.6 GB pack answers in a few milliseconds.     */
/*                                                                        */
/*  Kept dependency-free (stdio only) so the same code can be unit-tested  */
/*  on the host and included by napi_init.cpp.                            */
/**************************************************************************/
#ifndef HSL_PCK_FORMAT_H
#define HSL_PCK_FORMAT_H

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>

namespace hsl {

// Godot 4 PCK: "GDPC" + version + 3x engine version + flags + file_base(u64)
// + dir_offset(u64) + reserved, 112 bytes in total (matches scripts/pck_diet.py).
static const int PCK_HEADER_SIZE = 112;
static const int PCK_MAX_SAMPLES = 16;
static const int PCK_MAX_ENTRIES_SCAN = 20000;
static const uint32_t PCK_PATH_MAX = 4096;

// CompressedTexture2D: magic "GST2", data_format at 36, Image::Format at 48.
static const int CTEX_PROBE_SIZE = 52;
static const uint32_t CTEX_DATA_FORMAT_IMAGE = 0;
static const uint32_t CTEX_DATA_FORMAT_PNG = 1;
static const uint32_t CTEX_DATA_FORMAT_WEBP = 2;
static const uint32_t CTEX_DATA_FORMAT_BASIS = 3;

static inline bool ctex_format_is_astc(uint32_t format) {
	// FORMAT_ASTC_4x4 / _HDR / ASTC_8x8 / _HDR. Maleoon 935 samples these natively.
	return format >= 35 && format <= 38;
}

static inline uint32_t read_u32_le(const unsigned char *p) {
	return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static inline uint64_t read_u64_le(const unsigned char *p) {
	return (uint64_t)read_u32_le(p) | ((uint64_t)read_u32_le(p + 4) << 32);
}

static inline bool path_ends_with_ctex(const unsigned char *raw, uint32_t len) {
	// Godot pads the path with NULs to a 4-byte boundary.
	while (len > 0 && raw[len - 1] == 0) {
		len--;
	}
	static const char kSuffix[] = ".ctex";
	const uint32_t suffix = 5;
	if (len < suffix) {
		return false;
	}
	for (uint32_t i = 0; i < suffix; i++) {
		if (raw[len - suffix + i] != (unsigned char)kSuffix[i]) {
			return false;
		}
	}
	return true;
}

/**
 * Returns "astc" (already ASTC, no transcode), "desktop" (BC/S3TC/PNG/WebP/raw
 * RGBA that the GPU must transcode) or "unknown" (not a PCK / unreadable /
 * no `.ctex` found).
 */
static std::string pck_texture_format(const char *path) {
	const std::string unknown = "unknown";
	if (path == nullptr || path[0] == 0) {
		return unknown;
	}
	FILE *f = fopen(path, "rb");
	if (f == nullptr) {
		return unknown;
	}

	std::string verdict = unknown;
	do {
		if (fseek(f, 0, SEEK_END) != 0) {
			break;
		}
		const long long file_size = (long long)ftell(f);
		if (file_size < PCK_HEADER_SIZE) {
			break;
		}
		if (fseek(f, 0, SEEK_SET) != 0) {
			break;
		}
		unsigned char header[PCK_HEADER_SIZE];
		if (fread(header, 1, sizeof(header), f) != sizeof(header)) {
			break;
		}
		if (memcmp(header, "GDPC", 4) != 0) {
			break;
		}
		const uint64_t file_base = read_u64_le(header + 24);
		const uint64_t dir_offset = read_u64_le(header + 32);
		if (dir_offset < PCK_HEADER_SIZE || (long long)dir_offset >= file_size) {
			break;
		}
		if (fseek(f, (long)dir_offset, SEEK_SET) != 0) {
			break;
		}
		unsigned char count_buf[4];
		if (fread(count_buf, 1, 4, f) != 4) {
			break;
		}
		const uint32_t count = read_u32_le(count_buf);
		if (count == 0 || count > 5000000u) {
			break;
		}

		uint64_t sample_offsets[PCK_MAX_SAMPLES];
		int sampled = 0;
		for (uint32_t i = 0; i < count && sampled < PCK_MAX_SAMPLES && i < PCK_MAX_ENTRIES_SCAN; i++) {
			unsigned char len_buf[4];
			if (fread(len_buf, 1, 4, f) != 4) {
				break;
			}
			const uint32_t path_len = read_u32_le(len_buf);
			if (path_len == 0 || path_len > PCK_PATH_MAX) {
				break;
			}
			unsigned char path_buf[PCK_PATH_MAX];
			if (fread(path_buf, 1, path_len, f) != path_len) {
				break;
			}
			unsigned char meta[36]; // off(8) size(8) md5(16) flags(4)
			if (fread(meta, 1, sizeof(meta), f) != sizeof(meta)) {
				break;
			}
			if (path_ends_with_ctex(path_buf, path_len)) {
				sample_offsets[sampled++] = read_u64_le(meta);
			}
		}
		if (sampled == 0) {
			break;
		}

		int astc = 0;
		int desktop = 0;
		for (int i = 0; i < sampled; i++) {
			const uint64_t offset = file_base + sample_offsets[i];
			if ((long long)offset < 0 || (long long)offset + CTEX_PROBE_SIZE > file_size) {
				continue;
			}
			if (fseek(f, (long)offset, SEEK_SET) != 0) {
				continue;
			}
			unsigned char ctex[CTEX_PROBE_SIZE];
			if (fread(ctex, 1, sizeof(ctex), f) != sizeof(ctex)) {
				continue;
			}
			if (memcmp(ctex, "GST2", 4) != 0) {
				continue;
			}
			const uint32_t data_format = read_u32_le(ctex + 36);
			const uint32_t image_format = read_u32_le(ctex + 48);
			if (data_format == CTEX_DATA_FORMAT_IMAGE) {
				if (ctex_format_is_astc(image_format)) {
					astc++;
				} else {
					desktop++;
				}
			} else {
				// PNG / WebP / Basis Universal: needs a CPU transcode as well.
				desktop++;
			}
		}
		if (astc == 0 && desktop == 0) {
			break;
		}
		// Diet packs may keep a few unsupported textures; ASTC wins ties.
		verdict = (astc > 0 && astc >= desktop) ? "astc" : "desktop";
	} while (false);

	fclose(f);
	return verdict;
}

} // namespace hsl

#endif // HSL_PCK_FORMAT_H
