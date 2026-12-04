#!/usr/bin/env python3
"""VkPipelineCache hit/miss probe for Maleoon 935.

WHY
---
Canvas PSOs cost 50-111 ms and particle compute pipelines cost 45-85 ms *with*
`user://vulkan/pipelines.mobile.maleoon_935.cache` present (6.5 MB, and it grows
on every run). Either the cache is not really serving those pipelines, or the
driver caches only a coarse intermediate representation.

Godot validates its own header before handing the blob to `vkCreatePipelineCache`
(vendor/device/driver_version/uuid/data_hash) and silently ignores the whole file
on any mismatch - the only trace is a `print_verbose` nobody sees in a release
build. So step one is to make that decision visible.

WHAT
----
1. `pipeline_cache_create()`: log accept/reject (and why) at normal verbosity,
   including the loaded byte size.
2. `render_pipeline_create()` / `compute_pipeline_create()`: when the cache is
   live and `VK_EXT_PIPELINE_CREATION_CACHE_CONTROL` is enabled, first try the
   creation with `VK_PIPELINE_CREATE_FAIL_ON_PIPELINE_COMPILE_REQUIRED_BIT`.
   - `VK_SUCCESS`          -> the cache served it            => "[psocache] HIT  <kind> <ms>"
   - `VK_PIPELINE_COMPILE_REQUIRED` -> cache missed          => "[psocache] MISS <kind> <ms>"
   - anything else         -> probe unsupported, fall through
   The probe pipeline is returned on HIT; on MISS the flags are restored and the
   normal (blocking) creation runs as before, so behaviour is unchanged.

Disable with `HSL_PSO_PROBE=0`. Dev-only; remove before shipping.

    HSL_ENGINE_SRC=<engine-src> py -3 engine/patches/pso_cache_probe.py
"""
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parent.parent.parent
ENGINE = Path(__import__("os").environ.get("HSL_ENGINE_SRC", ROOT / "build" / "engine-src"))

DRIVER = "drivers/vulkan/rendering_device_driver_vulkan.cpp"

def dedent(block, n=1):
    """Remove one leading tab per line (anchors were written one level deep)."""
    out = []
    for line in block.split("\n"):
        out.append(line[n:] if line.startswith("\t" * n) else line)
    return "\n".join(out)



changes: list[str] = []


def patch(rel: str, old: str, new: str, label: str, count: int = 1, marker: str = "") -> None:
    p = ENGINE / rel
    if not p.is_file():
        sys.exit(f"!! {p} missing")
    s = p.read_text(encoding="utf-8", errors="surrogateescape")
    look = marker or new
    if look in s:
        print(f"  ==   {label}: already applied")
        return
    n = s.count(old)
    if n != count:
        sys.exit(f"!! {rel}: anchor for [{label}] found {n}x, expected {count}")
    p.write_text(s.replace(old, new, count), encoding="utf-8", errors="surrogateescape")
    changes.append(label)
    print(f"  ++   {label}")


# --- 1. make the cache accept/reject decision visible --------------------- #
CACHE_OLD_RAW = """			} else if (p_data.size() <= (int)sizeof(PipelineCacheHeader)) {
				print_verbose("Invalid/corrupt Vulkan pipelines cache. Existing shader pipeline cache will be ignored, which may result in stuttering during gameplay.");"""
CACHE_OLD = dedent(CACHE_OLD_RAW)
CACHE_NEW_RAW = """			} else if (p_data.size() <= (int)sizeof(PipelineCacheHeader)) {
				fprintf(stderr, "[psocache] rejected: corrupt blob (%d B)\\n", p_data.size());
				print_verbose("Invalid/corrupt Vulkan pipelines cache. Existing shader pipeline cache will be ignored, which may result in stuttering during gameplay.");"""
CACHE_NEW = dedent(CACHE_NEW_RAW)

HDR_OLD_RAW = """				if (loaded_header->magic != 868 + VK_PIPELINE_CACHE_HEADER_VERSION_ONE) {
					print_verbose("Invalid Vulkan pipelines cache magic number. Existing shader pipeline cache will be ignored, which may result in stuttering during gameplay.");"""
HDR_OLD = dedent(HDR_OLD_RAW)
HDR_NEW_RAW = """				if (loaded_header->magic != 868 + VK_PIPELINE_CACHE_HEADER_VERSION_ONE) {
					fprintf(stderr, "[psocache] rejected: bad magic 0x%08x\\n", loaded_header->magic);
					print_verbose("Invalid Vulkan pipelines cache magic number. Existing shader pipeline cache will be ignored, which may result in stuttering during gameplay.");"""
HDR_NEW = dedent(HDR_NEW_RAW)

MISMATCH_OLD_RAW = """					print_verbose("Invalid Vulkan pipelines cache header. This may be due to an engine change, GPU change or graphics driver version change. Existing shader pipeline cache will be ignored, which may result in stuttering during gameplay.");"""
MISMATCH_OLD = dedent(MISMATCH_OLD_RAW)
MISMATCH_NEW_RAW = """					fprintf(stderr, "[psocache] rejected: header mismatch (hash=%d size=%d vendor=%d device=%d drv=%u/%u uuid=%d abi=%d/%d)\\n",
							loaded_header->data_hash != hash_murmur3_buffer(loaded_buffer_start, loaded_buffer_size),
							loaded_header->data_size != loaded_buffer_size,
							loaded_header->vendor_id != current_header->vendor_id,
							loaded_header->device_id != current_header->device_id,
							loaded_header->driver_version, current_header->driver_version,
							memcmp(loaded_header->uuid, current_header->uuid, VK_UUID_SIZE) != 0,
							loaded_header->driver_abi, current_header->driver_abi);
					print_verbose("Invalid Vulkan pipelines cache header. This may be due to an engine change, GPU change or graphics driver version change. Existing shader pipeline cache will be ignored, which may result in stuttering during gameplay.");"""
MISMATCH_NEW = dedent(MISMATCH_NEW_RAW)

ACCEPT_OLD_RAW = """					pipelines_cache.current_size = loaded_buffer_size;
					pipelines_cache.buffer = p_data;"""
ACCEPT_OLD = ACCEPT_OLD_RAW
ACCEPT_NEW_RAW = """					pipelines_cache.current_size = loaded_buffer_size;
					pipelines_cache.buffer = p_data;
					fprintf(stderr, "[psocache] accepted: %d B of cached pipelines\\n", loaded_buffer_size);"""
ACCEPT_NEW = ACCEPT_NEW_RAW

# --- 2. probe each creation ---------------------------------------------- #
GRAPHICS_OLD = """	VkResult err = vkCreateGraphicsPipelines(vk_device, pipelines_cache.vk_cache, 1, &pipeline_create_info, VKC::get_allocation_callbacks(VK_OBJECT_TYPE_PIPELINE), &vk_pipeline);
	ERR_FAIL_COND_V_MSG(err, PipelineID(), "vkCreateGraphicsPipelines failed with error " + itos(err) + ".");"""
GRAPHICS_NEW = """	// HSL: does the pipeline cache actually serve this pipeline?
	{
		static const bool hsl_probe = !OS::get_singleton() || OS::get_singleton()->get_environment("HSL_PSO_PROBE") != "0";
		if (hsl_probe && pipelines_cache.vk_cache != VK_NULL_HANDLE &&
				enabled_device_extension_names.has(VK_EXT_PIPELINE_CREATION_CACHE_CONTROL_EXTENSION_NAME)) {
			const VkPipelineCreateFlags hsl_flags = pipeline_create_info.flags;
			pipeline_create_info.flags |= VK_PIPELINE_CREATE_FAIL_ON_PIPELINE_COMPILE_REQUIRED_BIT;
			VkPipeline hsl_probe_pipeline = VK_NULL_HANDLE;
			const uint64_t hsl_t0 = OS::get_singleton() ? OS::get_singleton()->get_ticks_usec() : 0;
			const VkResult hsl_probe_err = vkCreateGraphicsPipelines(vk_device, pipelines_cache.vk_cache, 1, &pipeline_create_info, VKC::get_allocation_callbacks(VK_OBJECT_TYPE_PIPELINE), &hsl_probe_pipeline);
			const double hsl_ms = OS::get_singleton() ? double(OS::get_singleton()->get_ticks_usec() - hsl_t0) / 1000.0 : 0.0;
			pipeline_create_info.flags = hsl_flags;
			if (hsl_probe_err == VK_SUCCESS) {
				fprintf(stderr, "[psocache] HIT  graphics %.2fms\\n", hsl_ms);
				return PipelineID(hsl_probe_pipeline);
			} else if (hsl_probe_err == VK_PIPELINE_COMPILE_REQUIRED) {
				fprintf(stderr, "[psocache] MISS graphics %.2fms\\n", hsl_ms);
			} else {
				fprintf(stderr, "[psocache] probe graphics unsupported (%d)\\n", (int)hsl_probe_err);
			}
		}
	}

	VkResult err = vkCreateGraphicsPipelines(vk_device, pipelines_cache.vk_cache, 1, &pipeline_create_info, VKC::get_allocation_callbacks(VK_OBJECT_TYPE_PIPELINE), &vk_pipeline);
	ERR_FAIL_COND_V_MSG(err, PipelineID(), "vkCreateGraphicsPipelines failed with error " + itos(err) + ".");"""

COMPUTE_OLD = """	VkResult err = vkCreateComputePipelines(vk_device, pipelines_cache.vk_cache, 1, &pipeline_create_info, VKC::get_allocation_callbacks(VK_OBJECT_TYPE_PIPELINE), &vk_pipeline);
	ERR_FAIL_COND_V_MSG(err, PipelineID(), "vkCreateComputePipelines failed with error " + itos(err) + ".");"""
COMPUTE_NEW = """	// HSL: does the pipeline cache actually serve this pipeline?
	{
		static const bool hsl_probe = !OS::get_singleton() || OS::get_singleton()->get_environment("HSL_PSO_PROBE") != "0";
		if (hsl_probe && pipelines_cache.vk_cache != VK_NULL_HANDLE &&
				enabled_device_extension_names.has(VK_EXT_PIPELINE_CREATION_CACHE_CONTROL_EXTENSION_NAME)) {
			const VkPipelineCreateFlags hsl_flags = pipeline_create_info.flags;
			pipeline_create_info.flags |= VK_PIPELINE_CREATE_FAIL_ON_PIPELINE_COMPILE_REQUIRED_BIT;
			VkPipeline hsl_probe_pipeline = VK_NULL_HANDLE;
			const uint64_t hsl_t0 = OS::get_singleton() ? OS::get_singleton()->get_ticks_usec() : 0;
			const VkResult hsl_probe_err = vkCreateComputePipelines(vk_device, pipelines_cache.vk_cache, 1, &pipeline_create_info, VKC::get_allocation_callbacks(VK_OBJECT_TYPE_PIPELINE), &hsl_probe_pipeline);
			const double hsl_ms = OS::get_singleton() ? double(OS::get_singleton()->get_ticks_usec() - hsl_t0) / 1000.0 : 0.0;
			pipeline_create_info.flags = hsl_flags;
			if (hsl_probe_err == VK_SUCCESS) {
				fprintf(stderr, "[psocache] HIT  compute %.2fms\\n", hsl_ms);
				return PipelineID(hsl_probe_pipeline);
			} else if (hsl_probe_err == VK_PIPELINE_COMPILE_REQUIRED) {
				fprintf(stderr, "[psocache] MISS compute %.2fms\\n", hsl_ms);
			} else {
				fprintf(stderr, "[psocache] probe compute unsupported (%d)\\n", (int)hsl_probe_err);
			}
		}
	}

	VkResult err = vkCreateComputePipelines(vk_device, pipelines_cache.vk_cache, 1, &pipeline_create_info, VKC::get_allocation_callbacks(VK_OBJECT_TYPE_PIPELINE), &vk_pipeline);
	ERR_FAIL_COND_V_MSG(err, PipelineID(), "vkCreateComputePipelines failed with error " + itos(err) + ".");"""


def main() -> int:
    patch(DRIVER, CACHE_OLD, CACHE_NEW, "psocache reject: corrupt blob",
          marker="[psocache] rejected: corrupt blob")
    patch(DRIVER, HDR_OLD, HDR_NEW, "psocache reject: bad magic",
          marker="[psocache] rejected: bad magic")
    patch(DRIVER, MISMATCH_OLD, MISMATCH_NEW, "psocache reject: header mismatch",
          marker="[psocache] rejected: header mismatch")
    patch(DRIVER, ACCEPT_OLD, ACCEPT_NEW, "psocache accept log",
          marker="[psocache] accepted:")
    patch(DRIVER, GRAPHICS_OLD, GRAPHICS_NEW, "psocache probe: graphics",
          marker="[psocache] HIT  graphics")
    patch(DRIVER, COMPUTE_OLD, COMPUTE_NEW, "psocache probe: compute",
          marker="[psocache] HIT  compute")
    print(f"\n  {len(changes)} changes applied to {ENGINE}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
