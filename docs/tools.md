# Tools

[English README](../README.md) · [中文 README](../README.zh-CN.md)

Packages are declared in [Brewfile](../Brewfile); other installers are in [setup.sh](../setup.sh).

| Tool                | Install              | Description                                                                                                         |
| ------------------- | -------------------- | ------------------------------------------------------------------------------------------------------------------- |
| Homebrew            | official installer   | Package manager for macOS                                                                                           |
| GNU Stow            | `brew`               | Symlink manager for dotfiles                                                                                        |
| Git                 | `brew`               | Version control (`git`)                                                                                             |
| Kitty               | official installer   | GPU-based terminal emulator                                                                                         |
| Zsh                 | macOS                | Shell and interactive environment                                                                                   |
| Starship            | `brew`               | Cross-shell prompt (`starship`)                                                                                     |
| Zsh plugins         | `git`                | `zsh-completions`, `fzf-tab`, `zsh-autosuggestions`, and `zsh-syntax-highlighting`                                  |
| Node                | `brew`               | Node.js runtime (`node`, `npm`, `npx`)                                                                              |
| Tmux                | `brew`               | Terminal multiplexer                                                                                                |
| Sketchybar          | `brew`               | macOS status bar replacement                                                                                        |
| Lua                 | `brew`               | Runtime for Sketchybar scripting and `check.sh` Lua checks                                                          |
| SwitchAudioSource   | `brew`               | Switch macOS audio devices (`SwitchAudioSource`)                                                                    |
| SbarLua             | `git`                | Lua API for Sketchybar                                                                                              |
| AeroSpace           | `brew --cask`        | Tiling window manager for macOS                                                                                     |
| OpenUsage           | `brew --cask`        | AI usage menu bar app                                                                                               |
| Tinycast            | `brew --cask`        | Native app launcher, bound to Command+Space in its settings                                                         |
| Yazi                | `brew`               | Terminal file manager                                                                                               |
| Lazygit             | `brew`               | Terminal UI for git operations                                                                                      |
| Eza                 | `brew`               | Modern `ls` replacement                                                                                             |
| Zoxide              | `brew`               | Smarter `cd` replacement                                                                                            |
| Direnv              | `brew`               | Per-directory environment loader                                                                                    |
| Ripgrep             | `brew`               | Fast text search (`rg`)                                                                                             |
| Fzf                 | `brew`               | Fuzzy finder                                                                                                        |
| Fd                  | `brew`               | Fast `find` alternative                                                                                             |
| Jq                  | `brew`               | JSON processor (Yazi previews)                                                                                      |
| 7zip                | `brew`               | Archive tool (`7zz`) (Yazi previews)                                                                                |
| FFmpeg              | `brew`               | Media toolkit (Yazi previews)                                                                                       |
| ImageMagick         | `brew`               | Image processing tools (Yazi previews)                                                                              |
| Poppler             | `brew`               | PDF utilities (`pdfinfo`, `pdftotext`, ...) (Yazi previews)                                                         |
| Resvg               | `brew`               | SVG rasterizer (Yazi previews)                                                                                      |
| Fontconfig          | `brew`               | Font query tools used by `check.sh --live`                                                                          |
| Python              | `brew`               | Runtime for CLI tools and `check.sh` specs                                                                          |
| Bat                 | `brew`               | `cat` replacement with syntax highlighting                                                                          |
| Gh                  | `brew`               | GitHub CLI                                                                                                          |
| Fastfetch           | `brew`               | System info summary                                                                                                 |
| hf                  | `brew`               | Hugging Face Hub CLI                                                                                                |
| Mole                | `brew`               | Deep clean and optimize macOS                                                                                       |
| Pearcleaner         | `brew --cask`        | App uninstaller + leftover cleanup                                                                                  |
| Fonts               | `brew --cask`        | JetBrains Mono, Monaspace, Maple Mono CN, Symbols Nerd Font, SketchyBar app font, SF Mono, SF Pro                   |
| Uv                  | `brew`               | Python package/venv manager                                                                                         |
| Syncthing           | `brew`               | Continuous file synchronization across Macs (`~/workspace/personal`)                                                |
| Zed                 | `brew --cask`        | Native GUI and SSH remote code editor (`zed` CLI linked into `~/.local/bin` when Homebrew's `zed` CLI is absent)    |
| OrbStack            | `brew --cask`        | Container and Linux VM runtime (`docker`, `orb`)                                                                    |
| Phi                 | `brew --cask`        | Browser used by the AeroSpace shortcut                                                                              |
| Mos                 | `brew --cask`        | Smooth mouse-wheel scrolling (Mac Studio only)                                                                      |
| LockIME             | `brew --cask`        | Switches the input source per app; rules in `home/.config/lockime/rules.json`                                       |
| Claude Code         | Native installer     | Anthropic coding CLI                                                                                                |
| Codex CLI           | Standalone installer | OpenAI coding CLI                                                                                                   |
| Antigravity CLI     | Native installer     | Google coding CLI (`agy`)                                                                                           |
