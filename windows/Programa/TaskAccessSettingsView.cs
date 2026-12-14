using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Programa;

/// <summary>Settings › Task Access, as macOS's: the repositories Ultra may start tasks in. Add takes a folder inside
/// a Git checkout and grants its top folder; Remove takes one away. Both act at once, not on Save.</summary>
internal sealed class TaskAccessSettingsView : StackPanel
{
    private readonly Func<nint> _window;
    private readonly StackPanel _rows = new() { Spacing = 8 };
    private readonly InfoBar _problem = new() { Severity = InfoBarSeverity.Error, IsClosable = true };

    internal TaskAccessSettingsView(Func<nint> window)
    {
        _window = window;
        Spacing = 12;
        Children.Add(new TextBlock { Text = Localizer.Get("TaskAccessDetail"), TextWrapping = TextWrapping.Wrap, Opacity = 0.7 });
        Children.Add(_rows);
        var add = new Button { Content = Localizer.Get("TaskAccessAdd"), MinHeight = 44 };
        add.Click += (_, _) => _ = AddAsync(add);
        Children.Add(add);
        Children.Add(_problem);
        Loaded += (_, _) => { TaskAccess.Shared.Changed += Render; Render(); };
        Unloaded += (_, _) => TaskAccess.Shared.Changed -= Render;
    }

    private void Render()
    {
        _rows.Children.Clear();
        var repositories = TaskAccess.Shared.Repositories;
        if (repositories.Count == 0) _rows.Children.Add(new TextBlock { Text = Localizer.Get("TaskAccessEmpty"), TextWrapping = TextWrapping.Wrap });
        foreach (var repository in repositories)
        {
            var remove = new Button { Content = Localizer.Get("TaskAccessRemove"), MinHeight = 44, VerticalAlignment = VerticalAlignment.Center };
            AutomationProperties.SetName(remove, string.Format(Localizer.Get("TaskAccessRemoveNamed"), repository.Name));
            var id = repository.Id;
            remove.Click += (_, _) => TaskAccess.Shared.Remove(id);
            var text = new StackPanel
            {
                Spacing = 2,
                Children =
                {
                    new TextBlock { Text = repository.Name, TextWrapping = TextWrapping.Wrap, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold },
                    new TextBlock { Text = repository.Checkout, FontSize = 12, Opacity = 0.7, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true },
                },
            };
            if (repository.GrantedByUltra) text.Children.Add(new TextBlock { Text = Localizer.Get("TaskAccessAddedByUltra"), TextWrapping = TextWrapping.Wrap, FontSize = 12 });
            var row = new Grid { ColumnSpacing = 12, ColumnDefinitions = { new() { Width = new GridLength(1, GridUnitType.Star) }, new() { Width = GridLength.Auto } } };
            Grid.SetColumn(remove, 1);
            row.Children.Add(text);
            row.Children.Add(remove);
            _rows.Children.Add(new Border
            {
                Child = row, Padding = new Thickness(12, 8, 12, 8), CornerRadius = new CornerRadius(6),
                Background = (Brush)Application.Current.Resources["CardBackgroundFillColorDefaultBrush"],
            });
        }
    }

    private async Task AddAsync(Button add)
    {
        _problem.IsOpen = false;
        var picker = new Windows.Storage.Pickers.FolderPicker { SuggestedStartLocation = Windows.Storage.Pickers.PickerLocationId.ComputerFolder };
        picker.FileTypeFilter.Add("*");
        WinRT.Interop.InitializeWithWindow.Initialize(picker, _window());
        if (await picker.PickSingleFolderAsync() is not { } folder) return;
        add.IsEnabled = false;
        var top = await Task.Run(() => MainWindow.GlobalTasks.Shared.TopLevel(folder.Path));
        add.IsEnabled = true;
        if (top is null) { Show("TaskAccessNotGit"); return; }
        var (_, refused) = TaskAccess.Shared.Grant(top, byUltra: false);
        if (refused is { } refusal) Show(refusal == TaskGrantRefusal.Full ? "TaskAccessFull" : "TaskAccessInvalid");
    }

    private void Show(string key)
    {
        _problem.Message = key == "TaskAccessFull" ? string.Format(Localizer.Get(key), TaskAccess.MaximumRepositories) : Localizer.Get(key);
        _problem.IsOpen = true;
    }
}
