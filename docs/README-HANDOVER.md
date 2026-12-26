# Goblins README handover

**Temporary file for the next agent.** After reading this handover, delete `docs/README-HANDOVER.md` in a separate commit on this branch and push the deletion before merge. Keep the README and its media.

**26 December 2026 · [PR #9](https://github.com/hansffu/goblins/pull/9) · [Preview the README](https://github.com/hansffu/goblins/blob/d334f2dc0b9aa9b7561977d42daee1d1ab9ade51/README.org) · [Watch the demo](https://github.com/hansffu/goblins/blob/d334f2dc0b9aa9b7561977d42daee1d1ab9ade51/README.org#watch-the-raid) · [MP4](https://github.com/hansffu/goblins/blob/d334f2dc0b9aa9b7561977d42daee1d1ab9ade51/docs/images/goblins-raid.mp4)**

The README tour is complete and pushed. PR #9 was open, ready for review and mergeable at handover. The local worktree was clean and matched the remote branch. No edits are waiting on the original machine. The next step is to review the rendered README and video with the user. Keep the PR open until the user asks to merge.

## Resume on the other machine

Use a fresh directory with Git, Nix flakes and access to the repository. Start by checking whether the PR has changed. If it has already merged, use the merged version on `master` for any follow-up. If the branch has advanced, keep the newer commits.

```sh
gh pr view 9 --repo hansffu/goblins --json state,url,headRefName,headRefOid,baseRefName,mergeable
git clone --branch readme-emacs-tour git@github.com:hansffu/goblins.git goblins-readme-tour
cd goblins-readme-tour
nix develop
git status -sb
git rev-parse HEAD
git diff --stat origin/master...HEAD
git diff --check origin/master...HEAD
```

If you already have the repository, use the existing topic worktree if present. Otherwise, from that repository, run the following when the local topic branch does not yet exist. Leave the main checkout, `docs-plan-cleanup` and other goblins’ worktrees alone.

```sh
git worktree list
git fetch origin
git worktree add --track -b readme-emacs-tour ../goblins-readme-tour origin/readme-emacs-tour
cd ../goblins-readme-tour
nix develop
```

| Reference | Verified revision |
| --- | --- |
| Base on `master` | `200188f49cbab90b3cdeb6c3fb5755b0273c9007` |
| Last README commit before this handover | `d334f2dc0b9aa9b7561977d42daee1d1ab9ade51` |


## What the user wants to preserve

- Keep the change documentation only. Show what Goblins can do, using Emacs in One Dark for the visuals. Keep client-specific instructions secondary.
- Introduce Goblins as a general-purpose Linux sandbox designed for agents. Codex and Claude Code have built-in support. A sandbox can also run a shell, another agent adapter or a Herdr server. The standalone installation requires configuration. See `docs/USAGE.org` before changing that wording.
- Lead with the workspace and expanded sidebar. The user looks there to see who needs attention. The red `?1` marks a blocking conversation for `fern`, and `!2` shows two pending permissions in the `weather` raid.
- Keep the demo easy to find. The first navigation row links to “Watch the 28-second demo” and the MP4. “Watch the raid” contains a looping GIF and a second MP4 link.
- Show collaboration first, then the permission decision. Two labelled shells on the left show commands for Codex and Claude Code. The message overview and reader update on the right. The demo ends on the host command approval popup.

**The demo is staged.** It uses the real graphical Emacs client, scripted terminal output and sample data. It does not record live agent sessions. The host prompt stays undecided and no USB command ran. Keep that disclosure in the caption. If the user asks for live footage, use isolated demo sessions with disposable data and check every frame for private content.

## Story and media

A greenhouse chart shows 72 °C. In the `weather` raid, `fern` (Codex) coordinates, `moss` (Claude Code) investigates the sensor and `pip` (Codex) traces the chart. The shared sample shows 72 °F, about 22 °C. The host chooses to convert in the decoder and retain the raw sample for debugging.

| File under `docs/images/` | What to check |
| --- | --- |
| `emacs-workspace.png` | Sidebar counts, Markdown question, table, recommendation and suggested answers |
| `goblins-raid.gif` and `goblins-raid.mp4` | Side-by-side messages followed by a host permission popup |
| `emacs-messages.png` | Direct messages between raid members |
| `emacs-package.png` | Request to add `yq` to a running sandbox |
| `emacs-host-run.png` | Request for `make sample` with the USB device and a 30-second timeout |
| `emacs-terminal.png` | Shared `samples` terminal and Fahrenheit reading |
| `emacs-status.png` | Status view in the later Emacs section |

Keep the distinction between replying and approving. A reply grants no permissions and a blocking thread stays blocking until its status changes. A host command runs as the user, including whatever a potentially modified Makefile executes.

## Verification and future edits

Claude reviewed the final changes with no outstanding findings. The temporary review raid was closed. No tests were run because the change is documentation only. Under `AGENTS.md`, both feature tests and the merge gate are exempt for this diff. GitHub’s `changes` job passed and `checks` and `release` were skipped.

The whitespace check passed. Emacs resolved 23 internal links and nine media references. GitHub rendered 15 distinct navigation destinations, six screenshots and the inline GIF. All eight remote media files matched the local copies. The MP4 was checked for playback and duration.

For a follow-up, read `AGENTS.md` and `.agents/skills/prepare-pr/SKILL.md` in the current checkout. Use the Git-backed `nix develop` shell. Keep one line per prose paragraph in Org. Use `[[#slug][text]]` links with matching `:CUSTOM_ID:` properties and verify the result in both Emacs and GitHub. Check `docs/USAGE.org`, `emacs/README.org` and the relevant guides for feature details.

Have a Claude reviewer check new Codex changes under the repository’s review rules. Commit each new logical change separately with the trailer `Co-Authored-By: Codex <noreply@openai.com>` and push to the same PR branch. No new PR is needed while #9 is open.

## Only if the media needs to be recreated

The finished media is in Git. The temporary recording helpers and source frames were outside the repository and are unavailable on this machine. The following settings are a recreation guide. Existing files can be used as-is.

- Use graphical Emacs 31.1 on X11 with Xvfb at 2400 × 1600, 24-bit color and 96 dpi. Load Doom Themes’ `doom-one` with JetBrains Mono 17, `magit-section`, `markdown-mode` and Ghostel.
- Model sample data on `emacs/goblins-tests.el`. Render the workspace, sidebar, question, message list, message reader and popup with the real client views. Use Ghostel for the labelled terminals and `x-export-frames` for PNG captures.
- The final silent MP4 is 1768 × 1036 at 10 fps for 28 seconds (280 frames). Encode with FFmpeg using `libx264 -crf 14 -pix_fmt yuv420p -movflags +faststart`. Generate the looping GIF with `palettegen=max_colors=160` and `paletteuse=dither=none:diff_mode=rectangle`.
- Compare the opening, conversation and final prompt with the committed demo. Check readability at GitHub’s README width, open both video links and inspect the extracted files before pushing. Keep capture scripts and raw frames out of the PR.
