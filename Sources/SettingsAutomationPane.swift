import AppKit
import SwiftUI

struct SettingsAutomationPane: View {
    @AppStorage(SocketControlSettings.appStorageKey) private var socketControlMode = SocketControlSettings.defaultMode.rawValue
    @EnvironmentObject private var fileStatus: SettingsFileStatusModel
    @FocusState private var trustedDirectoriesEditorFocused: Bool
    @State private var pendingOpenAccessMode: SocketControlMode?
    @State private var socketPasswordDraft = ""
    @State private var socketPasswordStatus: PasswordStatus?
    @State private var trustedDirectoriesDraft = ProgramaDirectoryTrust.shared.allTrustedPaths.joined(separator: "\n")

    /// The outcome of the last Set, Change or Clear, shown under the password row.
    private enum PasswordStatus: Equatable {
        case done(String)
        case failed(String)
    }

    private var selectedSocketControlMode: SocketControlMode {
        SocketControlSettings.migrateMode(socketControlMode)
    }

    /// Full open access asks first; every other mode applies at once.
    private var socketModeSelection: Binding<String> {
        Binding(
            get: { selectedSocketControlMode.rawValue },
            set: { newValue in
                let mode = SocketControlSettings.migrateMode(newValue)
                if mode == .allowAll && selectedSocketControlMode != .allowAll {
                    pendingOpenAccessMode = mode
                    return
                }
                socketControlMode = mode.rawValue
                if mode != .password {
                    socketPasswordStatus = nil
                }
            }
        )
    }

    private var isConfirmingOpenAccess: Binding<Bool> {
        Binding(
            get: { pendingOpenAccessMode != nil },
            set: { if !$0 { pendingOpenAccessMode = nil } }
        )
    }

    var body: some View {
        ScrollViewReader { proxy in
            form(proxy)
        }
    }

    private func form(_ proxy: ScrollViewProxy) -> some View {
        SettingsForm {
            Section {
                Picker(selection: socketModeSelection) {
                    ForEach(SocketControlMode.uiCases) { mode in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mode.displayName)
                            Text(mode.description)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .tag(mode.rawValue)
                    }
                } label: {
                    SettingsItem.socketControlMode.label
                }
                .pickerStyle(.radioGroup)
                .accessibilityIdentifier("AutomationSocketModePicker")
                .settingsRow(.socketControlMode)

                if selectedSocketControlMode == .password {
                    passwordRows
                }
                if selectedSocketControlMode == .allowAll {
                    SettingsStatusLabel(
                        String(localized: "settings.automation.openAccessWarning", defaultValue: "Warning: Full open access makes the control socket world-readable/writable on this Mac and disables auth checks. Use only for local debugging."),
                        severity: .error
                    )
                }
            } header: {
                Text(String(localized: "settings.section.socketControl", defaultValue: "Socket Control"))
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(localized: "settings.automation.socketMode.note", defaultValue: "Controls access to the local Unix socket for programmatic control. Choose a mode that matches your threat model."))
                    Text(String(localized: "settings.automation.socketOverrides.note", defaultValue: "Overrides: PROGRAMA_SOCKET_ENABLE, PROGRAMA_SOCKET_MODE, and PROGRAMA_SOCKET_PATH (set PROGRAMA_ALLOW_SOCKET_OVERRIDE=1 for release builds)."))
                }
            }

            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(SettingsItem.trustedDirectories.title())
                            Text(SettingsItem.trustedDirectories.help())
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Button(String(localized: "settings.customCommands.addFolder", defaultValue: "Add Folder…")) {
                            addTrustedDirectory()
                        }
                        .disabled(fileStatus.trustedDirectoriesManaged)
                    }
                    TextEditor(text: $trustedDirectoriesDraft)
                        .font(.system(.body, design: .monospaced))
                        .frame(minHeight: 60, maxHeight: 120)
                        .scrollContentBackground(.hidden)
                        .padding(4)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color(nsColor: .separatorColor), lineWidth: 0.5)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 9)
                                .strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 3)
                                .padding(-3)
                                .opacity(trustedDirectoriesEditorFocused ? 1 : 0)
                                .allowsHitTesting(false)
                        )
                        .focused($trustedDirectoriesEditorFocused)
                        .accessibilityLabel(SettingsItem.trustedDirectories.title())
                        .onChange(of: trustedDirectoriesEditorFocused) { _, isFocused in
                            if isFocused {
                                // The form does not follow Tab into a text editor below the window's edge.
                                proxy.scrollTo(SettingsItem.trustedDirectories.rawValue)
                            } else {
                                saveTrustedDirectories()
                            }
                        }
                        .onDisappear {
                            if trustedDirectoriesEditorFocused { saveTrustedDirectories() }
                        }
                        .onReceive(
                            NotificationCenter.default
                                .publisher(for: ProgramaDirectoryTrust.didChangeNotification)
                                .receive(on: RunLoop.main)
                        ) { _ in
                            reseedTrustedDirectoriesDraft()
                        }
                }
                .settingsRow(.trustedDirectories)
            } header: {
                Text(String(localized: "settings.section.customCommands", defaultValue: "Custom Commands"))
            } footer: {
                Text(String(localized: "settings.customCommands.trustedDirectories.note", defaultValue: "Place a programa.json in your project root to define custom commands. Trust a directory from the confirmation dialog, or add paths here. For git repos, trusting the root covers all subdirectories."))
            }
        }
        .confirmationDialog(
            String(localized: "settings.automation.openAccess.dialog.title", defaultValue: "Enable full open access?"),
            isPresented: isConfirmingOpenAccess,
            titleVisibility: .visible
        ) {
            Button(String(localized: "settings.automation.openAccess.dialog.confirm", defaultValue: "Enable Full Open Access"), role: .destructive) {
                socketControlMode = (pendingOpenAccessMode ?? .allowAll).rawValue
                pendingOpenAccessMode = nil
            }
            Button(String(localized: "settings.automation.openAccess.dialog.cancel", defaultValue: "Cancel"), role: .cancel) {
                pendingOpenAccessMode = nil
            }
        } message: {
            Text(String(localized: "settings.automation.openAccess.dialog.message", defaultValue: "This disables ancestry and password checks and opens the socket to all local users. Only enable when you understand the risk."))
        }
    }

    @ViewBuilder
    private var passwordRows: some View {
        let hasPassword = SocketControlPasswordStore.hasConfiguredPassword()
        LabeledContent {
            HStack(spacing: 6) {
                SecureField(
                    SettingsItem.socketPassword.title(),
                    text: $socketPasswordDraft,
                    prompt: Text(String(localized: "settings.automation.socketPassword.placeholder", defaultValue: "Password"))
                )
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(width: 160)
                Button(hasPassword
                    ? String(localized: "settings.automation.socketPassword.change", defaultValue: "Change")
                    : String(localized: "settings.automation.socketPassword.set", defaultValue: "Set")
                ) {
                    saveSocketPassword()
                }
                .disabled(socketPasswordDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if hasPassword {
                    Button(String(localized: "settings.automation.socketPassword.clear", defaultValue: "Clear")) {
                        clearSocketPassword()
                    }
                }
            }
        } label: {
            SettingsItem.socketPassword.label
        }
        .settingsRow(.socketPassword)

        switch socketPasswordStatus {
        case .failed(let message):
            SettingsStatusLabel(message, severity: .error)
        case .done(let message):
            Label(message, systemImage: "checkmark.circle.fill")
                .foregroundStyle(.secondary)
        case nil:
            if !hasPassword {
                SettingsStatusLabel(
                    String(localized: "settings.automation.socketPassword.subtitleUnset", defaultValue: "No password set. All clients will be blocked until one is configured."),
                    severity: .warning
                )
            }
        }
    }

    private func saveSocketPassword() {
        let trimmed = socketPasswordDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            socketPasswordStatus = .failed(String(localized: "settings.automation.socketPassword.enterFirst", defaultValue: "Enter a password first."))
            return
        }
        do {
            try SocketControlPasswordStore.savePassword(trimmed)
            socketPasswordDraft = ""
            socketPasswordStatus = .done(String(localized: "settings.automation.socketPassword.saved", defaultValue: "Password saved."))
        } catch {
            socketPasswordStatus = .failed(String(localized: "settings.automation.socketPassword.saveFailed", defaultValue: "Failed to save password (\(error.localizedDescription))."))
        }
    }

    private func clearSocketPassword() {
        do {
            try SocketControlPasswordStore.clearPassword()
            socketPasswordDraft = ""
            socketPasswordStatus = .done(String(localized: "settings.automation.socketPassword.cleared", defaultValue: "Password cleared."))
        } catch {
            socketPasswordStatus = .failed(String(localized: "settings.automation.socketPassword.clearFailed", defaultValue: "Failed to clear password (\(error.localizedDescription))."))
        }
    }

    /// Commits the textarea when it loses focus or Settings closes, never per keystroke: each
    /// save replaces the trusted set, and a half-typed path must not stand in for a real one.
    /// `replaceAll` keeps the per-config digests of roots that stay.
    private func saveTrustedDirectories() {
        guard !fileStatus.trustedDirectoriesManaged else { return }
        let paths = trustedDirectoriesDraft
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        ProgramaDirectoryTrust.shared.replaceAll(with: paths)
    }

    /// Re-reads the trusted set into the textarea, unless the user is mid-edit in it, so trust
    /// granted from the run dialog (or settings.json) is not overwritten by a stale draft.
    private func reseedTrustedDirectoriesDraft() {
        guard !trustedDirectoriesEditorFocused else { return }
        trustedDirectoriesDraft = ProgramaDirectoryTrust.shared.allTrustedPaths.joined(separator: "\n")
    }

    private func addTrustedDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "settings.customCommands.addFolder.prompt", defaultValue: "Trust Folder")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let path = url.path
        var paths = trustedDirectoriesDraft
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if !paths.contains(path) {
            paths.append(path)
            trustedDirectoriesDraft = paths.joined(separator: "\n")
            saveTrustedDirectories()
        }
    }
}
