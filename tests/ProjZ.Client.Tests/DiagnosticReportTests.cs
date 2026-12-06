using System.Text;
using System.Text.Json;
using ProjZ.Client.Protocol;

namespace ProjZ.Client.Tests;

[TestClass]
public sealed class DiagnosticReportTests
{
    [TestMethod]
    public async Task SavesReportDirectlyToDiagnosticsDirectory()
    {
        var temporary = Directory.CreateTempSubdirectory("projz-diagnostic-test-");
        var directory = Path.Combine(temporary.FullName, "diagnostics");
        string? file = null;
        try
        {
            var report = DiagnosticReport.Create("DISCONNECTED", null, null, null, null);
            var name = await DiagnosticReport.SaveAsync(directory, report, CancellationToken.None);
            file = Path.Combine(directory, name);
            CollectionAssert.AreEqual(report, await File.ReadAllBytesAsync(file));
        }
        finally
        {
            if (file is not null) File.Delete(file);
            if (Directory.Exists(directory)) Directory.Delete(directory);
            temporary.Delete();
        }
    }

    [TestMethod]
    [DataRow("GIT_AUTH")]
    [DataRow("GIT_HOOK_DECLINED")]
    [DataRow("GIT_COMMITTER_EMAIL")]
    public void ReportUsesOnlyAllowedFieldsAndKnownCodes(string gitError)
    {
        var id = Guid.NewGuid();
        var doctor = new DoctorResult("0.4.1", 2, true, true, "git version 2.43.0", new(true, true),
            "internal-host", false, "2.2.0", "unexpected-user");
        var state = new ProfileState(true, 9, 7, "exported-sha", "published-sha", id, "raw-secret");
        var operation = new RunOperation(id, "failed", "internal-caller", "awaitingPublication", null, null,
            gitError, @"https://login:password@git.internal /srv/private/source-file.xml TEST_SOURCE_TEXT TEST_HISTORY_COMMENT");
        var report = DiagnosticReport.Create("SSH_AUTH", doctor,
            new(id, "source", "UNKNOWN_SECRET_CODE", null, null, "raw-value"),
            new(id, "git", "OK", null, true, "denied"), new(id, state, operation), "OK", new(id, 4, 12, 800),
            PlatformStartDiagnostic.FromMessage("TEST_PRIVATE_1C_LOG [1cv8 exit=1 result=-12]"),
            PlatformStartDiagnostic.FromMessage("Ошибка запуска [1cv8 exit=255 display=headless output=empty]"));
        using var json = JsonDocument.Parse(report);
        var root = json.RootElement;
        Assert.AreEqual("SSH_AUTH", root.GetProperty("ssh").GetString());
        Assert.AreEqual("CHECK_FAILED", root.GetProperty("source").GetProperty("code").GetString());
        Assert.AreEqual(-12L, root.GetProperty("source").GetProperty("platformStart").GetProperty("CreateResult").GetInt64());
        Assert.AreEqual("denied", root.GetProperty("git").GetProperty("writeAccess").GetString());
        Assert.AreEqual(gitError, root.GetProperty("operation").GetProperty("error").GetString());
        Assert.AreEqual("2.43.0", root.GetProperty("ubuntu").GetProperty("git").GetString());
        Assert.AreEqual(12, root.GetProperty("trial").GetProperty("files").GetInt32());
        var trialStart = root.GetProperty("trial").GetProperty("platformStart");
        Assert.AreEqual(255, trialStart.GetProperty("ExitCode").GetInt32());
        Assert.AreEqual("headless", trialStart.GetProperty("Display").GetString());
        Assert.IsFalse(trialStart.GetProperty("HasOutput").GetBoolean());
        var serialized = Encoding.UTF8.GetString(report);
        foreach (var sentinel in new[] { "internal-host", "internal-caller", "unexpected-user", "raw-secret", "raw-value",
                     "UNKNOWN_SECRET_CODE", "password", "git.internal", "/srv/private/", "TEST_SOURCE_TEXT", "TEST_HISTORY_COMMENT",
                     "exported-sha", "published-sha", "TEST_PRIVATE_1C_LOG", id.ToString() })
            Assert.IsFalse(serialized.Contains(sentinel, StringComparison.Ordinal));
    }
}
