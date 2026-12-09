using System.Windows;
using System.Windows.Controls;

namespace ProjZ.Client;

public sealed class AuthorFileTextBox : TextBox
{
    public AuthorFileTextBox() => AllowDrop = true;

    protected override void OnPreviewDragOver(DragEventArgs e)
    {
        e.Effects = e.Data.GetDataPresent(DataFormats.FileDrop) ? DragDropEffects.Copy : DragDropEffects.None;
        e.Handled = true;
    }

    protected override void OnPreviewDrop(DragEventArgs e)
    {
        if (e.Data.GetData(DataFormats.FileDrop) is string[] { Length: 1 } paths) Text = paths[0];
        e.Handled = true;
    }
}
