using System.Windows;
using System.Windows.Controls;

namespace ProjZ.Client;

/// <summary>Pairs related form fields when the tab has room for two columns.</summary>
public sealed class FieldGrid : Panel
{
    private const double ColumnGap = 20;
    private const double TwoColumnWidth = 440;

    protected override Size MeasureOverride(Size availableSize) => Layout(availableSize.Width, arrange: false);

    protected override Size ArrangeOverride(Size finalSize)
    {
        Layout(finalSize.Width, arrange: true);
        return finalSize;
    }

    private Size Layout(double width, bool arrange)
    {
        var paired = double.IsFinite(width) && width >= TwoColumnWidth;
        var fieldWidth = paired ? (width - ColumnGap) / 2 : width;
        double rowTop = 0, rowHeight = 0, desiredWidth = 0;
        var column = 0;
        foreach (UIElement field in InternalChildren)
        {
            if (field.Visibility == Visibility.Collapsed) continue;
            if (!arrange) field.Measure(new Size(fieldWidth, double.PositiveInfinity));
            else field.Arrange(new Rect(column * (fieldWidth + ColumnGap), rowTop, fieldWidth, field.DesiredSize.Height));
            desiredWidth = Math.Max(desiredWidth, field.DesiredSize.Width);
            rowHeight = Math.Max(rowHeight, field.DesiredSize.Height);
            if (paired && column == 0) { column = 1; continue; }
            rowTop += rowHeight;
            rowHeight = 0;
            column = 0;
        }
        return new Size(double.IsFinite(width) ? width : desiredWidth, rowTop + rowHeight);
    }
}
