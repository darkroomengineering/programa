# Read a finding in Programa

Open the source terminal’s Review panel and expand **Review history**. Choose the author of the changes. Programa asks the installed Engine for a snapshot in that panel’s Git root. It uses the branch base for a branch review and the worktree for an uncommitted review. Selecting a finding asks Engine for its evidence references and decisions, and shows them below that finding while the list stays in place, so keyboard focus stays on the finding you chose. A finding whose evidence no longer matches the review says so below it, and screen readers read it by its id and that message instead of its earlier decision. The review panel never sends terminal input or makes an approval decision.

History is local to a repository that already allows Engine review reuse. A private workspace, a missing installation, an unreadable record or withdrawn permission makes history unavailable. The panel does not enable review reuse. Engine must support `findings` and `findings --detail`. Close the section to discard its view of the history. After changing the source or restoring a workspace, refresh Review and select the author again.

The summary is a snapshot. Only the selected finding can show detailed evidence. A different project, revision, patch or finding invalidates that selection. The source excerpt requires a committed observation on the exact revision and patch in the current review. Local edits and earlier revisions show the recorded location without an excerpt. Unavailable source, truncated history or old decisions cannot establish readiness. The pull request and CI checks remain separate.

On Windows the reader uses Git for Windows in Program Files and Bun in the current user's `.bun/bin` folder. It declines to compute a worktree diff when the repository specifies its own Git filters or LFS extensions.

## Synthetic walkthrough for Mac and Windows

Use the macOS unit scheme and Windows test project in CI. Use a disposable tagged build for each visual check. Keep all data synthetic. Do not run the app’s unit host against a personal profile.

1. Start with two separate fixture repositories, each containing a tracked `src/example.swift` with at least 24 numbered lines. Use Engine fixtures with an existing public-history opt-in and a committed branch change. Open a source terminal and a branch review for each repository.
2. In the first fixture, record a disputed critical finding at line 14 and another finding at line 22. Use Engine’s local `record` command with synthetic references. Choose the matching author in Review history. Confirm the two controls have distinct labels and that the blocker names the need for independent review.
3. With the keyboard, select the first finding. Check the recorded reviewer, decision, committed revision and excerpt around line 14. Verify that the terminal draft and pull request controls are unchanged.
4. Switch to the second workspace, then restore both. Read the second history. The first repository’s evidence must remain absent despite the matching filename. Reopen the original review to inspect its history again.
5. Change the first fixture’s patch before selecting the second finding. Expect a prompt to reload rather than stale evidence. Record the fix and its independent verification on the new revision. Refresh and confirm the decision and earlier evidence are both available. Check VoiceOver on Mac and Narrator on Windows.
6. Capture the disputed, unavailable and verified states separately on both platforms. Record the build, platform and any missing observations with the results.
