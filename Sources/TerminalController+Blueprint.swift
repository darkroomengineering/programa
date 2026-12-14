// Git-backed workspace blueprints (INC-2658): v2 socket handlers for `blueprint.list` and
// `blueprint.launch`. Discovery, validation, launch-plan resolution, and git worktree creation
// all run off-main; `v2MainSync` is used only for the final TabManager workspace creation and
// layout lookup, matching the socket threading and non-focus-stealing policies in AGENTS.md.
import Foundation

private final class BlueprintProvisionJobBox: @unchecked Sendable {
    var job: WorktreeProvisionJob?
}

extension TerminalController {
    // MARK: - V2 Blueprint Methods

    nonisolated func v2BlueprintList(
        params: [String: Any],
        store: WorkspaceBlueprintStore = .shared
    ) -> V2CallResult {
        var resolvedRepo: String?
        if let rawRepo = v2String(params, "repo") {
            let expanded = (rawRepo as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue else {
                return .err(code: "not_found", message: "Repository directory not found: \(rawRepo)", data: nil)
            }
            resolvedRepo = GitWorktreeManager.resolveRepoRoot(from: expanded)
                ?? URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL.path
        } else if v2HasNonNullParam(params, "repo") {
            return v2InvalidParam("repo")
        }

        let result = store.discover(repoRoot: resolvedRepo)
        return .ok([
            "repo": v2OrNull(resolvedRepo),
            "blueprints": result.blueprints.map { $0.toV2Dictionary() },
            "diagnostics": result.diagnostics.map { $0.toV2Dictionary() },
        ])
    }

    nonisolated func v2BlueprintLaunch(
        params: [String: Any],
        store: WorkspaceBlueprintStore = .shared,
        layoutStore: ProgramaLayoutStore? = nil
    ) -> V2CallResult {
        guard let blueprintID = v2String(params, "id"),
              WorkspaceBlueprintStore.isValidID(blueprintID) else {
            return v2InvalidParam("id")
        }
        guard let rawRepo = v2String(params, "repo") else {
            return v2InvalidParam("repo")
        }

        let expandedRepo = (rawRepo as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expandedRepo, isDirectory: &isDir), isDir.boolValue else {
            return .err(code: "not_found", message: "Repository directory not found: \(rawRepo)", data: nil)
        }

        let gitRepoRoot = GitWorktreeManager.resolveRepoRoot(from: expandedRepo)
        let effectiveRepoRoot = gitRepoRoot
            ?? URL(fileURLWithPath: expandedRepo, isDirectory: true).standardizedFileURL.path

        let providerOverride: WorkspaceBlueprintProvider?
        if let rawProvider = v2String(params, "provider") {
            guard let parsed = WorkspaceBlueprintProvider(rawValue: rawProvider) else {
                return v2InvalidParam("provider")
            }
            providerOverride = parsed
        } else if v2HasNonNullParam(params, "provider") {
            return v2InvalidParam("provider")
        } else {
            providerOverride = nil
        }

        guard let blueprint = store.blueprint(id: blueprintID, repoRoot: effectiveRepoRoot) else {
            return .err(code: "blueprint_not_found", message: "No workspace blueprint with id '\(blueprintID)'", data: nil)
        }

        if blueprint.mode.usesWorktree, gitRepoRoot == nil {
            return .err(code: "not_a_git_repo", message: "Blueprint '\(blueprintID)' requires a git repository", data: nil)
        }

        // Preflight on main: resolve target window and storage directory before creating any git worktree.
        let preflight: (windowId: UUID?, worktreeBaseDirectory: String) = v2MainSync {
            let tabManager = self.v2ResolveTabManager(params: params)
            let windowId = tabManager.flatMap { AppDelegate.shared?.windowId(for: $0) }
            let storageDir = StorageSettings.read().directory
            return (windowId, storageDir)
        }
        guard let windowId = preflight.windowId else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }

        // Socket focus policy: blueprint.launch is non-focus-intent, so `select` stays false.
        let overrides = WorkspaceBlueprintLaunchOverrides(
            branch: v2String(params, "branch"),
            baseBranch: v2String(params, "base_branch"),
            input: v2String(params, "input"),
            title: v2String(params, "title"),
            layout: v2String(params, "layout"),
            provider: providerOverride,
            select: false
        )

        let plan: WorkspaceBlueprintLaunchPlan
        do {
            plan = try WorkspaceBlueprintLaunchPlan.resolve(
                blueprint: blueprint,
                repoRoot: effectiveRepoRoot,
                overrides: overrides,
                worktreeBaseDirectory: blueprint.mode.usesWorktree ? preflight.worktreeBaseDirectory : nil
            )
        } catch let error as WorkspaceBlueprintLaunchError {
            return .err(code: "invalid_params", message: error.description, data: nil)
        } catch {
            return .err(code: "internal_error", message: String(describing: error), data: nil)
        }

        if let layoutName = plan.layout {
            let exists = v2MainSync {
                WorkspaceBlueprintLauncher.layoutExists(layoutName, store: layoutStore ?? .shared)
            }
            if !exists {
                return .err(code: "layout_not_found", message: "No saved layout or preset named '\(layoutName)'", data: nil)
            }
        }

        var createdEntry: GitWorktreeManager.WorktreeEntry?
        var branchExisted = false
        if plan.usesWorktree, let gitRepoRoot, let branch = plan.worktreeBranch {
            switch GitWorktreeManager.create(
                repoRoot: gitRepoRoot,
                branch: branch,
                base: plan.baseBranch,
                path: plan.workingDirectory
            ) {
            case .success(let entry, let existed):
                createdEntry = entry
                branchExisted = existed
            case .branchCheckedOut(let existingPath):
                return .err(
                    code: "branch_checked_out",
                    message: "Branch '\(branch)' is already checked out at \(existingPath)",
                    data: ["existing_path": existingPath]
                )
            case .worktreePathExists:
                return .err(code: "worktree_path_exists", message: "Path already exists: \(plan.workingDirectory)", data: nil)
            case .gitCommandFailed(let message):
                return .err(code: "git_command_failed", message: message, data: nil)
            }
        }

        let provisionBox = BlueprintProvisionJobBox()
        let completion: V2CallResult = v2MainSync {
            guard let tabManager = AppDelegate.shared?.tabManagerFor(windowId: windowId) else {
                return .err(code: "unavailable", message: "TabManager not available", data: nil)
            }
            switch WorkspaceBlueprintLauncher.openWorkspace(
                plan: plan,
                worktreeEntry: createdEntry,
                branchExisted: branchExisted,
                tabManager: tabManager,
                layoutStore: layoutStore ?? .shared
            ) {
            case .success(let launched):
                provisionBox.job = launched.provisionJob
                let workspaceId = launched.workspace.id
                var payload: [String: Any] = [
                    "blueprint_id": plan.blueprintID,
                    "mode": plan.mode.rawValue,
                    "workspace_id": workspaceId.uuidString,
                    "workspace_ref": self.v2Ref(kind: .workspace, uuid: workspaceId),
                    "window_id": windowId.uuidString,
                    "window_ref": self.v2Ref(kind: .window, uuid: windowId),
                    "working_directory": createdEntry?.path ?? plan.workingDirectory,
                    "verify_command": self.v2OrNull(plan.verifyCommand),
                ]
                if let entry = createdEntry {
                    payload["worktree"] = [
                        "path": entry.path,
                        "branch": self.v2OrNull(entry.branch),
                        "repo": plan.repoRoot,
                    ]
                }
                return .ok(payload)
            case .failure(let error):
                switch error {
                case .layoutNotFound:
                    return .err(code: "layout_not_found", message: error.description, data: nil)
                case .storageFailed:
                    return .err(code: "storage_failed", message: error.description, data: nil)
                case .unavailable:
                    return .err(code: "unavailable", message: error.description, data: nil)
                default:
                    return .err(code: "invalid_params", message: error.description, data: nil)
                }
            }
        }

        if case .err(let originalCode, let originalMessage, _) = completion,
           let entry = createdEntry,
           let gitRepoRoot,
           let branch = plan.worktreeBranch {
            switch GitWorktreeManager.remove(repoRoot: gitRepoRoot, path: entry.path, force: false) {
            case .success:
                if !branchExisted {
                    GitWorktreeManager.deleteBranchIfUnused(branch, repoRoot: gitRepoRoot)
                }
            case .worktreeNotFound, .worktreeDirty, .gitCommandFailed:
                return .err(
                    code: "cleanup_failed",
                    message: "\(originalMessage). The unused worktree could not be removed.",
                    data: [
                        "original_code": originalCode,
                        "worktree_path": entry.path,
                    ]
                )
            }
            return completion
        }

        guard let job = provisionBox.job,
              case .ok(let rawPayload) = completion,
              var payload = rawPayload as? [String: Any] else {
            return completion
        }
        let phase = (v2Bool(params, "wait_for_setup") ?? false)
            ? job.wait(timeout: WorktreeSetupConfig.maxTimeoutSeconds + 60)
            : job.phase
        payload["provision"] = phase.payload
        return .ok(payload)
    }
}
