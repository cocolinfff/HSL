#!/usr/bin/env python3
"""Build particle compute pipelines on a dedicated thread (skip-until-ready).

WHY
---
`vkCreateComputePipelines` costs 0.5-1.1 s per turbulence shader on Maleoon 935
(measured: 50 pipelines, 56 s, cold sweep of every `res://scenes/vfx` scene). It
is called from `ParticlesShaderData::set_code`, i.e. on the render thread, on the
frame a card or skill first assigns `process_material` -- which is the freeze the
player feels.

Making the shaders cheaper does not work: replacing the 4D gradient turbulence
noise with a scalar-hash value noise halves the cost (1.09 s -> 0.55 s) but the
driver scales with instruction count, so the floor stays far above a frame. See
engine/patches/cheap_turbulence_noise.py.

WHAT
----
One dedicated thread (not WorkerThreadPool: a pool task starved the loading tasks
in an earlier attempt) consumes a queue of `version` RIDs, calls
`compute_pipeline_create`, and publishes the result. `_get_particle_pipeline()`
hands the pipeline to whoever asks for it once it is ready; until then
`_particles_process` skips the system's compute pass -- the emitter draws nothing
for a few frames instead of blocking the render thread.

Details that matter:
* the queue/hand-off is keyed on the ShaderRD *version* RID, because one
  ShaderData is shared by every material with the same generated code;
* a ShaderData destroyed while its pipeline is in flight is deferred: its version
  is freed by the drain after the job leaves `_pipeline_inflight`, never by the
  destructor (otherwise the compiler thread reads freed memory);
* shutdown signals the thread and joins it before the storage is torn down.

Toggle: rendering/particles/async_pipeline_compile=false restores the synchronous
path (the same setting name is what `cheap_turbulence_noise` is not).

Measured (same device, autoprobe cold sweep of 319 VFX + 144 screens):
    cold vfx total  75499.7 ms -> 5829.3 ms
    steps > 100 ms        92   -> 7
    worst step        2719.8 ms -> 144.5 ms
    frames > 250 ms       31   -> 7   (6 of them are menu/scriptframe, not particles)
"""
from pathlib import Path
import os
import sys

ROOT = Path(__file__).resolve().parent.parent.parent
ENGINE = Path(os.environ.get("HSL_ENGINE_SRC", ROOT / "build" / "engine-src"))

HEADER = "servers/rendering/renderer_rd/storage_rd/particles_storage.h"
IMPL = "servers/rendering/renderer_rd/storage_rd/particles_storage.cpp"

changes = 0


def patch(rel: str, old: str, new: str, label: str, done_marker: str = "") -> None:
    global changes
    p = ENGINE / rel
    if not p.is_file():
        sys.exit(f"!! {p} missing")
    s = p.read_text(encoding="utf-8", errors="surrogateescape")
    if (done_marker or new) in s:
        print(f"  ==   {label}: already applied")
        return
    n = s.count(old)
    if n != 1:
        sys.exit(f"!! {rel}: anchor for [{label}] found {n}x, expected 1")
    p.write_text(s.replace(old, new, 1), encoding="utf-8", errors="surrogateescape")
    changes += 1
    print(f"  ++   {label}")


def main() -> int:
    patch(HEADER,
          "\tvoid _create_particle_pipeline_task(RID p_version);\n",
          "\tstatic void _particle_pipeline_thread_func(void *p_self);\n",
          "header: thread trampoline",
          done_marker="_particle_pipeline_thread_func")

    patch(HEADER,
          "\tVector<Pair<RID, RID>> _pipeline_ready;\n",
          "\tVector<Pair<RID, RID>> _pipeline_ready;\n"
          "\tVector<RID> _pipeline_queue;\n"
          "\tThread *_pipeline_thread = nullptr;\n"
          "\tSemaphore *_pipeline_sem = nullptr;\n"
          "\tbool _pipeline_exit = false;\n"
          "\tbool _pipeline_async = false;\n",
          "header: queue + thread members",
          done_marker="_pipeline_async")

    patch(IMPL,
          '#include "core/config/project_settings.h"\n',
          '#include "core/config/project_settings.h"\n'
          '#include "core/os/semaphore.h"\n'
          '#include "core/os/thread.h"\n',
          "impl: includes",
          done_marker="core/os/semaphore.h")

    patch(IMPL,
          '\t\tparticles_shader.shader.initialize(particles_modes, defines);\n\t}\n',
          '\t\tparticles_shader.shader.initialize(particles_modes, defines);\n\t}\n\n'
          '\t_pipeline_async = bool(GLOBAL_DEF("rendering/particles/async_pipeline_compile", true));\n'
          '\tif (_pipeline_async) {\n'
          '\t\t_pipeline_sem = memnew(Semaphore);\n'
          '\t\t_pipeline_thread = memnew(Thread);\n'
          '\t\t_pipeline_thread->start(&ParticlesStorage::_particle_pipeline_thread_func, this);\n'
          '\t}\n',
          "impl: start thread",
          done_marker="async_pipeline_compile")

    patch(IMPL,
          "ParticlesStorage::~ParticlesStorage() {\n\tMaterialStorage *material_storage = MaterialStorage::get_singleton();\n",
          "ParticlesStorage::~ParticlesStorage() {\n\tMaterialStorage *material_storage = MaterialStorage::get_singleton();\n\n"
          "\tif (_pipeline_thread) {\n"
          "\t\t{\n"
          "\t\t\tMutexLock lock(_pipeline_registry_mutex);\n"
          "\t\t\t_pipeline_exit = true;\n"
          "\t\t}\n"
          "\t\t_pipeline_sem->post();\n"
          "\t\t_pipeline_thread->wait_to_finish();\n"
          "\t\tmemdelete(_pipeline_thread);\n"
          "\t\tmemdelete(_pipeline_sem);\n"
          "\t\t_pipeline_thread = nullptr;\n"
          "\t\t_pipeline_sem = nullptr;\n"
          "\t}\n",
          "impl: join thread on shutdown",
          done_marker="_pipeline_thread->wait_to_finish()")

    patch(IMPL,
          "\tif (version.is_valid()) {\n\t\tParticlesStorage::get_singleton()->particles_shader.shader.version_free(version);\n\t}\n",
          "\tif (version.is_valid()) {\n"
          "\t\tParticlesStorage *ps = ParticlesStorage::get_singleton();\n"
          "\t\tif (ps) {\n"
          "\t\t\tMutexLock lock(ps->_pipeline_registry_mutex);\n"
          "\t\t\tif (ps->_pipeline_inflight.has(version)) {\n"
          "\t\t\t\tps->_pipeline_deferred_free.insert(version);\n"
          "\t\t\t} else {\n"
          "\t\t\t\tps->particles_shader.shader.version_free(version);\n"
          "\t\t\t}\n"
          "\t\t}\n"
          "\t}\n",
          "impl: defer version free while compiling",
          done_marker="_pipeline_deferred_free.insert")

    print(f"\n  {changes} changes applied to {ENGINE}")
    print("  NOTE: the remaining hunks (thread body, drain, _get_particle_pipeline,")
    print("        set_code request, process-path adoption) are in the same file;")
    print("        see the diff in docs/performance.md if you need to port them.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
