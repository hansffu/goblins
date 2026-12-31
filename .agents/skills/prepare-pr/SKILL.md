---
name: prepare-pr
description: Prepare, open or update a pull request for hansffu/goblins and decide whether it marks a pre-1.0 minor release. Use also for a local merge into master.
---

# Prepare a Goblins pull request

Read [AGENTS.md](../../../AGENTS.md) for review, commits and testing. Check the current branch, working tree and remote. Compare the entire branch with the current target using `git log --oneline origin/master..HEAD` and `git diff --stat origin/master...HEAD`, then read the relevant diff. Substitute the actual target for a stacked PR.

## Decide whether this is a milestone

- Default to a patch on master, including fixes, incremental features, documentation and breaking changes before 1.0. Leave off `release:minor` (for example, v0.1.12 → v0.1.13).
- Reserve `release:minor` for a deliberate milestone (v0.1.12 → v0.2.0). A good candidate completes a named capability users can adopt, such as the first end-to-end secrets workflow. Adding one more secrets command normally gets a patch.
- If a milestone looks plausible but the maintainer hasn't chosen it, recommend it with a reason and ask before marking it. Respect an existing explicit choice. Describe breaking changes and migration steps regardless of the bump. Moving to 1.0 requires a separate decision.

## Open or update the PR

1. Use a topic branch. Follow the repository's review and feature test requirements. Summarize what changed, why, how to verify it, test results and pending checks, and the release recommendation. Give the PR a title suitable for generated release notes.
2. When authorized to open a PR, push the topic branch (for example, `git push -u origin HEAD`). Check for an existing PR from that branch before creating one. Use the GitHub integration or `gh pr create --base master --head "$(git branch --show-current)" --title "…" --body-file …`. Update an existing PR without overwriting unrelated edits.
3. For an approved minor, apply `release:minor` before merging (for example, `gh pr edit NUMBER --add-label release:minor`). If the label is missing, arrange its creation with the maintainer. Verify the base, head, label and checks on GitHub. Return the PR link and any blockers. Opening a PR does not authorize merging it.

For an authorized local merge, follow the merge gate in AGENTS.md. To mark a minor, put `Release: minor` in the final trailer block of the merge commit after a blank line. For a patch, omit it. Push each merge separately. Wait for each release and pull master before the next merge. If a milestone run fails or is superseded, repeat its marker on the next push intended to release it. See [release behavior](../../../docs/README.org#releases) before retrying a failed release.

## Access
If you have a token available through goblins secrets, use that. Otherwise use github connector. Avoid using host requests if possible.
