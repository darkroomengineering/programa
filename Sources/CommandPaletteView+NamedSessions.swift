import AppKit
import SwiftUI

extension CommandPaletteView {
    func namedSessionCommandContributions() -> [CommandPaletteCommandContribution] {
        let subtitle = String(localized: "command.namedSession.subtitle", defaultValue: "Named Session")
        return [
            CommandPaletteCommandContribution(
                commandId: "palette.saveNamedSession",
                title: { _ in String(localized: "command.saveNamedSession.title", defaultValue: "Save Named Session…") },
                subtitle: { _ in subtitle },
                keywords: ["session", "save", "named", "snapshot", "resurrect", "workspaces"],
                dismissOnRun: false,
                when: { $0.bool(CommandPaletteContextKeys.hasWorkspace) }
            ),
            CommandPaletteCommandContribution(
                commandId: "palette.restoreNamedSession",
                title: { _ in String(localized: "command.restoreNamedSession.title", defaultValue: "Restore Named Session…") },
                subtitle: { _ in subtitle },
                keywords: ["session", "restore", "named", "load", "resurrect", "workspaces"],
                dismissOnRun: false
            ),
            CommandPaletteCommandContribution(
                commandId: "palette.deleteNamedSession",
                title: { _ in String(localized: "command.deleteNamedSession.title", defaultValue: "Delete Named Session…") },
                subtitle: { _ in subtitle },
                keywords: ["session", "delete", "remove", "named", "snapshot"],
                dismissOnRun: false
            )
        ]
    }

    func registerNamedSessionHandlers(_ registry: inout CommandPaletteHandlerRegistry) {
        registry.register(commandId: "palette.saveNamedSession") {
            guard !tabManager.tabs.isEmpty else {
                NSSound.beep()
                return
            }
            beginNamedSessionSaveFlow()
        }
        registry.register(commandId: "palette.restoreNamedSession") {
            beginNamedSessionRestorePickFlow()
        }
        registry.register(commandId: "palette.deleteNamedSession") {
            beginNamedSessionDeletePickFlow()
        }
    }

    func beginNamedSessionSaveFlow() {
        startRenameFlow(CommandPaletteRenameTarget(kind: .namedSessionSave, currentName: ""))
    }

    func beginNamedSessionRestorePickFlow() {
        switcherPicker = .namedSessionRestore
        resetCommandPaletteListState(initialQuery: "")
    }

    func beginNamedSessionDeletePickFlow() {
        switcherPicker = .namedSessionDelete
        resetCommandPaletteListState(initialQuery: "")
    }

    var namedSessionPickerEmptyStateText: String {
        if namedSessionStore.summaries.isEmpty {
            return String(
                localized: "commandPalette.search.namedSessionNone",
                defaultValue: "No named sessions saved yet."
            )
        }
        return String(
            localized: "commandPalette.search.namedSessionEmpty",
            defaultValue: "No named sessions match your search."
        )
    }

    func namedSessionEntriesFingerprint(kind: String) -> Int {
        var hasher = Hasher()
        hasher.combine(kind)
        hasher.combine(namedSessionStore.summaries)
        return hasher.finalize()
    }

    func namedSessionRestoreEntries() -> [CommandPaletteCommand] {
        let store = namedSessionStore
        let currentTabManager = tabManager
        let currentSidebarState = sidebarState
        return store.summaries.enumerated().map { index, summary in
            let name = summary.name
            let subtitle = Self.namedSessionSummarySubtitle(summary)
            return CommandPaletteCommand(
                id: "namedSessionRestore." + name,
                rank: index,
                title: name,
                subtitle: subtitle,
                shortcutHint: nil,
                kindLabel: nil,
                keywords: ["session", "restore", "named", name],
                dismissOnRun: true,
                action: {
                    Self.promptRestoreNamedSession(
                        named: name,
                        store: store,
                        currentTabManager: currentTabManager,
                        currentSidebarState: currentSidebarState
                    )
                }
            )
        }
    }

    func namedSessionDeleteEntries() -> [CommandPaletteCommand] {
        let store = namedSessionStore
        return store.summaries.enumerated().map { index, summary in
            let name = summary.name
            let subtitle = Self.namedSessionSummarySubtitle(summary)
            return CommandPaletteCommand(
                id: "namedSessionDelete." + name,
                rank: index,
                title: name,
                subtitle: subtitle,
                shortcutHint: nil,
                kindLabel: nil,
                keywords: ["session", "delete", "remove", "named", name],
                dismissOnRun: true,
                action: {
                    Self.confirmDeleteNamedSession(named: name, store: store)
                }
            )
        }
    }

    func applyNamedSessionSaveFlow(proposedName name: String) {
        guard NamedWorkspaceSessionStore.isValidName(name) else {
            NSSound.beep()
            return
        }
        dismissCommandPalette()
        let windowSnapshot = NamedWorkspaceSessionStore.captureWindowSnapshot(
            tabManager: tabManager,
            sidebarState: sidebarState,
            window: observedWindow
        )
        Self.saveNamedSession(windowSnapshot, name: name, store: namedSessionStore)
    }

    private static func namedSessionSummarySubtitle(_ summary: NamedWorkspaceSessionSummary) -> String {
        let countText = summary.workspaceCount == 1
            ? String(localized: "commandPalette.namedSession.workspaces.one", defaultValue: "1 workspace")
            : String(
                format: String(
                    localized: "commandPalette.namedSession.workspaces.other",
                    defaultValue: "%lld workspaces"
                ),
                summary.workspaceCount
            )
        let savedText = summary.savedAt.formatted(date: .abbreviated, time: .shortened)
        return "\(countText) · \(savedText)"
    }

    private static func saveNamedSession(
        _ windowSnapshot: SessionWindowSnapshot,
        name: String,
        store: NamedWorkspaceSessionStore
    ) {
        let saveFailedTitle = String(
            localized: "namedSession.saveFailed.title",
            defaultValue: "Named Session Not Saved"
        )
        do {
            try store.save(name: name, window: windowSnapshot, force: false)
        } catch NamedWorkspaceSessionStoreError.alreadyExists {
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = String(
                    localized: "namedSession.replace.title",
                    defaultValue: "Replace named session “\(name)”?"
                )
                alert.informativeText = String(
                    localized: "namedSession.replace.message",
                    defaultValue: "A named session with this name already exists. Replacing it overwrites the saved snapshot."
                )
                alert.addButton(withTitle: String(localized: "namedSession.replace.confirm", defaultValue: "Replace"))
                alert.addButton(withTitle: String(localized: "common.cancel", defaultValue: "Cancel"))
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                do {
                    try store.save(name: name, window: windowSnapshot, force: true)
                } catch {
                    showLayoutAlert(title: saveFailedTitle, message: error.localizedDescription)
                }
            }
        } catch {
            showLayoutAlert(title: saveFailedTitle, message: error.localizedDescription)
        }
    }

    private static func promptRestoreNamedSession(
        named name: String,
        store: NamedWorkspaceSessionStore,
        currentTabManager: TabManager,
        currentSidebarState: SidebarState
    ) {
        DispatchQueue.main.async {
            guard let session = store.load(name: name) else {
                showLayoutAlert(
                    title: String(
                        localized: "namedSession.restoreFailed.title",
                        defaultValue: "Named Session Can't Be Restored"
                    ),
                    message: String(
                        localized: "namedSession.restoreFailed.unreadable",
                        defaultValue: "The named session “\(name)” could not be read. It may have been deleted or damaged."
                    )
                )
                return
            }

            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = String(
                localized: "namedSession.restoreTarget.title",
                defaultValue: "Restore “\(name)”"
            )
            alert.informativeText = String(
                localized: "namedSession.restoreTarget.message",
                defaultValue: "Choose whether to open this session in a new window or replace the workspaces in the current window."
            )
            alert.addButton(withTitle: String(
                localized: "namedSession.restoreTarget.newWindow",
                defaultValue: "New Window"
            ))
            alert.addButton(withTitle: String(
                localized: "namedSession.restoreTarget.currentWindow",
                defaultValue: "Current Window"
            ))
            alert.addButton(withTitle: String(localized: "common.cancel", defaultValue: "Cancel"))

            switch alert.runModal() {
            case .alertFirstButtonReturn:
                _ = AppDelegate.shared?.createMainWindow(sessionWindowSnapshot: session.window)
            case .alertSecondButtonReturn:
                currentTabManager.restoreSessionSnapshot(session.window.tabManager)
                currentSidebarState.isVisible = session.window.sidebar.isVisible
            default:
                break
            }
        }
    }

    private static func confirmDeleteNamedSession(named name: String, store: NamedWorkspaceSessionStore) {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(
                localized: "namedSession.delete.title",
                defaultValue: "Delete named session “\(name)”?"
            )
            alert.informativeText = String(
                localized: "namedSession.delete.message",
                defaultValue: "This deletes \(name).json from Application Support. You can't undo this."
            )
            alert.addButton(withTitle: String(localized: "namedSession.delete.confirm", defaultValue: "Delete"))
            alert.addButton(withTitle: String(localized: "common.cancel", defaultValue: "Cancel"))
            alert.buttons.first?.hasDestructiveAction = true
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            do {
                try store.remove(name: name)
            } catch NamedWorkspaceSessionStoreError.notFound {
                // Already removed.
            } catch {
                showLayoutAlert(
                    title: String(
                        localized: "namedSession.deleteFailed.title",
                        defaultValue: "Named Session Not Deleted"
                    ),
                    message: error.localizedDescription
                )
            }
        }
    }
}
