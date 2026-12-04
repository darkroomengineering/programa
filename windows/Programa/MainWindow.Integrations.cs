using Darkroom.AppLink.Windows;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;

namespace Programa;

public sealed partial class MainWindow
{
    private static StackPanel CompanionSettings()
    {
        var panel = new StackPanel { Spacing = 12 };
        var refresh = new Button { Content = Localizer.Get("CompanionRefresh") };
        var status = new TextBlock { TextWrapping = TextWrapping.Wrap };
        AutomationProperties.SetLiveSetting(status, AutomationLiveSetting.Polite);
        var rows = new StackPanel { Spacing = 12 };
        panel.Children.Add(rows);
        panel.Children.Add(status);
        panel.Children.Add(refresh);

        var checking = false;
        async Task Refresh()
        {
            if (checking) return;
            checking = true;
            rows.Children.Clear();
            status.Text = Localizer.Get("CompanionChecking");
            try
            {
                var report = await BrowseeWindowsStatus.ReadAsync();
                foreach (var peer in report.Apps)
                {
                    var name = new TextBlock { Text = peer.Title };
                    AutomationProperties.SetHeadingLevel(name, AutomationHeadingLevel.Level2);
                    rows.Children.Add(new StackPanel
                    {
                        Spacing = 2,
                        Children =
                        {
                            name,
                            new TextBlock { Text = Localizer.Get(StatusKey(peer)), TextWrapping = TextWrapping.Wrap },
                            new TextBlock { Text = Localizer.Get(AccessKey(peer)), TextWrapping = TextWrapping.Wrap },
                        },
                    });
                }
                status.Text = "";
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException or InvalidOperationException
                or TimeoutException or System.Text.Json.JsonException)
            {
                status.Text = Localizer.Get("CompanionCheckFailed");
            }
            finally { checking = false; }
        }

        panel.Loaded += async (_, _) => await Refresh();
        refresh.Click += async (_, _) => await Refresh();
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
