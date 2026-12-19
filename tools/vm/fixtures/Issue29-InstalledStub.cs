// VM fixture only. Never ships as a product or runs during kit creation/tests.
using System.IO;
using System.Reflection;
[assembly: AssemblyTitle("Issue29 TEST FIXTURE - NOT WINTOOL")]
[assembly: AssemblyProduct("Issue29 TEST FIXTURE - NOT WINTOOL")]
[assembly: AssemblyVersion("1.0.5.0")]
#if OLDER
[assembly: AssemblyFileVersion("1.0.4.9000")]
[assembly: AssemblyInformationalVersion("1.0.4")]
#elif NEWER
[assembly: AssemblyFileVersion("1.0.5.9000")]
[assembly: AssemblyInformationalVersion("1.0.5")]
#elif INCONSISTENT
// File version says 1.0.5 stable while the product version says 1.0.4: the product must refuse it.
[assembly: AssemblyFileVersion("1.0.5.9000")]
[assembly: AssemblyInformationalVersion("1.0.4")]
#elif VERSIONLESS
// The builder links an empty Win32 resource file, so no RT_VERSION resource is emitted.
#else
[assembly: AssemblyFileVersion("1.0.5.3002")]
[assembly: AssemblyInformationalVersion("1.0.5-rc.2")]
#endif
internal static class InstalledStub
{
    private static int Main()
    {
        File.WriteAllText(Path.Combine(Path.GetDirectoryName(Assembly.GetExecutingAssembly().Location), "executed.marker"),
            "Issue29 fixture executed; no WinTool operation performed.");
        return 0;
    }
}
