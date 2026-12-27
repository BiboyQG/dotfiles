# Setup and maintenance

[English README](../README.md) · [中文 README](../README.zh-CN.md)

## Install or update

Run the commands in the [README quick start](../README.md#quick-start); to update an existing clone, run `git pull` and then `zsh setup.sh --skip-system-defaults` in it. Setup exits when the Xcode Command Line Tools are missing.

With `--skip-system-defaults`, setup asks for an administrator password only to install Homebrew, accept a pending Xcode license, or install or upgrade the pkg-based casks (SF Mono, SF Pro). Run `zsh setup.sh` without the flag once on each Mac: its defaults step turns off the input-source indicator (which otherwise stalls AeroSpace on every switch LockIME makes), reduces UI animation and Liquid Glass overhead (including Accessibility Reduce motion and Reduce transparency when the terminal has Full Disk Access), disables automatic system sleep on AC power, and excludes `~/workspace`, `~/.claude`, `~/.codex`, and `~/.gemini` from Spotlight indexing.

The Yazi flavor is installed at the revision pinned in [`package.toml`](../home/.config/yazi/package.toml), so a fresh machine matches the repository. To move that pin to the latest upstream version, run:

```sh
zsh setup.sh --skip-system-defaults --update
```

The summary then lists the changed lock file; commit that bump.

Setup stops on a conflicting existing file instead of adopting it; move or merge the reported path, then rerun. A plain `~/.zprofile` that differs from the managed one is moved to `~/.zprofile.local`; if `~/.zprofile.local` already exists, setup refuses until you merge the two.

## What setup does

1. Preflight before changing anything: Stow conflicts, `~/.zprofile`, modified or foreign checkouts of the zsh plugins, Homebrew taps and the Catppuccin tmux checkout, and strict validation of a running AeroSpace's configuration (a stopped AeroSpace is validated right after launch).
2. Apply macOS defaults (including Accessibility Reduce motion and Reduce transparency when the terminal has Full Disk Access), AC power settings, and NVRAM settings, unless `--skip-system-defaults` is given.
3. Install Homebrew if missing, install or upgrade the [Brewfile](../Brewfile) bundle (which taps third-party repositories and trusts tap-qualified entries), upgrade any remaining outdated formulae (including transitive dependencies not listed directly in `Brewfile`), and verify dynamic library linkage across all installed formulae. A Zed, Mos, or OrbStack app that Homebrew did not install is kept, and the Mos cask is installed on a Mac Studio only (`check.sh --live` applies the same rule).
4. Link `home/` with `stow --no-folding` (keeping target directories real rather than folding them into directory symlinks) without adopting existing files, create `~/.gitconfig` empty if it is missing, and (unless `--skip-system-defaults` is given) exclude `~/workspace`, `~/.claude`, `~/.codex`, and `~/.gemini` from Spotlight Search Privacy.
5. Install or update Claude Code, Codex CLI, and Antigravity CLI (official installers, `~/.local/bin`), the Git-managed zsh plugins (`${XDG_DATA_HOME:-~/.local/share}/zsh/plugins`, compiled to `.zwc` with a rebuilt completion dump), kitty, the `zed` CLI link (`~/.local/bin/zed` when Homebrew's `zed` CLI is absent), SbarLua and the SketchyBar menu helper (`~/.local/libexec/sketchybar`), the Catppuccin tmux plugin, and the pinned Yazi flavor; undeclared zsh and tmux plugins are removed.
6. Reload a running kitty so it picks up newly installed fonts, load the configuration in [`home/.config/lockime/rules.json`](../home/.config/lockime/rules.json) into LockIME and launch or relaunch it, reload AeroSpace's config in place (launching or relaunching it only when it is not running or its binary changed), then restart SketchyBar once AeroSpace responds, and check that each service responds.

## Manual macOS settings

macOS protects these preferences behind TCC/Full Disk Access or first-run app prompts, so set them once in System Settings on each Mac:

- **Terminal Full Disk Access** (*System Settings > Privacy & Security > Full Disk Access*): grant Full Disk Access to kitty (or Terminal) before running `zsh setup.sh` so it can enable Accessibility **Reduce motion** and **Reduce transparency** in `com.apple.universalaccess` (or toggle them directly in *System Settings > Accessibility > Display* if setup reports skipping them).
- **OrbStack first run and Docker Desktop migration**: if Docker Desktop was installed manually, quit and uninstall `Docker.app` first, then open `OrbStack.app` once so it links `/usr/local/bin/docker*` and updates the Docker context and credential store. Afterwards check `git -C ~/workspace/dotfiles status`: if OrbStack appended its `init.zsh` line through the `~/.zprofile` symlink, move that line into `~/.zprofile.local` and restore `home/.zprofile`.
- **Apple Intelligence** (*System Settings > Apple Intelligence & Siri*, optional): turn off on a memory- or storage-constrained MacBook Pro if unused.

## Configuration layout

| Location                                                                                       | Purpose                                                                |
| ---------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------- |
| [`home/`](../home/)                                                                            | GNU Stow package deployed into the home directory with `--no-folding`  |
| [`home/.config/`](../home/.config/)                                                            | Application settings and runtime scripts                               |
| [`home/bin/`](../home/bin/)                                                                    | Command helpers                                                        |
| [`setup.sh`](../setup.sh), [`check.sh`](../check.sh), [`lib/`](../lib/), [`tests/`](../tests/) | Installation, validation, shared logic, and check fixtures             |

Put machine-specific login-shell additions in untracked `~/.zprofile.local`, which loads after the managed login profile. Generated files are excluded through [`.gitignore`](../.gitignore) and [`home/.stow-local-ignore`](../home/.stow-local-ignore).

Git settings are tracked in [`home/.config/git/config`](../home/.config/git/config). Git reads `~/.gitconfig` after that file, and `git config --global` and `gh auth setup-git` write to `~/.gitconfig` while it exists, so setup keeps it present, empty and untracked: machine-local settings override the tracked ones without dirtying the repository.

### Agent instructions

Because setup runs `stow --no-folding`, every deployed directory stays a real directory and only individual files are symlinked: [`home/.codex/AGENTS.md`](../home/.codex/AGENTS.md) into `~/.codex`, [`home/.claude/settings.json`](../home/.claude/settings.json) into `~/.claude`, each skill in [`home/.claude/skills/`](../home/.claude/skills/) into `~/.claude/skills`, each rule in [`home/.gemini/config/rules/`](../home/.gemini/config/rules/) into `~/.gemini/config/rules`, and each skill in [`home/.gemini/config/skills/`](../home/.gemini/config/skills/) into `~/.gemini/config/skills`. Other files in those directories stay machine-local. Start a new agent session after editing them.

## Validate changes

`zsh check.sh` runs syntax and manifest checks, the fixtures in `check.sh` and `tests/`, strict C builds with static analysis, and isolated Stow simulations; it never installs or updates tools. `zsh check.sh --live` adds read-only checks of installed fonts, AeroSpace, an isolated tmux server, the Homebrew bundle, and dynamic library linkage across all installed Homebrew formulae, and lists undeclared Brew dependencies without removing them. If that listing cannot finish, the run ends with `Required checks passed with warnings` instead of failing.

## Troubleshooting

- **LockIME did not start on a first run:** approve the macOS prompt for the newly downloaded app, then rerun setup.
- **AeroSpace or SketchyBar does not start:** read the postflight output, then run `zsh check.sh --live`.
