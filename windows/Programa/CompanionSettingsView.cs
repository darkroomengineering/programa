using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Programa;

/// <summary>Settings › Integrations › Mobile Access. Pair a phone with a QR code,
/// choose what it can do, and remove access. Changes take effect immediately.</summary>
internal sealed class CompanionSettingsView : StackPanel
{
    private readonly StackPanel _body = new() { Spacing = 12 };
    private DispatcherTimer? _countdown;

    internal CompanionSettingsView()
    {
        Spacing = 12;
        Children.Add(new TextBlock { Text = Localizer.Get("CompanionDetail"), TextWrapping = TextWrapping.Wrap, Opacity = 0.7 });
        Children.Add(_body);
        Children.Add(new TextBlock { Text = Localizer.Get("CompanionTasksNote"), TextWrapping = TextWrapping.Wrap, Opacity = 0.7 });
        Children.Add(new TextBlock { Text = Localizer.Get("CompanionKeepOpen"), TextWrapping = TextWrapping.Wrap, Opacity = 0.7 });
        Loaded += (_, _) => { Companion.Changed += Render; Render(); };
        Unloaded += (_, _) => { Companion.Changed -= Render; StopCountdown(); };
    }

    private void Render()
    {
        _body.Children.Clear();
        StopCountdown();
        switch (Companion.Current)
        {
            case Companion.State.Unavailable:
                _body.Children.Add(Warning("CompanionReviewStorage"));
                _body.Children.Add(Act("CompanionRetry", Companion.LoadSession));
                break;
            case Companion.State.ReviewRequired:
                RenderReview();
                break;
            case Companion.State.Stopped:
                _body.Children.Add(Act("CompanionEnable", () => _ = Companion.EnableAsync()));
                if (Companion.IsOptedIn) _body.Children.Add(Confirmed("CompanionDisable", "CompanionDisableConfirm", () => _ = Companion.DisableAsync()));
                break;
            case Companion.State.Starting:
                _body.Children.Add(Busy("CompanionStarting"));
                break;
            case Companion.State.Stopping:
                _body.Children.Add(Busy("CompanionStopping"));
                break;
            case Companion.State.Unpaired:
                _body.Children.Add(Act("CompanionPair", () => _ = Companion.PairAsync()));
                _body.Children.Add(Confirmed("CompanionDisable", "CompanionDisableConfirm", () => _ = Companion.DisableAsync()));
                break;
            case Companion.State.Preparing:
                _body.Children.Add(Busy("CompanionPreparing"));
                break;
            case Companion.State.Inviting when Companion.Code is { } code:
                RenderInvitation(code);
                break;
            case Companion.State.Paired:
                _body.Children.Add(new TextBlock
                {
                    Text = string.Format(Localizer.Get("CompanionPairedDevice"), Companion.PairedName),
                    TextWrapping = TextWrapping.Wrap, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                });
                _body.Children.Add(new StackPanel
                {
                    Spacing = 8,
                    Children =
                    {
                        Confirmed("CompanionRevoke", "CompanionRevokeConfirm", () => _ = Companion.RevokeAsync()),
                        Confirmed("CompanionDisable", "CompanionDisableConfirm", () => _ = Companion.DisableAsync()),
                    },
                });
                _body.Children.Add(Toggle("CompanionViewWorkspaces", "CompanionViewWorkspacesDetail",
                    Companion.ViewWorkspaces, on => Companion.ViewWorkspaces = on));
                _body.Children.Add(Toggle("CompanionControlWorkspaces", "CompanionControlWorkspacesDetail",
                    Companion.ControlWorkspaces, on => Companion.ControlWorkspaces = on, Companion.ViewWorkspaces));
                _body.Children.Add(Toggle("CompanionGlobalChat", "CompanionGlobalChatDetail",
                    Companion.ShareGlobalChat, on => Companion.ShareGlobalChat = on));
                _body.Children.Add(ScopePicker());
                break;
        }
        _body.Children.Add(AppLinks());
        if (Companion.Issue is { } issue)
            _body.Children.Add(new InfoBar
            {
                Severity = InfoBarSeverity.Error, IsOpen = true, IsClosable = false,
                Message = Localizer.Get(issue switch
                {
                    Companion.Problem.Start => "CompanionErrorStart",
                    Companion.Problem.Invitation => "CompanionErrorInvitation",
                    Companion.Problem.Save => "CompanionErrorSave",
                    _ => "CompanionErrorRevoke",
                }),
            });
    }

    /// <summary>After a crash or a failed save: the last saved permissions and task repositories, then
    /// Resume or Clear, as macOS's review (INC-2598).</summary>
    private void RenderReview()
    {
        var review = Companion.Review;
        _body.Children.Add(Warning("CompanionReviewPaused"));
        var permissions = Companion.SavedPermissionKeys;
        if (permissions.Count == 0) _body.Children.Add(new TextBlock { Text = Localizer.Get("CompanionReviewNone"), TextWrapping = TextWrapping.Wrap });
        foreach (var key in permissions) _body.Children.Add(new TextBlock { Text = Localizer.Get(key), TextWrapping = TextWrapping.Wrap });
        foreach (var path in Companion.SavedTaskPaths)
            _body.Children.Add(new TextBlock
            {
                Text = path, IsTextSelectionEnabled = true, TextWrapping = TextWrapping.Wrap,
                FontFamily = new FontFamily("Cascadia Mono, Consolas"),
            });
        _body.Children.Add(new StackPanel
        {
            Spacing = 8,
            Children =
            {
                Act("CompanionReviewResume", () => Companion.ReviewAccess(review, resume: true)),
                Act("CompanionReviewClear", () => Companion.ReviewAccess(review, resume: false)),
            },
        });
    }

    private static InfoBar Warning(string key) => new()
    {
        Severity = InfoBarSeverity.Warning, IsOpen = true, IsClosable = false, Message = Localizer.Get(key),
    };

    private void RenderInvitation(Companion.Invitation code)
    {
        _body.Children.Add(new TextBlock { Text = Localizer.Get("CompanionScan"), TextWrapping = TextWrapping.Wrap });
        // Dark modules on white with a quiet zone, whatever the theme, so any camera reads it.
        var qr = new Border
        {
            Background = new SolidColorBrush(Microsoft.UI.Colors.White), Padding = new Thickness(12), CornerRadius = new CornerRadius(6),
            HorizontalAlignment = HorizontalAlignment.Left,
            Child = new Viewbox { Width = 184, Height = 184, Child = QrPath(code.Width, code.Dark) },
        };
        AutomationProperties.SetAccessibilityView(qr, Microsoft.UI.Xaml.Automation.Peers.AccessibilityView.Raw);
        _body.Children.Add(qr);
        var remaining = new TextBlock { TextWrapping = TextWrapping.Wrap };
        void Tick()
        {
            var left = code.Expires - DateTimeOffset.Now;
            if (left < TimeSpan.Zero) left = TimeSpan.Zero;
            remaining.Text = string.Format(Localizer.Get("CompanionExpires"), $"{(int)left.TotalMinutes}:{left.Seconds:00}");
        }
        Tick();
        _countdown = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1) };
        _countdown.Tick += (_, _) => Tick();
        _countdown.Start();
        _body.Children.Add(remaining);
        _body.Children.Add(new StackPanel
        {
            Spacing = 8,
            Children =
            {
                Act("CompanionCopyCode", () =>
                {
                    if (code.Expires <= DateTimeOffset.Now) return;
                    var package = new Windows.ApplicationModel.DataTransfer.DataPackage();
                    package.SetText(code.Url);
                    Windows.ApplicationModel.DataTransfer.Clipboard.SetContent(package);
                }),
                Act("CompanionCancelPairing", Companion.CancelPairing),
            },
        });
    }

    /// <summary>The QR modules as one path: each row's runs of dark modules as rectangles.</summary>
    internal static Microsoft.UI.Xaml.Shapes.Path QrPath(int width, bool[] dark)
    {
        var geometry = new GeometryGroup { FillRule = FillRule.Nonzero };
        for (var row = 0; row < width; row++)
            for (var column = 0; column < width;)
            {
                if (!dark[row * width + column]) { column++; continue; }
                var start = column;
                while (column < width && dark[row * width + column]) column++;
                geometry.Children.Add(new RectangleGeometry { Rect = new Windows.Foundation.Rect(start, row, column - start, 1) });
            }
        return new Microsoft.UI.Xaml.Shapes.Path
        {
            Data = geometry, Fill = new SolidColorBrush(Microsoft.UI.Colors.Black), Width = width, Height = width, Stretch = Stretch.None,
        };
    }

    private void StopCountdown()
    {
        _countdown?.Stop();
        _countdown = null;
    }

    private static Button Act(string key, Action action)
    {
        var button = MainWindow.SettingsAction(key);
        button.Click += (_, _) => action();
        return button;
    }

    /// <summary>A destructive button that asks first, in a flyout (Settings is already the one dialog).</summary>
    private static Button Confirmed(string key, string questionKey, Action action)
    {
        var confirm = MainWindow.SettingsAction(key);
        var flyout = new Flyout
        {
            Content = new StackPanel
            {
                Spacing = 12, MaxWidth = 320,
                Children = { new TextBlock { Text = Localizer.Get(questionKey), TextWrapping = TextWrapping.Wrap }, confirm },
            },
        };
        confirm.Click += (_, _) => { flyout.Hide(); action(); };
        var button = MainWindow.SettingsAction(key);
        button.Flyout = flyout;
        return button;
    }

    private static Grid Busy(string key)
    {
        var label = new TextBlock { Text = Localizer.Get(key), TextWrapping = TextWrapping.Wrap };
        Grid.SetColumn(label, 1);
        var progress = new ProgressRing { IsActive = true, Width = 20, Height = 20 };
        AutomationProperties.SetName(progress, label.Text);
        return new Grid
        {
            ColumnSpacing = 8, ColumnDefinitions = { new() { Width = GridLength.Auto }, new() },
            Children = { progress, label },
        };
    }

    /// <summary>Get the Mobile App: where the iPhone and Android companions come from, as on macOS.</summary>
    private static StackPanel AppLinks()
    {
        var links = new StackPanel();
        foreach (var (key, url) in new[]
        {
            ("CompanionGetAppIos", "https://github.com/darkroomengineering/programa/releases/latest"),
            ("CompanionGetAppAndroidPlay", "https://play.google.com/store/apps/details?id=com.darkroom.programa.android"),
            ("CompanionGetAppAndroidApk", "https://github.com/darkroomengineering/programa/releases/latest/download/programa-android.apk"),
        })
            links.Children.Add(new HyperlinkButton { Content = Localizer.Get(key), NavigateUri = new Uri(url), MinHeight = 44, Padding = new Thickness(0) });
        return new StackPanel { Spacing = 2, Children = { new TextBlock { Text = Localizer.Get("CompanionGetApp"), TextWrapping = TextWrapping.Wrap, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold }, links } };
    }

    /// <summary>Workspace Scope: where the phone may open new workspaces. Only matters with Control Workspaces.</summary>
    private static StackPanel ScopePicker()
    {
        var device = Companion.PairedId;
        var picker = new ComboBox
        {
            Header = Localizer.Get("CompanionScope"), IsEnabled = Companion.ControlWorkspaces, HorizontalAlignment = HorizontalAlignment.Stretch,
            Items = { Localizer.Get("CompanionScopeAllowed"), Localizer.Get("CompanionScopeDeveloper") },
            SelectedIndex = Companion.Scope == WorkspaceScope.DeveloperAndOpenWorkspaces ? 1 : 0,
        };
        AutomationProperties.SetHelpText(picker, Localizer.Get("CompanionScopeDetail"));
        picker.SelectionChanged += (_, _) =>
        {
            if (device is null || device != Companion.PairedId || picker.SelectedIndex < 0) return;
            Companion.Scope = picker.SelectedIndex == 1 ? WorkspaceScope.DeveloperAndOpenWorkspaces : WorkspaceScope.AllowedFolders;
        };
        return new StackPanel
        {
            Spacing = 2,
            Children = { picker, new TextBlock { Text = Localizer.Get("CompanionScopeDetail"), TextWrapping = TextWrapping.Wrap, Opacity = 0.7 } },
        };
    }

    private static StackPanel Toggle(string key, string detailKey, bool on, Action<bool> changed, bool enabled = true)
    {
        var device = Companion.PairedId;
        var toggle = new ToggleSwitch { Header = Localizer.Get(key), IsOn = on, IsEnabled = enabled };
        AutomationProperties.SetHelpText(toggle, Localizer.Get(detailKey));
        toggle.Toggled += (_, _) =>
        {
            if (device is not null && device == Companion.PairedId) changed(toggle.IsOn);
        };
        return new StackPanel
        {
            Spacing = 2,
            Children = { toggle, new TextBlock { Text = Localizer.Get(detailKey), TextWrapping = TextWrapping.Wrap, Opacity = 0.7 } },
        };
    }
}
