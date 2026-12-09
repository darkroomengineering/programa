import AppKit
import SwiftUI

extension CommandPaletteView {
    func rigCommandContributions() -> [CommandPaletteCommandContribution] {
        [
            CommandPaletteCommandContribution(
                commandId: "palette.bootAgentRig",
                title: { _ in String(localized: "command.bootAgentRig.title", defaultValue: "Boot Agent Rig…") },
                subtitle: { _ in String(localized: "command.bootAgentRig.subtitle", defaultValue: "Agent Rig") },
                keywords: ["rig", "agent", "team", "seats", "boot", "spawn", "claude", "codex", "agy", "multi"],
                dismissOnRun: false
            )
        ]
    }

    func registerRigHandlers(_ registry: inout CommandPaletteHandlerRegistry) {
        registry.register(commandId: "palette.bootAgentRig") {
            beginRigBootPickFlow()
        }
    }

    func beginRigBootPickFlow() {
        switcherPicker = .rigBoot
        resetCommandPaletteListState(initialQuery: "")
    }

    var rigBootEmptyStateText: String {
        String(
            localized: "commandPalette.search.rigBootEmpty",
            defaultValue: "No agent rigs match your search."
        )
    }

    func rigBootEntriesFingerprint() -> Int {
        var hasher = Hasher()
        hasher.combine("rigBoot")
        hasher.combine(programaConfigStore.configRevision)
        for key in programaConfigStore.loadedRigs.keys.sorted() {
            hasher.combine(key)
            hasher.combine(programaConfigStore.loadedRigs[key])
        }
        return hasher.finalize()
    }

    func rigBootEntries() -> [CommandPaletteCommand] {
        let currentTabManager = tabManager
        let repoRoot = resolvedRigBootDirectory(tabManager: currentTabManager)
        let configuredRigs = programaConfigStore.loadedRigs

        if configuredRigs.isEmpty {
            let presetName = ProgramaRigConfig.defaultTeamPresetName
            let presetConfig = ProgramaRigConfig.defaultTeamPreset
            let title = String(
                localized: "commandPalette.rig.defaultTeamTitle",
                defaultValue: "Team (Builder + Reviewer)"
            )
            let subtitle = String(
                localized: "commandPalette.rig.defaultTeamSubtitle",
                defaultValue: "Built-in preset · Builder (Claude) + Reviewer (Codex)"
            )
            return [
                CommandPaletteCommand(
                    id: "rigBoot.preset.team",
                    rank: 0,
                    title: title,
                    subtitle: subtitle,
                    shortcutHint: nil,
                    kindLabel: nil,
                    keywords: ["rig", "team", "builder", "reviewer", "claude", "codex", "preset"],
                    dismissOnRun: true,
                    action: {
                        ProgramaRigController.shared.bootRig(
                            name: presetName,
                            config: presetConfig,
                            repoRoot: repoRoot,
                            tabManager: currentTabManager
                        )
                    }
                )
            ]
        }

        let sortedNames = configuredRigs.keys.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }

        return sortedNames.enumerated().compactMap { index, rigName in
            guard let rigConfig = configuredRigs[rigName] else { return nil }
            let subtitle = Self.rigEntrySubtitle(for: rigConfig)
            let seatKeywords = rigConfig.seats.flatMap { seat -> [String] in
                var terms = [seat.name, seat.provider.rawValue]
                if let role = seat.role, !role.isEmpty {
                    terms.append(role)
                }
                return terms
            }
            return CommandPaletteCommand(
                id: "rigBoot." + rigName,
                rank: index,
                title: rigName,
                subtitle: subtitle,
                shortcutHint: nil,
                kindLabel: nil,
                keywords: ["rig", "agent", "boot", rigName] + seatKeywords,
                dismissOnRun: true,
                action: {
                    ProgramaRigController.shared.bootRig(
                        name: rigName,
                        config: rigConfig,
                        repoRoot: repoRoot,
                        tabManager: currentTabManager
                    )
                }
            )
        }
    }

    private func resolvedRigBootDirectory(tabManager: TabManager) -> String {
        if let dir = tabManager.selectedWorkspace?.currentDirectory
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !dir.isEmpty {
            return dir
        }
        return FileManager.default.homeDirectoryForCurrentUser.path
    }

    private static func rigEntrySubtitle(for config: ProgramaRigConfig) -> String {
        if let description = config.description?.trimmingCharacters(in: .whitespacesAndNewlines),
           !description.isEmpty {
            return description
        }
        let countText = config.seats.count == 1
            ? String(localized: "commandPalette.rig.seats.one", defaultValue: "1 seat")
            : String(
                format: String(
                    localized: "commandPalette.rig.seats.other",
                    defaultValue: "%lld seats"
                ),
                config.seats.count
            )
        let seatList = config.seats
            .map { "\($0.name) (\($0.provider.rawValue))" }
            .joined(separator: ", ")
        return "\(countText) · \(seatList)"
    }
}
