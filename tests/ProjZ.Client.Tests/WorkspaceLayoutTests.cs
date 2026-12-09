using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Xml.Linq;

namespace ProjZ.Client.Tests;

[TestClass]
public sealed class WorkspaceLayoutTests
{
    [TestMethod]
    public void DeleteActionOccupiesTheFooterOfTheProfilesPane()
    {
        var document = XDocument.Load(Path.Combine(AppContext.BaseDirectory, "layout", "MainWindow.xaml"));
        XNamespace wpf = "http://schemas.microsoft.com/winfx/2006/xaml/presentation";
        XNamespace xaml = "http://schemas.microsoft.com/winfx/2006/xaml";
        var delete = document.Descendants(wpf + "Button").Single(b => (string?)b.Attribute("Click") == "DeleteProfile_Click");
        var panel = delete.Parent!;
        Assert.AreEqual("ProfilesPane", (string?)panel.Parent?.Attribute(xaml + "Name"));
        var rows = panel.Element(wpf + "Grid.RowDefinitions")!.Elements().ToArray();
        var last = rows.Length - 1;
        Assert.AreEqual(last, (int)delete.Attribute("Grid.Row")!);
        Assert.AreEqual("*", (string?)rows[last - 1].Attribute("Height"));
        Assert.AreEqual("Auto", (string?)rows[last].Attribute("Height"));
        Assert.IsTrue(delete.Descendants(wpf + "DataTrigger").Any(t =>
            (string?)t.Attribute("Binding") == "{Binding SelectedItem, ElementName=ProfilesList}" &&
            (string?)t.Attribute("Value") == "{x:Null}"));
    }

    [TestMethod]
    public void AllTabFieldsAndFilePickersHaveGuidanceAndAccessibleLabels()
    {
        var document = XDocument.Load(Path.Combine(AppContext.BaseDirectory, "layout", "MainWindow.xaml"));
        XNamespace wpf = "http://schemas.microsoft.com/winfx/2006/xaml/presentation";
        XNamespace xaml = "http://schemas.microsoft.com/winfx/2006/xaml";
        var tabs = document.Descendants(wpf + "TabItem").ToList();
        CollectionAssert.AreEqual(new[] { "Сервер", "Хранилище 1С", "GitLab", "Расписание", "Проверка и запуск" },
            tabs.Select(tab => (string?)tab.Attribute("Header")).ToArray());
        foreach (var tab in tabs)
        {
            var targets = tab.Descendants(wpf + "Label")
                .Select(label => (string?)label.Attribute("Target")).ToHashSet();
            foreach (var control in tab.Descendants())
            {
                var name = (string?)control.Attribute(xaml + "Name");
                var kind = control.Name.LocalName;
                var click = (string?)control.Attribute("Click");
                var picker = kind == "Button" && click?.StartsWith("Choose", StringComparison.Ordinal) == true;
                if (!picker && kind is not ("TextBox" or "PasswordBox" or "ComboBox" or "CheckBox")) continue;
                var location = $"{tab.Attribute("Header")?.Value} / {name ?? click}";
                Assert.IsFalse(string.IsNullOrWhiteSpace((string?)control.Attribute("ToolTip")), location);
                if (picker || kind == "CheckBox")
                    Assert.IsFalse(string.IsNullOrWhiteSpace((string?)control.Attribute("Content")), location);
                else
                    Assert.IsTrue(name is not null && targets.Contains($"{{Binding ElementName={name}}}"), location);
            }
        }
    }

    [STATestMethod]
    public void PairedFieldsStackAtNarrowWidthsAndReflowAfterAFieldIsHidden()
    {
        // A detached panel exercises WPF layout without creating a desktop window.
        var panel = new FieldGrid();
        var first = new Border { Height = 36 };
        var second = new Border { Height = 48 };
        var third = new Border { Height = 36 };
        panel.Children.Add(first);
        panel.Children.Add(second);
        panel.Children.Add(third);

        void Layout(double width)
        {
            panel.Measure(new Size(width, double.PositiveInfinity));
            panel.Arrange(new Rect(0, 0, width, panel.DesiredSize.Height));
        }

        Layout(640);
        var left = LayoutInformation.GetLayoutSlot(first);
        var right = LayoutInformation.GetLayoutSlot(second);
        Assert.AreEqual(left.Top, right.Top);
        Assert.IsGreaterThan(left.Right, right.Left);
        Assert.AreEqual(left.Width, right.Width);
        Assert.AreEqual(right.Bottom, LayoutInformation.GetLayoutSlot(third).Top);

        Layout(320);
        left = LayoutInformation.GetLayoutSlot(first);
        right = LayoutInformation.GetLayoutSlot(second);
        Assert.AreEqual(320d, left.Width);
        Assert.AreEqual(left.Left, right.Left);
        Assert.AreEqual(left.Bottom, right.Top);
        Assert.AreEqual(right.Bottom, LayoutInformation.GetLayoutSlot(third).Top);

        second.Visibility = Visibility.Collapsed;
        Layout(640);
        Assert.AreEqual(LayoutInformation.GetLayoutSlot(first).Top, LayoutInformation.GetLayoutSlot(third).Top);
        Assert.AreEqual(36d, panel.DesiredSize.Height);
    }
}
