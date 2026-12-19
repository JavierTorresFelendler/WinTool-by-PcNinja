using System;
using WinTool.Core.Updates;
using Xunit;

namespace WinTool.Core.Tests
{
    public class InstalledCopyTests
    {
        [Theory]
        [InlineData(@"C:\Program Files\PcNinja\WinTool\WinTool-by-PcNinja.exe", @"C:\Program Files\PcNinja\WinTool", true)]
        [InlineData(@"C:\PROGRAM FILES\PCNINJA\WINTOOL\WINTOOL-BY-PCNINJA.EXE", @"C:\Program Files\PcNinja\WinTool", true)]
        [InlineData(@"C:\Program Files (x86)\PcNinja\WinTool\WinTool-by-PcNinja.exe", @"C:\Program Files\PcNinja\WinTool", false)]
        [InlineData(@"C:\Program Files Evil\PcNinja\WinTool\WinTool-by-PcNinja.exe", @"C:\Program Files\PcNinja\WinTool", false)]
        [InlineData(@"D:\Tools\Custom\WinTool-by-PcNinja.exe", @"D:\Tools\Custom\", true)]
        [InlineData(@"D:\Tools\Custom Other\WinTool-by-PcNinja.exe", @"D:\Tools\Custom", false)]
        [InlineData(@"D:\Tools\Custom\other.exe", @"D:\Tools\Custom", false)]
        [InlineData(@"D:\Tools\Custom\WinTool-by-PcNinja.exe", null, false)]
        public void Installed_identity_uses_the_exact_registered_executable(string exe, string folder, bool expected) =>
            Assert.Equal(expected, InstalledCopy.IsInstalled(exe, folder));

        [Theory]
        [InlineData(null, false, UniversalLaunch.AskInstall)]
        [InlineData("1.0.4.9000", false, UniversalLaunch.AskUpdate)]
        [InlineData("1.0.5.3001", false, UniversalLaunch.OpenInstalled)]
        [InlineData("1.0.5.9000", false, UniversalLaunch.OpenInstalled)]
        [InlineData("1.0.5.3001", true, UniversalLaunch.RunCurrent)]
        public void Registered_copy_routes_through_current_policy(string installed, bool self, UniversalLaunch expected)
        {
            var facts = new UniversalLaunchFacts
            {
                HasInstaller = true,
                IsInstalledSelf = self,
                CurrentVersion = new Version(1, 0, 5, 3001),
                InstalledVersion = installed == null ? null : Version.Parse(installed),
                InstalledProtected = installed != null
            };
            Assert.Equal(expected, UniversalLaunchPolicy.Decide(facts));
        }
    }
}
