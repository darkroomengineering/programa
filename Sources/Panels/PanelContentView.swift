import SwiftUI
import Foundation
import Bonsplit

struct PanelContentView: View {
    let panel: any Panel
    let paneId: PaneID
    let isFocused: Bool
    let isSelectedInPane: Bool
    let isVisibleInUI: Bool
    let portalPriority: Int
    let isSplit: Bool
    let appearance: PanelAppearance
    let hasUnreadNotification: Bool
    let interruptedAgentState: InterruptedAgentState?
    let onInterruptedAgentAction: (AgentInterruptedBannerAction) -> Void
    let onFocus: () -> Void
    let onRequestPanelFocus: () -> Void
    let onTriggerFlash: () -> Void

    var body: some View {
        switch panel.panelType {
        case .terminal:
            if let terminalPanel = panel as? TerminalPanel {
                TerminalPanelView(
                    panel: terminalPanel,
                    paneId: paneId,
                    isFocused: isFocused,
                    isVisibleInUI: isVisibleInUI,
                    portalPriority: portalPriority,
                    isSplit: isSplit,
                    appearance: appearance,
                    hasUnreadNotification: hasUnreadNotification,
                    interruptedAgentState: interruptedAgentState,
                    onInterruptedAgentAction: onInterruptedAgentAction,
                    onFocus: onFocus,
                    onTriggerFlash: onTriggerFlash
                )
            }
        case .markdown:
            if let markdownPanel = panel as? MarkdownPanel {
                MarkdownPanelView(
                    panel: markdownPanel,
                    isFocused: isFocused,
                    isVisibleInUI: isVisibleInUI,
                    portalPriority: portalPriority,
                    onRequestPanelFocus: onRequestPanelFocus
                )
            }
        case .review:
            if let reviewPanel = panel as? ReviewPanel {
                ReviewPanelView(
                    panel: reviewPanel,
                    isFocused: isFocused,
                    isVisibleInUI: isVisibleInUI,
                    portalPriority: portalPriority,
                    onRequestPanelFocus: onRequestPanelFocus
                )
            }
        case .asset:
            if let assetPanel = panel as? AssetPanel {
                if case .model = assetPanel.format {
                    ModelPanelView(
                        panel: assetPanel,
                        isFocused: isFocused,
                        isVisibleInUI: isVisibleInUI,
                        portalPriority: portalPriority,
                        onRequestPanelFocus: onRequestPanelFocus
                    )
                } else {
                    AssetImagePanelView(
                        panel: assetPanel,
                        isVisibleInUI: isVisibleInUI,
                        onRequestPanelFocus: onRequestPanelFocus
                    )
                }
            }
        case .race:
            if let racePanel = panel as? RacePanel {
                RacePanelView(
                    panel: racePanel,
                    isFocused: isFocused,
                    isVisibleInUI: isVisibleInUI,
                    portalPriority: portalPriority,
                    onRequestPanelFocus: onRequestPanelFocus
                )
            }
        }
    }
}
