# Contributing to voice-memo-obsidian

Thanks for stopping by! This is a personal open-source macOS automation project maintained by Joshua Sievert. Bug fixes, documentation improvements, and thoughtful enhancements are always welcome, and the process is intentionally lightweight.

Have a question or an idea you want to discuss first? Open an issue or reach out via [joshuasievert.com](https://joshuasievert.com).

## Branching and Promotion Flow

This repository uses a simple two-branch workflow:

- **`dev`**: active integration branch. All feature, bugfix, and documentation pull requests should target `dev`.
- **`main`**: stable branch. Once changes are verified on `dev`, the maintainer promotes `dev` into `main` via a promotion pull request (enforced by `.github/workflows/promotion-guard.yml`).

### Automatic Releases

Every merge into `main` is released automatically by `.github/workflows/release.yml`: it computes the next version with `scripts/version.sh`, tags the commit as `version_X.Y.Z`, and publishes a GitHub Release with generated notes. No secrets are needed beyond the built-in `GITHUB_TOKEN`.

- By default each release is a **patch** bump (`1.0.1` to `1.0.2`).
- Put `[minor]` or `[major]` in any commit message or promotion PR title since the last release to raise the bump. The highest marker wins.
- `[!major]`, `[!minor]` or `[!patch]` force a level; the newest override wins.
- Before the first tag exists, the previous version counts as `1.0.0`.

## Ways to Contribute

- **Bug fixes** in the shell scripts, Python summarizer/snapshotter, C wrapper, or SwiftUI menu bar app.
- **Documentation improvements** in `README.md` or setup guides.
- **Small enhancements** that keep the pipeline local-first, fast on Apple Silicon, and minimal in macOS permissions.

If you are thinking about a larger change (new dependencies, architectural shifts, or macOS permission changes), open an issue first so we can align before you spend time coding.

## Running Checks Locally

Before opening a pull request, run the same checks that CI runs:

```bash
# Bash syntax and ShellCheck
bash -n install.sh uninstall.sh scripts/voice-memo-watcher.sh scripts/transcribe.sh scripts/version.sh
shellcheck install.sh uninstall.sh scripts/voice-memo-watcher.sh scripts/transcribe.sh scripts/version.sh

# Python syntax
python3 -m py_compile scripts/summarize_transcript.py scripts/write_snapshot.py scripts/pause_control.py

# C wrapper strict compile check
clang -fsyntax-only -std=c11 -Wall -Wextra -Werror macos/VoiceMemoWatcher.c

# SwiftUI menu bar app check (on macOS)
swiftc -typecheck -target "$(uname -m)-apple-macos14.0" macos/VoiceMemoMonitor.swift
```

## Pull Request Guidelines

- **Target `dev`.** Keep `main` clean for verified promotions from `dev`.
- **Keep it local-first and minimal.** Avoid adding third-party Python dependencies or cloud API calls, and preserve the least-privilege macOS TCC boundary (only `VoiceMemoWatcher.app` gets Full Disk Access; `VoiceMemoMonitor.app` stays unprivileged).
- **No personal paths or secrets.** Never hardcode usernames, `/Users/<name>` paths, or vault names.
- **Clean typography.** Avoid em dashes (U+2014) in code, comments, and docs (CI checks for this).
- **Squash-friendly history.** Small, focused PRs are easiest to review and merge.

## Legal and Contribution License (MIT + DCO)

No separate Contributor License Agreement (CLA) is required. By submitting a pull request to this repository, you agree to two simple terms:

1. **Inbound = Outbound (MIT License):** Your contributions are licensed under the project's [MIT License](LICENSE), under the same terms as the rest of the repository.
2. **Developer Certificate of Origin (DCO):** Sign off your commits using `git commit -s` (adding a `Signed-off-by: Name <email>` line) to certify that you wrote the contribution or have the legal right to submit it under the MIT License. See https://developercertificate.org/ for the full DCO text.

## Code of Conduct

Participation in this project is governed by the [Code of Conduct](CODE_OF_CONDUCT.md). In short: be respectful, assume good intent, and keep feedback constructive.

## Security Issues

Please do not open public issues for security vulnerabilities. See [SECURITY.md](SECURITY.md) for private reporting instructions.
