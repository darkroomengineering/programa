using System.Globalization;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;

namespace Programa;

/// <summary>The Provider Usage panel's Fleet section, as on macOS (Sources/SidebarQuotaFooter.swift): running boxes with
/// their slots, warm stopped boxes, the queue and the security scopes. Shown only when Fleet is set up.</summary>
public sealed partial class MainWindow
{
    private static FrameworkElement FleetSection(FleetState state)
    {
        var section = new StackPanel { Spacing = 8 };
        var header = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        var title = new TextBlock { Text = Localizer.Get("UsageFleetTitle"), FontSize = 12, FontWeight = FontWeights.SemiBold };
        AutomationProperties.SetHeadingLevel(title, Microsoft.UI.Xaml.Automation.Peers.AutomationHeadingLevel.Level2);
        header.Children.Add(title);
        if (state.Snapshot is { } summarized) header.Children.Add(Secondary(FleetStatus.SummaryText(summarized, Localizer.Get), 10, VerticalAlignment.Bottom));
        section.Children.Add(header);

        if (state.Snapshot is { } snapshot)
        {
            foreach (var box in snapshot.Boxes) section.Children.Add(FleetBoxRow(box));
            foreach (var box in snapshot.Stopped) section.Children.Add(FleetStoppedRow(box));
            if (FleetStatus.QueueText(snapshot.Queue, Localizer.Get) is { } queue)
            {
                var color = new SolidColorBrush(snapshot.Queue.Refused > 0 ? Colors.Red : Colors.Orange);
                var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
                row.Children.Add(new FontIcon { Glyph = ((char)0xE823).ToString(), FontSize = 10, Foreground = color });
                row.Children.Add(new TextBlock { Text = queue, FontSize = 10, Foreground = color, TextTrimming = TextTrimming.CharacterEllipsis });
                AutomationProperties.SetName(row, queue);
                section.Children.Add(row);
            }
            if (snapshot.Scopes.Count > 0) section.Children.Add(FleetScopesRow(snapshot.Scopes));
        }

        if (state is FleetState.Failed failed)
        {
            var line = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            line.Children.Add(new FontIcon { Glyph = ((char)0xE7BA).ToString(), FontSize = 12 });
            line.Children.Add(Secondary(Localizer.Get(failed.Error switch
            {
                FleetError.Unauthorized => "UsageFleetErrorUnauthorized",
                FleetError.Invalid => "UsageFleetErrorInvalid",
                _ => "UsageFleetErrorUnreachable",
            }), 11));
            section.Children.Add(line);
        }
        return section;
    }

    private static string FleetBoxName(string provider, string id) =>
        $"{CultureInfo.CurrentCulture.TextInfo.ToTitleCase(provider.ToLowerInvariant())} · {id}";

    /// <summary>The box, its busy slots and a bar of them (orange from 60%, red from 85%), then its rate and models.</summary>
    private static FrameworkElement FleetBoxRow(FleetSnapshot.Box box)
    {
        var name = FleetBoxName(box.Provider, box.Id);
        var slots = string.Format(CultureInfo.CurrentCulture, Localizer.Get("UsageFleetSlots"), box.BusySlots, box.Slots);
        var row = new StackPanel { Spacing = 5 };
        var top = new Grid();
        top.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        top.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        top.Children.Add(new TextBlock { Text = name, FontSize = 11, FontWeight = FontWeights.Medium, TextTrimming = TextTrimming.CharacterEllipsis });
        var count = new TextBlock { Text = slots, FontSize = 10, FontWeight = FontWeights.Medium, FontFamily = new FontFamily("Cascadia Mono, Consolas"), Margin = new Thickness(8, 0, 0, 0) };
        Grid.SetColumn(count, 1);
        top.Children.Add(count);
        row.Children.Add(top);
        row.Children.Add(new ProgressBar { Minimum = 0, Maximum = 100, Value = box.UsedPercent, Height = 4, MinHeight = 4, Foreground = UsageBarBrush(box.UsedPercent) });
        var detail = FleetStatus.BoxDetailText(box);
        if (detail is not null) row.Children.Add(Secondary(detail, 10));
        AutomationProperties.SetName(row, detail is null ? $"{name}, {slots}" : $"{name}, {slots}, {detail}");
        return row;
    }

    private static FrameworkElement FleetStoppedRow(FleetSnapshot.StoppedBox box)
    {
        var name = FleetBoxName(box.Provider, box.Id);
        var wipes = string.Format(CultureInfo.CurrentCulture, Localizer.Get("UsageFleetWarmWipesIn"), FleetStatus.DurationText(box.RemainingSeconds, Localizer.Get));
        var row = new Grid();
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var label = Secondary(name, 11);
        label.TextWrapping = TextWrapping.NoWrap;
        label.TextTrimming = TextTrimming.CharacterEllipsis;
        row.Children.Add(label);
        var state = Secondary(wipes, 10, VerticalAlignment.Center);
        state.Margin = new Thickness(8, 0, 0, 0);
        Grid.SetColumn(state, 1);
        row.Children.Add(state);
        AutomationProperties.SetName(row, $"{name}, {wipes}");
        return row;
    }

    /// <summary>A dot per scope: green when ready, orange when busy, faint with no boxes. The tooltip and the
    /// accessible name say the same in words.</summary>
    private static FrameworkElement FleetScopesRow(IReadOnlyList<FleetSnapshot.ScopeStatus> scopes)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12 };
        foreach (var scope in scopes)
        {
            var readiness = FleetStatus.ScopeReadiness(scope);
            var status = Localizer.Get(readiness switch { "ready" => "UsageFleetScopeReady", "busy" => "UsageFleetScopeBusy", _ => "UsageFleetScopeCold" });
            var item = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
            item.Children.Add(new Ellipse
            {
                Width = 6, Height = 6, VerticalAlignment = VerticalAlignment.Center,
                Fill = readiness switch
                {
                    "ready" => new SolidColorBrush(Colors.Green),
                    "busy" => new SolidColorBrush(Colors.Orange),
                    _ => (Brush)Application.Current.Resources["TextFillColorDisabledBrush"],
                },
            });
            item.Children.Add(Secondary(scope.Scope, 10, VerticalAlignment.Center));
            var name = $"{scope.Scope}, {status}";
            AutomationProperties.SetName(item, name);
            ToolTipService.SetToolTip(item, name);
            row.Children.Add(item);
        }
        return row;
    }
}
