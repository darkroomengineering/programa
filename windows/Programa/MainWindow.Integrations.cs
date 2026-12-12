using Darkroom.AppLink.Windows;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;

namespace Programa;

public sealed partial class MainWindow
{
    private static TextBlock IntegrationHeading(string key)
    {
        var title = SubHeading(key);
        title.Margin = new Thickness(0);
        AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level2);
        return title;
    }

    // Search indexes each top-level panel once, using its first label as the result title.
    private static StackPanel IntegrationSection(string key, StackPanel panel)
    {
        panel.Children.Insert(0, IntegrationHeading(key));
        return panel;
    }

    private static StackPanel CompanionSettings()
    {
        var panel = new StackPanel { Spacing = 12 };
        var refresh = new Button { Content = Localizer.Get("CompanionRefresh"), MinHeight = 44 };
        AutomationProperties.SetName(refresh, Localizer.Get("CompanionRefreshLabel"));
        var title = IntegrationHeading("SettingsDarkroomApps");
        title.VerticalAlignment = VerticalAlignment.Center;
        Grid.SetColumn(refresh, 1);
        panel.Children.Add(new Grid
        {
            ColumnSpacing = 8,
            ColumnDefinitions = { new() { Width = new GridLength(1, GridUnitType.Star) }, new() { Width = GridLength.Auto } },
            Children = { title, refresh },
        });
        var status = new TextBlock { TextWrapping = TextWrapping.Wrap };
        AutomationProperties.SetLiveSetting(status, AutomationLiveSetting.Polite);
        var rows = new StackPanel { Spacing = 12 };
        panel.Children.Add(status);
        panel.Children.Add(rows);

        void Report(string? key, bool announce)
        {
            status.Visibility = key is null ? Visibility.Collapsed : Visibility.Visible;
            status.Text = key is null ? string.Empty : Localizer.Get(key);
            if (announce && key is not null && status.IsLoaded)
                FrameworkElementAutomationPeer.CreatePeerForElement(status)?.RaiseAutomationEvent(AutomationEvents.LiveRegionChanged);
        }

        async Task Refresh(bool manual)
        {
            if (!refresh.IsEnabled) return;
            refresh.IsEnabled = false;
            rows.Children.Clear();
            Report("CompanionChecking", announce: false);
            try
            {
                var access = new CompanionAccess();
                var report = await BrowseeWindowsStatus.ReadAsync(access);
                if (!panel.IsLoaded) return;
                foreach (var peer in report.Apps)
                {
                    var name = new TextBlock { Text = peer.Title, TextWrapping = TextWrapping.Wrap };
                    AutomationProperties.SetHeadingLevel(name, AutomationHeadingLevel.Level3);
                    var row = new StackPanel { Spacing = 2, Children = { name } };
                    row.Children.Add(new TextBlock { Text = Localizer.Get(StatusKey(peer)), TextWrapping = TextWrapping.Wrap });
                    if (peer.Present && peer.Verified)
                        row.Children.Add(new TextBlock { Text = Localizer.Get(AccessKey(peer)), TextWrapping = TextWrapping.Wrap });
                    if (access.Manage(peer) is { } manage)
                    {
                        var button = new Button { Content = Localizer.Get("CompanionManageAccess"), MinHeight = 44 };
                        AutomationProperties.SetName(button, string.Format(Localizer.Get("CompanionManageAccessLabel"), peer.Title));
                        button.Click += async (_, _) =>
                        {
                            if (!button.IsEnabled || !button.IsLoaded) return;
                            button.IsEnabled = false;
                            using var request = new CancellationTokenSource();
                            void Cancel(object sender, RoutedEventArgs args) => request.Cancel();
                            button.Unloaded += Cancel;
                            try
                            {
                                var opened = await Task.Run(() => manage(request.Token));
                                if (!button.IsLoaded || request.IsCancellationRequested) return;
                                if (opened) button.IsEnabled = true;
                                else Report("CompanionManageFailed", announce: true);
                            }
                            finally { button.Unloaded -= Cancel; }
                        };
                        row.Children.Add(button);
                    }
                    if (SettingsCatalog.Website(peer) is { } site)
                    {
                        var website = new HyperlinkButton { Content = Localizer.Get("CompanionWebsite"), NavigateUri = site, MinHeight = 44, Padding = new Thickness(0) };
                        AutomationProperties.SetName(website, string.Format(Localizer.Get("CompanionWebsiteLabel"), peer.Title));
                        row.Children.Add(website);
                    }
                    rows.Children.Add(row);
                }
                Report(manual ? "CompanionRefreshed" : null, announce: manual);
            }
            catch (Exception error) when (error is IOException or InvalidDataException or UnauthorizedAccessException or InvalidOperationException
                or TimeoutException or System.Text.Json.JsonException
                or System.ComponentModel.Win32Exception or System.Security.SecurityException)
            {
                if (!panel.IsLoaded) return;
                rows.Children.Clear();
                Report("CompanionCheckFailed", announce: manual);
            }
            finally { refresh.IsEnabled = true; }
        }

        panel.Loaded += async (_, _) => await Refresh(manual: false);
        refresh.Click += async (_, _) => await Refresh(manual: true);
        return panel;
    }

    private static string StatusKey(CompanionDiscovery.Peer peer) => peer.State switch
    {
        "not_installed" => "CompanionNotFound",
        "identity_unverified" => "CompanionIdentityUnverified",
        "not_running" => "CompanionClosed",
        "ready" or "disabled" => "CompanionRunning",
        _ => peer.Running == true ? "CompanionUnavailable" : "CompanionRunningUnknown",
    };
    private static string AccessKey(CompanionDiscovery.Peer peer) => peer.Access switch
    {
        "enabled" => "CompanionBrowseeOutsideAccessEnabled",
        "disabled" => "CompanionBrowseeOutsideAccessDisabled",
        _ => "CompanionAccessUnknown",
    };

}
