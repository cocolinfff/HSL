using System;
using System.Runtime.InteropServices;
using HarmonyLib;

namespace HslProbe;

public static class Entry
{
    // Called through coreclr_create_delegate; must stay a plain static method.
    public static int Run()
    {
        Console.WriteLine("[hslprobe] CoreCLR up: " + Environment.Version +
                          ", rid=" + RuntimeInformation.RuntimeIdentifier +
                          ", arch=" + RuntimeInformation.ProcessArchitecture);

        var harmony = new Harmony("hsl.probe");
        try
        {
            harmony.PatchAll(typeof(Entry).Assembly);
            Console.WriteLine("[hslprobe] Harmony PatchAll ok");
        }
        catch (Exception e)
        {
            Console.WriteLine("[hslprobe] PatchAll FAILED: " + e);
            return 3;
        }

        int r = Target(21);
        Console.WriteLine("[hslprobe] Target(21) = " + r + " (expect 42)");
        return r == 42 ? 49 : 2;
    }

    [HarmonyPatch(typeof(Entry), nameof(Target))]
    private static class TargetPatch
    {
        private static void Prefix() => Console.WriteLine("[hslprobe] prefix hit");
        private static void Postfix(ref int __result) => Console.WriteLine("[hslprobe] postfix hit -> " + __result);
    }

    public static int Target(int x)
    {
        Console.WriteLine("[hslprobe] target body");
        return x * 2;
    }
}
