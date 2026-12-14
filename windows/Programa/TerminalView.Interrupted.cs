using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Programa;

/// <summary>The macOS interrupted-agent banner (AgentInterruptedBanner.swift): an agent whose hooks
/// reported its session start, and whose shell shows a prompt again without the session's end, was
/// killed. A bar across the top of the terminal then offers Resume and Dismiss. While an agent is
/// present again (a hook, the screen, a process or its own report says so), the bar hides without
/// forgetting the interruption, as macOS interruptedAgentBannerState (#851).</summary>
public sealed partial class TerminalView
{
    private InfoBar? _interruptedBar;
    private readonly InterruptedBannerState _interruption = new();

    /// <summary>An agent's hooks reported its session start (agent.event session.started) and not yet its end.</summary>
    internal bool HookSessionOpen { get; set; }

    /// <summary>Raised on the UI thread when the shell shows a prompt while <see cref="HookSessionOpen"/>.</summary>
    internal event Action<TerminalView>? AgentInterrupted;

    /// <summary>The bar is showing.</summary>
    internal bool InterruptedBannerShown => _interruptedBar is { IsOpen: true };

    /// <summary>An agent runs here now: a hook or screen report, or the program's own report since the interruption.</summary>
    private bool AgentPresentSinceInterruption => HookStatus is not null || DetectedStatus is not null || (ProgramStatus is not null && _interruption.ProgramReportedSince);

    /// <summary>Opens or hides the bar to match the interruption and whether an agent is present; on every status change.</summary>
    private void UpdateInterruptedBanner()
    {
        if (_interruptedBar is { } bar) bar.IsOpen = _interruption.Visible(AgentPresentSinceInterruption);
    }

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
            // Dismiss forgets the interruption; the bar hiding for a returning agent does not.
            _interruptedBar.Closed += (_, args) => { if (args.Reason == InfoBarCloseReason.CloseButton) _interruption.Resolve(); };
            _root.Children.Add(_interruptedBar);
        }
        var bar = _interruptedBar;
        bar.Message = agentName is null ? Localizer.Get("AgentInterrupted") : string.Format(Localizer.Get("AgentInterruptedNamed"), agentName);
        var button = new Button { Content = Localizer.Get("AgentInterruptedResume"), MinHeight = 44 };
        AutomationProperties.SetName(button, agentName is null ? Localizer.Get("AgentInterruptedResumeHelp") : string.Format(Localizer.Get("AgentInterruptedResumeHelpNamed"), agentName));
        button.Click += (_, _) =>
        {
            if (!resume()) return;
            _interruption.Resolve();
            UpdateInterruptedBanner();
        };
        bar.ActionButton = button;
        AutomationProperties.SetHelpText(bar, Localizer.Get("AgentInterruptedDismissHelp"));
        _interruption.Interrupt();
        UpdateInterruptedBanner();
    }

    /// <summary>The agent's hooks started a new session: the interruption is over.</summary>
    internal void HideInterruptedBanner()
    {
        _interruption.Resolve();
        UpdateInterruptedBanner();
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

/// <summary>Whether a terminal's interrupted-agent bar shows: from the interruption until Resume, Dismiss
/// or a new hook session, and only while no agent is present there (macOS interruptedAgentBannerState).</summary>
internal sealed class InterruptedBannerState
{
    /// <summary>An interruption nobody resumed, dismissed or replaced with a new session.</summary>
    internal bool Pending { get; private set; }

    /// <summary>The program reported its own status since the interruption, so an older report left over
    /// from the agent that died does not count as its return.</summary>
    internal bool ProgramReportedSince { get; private set; }

    internal void Interrupt() => (Pending, ProgramReportedSince) = (true, false);

    internal void Resolve() => Pending = false;

    internal void NoteProgramReport() => ProgramReportedSince = true;

    internal bool Visible(bool agentPresent) => Pending && !agentPresent;
}
