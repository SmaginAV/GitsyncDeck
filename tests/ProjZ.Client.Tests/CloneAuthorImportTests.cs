using System.Windows;
using System.Windows.Controls;
using System.Windows.Threading;
using ProjZ.Client.Connections;
using ProjZ.Client.Protocol;

namespace ProjZ.Client.Tests;

[TestClass]
public sealed class CloneAuthorImportTests
{
    [STATestMethod]
    public void InvalidImportCanBeCorrectedBeforeSubmittingTheNewProfile()
    {
        var source = new ProfileConfiguration(Guid.NewGuid(), "Demo", "demo",
            new("tcp://example.invalid/old", "old", "8.3", "source"),
            new("https://example.invalid/demo.git", "main", "git"), "UTC", new(false, 10, "minutes"));
        CloneProfileParameters? submitted = null;
        var window = new CloneProfileWindow(source, (values, _) =>
        {
            submitted = values;
            // End at the server boundary without creating a real profile or showing a modal window.
            return Task.FromException<ProfileSnapshot>(new RemoteException("TEST", "Test response"));
        }, CancellationToken.None);
        var path = Path.Combine(Path.GetTempPath(), $"{Guid.NewGuid():N}.json");
        try
        {
            window.ProfileName.Text = "New profile";
            window.StorageName.Text = "new";
            window.StorageUser.Text = "demo";
            window.BranchName.Text = "new-branch";
            File.WriteAllText(path, "{");
            window.AuthorsFileBox.Text = path;
            Click(window, "Импортировать авторов");
            StringAssert.Contains(window.Status.Text, "Строка JSON");
            Assert.AreEqual(path, window.AuthorsFileBox.Text);
            Assert.AreEqual("New profile", window.ProfileName.Text);
            Assert.IsNull(submitted);

            Click(window, "Создать профиль");
            Assert.IsNull(submitted);
            File.WriteAllText(path, """{"Test":{"email":"test@example.invalid"}}""");
            Click(window, "Импортировать авторов");
            Assert.AreEqual("Авторов в таблице: 1", window.AuthorCount.Text);
            Assert.IsEmpty(window.AuthorsFileBox.Text);
            Click(window, "Создать профиль");
            Assert.AreEqual("test@example.invalid", submitted?.Authors["Test"].Email);

            submitted = null;
            File.Delete(path);
            window.AuthorsFileBox.Text = path;
            Click(window, "Создать профиль");
            StringAssert.Contains(window.Status.Text, "Не удалось открыть файл");
            Assert.IsNull(submitted);
            File.WriteAllText(path, """{"Другой":{"name":"Тест"}}""");
            Click(window, "Создать профиль");
            Assert.AreEqual(1, submitted?.Authors.Count);
            Assert.AreEqual("Тест", submitted?.Authors["Другой"].Name);
        }
        finally
        {
            File.Delete(path);
            window.Close();
        }
    }

    private static void Click(Window window, string caption)
    {
        var button = FindButton(window, caption) ?? throw new AssertFailedException(caption);
        window.Dispatcher.Invoke(() => button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent)), DispatcherPriority.Normal);
        var deadline = System.Diagnostics.Stopwatch.StartNew();
        while (!window.IsEnabled && deadline.Elapsed < TimeSpan.FromSeconds(5))
            window.Dispatcher.Invoke(() => { }, DispatcherPriority.Background);
        Assert.IsTrue(window.IsEnabled, caption);
    }

    private static Button? FindButton(DependencyObject parent, string caption)
    {
        if (parent is Button button && Equals(button.Content, caption)) return button;
        return LogicalTreeHelper.GetChildren(parent).OfType<DependencyObject>()
            .Select(child => FindButton(child, caption)).FirstOrDefault(match => match is not null);
    }
}
