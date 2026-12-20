using WinTool.Core.Json;
using WinTool.Upgrade;
using Xunit;

namespace WinTool.Upgrade.Tests;

[CollectionDefinition("Upgrade history environment", DisableParallelization = true)]
public sealed class UpgradeHistoryEnvironment { }

[Collection("Upgrade history environment")]
public sealed class LegacyHistoryTests
{
#if DEBUG
    [Fact]
    public void Dashboard_read_does_not_initialize_machine_data()
    {
        var root = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString("N"));
        const string variable = WinTool.Core.WinToolPaths.DataRootVariable;
        var saved = Environment.GetEnvironmentVariable(variable);
        try
        {
            Environment.SetEnvironmentVariable(variable, root);
            Assert.Equal(root, WinTool.Core.WinToolPaths.DataRootOverride);
            Assert.Null(UpgradeHistory.ReadStatus());
            Assert.False(Directory.Exists(root));
        }
        finally { Environment.SetEnvironmentVariable(variable, saved); }
    }
#endif

    [Fact]
    public void Reading_missing_history_leaves_the_directory_absent()
    {
        var folder = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString("N"), "Upgrade");
        Assert.Null(UpgradeHistory.ReadStatusFrom(folder));
        Assert.False(Directory.Exists(folder));
    }

    [Fact]
    public void Reading_existing_history_preserves_the_record()
    {
        var folder = Directory.CreateDirectory(Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString("N")));
        var file = Path.Combine(folder.FullName, "Last-Upgrade.json");
        try
        {
            var attempt = new UpgradeAttempt(DateTimeOffset.UtcNow, @"E:\", @"E:\sources\install.wim",
                1, 19045, 26200, "Professional", null, "LegacyStateUnconfirmed", "Imported");
            var json = JsonData.Serialize(attempt);
            File.WriteAllText(file, json);
            var result = UpgradeHistory.ReadStatusFrom(folder.FullName);
            Assert.NotNull(result);
            Assert.Equal(attempt.State, result!.State);
            Assert.Equal(attempt.ImagePath, result.ImagePath);
            Assert.Equal(json, File.ReadAllText(file));
        }
        finally
        {
            File.Delete(file);
            folder.Delete();
        }
    }

    [Fact]
    public void Imported_history_does_not_claim_a_verified_upgrade_outcome()
    {
        var old = new UpgradeAttempt(DateTimeOffset.UtcNow.AddDays(-1), @"E:\", @"E:\sources\install.wim",
            1, 19045, 26200, "Professional", 0, "TargetWindowsObserved", "old success claim");
        var imported = JsonData.Deserialize<UpgradeAttempt>(UpgradeHistory.ValidateLegacyState(JsonData.Serialize(old)));
        Assert.NotNull(imported);
        Assert.Equal("LegacyStateUnconfirmed", imported!.State);
        Assert.Null(imported.ProcessExitCode);
        Assert.Null(imported.SetupFailure);
        Assert.Throws<FormatException>(() => UpgradeHistory.ValidateLegacyState(JsonData.Serialize(old with { ImageIndex = 0 })));
    }
}
