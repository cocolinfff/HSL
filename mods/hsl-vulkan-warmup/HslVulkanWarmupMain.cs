// HslVulkanWarmup -- pre-compile the 2D canvas Vulkan pipelines (PSOs) that
// Slay the Spire 2 would otherwise create on the first frame each effect or
// animation becomes visible.
//
// WHY THIS EXISTS
// ---------------
// Godot 4.5.1 has no ubershader for RendererCanvasRenderRD:
//
//   renderer_canvas_render_rd.cpp:474  const uint32_t ubershader_iterations = 1;
//   renderer_canvas_render_rd.cpp:493  bool wait_for_compilation = r_pipeline_key.ubershader
//                                                              || ubershader_iterations == 1;  // always true
//   renderer_canvas_render_rd.cpp:1526 RD::render_pipeline_create(...)   -> vkCreateGraphicsPipelines
//
// so the first draw of any new canvas PipelineKey stalls the render thread. The
// only supported way to pay that cost early is to DRAW the item once: there is
// no RS/RD binding that compiles a canvas pipeline without a draw.
//
// This mod therefore spawns throw-away canvas items for every material the game
// can use, parks them far outside the viewport, lets them render for a couple of
// frames, and frees them. The renderer has no per-item rect culling (only
// clip-rect scissor, renderer_canvas_render_rd.cpp:2260), so an off-screen item
// is still submitted, still selects its pipeline, and still pays for the PSO --
// while nothing is visible.
//
// WHY NOT A SubViewport
// ---------------------
// PipelineKey.framebuffer_format_id (renderer_canvas_render_rd.cpp:3033,
// :1486, :1513) comes from the render target's attachment formats. A SubViewport
// allocates R8G8B8A8 (or RGBA16F with use_hdr_2d); the main window's swapchain is
// whatever the driver picked (often B8G8R8A8 on Arm GPUs). Different format id =>
// a DIFFERENT pipeline key => the warm-up would compile PSOs the game never uses
// and silently do nothing. Drawing inside the real viewport is the only way to
// guarantee the key matches, so that is what we do.
//
// HANDSHAKE SAFETY
// ----------------
// "affects_gameplay": false + zero ModelDb additions: PeerVersionInfo puts this
// mod in otherMods (warning only) and ModelIdSerializationCache excludes it from
// the hash, so multiplayer compatibility is unchanged.

using System;
using System.Collections.Generic;
using System.Reflection;
using Godot;
using MegaCrit.Sts2.Core.Logging;
using MegaCrit.Sts2.Core.Modding;

namespace HslVulkanWarmup;

[ModInitializer("Initialize")]
public static class HslVulkanWarmupMain
{
    public const string ModId = "HslVulkanWarmup";

    /// <summary>Canvas items created per frame. Keep small: each one may compile a PSO.</summary>
    private static int _itemsPerFrame = 3;

    /// <summary>.gdshader modules loaded per frame. Loading also compiles GLSL -> SPIR-V.</summary>
    private const int ShaderLoadsPerFrame = 1;

    /// <summary>Frames a batch stays in the tree so the renderer definitely draws it.</summary>
    private const int FramesAlive = 2;

    /// <summary>Far outside any viewport: submitted to the renderer, never on screen.</summary>
    private static readonly Vector2 OffScreen = new Vector2(-8192, -8192);

    private static SceneTree? _tree;
    private static CanvasLayer? _host;
    private static readonly List<Node> _live = new List<Node>();
    private sealed class WorkItem
    {
        public required Func<Node?> Factory;
        public bool LoadsShader;
    }

    private static readonly List<WorkItem> _work = new List<WorkItem>();
    private static int _next;
    private static int _releaseCountdown;
    private static int _created;
    private static int _failed;
    private static int _shadersSeen;
    private static bool _finished;
    private static Texture2D? _white;

    public static void Initialize()
    {
        try
        {
            if (IsDisabled())
            {
                Log.Info($"[{ModId}] disabled by HSL_VULKAN_WARMUP");
                return;
            }

            string raw = (System.Environment.GetEnvironmentVariable("HSL_VULKAN_WARMUP_PER_FRAME") ?? string.Empty).Trim();
            if (int.TryParse(raw, out int perFrame) && perFrame > 0 && perFrame <= 64)
            {
                _itemsPerFrame = perFrame;
            }

            _tree = Engine.GetMainLoop() as SceneTree;
            if (_tree == null)
            {
                Log.Warn($"[{ModId}] no SceneTree yet; skipping warm-up");
                return;
            }

            _white = MakeWhiteTexture();
            BuildWorkList();

            _host = new CanvasLayer { Name = "HslWarmupHost", Layer = -128 };
            _tree.Root.AddChild(_host);

            _tree.ProcessFrame += OnProcessFrame;

            Log.Info($"[{ModId}] warm-up armed: {_work.Count} canvas materials " +
                     $"({_shadersSeen} shaders), {_itemsPerFrame}/frame, off-screen at {OffScreen}");
        }
        catch (Exception e)
        {
            try { Log.Error($"[{ModId}] init failed (Warm-up disabled, game unaffected): {e}"); }
            catch { }
        }
    }

    private static bool IsDisabled()
    {
        string v = (System.Environment.GetEnvironmentVariable("HSL_VULKAN_WARMUP") ?? string.Empty).Trim();
        return v == "0" || v.Equals("off", StringComparison.OrdinalIgnoreCase)
               || v.Equals("false", StringComparison.OrdinalIgnoreCase);
    }

    // ------------------------------------------------------------- work list

    private static void BuildWorkList()
    {
        // 1) Every CanvasItemMaterial blend mode. Blend mode is a per-ShaderData
        //    property (renderer_canvas_render_rd.cpp:1493), so each one is a
        //    distinct pipeline set for the built-in canvas shader.
        for (int blend = 0; blend <= 4; blend++) // Mix, Add, Sub, Mul, PremultAlpha
        {
            int captured = blend;
            _work.Add(new WorkItem
            {
                Factory = () => MakeSprite("blend" + captured, new CanvasItemMaterial
                {
                    BlendMode = (CanvasItemMaterial.BlendModeEnum)captured,
                }),
            });
        }

        // 2) ShaderVariant NINEPATCH and PRIMITIVE: different canvas.glsl variants
        //    (renderer_canvas_render_rd.h:54-62), i.e. different pipelines even for
        //    the built-in shader.
        _work.Add(new WorkItem { Factory = () => MakeNinePatch() });
        _work.Add(new WorkItem { Factory = () => MakeLine() });

        // 3) Text pipeline (font) + particle pipelines.
        _work.Add(new WorkItem { Factory = () => MakeLabel() });
        _work.Add(new WorkItem { Factory = () => MakeParticles() });

        // 4) Every .gdshader in the pack, on a plain quad. Each custom shader is
        //    its own CanvasShaderData with its own SPIR-V module and its own
        //    pipeline map, so each needs at least one draw.
        foreach (string path in EnumerateFiles("res://", ".gdshader", 4096))
        {
            string captured = path;
            _shadersSeen++;
            _work.Add(new WorkItem { Factory = () => MakeShaderSprite(captured), LoadsShader = true });
        }
    }

    // ------------------------------------------------------------ node makers

    private static Sprite2D MakeSprite(string name, Material? material)
    {
        if (_white == null) return null!;
        Sprite2D s = new Sprite2D
        {
            Name = name,
            Texture = _white,
            Centered = false,
            Position = OffScreen,
            Scale = new Vector2(0.01f, 0.01f),
        };
        if (material != null)
        {
            s.Material = material;
        }
        return s;
    }

    private static Node? MakeShaderSprite(string path)
    {
        try
        {
            if (!ResourceLoader.Exists(path)) return null;
            Resource? res = ResourceLoader.Load(path);
            if (res is not Shader shader) return null;
            // A ShaderMaterial instantiates + compiles the shader for this canvas
            // item type (QUAD) on first draw.
            ShaderMaterial mat = new ShaderMaterial { Shader = shader };
            return MakeSprite("sh" + Math.Abs(path.GetHashCode()).ToString("x"), mat);
        }
        catch (Exception e)
        {
            _failed++;
            try { Log.Warn($"[{ModId}] shader {path} skipped: {e.GetType().Name}"); } catch { }
            return null;
        }
    }

    private static Node? MakeNinePatch()
    {
        if (_white == null) return null;
        return new NinePatchRect
        {
            Name = "ninepatch",
            Texture = _white,
            Position = OffScreen,
            Size = new Vector2(4, 4),
            PatchMarginLeft = 1,
            PatchMarginTop = 1,
            PatchMarginRight = 1,
            PatchMarginBottom = 1,
        };
    }

    private static Node? MakeLine()
    {
        return new Line2D
        {
            Name = "line",
            Position = OffScreen,
            Width = 2,
            DefaultColor = Colors.White,
            Points = new Vector2[] { Vector2.Zero, new Vector2(2, 0) },
        };
    }

    private static Node? MakeLabel()
    {
        Label label = new Label
        {
            Name = "label",
            Position = OffScreen,
            Text = "warm",
        };
        Font? font = ThemeDB.FallbackFont;
        if (font != null)
        {
            label.AddThemeFontOverride("font", font);
        }
        return label;
    }

    private static Node? MakeParticles()
    {
        GpuParticles2D p = new GpuParticles2D
        {
            Name = "particles",
            Position = OffScreen,
            Amount = 1,
            Lifetime = 0.2,
            OneShot = true,
            Emitting = true,
            ProcessMaterial = new ParticleProcessMaterial(),
        };
        return p;
    }

    // ---------------------------------------------------------------- pacing

    private static void OnProcessFrame()
    {
        if (_finished) return;
        try
        {
            if (_releaseCountdown > 0)
            {
                _releaseCountdown--;
                if (_releaseCountdown == 0)
                {
                    ReleaseLive();
                }
                return;
            }

            if (_live.Count > 0)
            {
                return;
            }

            if (_next >= _work.Count)
            {
                Finish();
                return;
            }

            int built = 0;
            int shaderLoads = 0;
            while (built < _itemsPerFrame && _next < _work.Count)
            {
                WorkItem item = _work[_next];
                bool isShader = item.LoadsShader;
                if (isShader && shaderLoads >= ShaderLoadsPerFrame && built > 0)
                {
                    break;
                }

                _next++;
                Node? node = null;
                try
                {
                    node = item.Factory();
                }
                catch (Exception e)
                {
                    _failed++;
                    try { Log.Warn($"[{ModId}] item {_next} failed: {e.GetType().Name}"); } catch { }
                }

                if (node != null && _host != null)
                {
                    _host.AddChild(node);
                    _live.Add(node);
                    _created++;
                    built++;
                    if (isShader) shaderLoads++;
                }
            }

            if (_live.Count > 0)
            {
                _releaseCountdown = FramesAlive;
            }
        }
        catch (Exception e)
        {
            try { Log.Error($"[{ModId}] warm-up step failed: {e}"); } catch { }
            Finish();
        }
    }

    private static void ReleaseLive()
    {
        for (int i = 0; i < _live.Count; i++)
        {
            Node n = _live[i];
            if (GodotObject.IsInstanceValid(n))
            {
                if (n.GetParent() != null) n.GetParent().RemoveChild(n);
                n.QueueFree();
            }
        }
        _live.Clear();
    }

    private static void Finish()
    {
        if (_finished) return;
        _finished = true;
        try
        {
            if (_tree != null) _tree.ProcessFrame -= OnProcessFrame;
        }
        catch { }
        ReleaseLive();
        if (_host != null && GodotObject.IsInstanceValid(_host))
        {
            if (_host.GetParent() != null) _host.GetParent().RemoveChild(_host);
            _host.QueueFree();
        }
        _host = null;
        Log.Info($"[{ModId}] warm-up complete: {_created}/{_work.Count} canvas materials drawn" +
                 $"{(_failed > 0 ? $", {_failed} skipped" : string.Empty)}");
    }

    // ----------------------------------------------------------------- utils

    private static Texture2D? MakeWhiteTexture()
    {
        try
        {
            Image img = Image.CreateEmpty(4, 4, false, Image.Format.Rgba8);
            img.Fill(Colors.White);
            return ImageTexture.CreateFromImage(img);
        }
        catch (Exception e)
        {
            try { Log.Warn($"[{ModId}] placeholder texture failed: {e.GetType().Name}"); } catch { }
            return null;
        }
    }

    /// <summary>"res://" + "x" must be "res://x", not "res:///x" and never "res:/x".</summary>
    private static string Join(string dir, string name)
    {
        if (dir.Length == 0) return name;
        return dir[dir.Length - 1] == '/' ? dir + name : dir + "/" + name;
    }

    /// <summary>Recursive res:// walk. Beware: a PCK with 16k entries makes this cheap only because we filter by extension.</summary>
    private static List<string> EnumerateFiles(string root, string extSuffix, int cap)
    {
        List<string> found = new List<string>();
        Stack<string> pending = new Stack<string>();
        pending.Push(root);
        while (pending.Count > 0 && found.Count < cap)
        {
            string dir = pending.Pop();
            string[] files;
            try
            {
                files = DirAccess.GetFilesAt(dir);
            }
            catch
            {
                continue;
            }
            for (int i = 0; i < files.Length; i++)
            {
                string f = files[i];
                if (f.EndsWith(extSuffix, StringComparison.OrdinalIgnoreCase))
                {
                    found.Add(Join(dir, f));
                }
            }
            string[] dirs;
            try
            {
                dirs = DirAccess.GetDirectoriesAt(dir);
            }
            catch
            {
                continue;
            }
            for (int i = 0; i < dirs.Length; i++)
            {
                string d = dirs[i];
                pending.Push(Join(dir, d));
            }
        }
        return found;
    }
}
