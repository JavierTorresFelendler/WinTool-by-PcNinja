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
// Readable but inconsistent: product 1.0.4 with a 1.0.5 file version.
[assembly: AssemblyFileVersion("1.0.5.9000")]
[assembly: AssemblyInformationalVersion("1.0.4")]
#elif VERSIONLESS
// Built with an empty /win32res file, so the PE has no version resource at all.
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
