# Repository Guidelines

## Project Structure & Module Organization

This repository manages dotfiles for an Apple Silicon Mac; Intel Macs are not supported. Deployable files live in the `home/` GNU Stow package and are linked with `stow --no-folding` so deployed directories stay real directories; the per-directory layout is in `docs/setup.md`. Repository tooling stays at the root: `setup.sh` installs and links the environment, `check.sh` validates it, `Brewfile` declares packages, and `lib/` holds the zsh helpers that `setup.sh` and `check.sh` run. User documentation is in `docs/`.

## Build, Test, and Development Commands

- `zsh check.sh` runs the standard non-destructive suite: syntax checks, fixtures, strict C compilation, manifest validation, and isolated Stow simulations.
- `zsh check.sh --live` adds read-only checks against installed fonts, AeroSpace, tmux, and Homebrew. Run it for machine-integrated changes.
- `zsh setup.sh --skip-system-defaults` installs or updates dependencies, deploys links, and restarts or reloads kitty, LockIME, AeroSpace, and SketchyBar, without changing macOS defaults, AC power, or NVRAM.
- `zsh setup.sh` additionally applies macOS defaults, AC power, and NVRAM preferences (asks for sudo up front).
- Add `--update` to either command to move `home/.config/yazi/package.toml` to the latest upstream version; commit the lock change it lists.

## Coding Style & Naming Conventions

Preserve the style of the file being edited. Shell code uses zsh or bash explicitly, `set -euo pipefail`, two-space indentation, `snake_case` functions and locals, and uppercase global constants. Lua also uses two-space indentation and local `snake_case` helpers. Python uses four-space indentation and the standard library only. Keep TOML, JSON, plist, and application configs minimal; prefer existing mechanisms over new utilities. Remove debug output, dead code, and temporary scaffolding.

## Testing Guidelines

Add deterministic fixtures to `check.sh` or a focused `tests/*_spec.lua` or `tests/*_spec.py` file that takes the repository root as its first argument; add a Python spec to `RUNTIME_SPECS` in `check.sh` by its name without `_spec.py` (those specs run in parallel, so each must use its own temp directory) and a Lua spec as its own `lua tests/<name>_spec.lua "$ROOT"` line. Mock external services instead of depending on network state. Run `zsh check.sh` for every change and `zsh check.sh --live` when runtime integration is affected. Also run `git diff --check` before committing.

## Commit & Pull Request Guidelines

Follow the established Conventional Commit style, such as `fix(yazi): restore zoxide directory jump` or `refactor(check): build the SketchyBar helpers with the shared flags`. Keep commits scoped to one concern and stage exact paths; never sweep unrelated working-tree changes into a commit. Commit directly on `main` without asking once the checks in Testing Guidelines pass. Pull requests should explain the problem, user-visible impact, validation performed, and any macOS-specific assumptions. Include screenshots for visual SketchyBar changes and link relevant issues when available.

## Security & Local Configuration

Do not commit secrets, tokens, generated application state, or machine-local Codex or Claude Code data. Put login-shell overrides in untracked `~/.zprofile.local` and machine-local Git settings in untracked `~/.gitconfig` (the tracked config is `home/.config/git/config`). Update `home/.stow-local-ignore` when a new generated path must remain undeployed; `stow --no-folding` keeps every deployed directory a real directory.
