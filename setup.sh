#!/usr/bin/env zsh
set -euo pipefail

DOTFILES_DIR="${0:A:h}"
source "$DOTFILES_DIR/lib/brew_bundle.zsh"
source "$DOTFILES_DIR/lib/zinit_update.zsh"
SKIPPED=()
SKIP_LOG_FILE=""
CAN_SUDO=0
SUDO_KEEPALIVE_PID=""
INSTALLER_PIDS=()
INSTALLER_WORK_DIR=""
APPLY_SYSTEM_DEFAULTS=1
UPDATE_LOCKS=0
NEEDS_XCODE_LICENSE=0
STOW_IGNORE_REGEXES=()
STOW_IGNORE_FULL_PATH=()
STOW_CONFIG_CWD="/var/empty"
STOW_CONFIG_HOME="$STOW_CONFIG_CWD/dotfiles-stow-home"

log() {
  printf "\n==> %s\n" "$*"
}

info() {
  printf "  %s\n" "$*"
}

warn() {
  printf "WARN: %s\n" "$*" >&2
}

skip() {
  SKIPPED+=("$*")
  if [[ -n "$SKIP_LOG_FILE" ]]; then
    print -r -- "$*" >>"$SKIP_LOG_FILE"
  fi
  warn "$*"
}

have() {
  command -v "$1" >/dev/null 2>&1
}

# -a: pgrep otherwise skips its own ancestors, and a kitty window opened by
# AeroSpace's cmd-enter runs this script under AeroSpace.
process_running() {
  pgrep -a -x "$1" >/dev/null 2>&1
}

run_stow() {
  (
    export HOME="$STOW_CONFIG_HOME"
    cd "$STOW_CONFIG_CWD"
    stow "$@"
  )
}

usage() {
  printf "usage: zsh setup.sh [--skip-system-defaults] [--update]\n"
  printf "  --update  move the Yazi flavor lock to the latest upstream version\n"
}

parse_args() {
  while (( $# )); do
    case "$1" in
      --skip-system-defaults)
        APPLY_SYSTEM_DEFAULTS=0
        ;;
      --update)
        UPDATE_LOCKS=1
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *)
        printf "Unknown option: %s\n" "$1" >&2
        usage >&2
        exit 2
        ;;
    esac
    shift
  done
}

ensure_latest_git_checkout() {
  local repository="$1"
  local destination="$2"

  if [[ ! -d "$destination/.git" ]]; then
    git clone --filter=blob:none --depth=1 "$repository" "$destination"
    return 0
  fi

  git -C "$destination" fetch --prune origin

  local branch
  branch="$(git -C "$destination" symbolic-ref --short refs/remotes/origin/HEAD)"
  branch="${branch#origin/}"
  git -C "$destination" checkout --quiet "$branch"
  git -C "$destination" merge --ff-only "origin/$branch"
}

ensure_sudo() {
  if sudo -n true >/dev/null 2>&1; then
    CAN_SUDO=1
  elif [[ -t 0 ]]; then
    log "Requesting administrator password once"
    sudo -v
    CAN_SUDO=1
  else
    skip "No cached sudo credential and no TTY; privileged setup steps will be skipped."
  fi

  if (( CAN_SUDO )); then
    # Stop once this script is gone, so a killed run cannot leave an orphan
    # extending the sudo credential.
    local parent=$$
    while kill -0 "$parent" 2>/dev/null && sudo -n true >/dev/null 2>&1; do
      sleep 10
    done &
    SUDO_KEEPALIVE_PID=$!
  fi
}

cleanup_sudo() {
  if [[ -n "$SUDO_KEEPALIVE_PID" ]]; then
    kill "$SUDO_KEEPALIVE_PID" >/dev/null 2>&1 || true
  fi
  if (( ${#INSTALLER_PIDS[@]} )); then
    local descendants pid
    descendants="$(
      command ps -ax -o pid=,ppid= 2>/dev/null | command awk -v roots="${INSTALLER_PIDS[*]}" '
        BEGIN {
          n = split(roots, r, " ")
          for (i = 1; i <= n; i++) if (r[i] != "") target[r[i]] = 1
        }
        {
          pid = $1 + 0
          ppid = $2 + 0
          parent[pid] = ppid
          pids[++count] = pid
        }
        END {
          changed = 1
          while (changed) {
            changed = 0
            for (i = 1; i <= count; i++) {
              p = pids[i]
              if (!target[p] && target[parent[p]]) {
                target[p] = 1
                changed = 1
              }
            }
          }
          for (i = 1; i <= count; i++) {
            p = pids[i]
            if (target[p]) print p
          }
        }
      '
    )" || descendants=""
    for pid in "${INSTALLER_PIDS[@]}" ${=descendants}; do
      kill "$pid" >/dev/null 2>&1 || true
    done
    for pid in "${INSTALLER_PIDS[@]}"; do
      wait "$pid" 2>/dev/null || true
    done
    INSTALLER_PIDS=()
  fi
  if [[ -n "$INSTALLER_WORK_DIR" ]]; then
    command rm -rf -- "$INSTALLER_WORK_DIR"
    INSTALLER_WORK_DIR=""
  fi
}

# zsh skips the EXIT trap when a signal kills the script.
trap cleanup_sudo EXIT
trap 'cleanup_sudo; exit 130' INT
trap 'cleanup_sudo; exit 143' TERM

sudo_run() {
  if (( CAN_SUDO )); then
    sudo "$@"
  else
    skip "Skipped sudo command: sudo $*"
  fi
}

require_command_line_tools() {
  log "Checking Xcode Command Line Tools"

  if ! xcode-select -p >/dev/null 2>&1; then
    printf "Xcode Command Line Tools are missing. Run: xcode-select --install\n" >&2
    exit 1
  fi
}

require_supported_platform() {
  if [[ "$(uname -s)" != "Darwin" ]]; then
    printf "This setup script only supports macOS.\n" >&2
    exit 1
  fi

  if [[ "$(uname -m)" != "arm64" ]]; then
    printf "This setup script only supports Apple Silicon Macs.\n" >&2
    exit 1
  fi
}

preflight_xcode_license() {
  NEEDS_XCODE_LICENSE=0
  if [[ "$(xcode-select -p)" != /Library/Developer/CommandLineTools ]] \
    && ! xcodebuild -license check >/dev/null 2>&1; then
    NEEDS_XCODE_LICENSE=1
  fi
}

preflight_git_checkout() {
  local checkout="$1"
  local status_output
  if [[ ! -d "$checkout/.git" ]]; then
    printf "Expected an existing Git checkout: %s\n" "$checkout" >&2
    return 1
  fi
  if ! status_output="$(
    GIT_OPTIONAL_LOCKS=0 git -C "$checkout" status --porcelain 2>&1
  )"; then
    printf "Could not inspect Git checkout %s: %s\n" \
      "$checkout" "$status_output" >&2
    return 1
  fi
  if [[ -n "$status_output" ]]; then
    printf "Refusing to update modified Git checkout: %s\n" "$checkout" >&2
    return 1
  fi
}

# GitHub owner and repository names are case-insensitive.
preflight_github_checkout() {
  local repository="$1"
  local checkout="$2"
  local remote actual_repository

  [[ -e "$checkout" || -L "$checkout" ]] || return 0
  preflight_git_checkout "$checkout" || return 1
  remote="$(git -C "$checkout" remote get-url origin 2>/dev/null || true)"
  # Legacy TPM checkouts used https://git::@github.com/<owner>/<repo>; a
  # url.insteadOf in ~/.gitconfig makes get-url print git@github.com: or ssh://.
  actual_repository="${${remote%.git}#(https://(git::@|)github.com/|git@github.com:|ssh://git@github.com/)}"
  if [[ "${(L)actual_repository}" != "${(L)repository}" ]]; then
    printf "Unexpected origin for Git checkout %s at %s: %s\n" \
      "$repository" "$checkout" "${remote:-missing}" >&2
    return 1
  fi
}

preflight_existing_git_checkouts() {
  log "Checking existing dependency checkouts"
  preflight_github_checkout "zdharma-continuum/zinit" \
    "${XDG_DATA_HOME:-$HOME/.local/share}/zinit/zinit.git" || return 1
}

declared_brew_taps() {
  brew_bundle_taps "$DOTFILES_DIR/Brewfile"
}

preflight_brew_taps() {
  local taps_root="${1:-/opt/homebrew/Library/Taps}"

  log "Checking existing Homebrew taps"
  local output tap owner repo
  local -a taps
  output="$(declared_brew_taps)" || return 1
  taps=("${(@f)output}")
  taps=("${(@)taps:#}")
  for tap in "${taps[@]}"; do
    owner="${tap%%/*}"
    repo="${tap#*/}"
    if [[ "${(L)repo}" == homebrew-* ]]; then
      repo="${repo#*-}"
    fi
    preflight_github_checkout "$owner/homebrew-$repo" \
      "$taps_root/${(L)owner}/homebrew-${(L)repo}" || return 1
  done
}

preflight_zprofile() {
  if [[ -f "$HOME/.zprofile" && ! -L "$HOME/.zprofile" ]]; then
    if ! cmp -s "$DOTFILES_DIR/home/.zprofile" "$HOME/.zprofile" \
      && [[ -e "$HOME/.zprofile.local" || -L "$HOME/.zprofile.local" ]]; then
      printf "Refusing to replace both .zprofile and .zprofile.local. Merge them first.\n" >&2
      return 1
    fi
  fi
}

# Print a manifest's content lines: trimmed, without blanks or comments.
manifest_lines() {
  local line

  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -n "$line" && "$line" != \#* ]] || continue
    print -r -- "$line"
  done <"$1"
}

stow_target_directories() {
  local manifest="$DOTFILES_DIR/stow-target-dirs.txt"
  local line component
  local -a lines components
  local -A seen
  local safe_component='^[A-Za-z0-9._ -]+$'

  if [[ ! -r "$manifest" ]]; then
    printf "Missing Stow target directory manifest: %s\n" "$manifest" >&2
    return 1
  fi

  lines=("${(@f)$(manifest_lines "$manifest")}")
  for line in "${lines[@]}"; do
    [[ -n "$line" ]] || continue
    components=("${(@s:/:)line}")
    if [[ "$line" == /* || "$line" == */ || "$line" == *//* ]]; then
      printf "Invalid Stow target directory: %s\n" "$line" >&2
      return 1
    fi
    for component in "${components[@]}"; do
      if [[ -z "$component" || "$component" == "." || "$component" == ".." \
        || ! "$component" =~ $safe_component ]]; then
        printf "Invalid Stow target directory: %s\n" "$line" >&2
        return 1
      fi
    done
    if [[ -n "${seen[$line]:-}" ]]; then
      printf "Duplicate Stow target directory: %s\n" "$line" >&2
      return 1
    fi
    seen[$line]=1
    print -r -- "$line"
  done
}

load_stow_ignore_patterns() {
  local manifest="$DOTFILES_DIR/home/.stow-local-ignore"
  local line regex full_path
  local -a lines

  if [[ ! -r "$manifest" ]]; then
    printf "Missing Stow ignore manifest: %s\n" "$manifest" >&2
    return 1
  fi

  STOW_IGNORE_REGEXES=()
  STOW_IGNORE_FULL_PATH=()
  lines=("${(@f)$(manifest_lines "$manifest")}")
  for line in "${lines[@]}"; do
    [[ -n "$line" ]] || continue
    # Stow matches a pattern containing a slash against the whole package
    # path and any other pattern against the basename.
    if [[ "$line" == */* ]]; then
      regex="(^|/)(${line})(/|$)"
      full_path=1
    else
      regex="^(${line})$"
      full_path=0
    fi
    STOW_IGNORE_REGEXES+=("$regex")
    STOW_IGNORE_FULL_PATH+=("$full_path")
  done
}

stow_path_is_ignored() {
  # Stow uses Perl regexes; keep preflight compatible with lookahead rules.
  setopt local_options rematch_pcre
  local relative="$1"
  local index subject

  [[ "$relative" == ".stow-local-ignore" ]] && return 0
  for (( index = 1; index <= ${#STOW_IGNORE_REGEXES[@]}; index++ )); do
    if (( STOW_IGNORE_FULL_PATH[index] )); then
      subject="/$relative"
    else
      subject="${relative:t}"
    fi
    [[ "$subject" =~ ${STOW_IGNORE_REGEXES[index]} ]] && return 0
  done
  return 1
}

preflight_folded_container_payload() {
  local source="$1"
  local output entry relative container deepest first
  local -a containers

  output="$(stow_target_directories)" || return 1
  containers=("${(@f)output}")
  # After the migration Stow links each entry directly below a manifest
  # directory and folds deeper directories, so an ignored entry at that level
  # strands its whole subtree while anything below a linked directory stays
  # reachable. Finder's .DS_Store is not data worth blocking on.
  for entry in "$source"/**/*(DN); do
    relative="${entry#$DOTFILES_DIR/home/}"
    [[ "${relative:t}" == .DS_Store ]] && continue
    deepest=""
    for container in "${containers[@]}"; do
      [[ "$relative" == "$container"/* ]] || continue
      (( ${#container} > ${#deepest} )) && deepest="$container"
    done
    first="${relative#$deepest/}"
    first="${first%%/*}"
    first="$deepest/$first"
    if stow_path_is_ignored "$first"; then
      printf "Ignored machine-local data would be stranded by Stow migration: %s\n" \
        "$entry" >&2
      return 1
    fi
  done
}

preflight_stow_manifests() {
  local output container source target resolved
  local -a containers

  output="$(stow_target_directories)" || return 1
  if [[ -z "$output" ]]; then
    printf "Stow target directory manifest is empty.\n" >&2
    return 1
  fi
  load_stow_ignore_patterns || return 1
  containers=("${(@f)output}")
  for container in "${containers[@]}"; do
    source="$DOTFILES_DIR/home/$container"
    target="$HOME/$container"
    if [[ ! -d "$source" || -L "$source" ]]; then
      printf "Stow target directory is not a source directory: %s\n" "$container" >&2
      return 1
    fi
    if [[ -L "$target" ]]; then
      resolved="$(realpath "$target" 2>/dev/null || true)"
      if [[ "$resolved" == "$source" ]]; then
        preflight_folded_container_payload "$source" || return 1
      fi
    fi
  done
}

preflight_stow_directory() {
  local source_dir="$1"
  local target_dir="$2"
  local source target resolved

  for source in "$source_dir"/*(DN); do
    stow_path_is_ignored "${source#$DOTFILES_DIR/home/}" && continue
    target="$target_dir/${source:t}"

    if [[ "$source" == "$DOTFILES_DIR/home/.zprofile" \
      && -f "$target" && ! -L "$target" ]]; then
      continue
    fi

    if [[ -d "$source" ]]; then
      if [[ -L "$target" ]]; then
        resolved="$(realpath "$target" 2>/dev/null || true)"
        if [[ "$resolved" != "$source" ]]; then
          printf "Stow conflict: %s is not managed by this repository.\n" "$target" >&2
          return 1
        fi
      elif [[ -e "$target" && ! -d "$target" ]]; then
        printf "Stow conflict: %s is not a directory.\n" "$target" >&2
        return 1
      elif [[ -d "$target" ]]; then
        preflight_stow_directory "$source" "$target" || return 1
      fi
    elif [[ -L "$target" ]]; then
      resolved="$(realpath "$target" 2>/dev/null || true)"
      if [[ "$resolved" != "$source" ]]; then
        printf "Stow conflict: %s is not managed by this repository.\n" "$target" >&2
        return 1
      fi
    elif [[ -e "$target" ]]; then
      printf "Stow conflict: %s already exists.\n" "$target" >&2
      return 1
    fi
  done
}

preflight_stow_simulation() {
  have stow || return 0

  local output container resolved pattern
  local -a containers
  local -a stow_args=(
    --dir="$DOTFILES_DIR"
    --simulate
    --restow
    --target="$HOME"
    --ignore='^\.zprofile$'
  )
  output="$(stow_target_directories)" || return 1
  containers=("${(@f)output}")
  for container in "${containers[@]}"; do
    if [[ -L "$HOME/$container" ]]; then
      resolved="$(realpath "$HOME/$container" 2>/dev/null || true)"
      if [[ "$resolved" == "$DOTFILES_DIR/home/$container" ]]; then
        pattern="^${container//./\\.}(/|$)"
        stow_args+=(--ignore="$pattern")
      fi
    fi
  done

  run_stow "${stow_args[@]}" home
}

preflight_dotfiles() {
  log "Checking dotfile conflicts"
  preflight_stow_manifests || return 1
  preflight_zprofile || return 1
  preflight_stow_directory "$DOTFILES_DIR/home" "$HOME" || return 1
  preflight_stow_simulation || return 1
}

preflight_aerospace_config() {
  have aerospace || return 0
  if ! process_running AeroSpace; then
    info "Deferring AeroSpace validation until its server is running"
    return 0
  fi
  if ! aerospace list-workspaces --all --count >/dev/null 2>&1; then
    printf "AeroSpace is running, but its CLI is not responding.\n" >&2
    return 1
  fi

  local active_config
  if ! active_config="$(aerospace config --config-path)" \
    || [[ ! -r "$active_config" ]]; then
    printf "Could not read the active AeroSpace configuration.\n" >&2
    return 1
  fi
  if ! cmp -s "$DOTFILES_DIR/home/.config/aerospace/aerospace.toml" \
    "$active_config"; then
    printf "Active AeroSpace config differs from this repository: %s\n" \
      "$active_config" >&2
    return 1
  fi
  log "Checking AeroSpace configuration"
  aerospace reload-config --dry-run --warnings-as-errors --no-gui
}

tmux_plugin_repositories() {
  local manifest="$DOTFILES_DIR/home/.config/tmux/plugins.conf"
  local line repository
  local -a lines

  if [[ ! -r "$manifest" ]]; then
    printf "Missing tmux plugin manifest: %s\n" "$manifest" >&2
    return 1
  fi

  lines=("${(@f)$(manifest_lines "$manifest")}")
  for line in "${lines[@]}"; do
    [[ -n "$line" ]] || continue
    if [[ ! "$line" =~ "^set -g @plugin '([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)'\$" ]]; then
      printf "Invalid tmux plugin manifest line: %s\n" "$line" >&2
      return 1
    fi
    repository="${match[1]}"
    print -r -- "$repository"
  done
}

preflight_tmux_plugins() {
  log "Checking tmux plugin manifest"

  local output repository plugin
  local -a repositories
  local -A seen_plugins
  output="$(tmux_plugin_repositories)" || return 1
  repositories=("${(@f)output}")
  repositories=("${(@)repositories:#}")
  if (( ! ${#repositories[@]} )); then
    printf "The tmux plugin manifest is empty.\n" >&2
    return 1
  fi

  for repository in "${repositories[@]}"; do
    plugin="${repository##*/}"
    if [[ -n "${seen_plugins[$plugin]:-}" ]]; then
      printf "Duplicate tmux plugin directory in manifest: %s\n" "$plugin" >&2
      return 1
    fi
    seen_plugins[$plugin]=1

    preflight_github_checkout "$repository" "$HOME/.tmux/plugins/$plugin" || return 1
  done
}

preflight_setup() {
  require_supported_platform
  require_command_line_tools
  preflight_xcode_license
  preflight_brew_taps || return 1
  preflight_existing_git_checkouts || return 1
  preflight_dotfiles || return 1
  preflight_tmux_plugins || return 1
  preflight_aerospace_config || return 1
}

setup_system_preferences() {
  log "Applying macOS defaults"

  osascript -e 'tell application "System Settings" to quit' >/dev/null 2>&1 || true

  defaults write com.apple.AppleMultitouchTrackpad Clicking -bool true
  defaults write com.apple.driver.AppleBluetoothMultitouch.trackpad Clicking -bool true
  defaults -currentHost write NSGlobalDomain com.apple.mouse.tapBehavior -int 1
  defaults write com.apple.AppleMultitouchTrackpad TrackpadThreeFingerDrag -bool true
  defaults write com.apple.LaunchServices LSQuarantine -bool false
  defaults write NSGlobalDomain NSAutomaticCapitalizationEnabled -bool false
  defaults write NSGlobalDomain NSAutomaticDashSubstitutionEnabled -bool false
  defaults write NSGlobalDomain NSAutomaticPeriodSubstitutionEnabled -bool false
  defaults write NSGlobalDomain NSAutomaticQuoteSubstitutionEnabled -bool false
  defaults write NSGlobalDomain NSAutomaticSpellingCorrectionEnabled -bool false
  defaults write NSGlobalDomain KeyRepeat -int 1
  defaults write NSGlobalDomain InitialKeyRepeat -int 20
  defaults write NSGlobalDomain AppleShowAllExtensions -bool true
  defaults write NSGlobalDomain com.apple.springing.enabled -bool true
  defaults write NSGlobalDomain com.apple.springing.delay -float 0
  defaults write com.apple.finder ShowStatusBar -bool true
  defaults write com.apple.finder ShowPathbar -bool true
  defaults write com.apple.finder _FXShowPosixPathInTitle -bool true
  defaults write com.apple.finder _FXSortFoldersFirst -bool true
  defaults write com.apple.finder FXDefaultSearchScope -string "SCcf"
  defaults write com.apple.finder FXEnableExtensionChangeWarning -bool false
  defaults write com.apple.desktopservices DSDontWriteNetworkStores -bool true
  defaults write com.apple.desktopservices DSDontWriteUSBStores -bool true
  defaults write com.apple.frameworks.diskimages skip-verify -bool true
  defaults write com.apple.frameworks.diskimages skip-verify-locked -bool true
  defaults write com.apple.frameworks.diskimages skip-verify-remote -bool true
  defaults write com.apple.frameworks.diskimages auto-open-ro-root -bool true
  defaults write com.apple.frameworks.diskimages auto-open-rw-root -bool true
  defaults write com.apple.finder FXPreferredViewStyle -string "Nlsv"
  defaults write com.apple.finder WarnOnEmptyTrash -bool false
  defaults write com.apple.dock autohide -bool true
  defaults write com.apple.dock "autohide-delay" -float "0"
  # The input-source indicator beside the cursor blocks the focused app's
  # main thread for about 0.5 s on every input-source change, which stalls
  # AeroSpace's Accessibility calls while LockIME switches.
  defaults write NSGlobalDomain TSMLanguageIndicatorEnabled -bool false

  local consumer
  for consumer in Dock Finder; do
    killall "$consumer" >/dev/null 2>&1 || true
  done
  info "Key repeat defaults take effect after the next login."

  if ! sudo_run nvram StartupMute=%01; then
    skip "Could not set the startup mute NVRAM value on this Mac."
  fi
}

install_homebrew() {
  log "Checking Homebrew"

  if [[ ! -x /opt/homebrew/bin/brew ]]; then
    # The non-interactive installer requires a cached sudo credential on macOS.
    (( CAN_SUDO )) || ensure_sudo
    if ! (( CAN_SUDO )); then
      printf "Installing Homebrew needs administrator access; rerun from a terminal that can prompt for sudo.\n" >&2
      exit 1
    fi
    local installer
    if ! installer="$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"; then
      printf "Could not download the Homebrew installer.\n" >&2
      exit 1
    fi
    NONINTERACTIVE=1 /bin/bash -c "$installer"
  fi

  if [[ ! -x /opt/homebrew/bin/brew ]]; then
    printf "Homebrew installation completed but the brew executable was not found.\n" >&2
    exit 1
  fi

  eval "$(/opt/homebrew/bin/brew shellenv)"
}

install_brew_packages() {
  log "Installing Homebrew packages"

  local bundle_cask_skip
  bundle_cask_skip="$(brew_bundle_cask_skip)"
  HOMEBREW_BUNDLE_CASK_SKIP="$bundle_cask_skip" brew bundle install --file="$DOTFILES_DIR/Brewfile"
  # `brew bundle install` skips up-to-date Brewfile formulae without upgrading
  # their non-Brewfile dependencies, which can leave older transitive formulae
  # linked against a dylib SONAME that another upgrade just replaced.
  HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ASK=1 brew upgrade --formula
  log "Checking Homebrew formula linkage"
  brew_check_linkage
}

link_dotfiles() {
  log "Linking dotfiles with Stow"

  preflight_dotfiles || return 1

  if [[ -f "$HOME/.zprofile" && ! -L "$HOME/.zprofile" ]]; then
    if cmp -s "$DOTFILES_DIR/home/.zprofile" "$HOME/.zprofile"; then
      rm -- "$HOME/.zprofile"
    else
      mv "$HOME/.zprofile" "$HOME/.zprofile.local"
      info "Preserved the existing .zprofile as .zprofile.local"
    fi
  fi

  local output container
  local -a containers
  output="$(stow_target_directories)" || return 1
  containers=("${(@f)output}")
  for container in "${containers[@]}"; do
    if [[ -L "$HOME/$container" ]]; then
      rm "$HOME/$container"
    fi
    mkdir -p "$HOME/$container"
  done

  # Stow plans every operation first and aborts on a conflict before
  # changing anything, so no separate --simulate pass is needed.
  if ! run_stow --dir="$DOTFILES_DIR" --restow --target="$HOME" home; then
    printf "Stow found conflicting files. Back them up or remove them, then rerun setup.\n" >&2
    exit 1
  fi

  local legacy_agents_dir="$HOME/Library/LaunchAgents"
  if [[ -L "$legacy_agents_dir" \
    && "$(readlink "$legacy_agents_dir")" == (|*/)home/Library/LaunchAgents ]]; then
    launchctl bootout "gui/$(id -u)/com.biboy.openusage" 2>/dev/null || true
    rm -- "$legacy_agents_dir"
    mkdir -p "$legacy_agents_dir"
  fi
  local legacy_plist="$legacy_agents_dir/com.biboy.openusage.plist"
  if [[ -L "$legacy_plist" \
    && "$(readlink "$legacy_plist")" == (|*/)home/Library/LaunchAgents/com.biboy.openusage.plist ]]; then
    launchctl bootout "gui/$(id -u)/com.biboy.openusage" 2>/dev/null \
      || launchctl bootout "gui/$(id -u)" "$legacy_plist" 2>/dev/null \
      || true
    rm -- "$legacy_plist"
  fi

  # Git reads the tracked ~/.config/git/config first and writes
  # `git config --global` (and gh auth setup-git) into ~/.gitconfig whenever
  # that file exists, so keeping an untracked one keeps tool-written
  # settings out of the repository. The restow above has removed any link
  # left from the formerly tracked ~/.gitconfig; -L guards a leftover one.
  [[ -e "$HOME/.gitconfig" || -L "$HOME/.gitconfig" ]] || : >"$HOME/.gitconfig"
}

install_claude_cli() {
  # The native installer downloads the release on every run; an installed
  # Claude Code checks its own release metadata and downloads only on a change.
  if [[ -x "$HOME/.local/bin/claude" ]]; then
    log "Updating Claude Code with its own updater"
    "$HOME/.local/bin/claude" update
  else
    log "Installing latest Claude Code with the native installer"
    curl -fsSL https://claude.ai/install.sh \
      | PATH="$HOME/.local/bin:$PATH" /bin/bash -s -- latest
  fi
  "$HOME/.local/bin/claude" --version
}

install_codex_cli() {
  log "Installing latest Codex CLI with the standalone installer"
  curl -fsSL https://chatgpt.com/codex/install.sh \
    | PATH="$HOME/.local/bin:$PATH" CODEX_NON_INTERACTIVE=1 \
      CODEX_INSTALL_DIR="$HOME/.local/bin" /bin/sh -s -- --release latest
  "$HOME/.local/bin/codex" --version
}

install_agy_cli() {
  # install.sh exits early when the binary already exists, and its final
  # `agy install` step appends a PATH line to ~/.zshrc and ~/.zprofile, so
  # first-time installs run against a disposable HOME.
  if [[ -x "$HOME/.local/bin/agy" ]]; then
    log "Updating Antigravity CLI with its own updater"
    "$HOME/.local/bin/agy" update
  else
    log "Installing latest Antigravity CLI with the native installer"
    local install_dir="$HOME/.local/bin"
    local installer_home
    local install_status=0
    installer_home="$(mktemp -d)"
    {
      curl -fsSL https://antigravity.google/cli/install.sh \
        | HOME="$installer_home" PATH="$install_dir:$PATH" \
          /bin/bash -s -- --dir "$install_dir"
    } || install_status=$?
    rm -rf -- "$installer_home"
    (( install_status == 0 )) || return "$install_status"
  fi
  "$HOME/.local/bin/agy" --version
}

install_zinit() {
  log "Installing latest zinit"

  local zinit_dir="${XDG_DATA_HOME:-$HOME/.local/share}/zinit/zinit.git"
  ensure_latest_git_checkout https://github.com/zdharma-continuum/zinit.git "$zinit_dir"
  rm -f -- "$zinit_dir/zinit.zsh.zwc"
  zsh -fc 'zcompile -U "$1"' zsh "$zinit_dir/zinit.zsh"
}

install_zsh_plugins() {
  log "Installing latest zsh plugins"
  local zinit_dir="${XDG_DATA_HOME:-$HOME/.local/share}/zinit/zinit.git"
  local state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/dotfiles"
  local update_log="$state_dir/zinit-update.log"
  local exit_code=0
  mkdir -p "$state_dir"
  # Source the declared plugin set, prune checkouts it no longer declares (a
  # stale upstream would otherwise fail the update), and retain diagnostics
  # even if zinit exits the child shell before returning to us.
  # `@zinit-scheduler burst` loads the deferred snippets so --clean keeps them.
  zsh -c 'source "$HOME/.zshrc"; ZINIT[ZCOMPDUMP_PATH]="$HOME/.zcompdump-${ZSH_VERSION}"; @zinit-scheduler burst; zinit delete --clean --yes; zinit update --all --no-pager' </dev/null \
    >"$update_log" 2>&1 || exit_code=$?
  cat "$update_log"
  if ! zinit_update_succeeded "$update_log" "$exit_code" \
    || ! verify_zinit_checkouts "${XDG_DATA_HOME:-$HOME/.local/share}/zinit/plugins" "$update_log"; then
    printf "Zinit update failed verification; see %s\n" "$update_log" >&2
    return 1
  fi
  zsh -fc 'source "$1"; zinit cclear && zinit creinstall -q zsh-users/zsh-completions && rm -f -- "$HOME"/.zcompdump*(N)' \
    zsh "$zinit_dir/zinit.zsh" </dev/null
}

install_yazi_flavor() {
  if (( UPDATE_LOCKS )); then
    log "Updating the Yazi flavor to its latest version"
    ya pkg upgrade yazi-rs/flavors:catppuccin-mocha
  else
    log "Installing the Yazi flavor pinned in package.toml"
    ya pkg install
  fi
}

install_kitty() {
  local app_dir="/Applications/kitty.app"
  local kitty_bin="$app_dir/Contents/MacOS/kitty"
  local installed_version latest_version=""

  # The installer picks its release from current-version.txt; skip the
  # download when the installed app already reports that version.
  installed_version="$("$kitty_bin" --version 2>/dev/null)" || installed_version=""
  installed_version="${${(z)installed_version}[2]}"
  if [[ -n "$installed_version" ]]; then
    latest_version="$(curl -fsSL https://sw.kovidgoyal.net/kitty/current-version.txt)" \
      || latest_version=""
  fi
  if [[ -n "$installed_version" && "$installed_version" == "$latest_version" ]]; then
    log "kitty $installed_version is already the latest release"
  else
    log "Installing latest kitty with the official installer"
    curl -fsSL https://sw.kovidgoyal.net/kitty/installer.sh | sh /dev/stdin launch=n
  fi

  mkdir -p "$HOME/.local/bin"
  ln -sf "$kitty_bin" "$HOME/.local/bin/kitty"
  ln -sf "$app_dir/Contents/MacOS/kitten" "$HOME/.local/bin/kitten"
}

install_zed_cli() {
  log "Linking Zed CLI"

  # The Homebrew cask links /opt/homebrew/bin/zed, while a hand-installed
  # /Applications/Zed.app stays on the skip list and needs its own link.
  mkdir -p "$HOME/.local/bin"
  ln -sf "/Applications/Zed.app/Contents/MacOS/cli" "$HOME/.local/bin/zed"
  "$HOME/.local/bin/zed" --version
}

install_sketchybar_helpers() {
  local helper_bin_dir="$HOME/.local/libexec/sketchybar"
  local menus_dir="$DOTFILES_DIR/home/.config/sketchybar/helpers/menus"
  local build_dir

  mkdir -p "$helper_bin_dir"
  rm -f -- "$helper_bin_dir/cpu_load" "$helper_bin_dir/network_load"
  if [[ -x "$helper_bin_dir/menus" \
    && "$helper_bin_dir/menus" -nt "$menus_dir/menus.c" \
    && "$helper_bin_dir/menus" -nt "$menus_dir/makefile" \
    && "$helper_bin_dir/menus" -nt "$menus_dir/../common.mk" ]]; then
    info "SketchyBar menu helper already up to date"
    return 0
  fi

  build_dir="$(mktemp -d)"
  if make -C "$menus_dir" BINDIR="$build_dir"; then
    /usr/bin/install -m 755 "$build_dir/menus" "$helper_bin_dir/menus"
  else
    rm -f -- "$helper_bin_dir/menus"
    skip "Could not build the optional private-framework SketchyBar menu helper."
  fi
  rm -r -- "$build_dir"
}

install_sketchybar_assets() {
  log "Installing Sketchybar assets"

  install_sketchybar_helpers

  local sbarlua_repository="https://github.com/FelixKratz/SbarLua.git"
  local sbarlua_dir="$HOME/.local/share/sketchybar_lua"
  local sbarlua_stamp="$sbarlua_dir/.dotfiles-ref"
  local tmp_dir latest_commit installed_commit build_status=0

  # One ls-remote request tells whether the stamped build is still current;
  # the clone below only happens when it is not.
  latest_commit="$(git ls-remote "$sbarlua_repository" HEAD)"
  latest_commit="${latest_commit%%$'\t'*}"
  if [[ -f "$sbarlua_dir/sketchybar.so" && -r "$sbarlua_stamp" \
    && "$(<"$sbarlua_stamp")" == "$latest_commit" ]]; then
    info "SbarLua already installed"
    return 0
  fi

  tmp_dir="$(mktemp -d)"
  # Check the build status explicitly instead of relying on errexit: zsh 5.9
  # skips always blocks and EXIT traps when errexit stops a function, which
  # used to leave the clone behind after a failed make.
  {
    git clone --filter=blob:none --depth=1 "$sbarlua_repository" "$tmp_dir" \
      && installed_commit="$(git -C "$tmp_dir" rev-parse HEAD)" \
      && make -C "$tmp_dir" install
  } || build_status=$?
  rm -rf -- "$tmp_dir"
  (( build_status == 0 )) || return "$build_status"
  printf "%s\n" "$installed_commit" >"$sbarlua_stamp"
}

install_tmux_plugins() {
  log "Installing latest tmux plugins"

  local output repository plugin plugin_dir
  local -a repositories
  local -A declared_plugins
  output="$(tmux_plugin_repositories)" || return 1
  repositories=("${(@f)output}")
  repositories=("${(@)repositories:#}")

  mkdir -p "$HOME/.tmux/plugins"
  for repository in "${repositories[@]}"; do
    plugin="${repository##*/}"
    declared_plugins[$plugin]=1
    ensure_latest_git_checkout "https://github.com/$repository.git" \
      "$HOME/.tmux/plugins/$plugin"
  done

  # plugins.conf is the manifest; remove checkouts it no longer declares.
  for plugin_dir in "$HOME/.tmux/plugins"/*(N/); do
    (( ${+declared_plugins[${plugin_dir:t}]} )) || rm -rf -- "$plugin_dir"
  done
}

accept_xcode_license() {
  if (( NEEDS_XCODE_LICENSE )); then
    log "Accepting Xcode license"
    (( CAN_SUDO )) || ensure_sudo
    sudo_run xcodebuild -license accept
  fi
}

wait_for_process_exit() {
  local attempt
  for attempt in {1..40}; do
    process_running "$1" || return 0
    sleep 0.25
  done
  return 1
}

restart_lockime() {
  # LockIME keeps its rules in its own defaults domain and writes them back
  # whenever it saves, so the rules are loaded while it is not running.
  if process_running LockIME; then
    if ! osascript -e 'quit app "LockIME"' >/dev/null; then
      skip "Could not stop LockIME."
      return 1
    fi
    if ! wait_for_process_exit LockIME; then
      skip "LockIME did not stop; restart it manually."
      return 1
    fi
  fi

  local rules_hex
  rules_hex="$(xxd -p "$DOTFILES_DIR/home/.config/lockime/rules.json" | tr -d '\n')"
  if [[ -z "$rules_hex" ]]; then
    skip "Could not read the LockIME rules."
    return 1
  fi
  defaults write com.oomol.LockIME lockConfiguration -data "$rules_hex"
  if ! open -gja LockIME; then
    skip "Could not open LockIME."
    return 1
  fi

  local attempt
  for attempt in {1..20}; do
    process_running LockIME && return 0
    sleep 0.25
  done
  skip "LockIME did not start."
  return 1
}

wait_for_aerospace() {
  local attempt
  for attempt in {1..40}; do
    process_running AeroSpace && aerospace list-workspaces --all --count >/dev/null 2>&1 && return 0
    sleep 0.25
  done
  return 1
}

restart_aerospace() {
  if process_running AeroSpace; then
    if ! preflight_aerospace_config; then
      skip "AeroSpace configuration did not pass strict validation."
      return 1
    fi
    # Quitting AeroSpace drops every window's workspace assignment, so reload
    # in place unless the binary changed under the running server.
    local version_output client_version server_version
    version_output="$(aerospace --version 2>/dev/null)" || version_output=""
    client_version="$(printf '%s\n' "$version_output" | awk '/CLI client version:/ { print $NF }')"
    server_version="$(printf '%s\n' "$version_output" | awk '/server version:/ { print $NF }')"
    if [[ -n "$client_version" && "$client_version" == "$server_version" ]]; then
      if ! aerospace reload-config --no-gui; then
        skip "Could not reload AeroSpace config."
        return 1
      fi
      return 0
    fi
    if ! osascript -e 'quit app "AeroSpace"'; then
      skip "Could not stop AeroSpace."
      return 1
    fi
    if ! wait_for_process_exit AeroSpace; then
      skip "AeroSpace did not stop; restart it manually."
      return 1
    fi
  fi

  if ! open -g -a AeroSpace; then
    skip "Could not open AeroSpace."
    return 1
  fi

  if ! wait_for_aerospace; then
    skip "AeroSpace started but its CLI is not ready."
    return 1
  fi
  # The fresh launch already loaded the config; only the deferred strict
  # validation is still outstanding.
  if ! preflight_aerospace_config; then
    skip "AeroSpace configuration did not pass strict validation after launch."
    return 1
  fi
}

restart_sketchybar() {
  if ! brew services restart sketchybar; then
    skip "Could not start SketchyBar."
    return 1
  fi

  # The bar answers --query bar before (or without) loading sketchybarrc;
  # space.1 exists only once the Lua config has run.
  local attempt
  for attempt in {1..40}; do
    sketchybar --query space.1 >/dev/null 2>&1 && return 0
    sleep 0.25
  done
  skip "SketchyBar service started but its Lua configuration did not load."
  return 1
}

restart_services() {
  log "Restarting LockIME, AeroSpace, and SketchyBar"

  local failed=0
  restart_lockime || failed=1
  if restart_aerospace; then
    restart_sketchybar || failed=1
  else
    failed=1
    skip "AeroSpace is not ready; SketchyBar was not restarted."
  fi

  if (( failed )); then
    printf "One or more required services failed postflight checks.\n" >&2
    return 1
  fi
}

print_summary() {
  local exit_code="$1"

  if (( exit_code )); then
    warn "Setup finished with failed service postflight checks"
  else
    log "Setup complete"
  fi

  if (( ${#SKIPPED[@]} )); then
    printf "Skipped steps:\n"
    local item
    for item in "${SKIPPED[@]}"; do
      printf "  - %s\n" "$item"
    done
  fi

  if (( UPDATE_LOCKS )); then
    local lock_status
    lock_status="$(git -C "$DOTFILES_DIR" status --short -- \
      home/.config/yazi/package.toml)"
    if [[ -n "$lock_status" ]]; then
      printf "Updated lock file; commit the bump:\n%s\n" "$lock_status"
    else
      printf "Lock file is unchanged.\n"
    fi
  fi
}

install_zsh_stack() {
  install_zinit
  install_zsh_plugins
}

run_parallel_installers() {
  mkdir -p "$HOME/.local/bin"
  INSTALLER_WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-installers.XXXXXX")"
  INSTALLER_PIDS=()

  local -a steps=(
    install_claude_cli
    install_codex_cli
    install_agy_cli
    install_zsh_stack
    install_kitty
    install_zed_cli
    install_sketchybar_assets
    install_tmux_plugins
    install_yazi_flavor
  )
  local index=0 step
  for step in "${steps[@]}"; do
    index=$(( index + 1 ))
    (
      SKIP_LOG_FILE="$INSTALLER_WORK_DIR/$index.skip"
      "$step"
    ) >"$INSTALLER_WORK_DIR/$index.log" 2>&1 &
    INSTALLER_PIDS+=("$!")
  done

  local installer_status=0 job_status skipped_item
  for (( index = 1; index <= ${#INSTALLER_PIDS[@]}; index++ )); do
    job_status=0
    wait "${INSTALLER_PIDS[index]}" || job_status=$?
    if (( job_status != 0 && installer_status == 0 )); then
      installer_status=$job_status
    fi
    cat "$INSTALLER_WORK_DIR/$index.log"
    if [[ -s "$INSTALLER_WORK_DIR/$index.skip" ]]; then
      while IFS= read -r skipped_item || [[ -n "$skipped_item" ]]; do
        SKIPPED+=("$skipped_item")
      done <"$INSTALLER_WORK_DIR/$index.skip"
    fi
  done

  INSTALLER_PIDS=()
  command rm -rf -- "$INSTALLER_WORK_DIR"
  INSTALLER_WORK_DIR=""
  return "$installer_status"
}

main() {
  parse_args "$@"
  preflight_setup
  if (( APPLY_SYSTEM_DEFAULTS )); then
    ensure_sudo
  fi
  accept_xcode_license
  if (( APPLY_SYSTEM_DEFAULTS )); then
    setup_system_preferences
  else
    info "Skipping macOS defaults"
  fi
  install_homebrew
  install_brew_packages
  link_dotfiles
  run_parallel_installers
  local exit_code=0
  restart_services || exit_code=1
  print_summary "$exit_code"
  return "$exit_code"
}

if [[ "${ZSH_EVAL_CONTEXT:-}" == toplevel ]]; then
  main "$@"
fi
