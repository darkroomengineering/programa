using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Programa;

/// <summary>The macOS interrupted-agent banner (AgentInterruptedBanner.swift): an agent whose hooks
/// reported its session start, and whose shell shows a prompt again without the session's end, was
/// killed. A bar across the top of the terminal then offers Resume and Dismiss.</summary>
public sealed partial class TerminalView
{
    private InfoBar? _interruptedBar;

    /// <summary>An agent's hooks reported its session start (agent.event session.started) and not yet its end.</summary>
    internal bool HookSessionOpen { get; set; }

    /// <summary>Raised on the UI thread when the shell shows a prompt while <see cref="HookSessionOpen"/>.</summary>
    internal event Action<TerminalView>? AgentInterrupted;

    /// <summary>The bar is showing.</summary>
    internal bool InterruptedBannerShown => _interruptedBar is { IsOpen: true };

    /// <summary>A prompt came back: an agent session still open died without its SessionEnd hook.</summary>
    private void CheckAgentInterrupted()
    {
        if (!HookSessionOpen) return;
        HookSessionOpen = false;
        // Its last report is stale now: clear it, as a clean session end would.
        ReportHookState(null, null);
        AgentInterrupted?.Invoke(this);
    }

    /// <summary>Shows the bar: "<paramref name="agentName"/> stopped unexpectedly." with Resume, which
    /// runs <paramref name="resume"/>, and Dismiss.</summary>
    internal void ShowInterruptedBanner(string? agentName, Func<bool> resume)
    {
        if (_interruptedBar is null)
        {
            _interruptedBar = new InfoBar
            {
                Severity = InfoBarSeverity.Warning,
                IsClosable = true,
                VerticalAlignment = VerticalAlignment.Top,
                HorizontalAlignment = HorizontalAlignment.Stretch,
                Margin = new Thickness(0),
            };
            _root.Children.Add(_interruptedBar);
        }
        var bar = _interruptedBar;
        bar.Message = agentName is null ? Localizer.Get("AgentInterrupted") : string.Format(Localizer.Get("AgentInterruptedNamed"), agentName);
        var button = new Button { Content = Localizer.Get("AgentInterruptedResume") };
        AutomationProperties.SetName(button, agentName is null ? Localizer.Get("AgentInterruptedResumeHelp") : string.Format(Localizer.Get("AgentInterruptedResumeHelpNamed"), agentName));
        button.Click += (_, _) => { if (resume()) bar.IsOpen = false; };
        bar.ActionButton = button;
        AutomationProperties.SetHelpText(bar, Localizer.Get("AgentInterruptedDismissHelp"));
        bar.IsOpen = true;
    }

    internal void HideInterruptedBanner()
    {
        if (_interruptedBar is { } bar) bar.IsOpen = false;
    }

    /// <summary>The brand name for a resume provider, as macOS names it, or null.</summary>
    internal static string? AgentBrand(string provider) => provider switch
    {
        "claude" or "claude-code" => "Claude",
        "codex" => "Codex",
        "opencode" => "OpenCode",
        _ => null,
    };
}
