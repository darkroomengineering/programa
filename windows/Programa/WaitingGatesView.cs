using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.System;
using Windows.UI.Core;

namespace Programa;

/// <summary>The Waiting for You section at the top of the notifications panel: one row per <see cref="WaitingGates"/> row,
/// hidden without any. Rows are kept and changed in place, so a gate that opens or settles elsewhere never moves the focus.
/// Each row is a Tab stop that a screen reader reads whole, before its buttons: opening the panel lands on a row, never on
/// Approve.</summary>
internal sealed partial class WaitingGatesView : StackPanel
{
    private readonly WaitingGates _gates;
    private readonly Action<ApprovalGate> _goTo;
    private readonly Action _emptied;
    private readonly StackPanel _list = new() { Spacing = 8 };
    private readonly Dictionary<Guid, GateRow> _rows = [];

    /// <param name="goTo">Goes to a gate's workspace and terminal.</param>
    /// <param name="emptied">Takes the focus when the row that had it was the last.</param>
    internal WaitingGatesView(WaitingGates gates, Action<ApprovalGate> goTo, Action emptied)
    {
        _gates = gates;
        _goTo = goTo;
        _emptied = emptied;
        Spacing = 8;
        var heading = new TextBlock { Text = Localizer.Get("WaitingGatesTitle"), Style = (Style)Application.Current.Resources["SubtitleTextBlockStyle"] };
        AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level2);
        Children.Add(heading);
        Children.Add(new ScrollViewer { Content = _list, MaxHeight = 360, IsTabStop = false });
        _gates.Attended = FocusedGate;
        _gates.Changed += Refresh;
        Refresh();
    }

    /// <summary>The panel closed.</summary>
    internal void Detach()
    {
        _gates.Changed -= Refresh;
        // Another window's panel may have opened since: it then asks for its own row.
        if (_gates.Attended == FocusedGate) _gates.PanelClosed();
    }

    private Guid? FocusedGate() => _rows.Values.FirstOrDefault(row => row.HasFocusInside)?.GateId;

    private void Refresh()
    {
        var rows = _gates.Rows();
        var kept = rows.Select(row => row.Gate.Id).ToHashSet();
        if (FocusedGate() is { } focused && !kept.Contains(focused)) MoveFocusFrom(focused, kept);
        foreach (var id in _rows.Keys.Where(id => !kept.Contains(id)).ToList())
        {
            _list.Children.Remove(_rows[id]);
            _rows.Remove(id);
        }
        for (var index = 0; index < rows.Count; index++)
        {
            if (!_rows.TryGetValue(rows[index].Gate.Id, out var row))
            {
                _rows[rows[index].Gate.Id] = row = new GateRow(rows[index].Gate, _gates, _goTo);
                _list.Children.Insert(index, row);
            }
            row.Show(rows[index]);
        }
        Visibility = rows.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    /// <summary>Before a row goes, its focus moves to the next row, else the one before it.</summary>
    private void MoveFocusFrom(Guid gone, HashSet<Guid> kept)
    {
        var rows = _list.Children.OfType<GateRow>().ToList();
        var at = rows.FindIndex(row => row.GateId == gone);
        if (rows.Skip(at + 1).Concat(rows.Take(at).Reverse()).FirstOrDefault(row => kept.Contains(row.GateId)) is { } next) next.Focus(FocusState.Programmatic);
        else _emptied();
    }

    private static Brush ThemeBrush(string key) => (Brush)Application.Current.Resources[key];

    private static string ProofWords(UltronProofVerdict verdict) => Localizer.Get(verdict switch
    {
        UltronProofVerdict.Pass => "GateProofPassed",
        UltronProofVerdict.Fail => "GateProofFailed",
        _ => "GateProofCannotTell",
    });

    private static (int Glyph, string Brush) ProofStyle(UltronProofVerdict verdict) => verdict switch
    {
        UltronProofVerdict.Pass => (0xE73E, "SystemFillColorSuccessBrush"),
        UltronProofVerdict.Fail => (0xE783, "SystemFillColorCriticalBrush"),
        _ => (0xE9CE, "SystemFillColorCautionBrush"),
    };

    /// <summary>What a notice row says, or null while the gate waits.</summary>
    private static string? NoticeWords(WaitingGateStage stage) => stage switch
    {
        WaitingGateStage.NotDelivered { Reason: var reason } => Localizer.Get(reason switch
        {
            ApprovalGateDelivery.SkippedNoSurface => "GateNotDeliveredNoTerminal",
            ApprovalGateDelivery.SkippedPrivateWorkspace => "GateNotDeliveredPrivate",
            ApprovalGateDelivery.SkippedAuthPrompt => "GateNotDeliveredSignIn",
            ApprovalGateDelivery.SkippedBusyOrNotWaiting => "GateNotDeliveredBusy",
            _ => "GateNotDeliveredFailed",
        }),
        WaitingGateStage.SettledElsewhere { State: var state } => Localizer.Get(state switch
        {
            null => "GateGone",
            ApprovalGateState.Approved => "GateAlreadyApproved",
            ApprovalGateState.ChangesRequested => "GateAlreadyChangesRequested",
            ApprovalGateState.Held => "GateAlreadyHeld",
            _ => "GateAlreadySuperseded",
        }),
        _ => null,
    };

    private sealed partial class GateRow : UserControl
    {
        private readonly ApprovalGate _gate;
        private readonly WaitingGates _gates;
        private readonly Action<ApprovalGate> _goTo;
        private readonly TextBlock _place = new() { FontSize = 12, Opacity = 0.7, TextWrapping = TextWrapping.Wrap };
        /// <summary>The buttons, the feedback box or the notice: what the row's stage needs.</summary>
        private readonly Border _stage = new() { Margin = new Thickness(0, 4, 0, 0) };
        private WaitingGateStage? _shown;
        private TextBox? _feedback;
        private TextBlock? _refusal;

        internal GateRow(ApprovalGate gate, WaitingGates gates, Action<ApprovalGate> goTo)
        {
            _gate = gate;
            _gates = gates;
            _goTo = goTo;
            IsTabStop = true;
            UseSystemFocusVisuals = true;
            var title = new TextBlock { Text = gate.Title, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, TextWrapping = TextWrapping.Wrap };
            var (glyph, brush) = ProofStyle(gate.ProofVerdict);
            var proof = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            proof.Children.Add(new FontIcon { Glyph = char.ConvertFromUtf32(glyph), FontSize = 12, Foreground = ThemeBrush(brush), VerticalAlignment = VerticalAlignment.Center });
            proof.Children.Add(new TextBlock { Text = ProofWords(gate.ProofVerdict), VerticalAlignment = VerticalAlignment.Center });
            var content = new StackPanel { Spacing = 4 };
            content.Children.Add(title);
            content.Children.Add(_place);
            content.Children.Add(Summary());
            content.Children.Add(proof);
            content.Children.Add(_stage);
            Content = new Border
            {
                Child = content,
                Padding = new Thickness(12),
                CornerRadius = new CornerRadius(4),
                BorderThickness = new Thickness(1),
                Background = ThemeBrush("CardBackgroundFillColorDefaultBrush"),
                BorderBrush = ThemeBrush("CardStrokeColorDefaultBrush"),
            };
            AutomationProperties.SetHelpText(this, gate.Summary);
        }

        internal Guid GateId => _gate.Id;

        internal bool HasFocusInside
        {
            get
            {
                if (XamlRoot is null) return false;
                for (var node = FocusManager.GetFocusedElement(XamlRoot) as DependencyObject; node is not null; node = VisualTreeHelper.GetParent(node))
                    if (ReferenceEquals(node, this)) return true;
                return false;
            }
        }

        protected override AutomationPeer OnCreateAutomationPeer() => new GateRowPeer(this);

        internal void Show(WaitingGateRow row)
        {
            var place = _gate.PrLabel is { } label ? $"{row.WorkspaceTitle} · {label}" : row.WorkspaceTitle;
            _place.Text = place;
            var name = $"{_gate.Title}, {place}, {ProofWords(_gate.ProofVerdict)}";
            AutomationProperties.SetName(this, NoticeWords(row.Stage) is { } notice ? $"{name}, {notice}" : name);
            var before = _shown;
            _shown = row.Stage;
            if (before is WaitingGateStage.Writing && row.Stage is WaitingGateStage.Writing writing) ShowRefusal(writing.Refused);
            else if (before != row.Stage) ShowStage(row.Stage, comingBack: before is WaitingGateStage.Writing);
        }

        /// <summary>Swaps what is under the gate. A person whose focus was in it goes on in what replaces it: the feedback box,
        /// Request Changes after a cancel, or the row itself, which then reads its notice.</summary>
        private void ShowStage(WaitingGateStage stage, bool comingBack)
        {
            var attended = HasFocusInside;
            // On the row itself the focus does not move, so a screen reader has to be told.
            if (attended && ReferenceEquals(FocusManager.GetFocusedElement(XamlRoot), this) && NoticeWords(stage) is { } notice)
                FrameworkElementAutomationPeer.FromElement(this)?.RaiseNotificationEvent(AutomationNotificationKind.Other, AutomationNotificationProcessing.ImportantMostRecent, notice, "gate-notice");
            // The row takes the focus first, so it is never on a control that leaves the panel.
            if (attended) Focus(FocusState.Programmatic);
            _feedback = null;
            _refusal = null;
            Control? next = null;
            _stage.Child = stage switch
            {
                WaitingGateStage.Writing writing => FeedbackForm(writing, out next),
                WaitingGateStage.Deciding => Actions(out next),
                _ => Notice(stage),
            };
            if (!attended || next is not { } control || (stage is WaitingGateStage.Deciding && !comingBack)) return;
            control.Loaded += (_, _) => control.Focus(FocusState.Programmatic);
        }

        /// <summary>The summary, three lines at first, with Show more when there is more.</summary>
        private StackPanel Summary()
        {
            var text = new TextBlock { Text = _gate.Summary, TextWrapping = TextWrapping.Wrap, TextTrimming = TextTrimming.CharacterEllipsis, MaxLines = 3 };
            var label = new TextBlock { FontSize = 12 };
            var toggle = new HyperlinkButton { Content = label, Padding = new Thickness(0), Visibility = Visibility.Collapsed };
            void Update()
            {
                var expanded = text.MaxLines == 0;
                toggle.Visibility = expanded || text.IsTextTrimmed ? Visibility.Visible : Visibility.Collapsed;
                label.Text = Localizer.Get(expanded ? "SidebarShowLess" : "SidebarShowMore");
                AutomationProperties.SetName(toggle, $"{label.Text}, {_gate.Title}");
            }
            text.IsTextTrimmedChanged += (_, _) => Update();
            toggle.Click += (_, _) =>
            {
                text.MaxLines = text.MaxLines == 0 ? 3 : 0;
                Update();
            };
            Update();
            var block = new StackPanel();
            block.Children.Add(text);
            block.Children.Add(toggle);
            return block;
        }

        private Grid Actions(out Control requestChanges)
        {
            var id = _gate.Id;
            requestChanges = Action("GateRequestChanges", () => _gates.StartWriting(id));
            return Buttons(Action("GateApprove", () => _gates.Approve(id)), (Button)requestChanges, Action("GateHold", () => _gates.Hold(id)), GoTo());
        }

        private StackPanel FeedbackForm(WaitingGateStage.Writing writing, out Control box)
        {
            var id = _gate.Id;
            // Takes any length and line breaks, so a paste arrives whole; WaitingGates.Problem says when it is too long to send.
            var feedback = new TextBox { Header = Localizer.Get("GateFeedbackLabel"), Text = writing.Draft, AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, MaxHeight = 160 };
            void Send() => _gates.RequestChanges(id, feedback.Text);
            AutomationProperties.SetName(feedback, $"{Localizer.Get("GateFeedbackLabel")} {_gate.Title}");
            feedback.TextChanged += (_, _) => ShowRefusal(_gates.KeepDraft(id, feedback.Text));
            // Enter sends, Shift+Enter breaks the line.
            feedback.PreviewKeyDown += (_, args) =>
            {
                if (args.Key != VirtualKey.Enter || InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Shift).HasFlag(CoreVirtualKeyStates.Down)) return;
                args.Handled = true;
                Send();
            };
            _refusal = new TextBlock { Visibility = Visibility.Collapsed, Foreground = ThemeBrush("SystemFillColorCriticalBrush"), TextWrapping = TextWrapping.Wrap };
            _feedback = feedback;
            ShowRefusal(writing.Refused);
            var form = new StackPanel { Spacing = 8 };
            form.Children.Add(feedback);
            form.Children.Add(_refusal);
            form.Children.Add(Buttons(Action("GateSendFeedback", Send), Action("Cancel", () => _gates.Dismiss(id))));
            box = feedback;
            return form;
        }

        /// <summary>Says why the feedback cannot be sent, back in the box, whose help text a screen reader then reads. One that
        /// is already in the box is told once, when the reason appears.</summary>
        private void ShowRefusal(FeedbackProblem? problem)
        {
            if (_feedback is null || _refusal is null) return;
            var words = problem switch
            {
                FeedbackProblem.Blank => Localizer.Get("GateFeedbackRequired"),
                FeedbackProblem.TooLong => Localizer.Get("GateFeedbackTooLong"),
                _ => "",
            };
            var isNew = words != _refusal.Text;
            _refusal.Text = words;
            _refusal.Visibility = problem is null ? Visibility.Collapsed : Visibility.Visible;
            AutomationProperties.SetHelpText(_feedback, words);
            if (problem is null || !HasFocusInside) return;
            _feedback.Focus(FocusState.Programmatic);
            if (isNew) FrameworkElementAutomationPeer.FromElement(_feedback)?.RaiseNotificationEvent(AutomationNotificationKind.Other, AutomationNotificationProcessing.ImportantMostRecent, words, "gate-feedback");
        }

        private StackPanel Notice(WaitingGateStage stage)
        {
            var notice = new StackPanel { Spacing = 8 };
            notice.Children.Add(new TextBlock { Text = NoticeWords(stage), TextWrapping = TextWrapping.Wrap });
            // Selectable, so the person can still paste it into the terminal.
            var feedback = stage is WaitingGateStage.NotDelivered undelivered ? undelivered.Feedback : (stage as WaitingGateStage.SettledElsewhere)?.Draft;
            if (!string.IsNullOrWhiteSpace(feedback))
                notice.Children.Add(new TextBlock { Text = feedback, Opacity = 0.8, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true });
            notice.Children.Add(Buttons(GoTo(), Action("GateDismiss", () => _gates.Dismiss(_gate.Id))));
            return notice;
        }

        private Button GoTo() => Action("GateGoToWorkspace", () => _goTo(_gate));

        /// <summary>A button named with its gate, so a list of buttons tells them apart; its text wraps when text is enlarged.</summary>
        private Button Action(string labelKey, Action run)
        {
            var label = Localizer.Get(labelKey);
            var button = new Button
            {
                Content = new TextBlock { Text = label, TextWrapping = TextWrapping.Wrap, TextAlignment = TextAlignment.Center },
                HorizontalAlignment = HorizontalAlignment.Stretch,
                VerticalAlignment = VerticalAlignment.Stretch,
            };
            AutomationProperties.SetName(button, $"{label}, {_gate.Title}");
            button.Click += (_, _) => run();
            return button;
        }

        /// <summary>Two buttons a line, equally wide.</summary>
        private static Grid Buttons(params Button[] buttons)
        {
            var grid = new Grid { ColumnSpacing = 8, RowSpacing = 8 };
            for (var column = 0; column < 2; column++) grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            for (var index = 0; index < buttons.Length; index++)
            {
                if (index % 2 == 0) grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
                Grid.SetRow(buttons[index], index / 2);
                Grid.SetColumn(buttons[index], index % 2);
                grid.Children.Add(buttons[index]);
            }
            return grid;
        }
    }

    private sealed partial class GateRowPeer(GateRow owner) : FrameworkElementAutomationPeer(owner)
    {
        protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.Group;
        protected override string GetClassNameCore() => nameof(GateRow);
    }
}
