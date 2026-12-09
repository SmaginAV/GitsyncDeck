using System.Text.Json;
using ProjZ.Client.Connections;
using ProjZ.Client.Protocol;

namespace ProjZ.Client.Tests;

[TestClass]
public sealed class ConnectionTests
{
    [TestMethod]
    public void PersistedConnectionHasOnlyExplicitNonsecretFields()
    {
        var directory = Path.Combine(Path.GetTempPath(), "projz-settings-" + Guid.NewGuid().ToString("N"));
        try
        {
            var store = new ConnectionSettingsStore(directory);
            var value = new ConnectionSettings("127.0.0.1", 22220, "projz", false, "", null, "tools", Guid.NewGuid());
            store.Save(value); Assert.AreEqual(value, store.Load());
            using var json = JsonDocument.Parse(File.ReadAllBytes(Path.Combine(directory, "connection.json")));
            CollectionAssert.AreEquivalent(new[] { "Host", "Port", "User", "UseKey", "KeyPath", "Fingerprint", "ToolsDirectory", "LastProfileId" },
                json.RootElement.EnumerateObject().Select(p => p.Name).ToArray());
            Assert.HasCount(1, Directory.GetFiles(directory));
        }
        finally { if (File.Exists(Path.Combine(directory, "connection.json"))) File.Delete(Path.Combine(directory, "connection.json")); if (Directory.Exists(directory)) Directory.Delete(directory); }
    }
    [TestMethod]
    public void InstallerUserAndConnectionPortCannotBecomeCommandText()
    {
        var value = new ConnectionSettings("localhost", 22, "projz;id", false, "", null, "");
        (value with { User = "projz.ssh-qa" }).Validate();
        (value with { User = "Demo.Operator" }).Validate();
        Assert.ThrowsExactly<RemoteException>(() => value.Validate());
        Assert.ThrowsExactly<RemoteException>(() => (value with { User = "projz.ssh-qa\n" }).Validate());
        Assert.ThrowsExactly<RemoteException>(() => (value with { User = "projz.ssh-qa/other" }).Validate());
        Assert.ThrowsExactly<RemoteException>(() => (value with { User = "projz", Port = 0 }).Validate());
        Assert.ThrowsExactly<RemoteException>(() => (value with { User = "projz", Fingerprint = "untrusted" }).Validate());
    }

    [TestMethod]
    [DataRow("tcp://localhost/storage", "ubuntu.example", "Etc/UTC", "Etc/UTC")]
    [DataRow("tcp://[::1]/storage", "ubuntu.example", "Asia/Yekaterinburg", "Asia/Yekaterinburg")]
    [DataRow("tcp://192.0.2.4:1542/storage", "192.0.2.4", "Etc/UTC", "Etc/UTC")]
    [DataRow("https://UBUNTU.example./storage", "ubuntu.example", "Etc/UTC", "Etc/UTC")]
    [DataRow("tcp://repo.example/storage", "ubuntu.example", "Etc/UTC", "Europe/Moscow")]
    [DataRow("tcp://localhost/storage", "ubuntu.example", null, "Europe/Moscow")]
    [DataRow("", null, null, "Europe/Moscow")]
    public void SourceTimeZoneUsesUbuntuOnlyForItsOwnSource(string endpoint, string? sshHost, string? zone, string expected)
    {
        Assert.AreEqual(expected, SourceTimeZone.Suggest(endpoint, sshHost, zone));
    }

    [TestMethod]
    public void ClientErrorReportOmitsExceptionMessages()
    {
        const string secretInMessage = "https://token@example.invalid/internal/path";
        var failure = Assert.ThrowsExactly<InvalidOperationException>(() => throw new InvalidOperationException(secretInMessage));
        var report = ClientErrorLog.Format("status-refresh", failure);
        StringAssert.Contains(report, "status-refresh");
        StringAssert.Contains(report, "InvalidOperationException");
        Assert.IsFalse(report.Contains(secretInMessage, StringComparison.Ordinal));
    }

    [TestMethod]
    public void ServerErrorsAreDistinctFromLostConnection()
    {
        Assert.IsTrue(new RemoteException("NO_CONNECTION", "safe").IsConnectivityFailure);
        Assert.IsFalse(new RemoteException("BUSY", "safe").IsConnectivityFailure);
        Assert.IsFalse(new RemoteException("EXECUTOR_NOT_READY", "safe").IsConnectivityFailure);
    }
}
