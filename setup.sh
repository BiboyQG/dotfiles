#!/usr/bin/env zsh
set -euo pipefail

DOTFILES_DIR="${0:A:h}"
source "$DOTFILES_DIR/lib/brew_bundle.zsh"
source "$DOTFILES_DIR/lib/process_tree.zsh"
ZSH_PLUGINS=(
  "zsh-users/zsh-completions:zsh-completions"
  "Aloxaf/fzf-tab:fzf-tab"
  "zsh-users/zsh-autosuggestions:zsh-autosuggestions"
  "zsh-users/zsh-syntax-highlighting:zsh-syntax-highlighting"
)
SKIPPED=()
SKIP_LOG_FILE=""
CAN_SUDO=0
SUDO_CHECKED=0
SUDO_KEEPALIVE_PID=""
CLEANED_UP=0
INSTALLER_PIDS=()
INSTALLER_WORK_DIR=""
APPLY_SYSTEM_DEFAULTS=1
UPDATE_LOCKS=0
NEEDS_XCODE_LICENSE=0
XCODE_DEVELOPER_DIR=""
DOTFILES_PREFLIGHTED=0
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

  git -C "$destination" remote set-url origin "$repository"

  local branch symref_output missing_head=0
  if ! branch="$(git -C "$destination" symbolic-ref --quiet --short refs/remotes/origin/HEAD)"; then
    missing_head=1
    symref_output="$(git -C "$destination" ls-remote --symref origin HEAD)" || return 1
    symref_output="${${(@f)symref_output}[1]:-}"
    if [[ "$symref_output" != "ref: refs/heads/"*$'\tHEAD' ]]; then
      printf "Could not resolve default branch for %s\n" "$repository" >&2
      return 1
    fi
    branch="${${symref_output#ref: refs/heads/}%$'\tHEAD'}"
  fi
  branch="${branch#origin/}"
  [[ -n "$branch" ]] || return 1
  git -C "$destination" fetch --depth=1 --prune origin \
    "+refs/heads/${branch}:refs/remotes/origin/${branch}"
  if (( missing_head )); then
    git -C "$destination" symbolic-ref refs/remotes/origin/HEAD "refs/remotes/origin/$branch"
  fi
  git -C "$destination" checkout --quiet -B "$branch" "origin/$branch"
}

ensure_sudo() {
  (( CAN_SUDO || SUDO_CHECKED )) && return 0
  SUDO_CHECKED=1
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
  (( CLEANED_UP )) && return 0
  CLEANED_UP=1
  local -a pids_to_kill=()
  [[ -n "$SUDO_KEEPALIVE_PID" ]] && pids_to_kill+=("$SUDO_KEEPALIVE_PID")
  (( ${#INSTALLER_PIDS[@]} )) && pids_to_kill+=("${INSTALLER_PIDS[@]}")
  SUDO_KEEPALIVE_PID=""
  INSTALLER_PIDS=()
  if (( ${#pids_to_kill[@]} )); then
    kill_process_trees "${pids_to_kill[@]}"
  fi
  if [[ -n "$INSTALLER_WORK_DIR" ]]; then
    local work_dir="$INSTALLER_WORK_DIR"
    INSTALLER_WORK_DIR=""
    command rm -rf -- "$work_dir"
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

  if ! XCODE_DEVELOPER_DIR="$(xcode-select -p 2>/dev/null)" \
    || [[ -z "$XCODE_DEVELOPER_DIR" ]]; then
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
  local developer_dir="${XCODE_DEVELOPER_DIR:-}"
  if [[ -z "$developer_dir" ]]; then
    developer_dir="$(xcode-select -p 2>/dev/null || true)"
  fi
  if [[ -n "$developer_dir" && "$developer_dir" != /Library/Developer/CommandLineTools ]] \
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
  local plugins_dir="${XDG_DATA_HOME:-$HOME/.local/share}/zsh/plugins"
  local spec repository name
  for spec in "${ZSH_PLUGINS[@]}"; do
    repository="${spec%%:*}"
    name="${spec#*:}"
    preflight_github_checkout "$repository" "$plugins_dir/$name" || return 1
  done
  preflight_github_checkout "catppuccin/tmux" \
    "$HOME/.tmux/plugins/tmux" || return 1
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

preflight_stow_manifests() {
  load_stow_ignore_patterns
}

preflight_stow_directory() {
  local source_dir="$1"
  local target_dir="$2"
  local source target

  for source in "$source_dir"/*(DN); do
    stow_path_is_ignored "${source#$DOTFILES_DIR/home/}" && continue
    target="$target_dir/${source:t}"

    if [[ "$source" == "$DOTFILES_DIR/home/.zprofile" \
      && -f "$target" && ! -L "$target" ]]; then
      continue
    fi

    if [[ -d "$source" ]]; then
      if [[ -L "$target" ]]; then
        if ! [[ "$(readlink "$target")" != /* && -e "$target" && "${target:A}" == "${source:A}" ]]; then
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
      if ! [[ "$(readlink "$target")" != /* && -e "$target" && "${target:A}" == "${source:A}" ]]; then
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

  local -a stow_args=(
    --dir="$DOTFILES_DIR"
    --simulate
    --restow
    --no-folding
    --target="$HOME"
  )
  if [[ -f "$HOME/.zprofile" && ! -L "$HOME/.zprofile" ]]; then
    stow_args+=(--ignore='^\.zprofile$')
  fi

  run_stow "${stow_args[@]}" home
}

preflight_dotfiles() {
  DOTFILES_PREFLIGHTED=0
  log "Checking dotfile conflicts"
  preflight_stow_manifests || return 1
  preflight_zprofile || return 1
  preflight_stow_directory "$DOTFILES_DIR/home" "$HOME" || return 1
  preflight_stow_simulation || return 1
  if have stow; then
    DOTFILES_PREFLIGHTED=1
  fi
}

read_aerospace_versions() {
  client_version=""
  server_version=""
  local version_output line value

  version_output="$(aerospace --version 2>/dev/null)" || version_output=""
  for line in "${(@f)version_output}"; do
    if [[ "$line" == *"CLI client version:"* ]]; then
      value="${line#*CLI client version:}"
      value="${value#"${value%%[![:space:]]*}"}"
      client_version="${value%"${value##*[![:space:]]}"}"
    elif [[ "$line" == *"server version:"* ]]; then
      value="${line#*server version:}"
      value="${value#"${value%%[![:space:]]*}"}"
      value="${value%"${value##*[![:space:]]}"}"
      [[ "$value" == Unknown* ]] || server_version="$value"
    fi
  done
}

preflight_aerospace_config() {
  local allow_defer=1
  [[ "${1:-}" == --no-defer ]] && allow_defer=0

  if ! have aerospace; then
    (( allow_defer )) && return 0
    printf "AeroSpace CLI is not installed.\n" >&2
    return 1
  fi
  if ! process_running AeroSpace; then
    if (( allow_defer )); then
      info "Deferring AeroSpace validation until its server is running"
      return 0
    fi
    printf "AeroSpace is not running.\n" >&2
    return 1
  fi
  local client_version="" server_version=""
  read_aerospace_versions
  if [[ -n "$client_version" && -n "$server_version" \
    && "$client_version" != "$server_version" ]]; then
    if (( allow_defer )); then
      info "Deferring AeroSpace validation until the upgraded server restarts"
      return 0
    fi
    printf "AeroSpace CLI (%s) does not match running server (%s).\n" \
      "$client_version" "$server_version" >&2
    return 1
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

preflight_setup() {
  require_supported_platform
  require_command_line_tools
  preflight_xcode_license
  preflight_brew_taps || return 1
  preflight_existing_git_checkouts || return 1
  preflight_dotfiles || return 1
  preflight_aerospace_config || return 1
}

needs_startup_mute() {
  [[ "$(nvram StartupMute 2>/dev/null || true)" != $'StartupMute\t%01' ]]
}

needs_ac_sleep_disabled() {
  local output line in_ac=0
  local -a fields

  output="$(pmset -g custom 2>/dev/null)" || return 0
  for line in "${(@f)output}"; do
    line="${line%"${line##*[![:space:]]}"}"
    if [[ -n "$line" && "$line" != [[:space:]]* ]]; then
      if [[ "$line" == "AC Power:" ]]; then
        in_ac=1
      else
        in_ac=0
      fi
      continue
    fi
    if (( in_ac )); then
      fields=(${=line})
      if [[ "${fields[1]:-}" == "sleep" ]]; then
        [[ "${fields[2]:-}" == "0" ]] && return 1
        return 0
      fi
    fi
  done
  return 0
}

setup_system_preferences() {
  log "Applying macOS defaults"

  osascript -e 'tell application "System Settings" to quit' >/dev/null 2>&1 || true

  local dock_before finder_before tsm_before
  dock_before="$(defaults export com.apple.dock - 2>/dev/null || true)"
  finder_before="$(defaults export com.apple.finder - 2>/dev/null || true)"
  tsm_before="$(defaults read NSGlobalDomain TSMLanguageIndicatorEnabled 2>/dev/null || true)"

  defaults write com.apple.AppleMultitouchTrackpad Clicking -bool true
  defaults write com.apple.driver.AppleBluetoothMultitouch.trackpad Clicking -bool true
  defaults -currentHost write NSGlobalDomain com.apple.mouse.tapBehavior -int 1
  defaults write com.apple.AppleMultitouchTrackpad TrackpadThreeFingerDrag -bool true
  defaults write com.apple.driver.AppleBluetoothMultitouch.trackpad TrackpadThreeFingerDrag -bool true
  defaults -currentHost write NSGlobalDomain com.apple.trackpad.threeFingerDragGesture -int 1
  defaults write NSGlobalDomain NSAutomaticCapitalizationEnabled -bool false
  defaults write NSGlobalDomain NSAutomaticDashSubstitutionEnabled -bool false
  defaults write NSGlobalDomain NSAutomaticPeriodSubstitutionEnabled -bool false
  defaults write NSGlobalDomain NSAutomaticQuoteSubstitutionEnabled -bool false
  defaults write NSGlobalDomain NSAutomaticSpellingCorrectionEnabled -bool false
  defaults write NSGlobalDomain ApplePressAndHoldEnabled -bool false
  defaults write NSGlobalDomain KeyRepeat -int 1
  defaults write NSGlobalDomain InitialKeyRepeat -int 20
  defaults write NSGlobalDomain AppleShowAllExtensions -bool true
  defaults write NSGlobalDomain com.apple.springing.enabled -bool true
  defaults write NSGlobalDomain com.apple.springing.delay -float 0
  defaults write NSGlobalDomain _HIHideMenuBar -bool true
  defaults write NSGlobalDomain NSWindowShouldDragOnGesture -bool true
  defaults write NSGlobalDomain NSGlassTintAmount -float 1
  defaults write NSGlobalDomain NSAutomaticWindowAnimationsEnabled -bool false
  defaults write NSGlobalDomain NSWindowResizeTime -float 0.001
  defaults write NSGlobalDomain QLPanelAnimationDuration -float 0
  defaults write com.apple.WindowManager EnableStandardClickToShowDesktop -bool false
  defaults write com.apple.WindowManager EnableTiledWindowMargins -bool false
  defaults write com.apple.finder ShowStatusBar -bool true
  defaults write com.apple.finder ShowPathbar -bool true
  defaults write com.apple.finder _FXShowPosixPathInTitle -bool true
  defaults write com.apple.finder _FXSortFoldersFirst -bool true
  defaults write com.apple.finder FXDefaultSearchScope -string "SCcf"
  defaults write com.apple.finder FXEnableExtensionChangeWarning -bool false
  defaults write com.apple.desktopservices DSDontWriteNetworkStores -bool true
  defaults write com.apple.finder FXPreferredViewStyle -string "Nlsv"
  defaults write com.apple.finder WarnOnEmptyTrash -bool false
  defaults write com.apple.finder DisableAllAnimations -bool true
  defaults write com.apple.dock autohide -bool true
  defaults write com.apple.dock "autohide-delay" -float "0"
  defaults write com.apple.dock "autohide-time-modifier" -float "0"
  defaults write com.apple.dock launchanim -bool false
  defaults write com.apple.dock mineffect -string "scale"
  defaults write com.apple.dock mru-spaces -bool false
  defaults write com.apple.dock expose-group-apps -bool true
  # The input-source indicator beside the cursor blocks the focused app's
  # main thread for about 0.5 s on every input-source change, which stalls
  # AeroSpace's Accessibility calls while LockIME switches.
  defaults write NSGlobalDomain TSMLanguageIndicatorEnabled -bool false

  local activate_settings="${1:-/System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings}"
  if [[ -x "$activate_settings" ]]; then
    "$activate_settings" -u >/dev/null 2>&1 || true
  else
    info "Key repeat defaults take effect after the next login."
  fi

  if [[ "$(defaults export com.apple.dock - 2>/dev/null || true)" != "$dock_before" ]]; then
    killall Dock >/dev/null 2>&1 || true
  fi
  if [[ "$(defaults export com.apple.finder - 2>/dev/null || true)" != "$finder_before" ]]; then
    killall Finder >/dev/null 2>&1 || true
  fi
  if [[ "$(defaults read NSGlobalDomain TSMLanguageIndicatorEnabled 2>/dev/null || true)" != "$tsm_before" ]]; then
    killall TextInputMenuAgent >/dev/null 2>&1 || true
  fi

  if needs_startup_mute; then
    (( CAN_SUDO )) || ensure_sudo
    if ! sudo_run nvram StartupMute=%01; then
      skip "Could not set the startup mute NVRAM value on this Mac."
    fi
  fi
  if needs_ac_sleep_disabled; then
    (( CAN_SUDO )) || ensure_sudo
    if ! sudo_run pmset -c sleep 0; then
      skip "Could not disable automatic sleep on AC power."
    fi
  fi
}

setup_accessibility_display() {
  local appservices_lib="${1:-/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices}"

  log "Configuring Accessibility Reduce motion and Reduce transparency"
  if ! have python3; then
    skip "python3 is unavailable; enable Reduce motion and Reduce transparency in System Settings > Accessibility > Display."
    return 0
  fi

  # HIServices writes com.apple.universalaccess (TCC-protected: the calling
  # terminal needs Full Disk Access) and posts distributed notifications so
  # WindowServer applies both toggles immediately; a fresh subprocess verifies
  # cfprefsd persisted the write instead of rejecting it silently.
  if ! python3 - "$appservices_lib" <<'PY'
import ctypes
import subprocess
import sys

VERIFY_CODE = """
import ctypes, sys
lib = ctypes.CDLL(sys.argv[1])
for name in ("_AXInterfaceGetReduceMotionEnabled", "_AXInterfaceGetReduceTransparencyEnabled"):
    fn = getattr(lib, name, None)
    if fn is None:
        raise SystemExit(1)
    fn.argtypes = []
    fn.restype = ctypes.c_ubyte
    if not fn():
        raise SystemExit(1)
"""


def main() -> int:
    lib_path = sys.argv[1]
    lib = ctypes.CDLL(lib_path)
    get_motion = getattr(lib, "_AXInterfaceGetReduceMotionEnabled", None)
    set_motion = getattr(lib, "_AXInterfaceSetReduceMotionEnabled", None)
    get_transp = getattr(lib, "_AXInterfaceGetReduceTransparencyEnabled", None)
    set_transp = getattr(lib, "_AXInterfaceSetReduceTransparencyEnabled", None)
    if None in (get_motion, set_motion, get_transp, set_transp):
        return 1

    get_motion.argtypes = []
    get_motion.restype = ctypes.c_ubyte
    set_motion.argtypes = [ctypes.c_ubyte]
    set_motion.restype = None
    get_transp.argtypes = []
    get_transp.restype = ctypes.c_ubyte
    set_transp.argtypes = [ctypes.c_ubyte]
    set_transp.restype = None

    motion = bool(get_motion())
    transp = bool(get_transp())
    if motion and transp:
        return 0
    if not motion:
        set_motion(1)
    if not transp:
        set_transp(1)

    res = subprocess.run([sys.executable, "-c", VERIFY_CODE, lib_path])
    return 0 if res.returncode == 0 else 1


try:
    raise SystemExit(main())
except Exception:
    raise SystemExit(1)
PY
  then
    skip "Could not enable Reduce motion and Reduce transparency; grant Full Disk Access to your terminal or set them in System Settings > Accessibility > Display."
  fi
}

setup_spotlight_exclusions() {
  local coreservices_lib="${1:-/System/Library/Frameworks/CoreServices.framework/CoreServices}"
  local dir
  local -a targets=()

  log "Configuring Spotlight Search Privacy exclusions"
  for dir in \
    "$HOME/workspace" \
    "$HOME/.claude" \
    "$HOME/.codex" \
    "$HOME/.gemini"; do
    [[ -d "$dir" ]] && targets+=("${dir:A}")
  done
  (( ${#targets[@]} )) || return 0

  if ! have python3; then
    skip "python3 is unavailable; add Spotlight exclusions in System Settings > Spotlight."
    return 0
  fi

  # System Settings > Spotlight > Search Privacy uses CoreServices's private
  # _MDCopyExclusionList / _MDSetExclusion RPCs to mds (no sudo or Full Disk
  # Access needed for user-owned folders); skip if a future macOS drops them.
  if ! python3 - "$coreservices_lib" "${targets[@]}" <<'PY'
import ctypes
import os
import sys
import unicodedata

UTF8 = 0x08000100


def norm(path: str) -> str:
    return unicodedata.normalize("NFC", os.path.realpath(path))


def main() -> int:
    coreservices_path = sys.argv[1]
    targets = sys.argv[2:]
    cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
    cs = ctypes.CDLL(coreservices_path)

    cf.CFGetTypeID.argtypes = [ctypes.c_void_p]
    cf.CFGetTypeID.restype = ctypes.c_ulong
    cf.CFArrayGetTypeID.argtypes = []
    cf.CFArrayGetTypeID.restype = ctypes.c_ulong
    cf.CFStringGetTypeID.argtypes = []
    cf.CFStringGetTypeID.restype = ctypes.c_ulong
    cf.CFStringCreateWithCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32]
    cf.CFStringCreateWithCString.restype = ctypes.c_void_p
    cf.CFArrayGetCount.argtypes = [ctypes.c_void_p]
    cf.CFArrayGetCount.restype = ctypes.c_long
    cf.CFArrayGetValueAtIndex.argtypes = [ctypes.c_void_p, ctypes.c_long]
    cf.CFArrayGetValueAtIndex.restype = ctypes.c_void_p
    cf.CFStringGetLength.argtypes = [ctypes.c_void_p]
    cf.CFStringGetLength.restype = ctypes.c_long
    cf.CFStringGetMaximumSizeForEncoding.argtypes = [ctypes.c_long, ctypes.c_uint32]
    cf.CFStringGetMaximumSizeForEncoding.restype = ctypes.c_long
    cf.CFStringGetCString.argtypes = [
        ctypes.c_void_p,
        ctypes.c_char_p,
        ctypes.c_long,
        ctypes.c_uint32,
    ]
    cf.CFStringGetCString.restype = ctypes.c_ubyte
    cf.CFRelease.argtypes = [ctypes.c_void_p]
    cf.CFRelease.restype = None

    copy_list = getattr(cs, "_MDCopyExclusionList", None)
    set_exclusion = getattr(cs, "_MDSetExclusion", None)
    if copy_list is None or set_exclusion is None:
        return 1
    copy_list.argtypes = []
    copy_list.restype = ctypes.c_void_p
    set_exclusion.argtypes = [ctypes.c_void_p, ctypes.c_ubyte]
    set_exclusion.restype = ctypes.c_int

    existing: set[str] = set()
    arr = copy_list()
    if arr:
        array_type = cf.CFArrayGetTypeID()
        string_type = cf.CFStringGetTypeID()
        try:
            if cf.CFGetTypeID(arr) != array_type:
                return 1
            count = cf.CFArrayGetCount(arr)
            for idx in range(count):
                item = cf.CFArrayGetValueAtIndex(arr, idx)
                if not item or cf.CFGetTypeID(item) != string_type:
                    return 1
                cap = cf.CFStringGetMaximumSizeForEncoding(cf.CFStringGetLength(item), UTF8) + 1
                buf = ctypes.create_string_buffer(cap)
                if not cf.CFStringGetCString(item, buf, cap, UTF8):
                    return 1
                existing.add(norm(os.fsdecode(buf.value)))
        finally:
            cf.CFRelease(arr)

    for target in targets:
        key = norm(target)
        if key in existing:
            continue
        real_target = os.path.realpath(target)
        cf_path = cf.CFStringCreateWithCString(None, os.fsencode(real_target), UTF8)
        if not cf_path:
            return 1
        try:
            if set_exclusion(cf_path, 1) != 0:
                return 1
        finally:
            cf.CFRelease(cf_path)
        existing.add(key)
    return 0


try:
    raise SystemExit(main())
except Exception:
    raise SystemExit(1)
PY
  then
    skip "Could not configure Spotlight Search Privacy exclusions; add them in System Settings > Spotlight."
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

  export HOMEBREW_PREFIX=/opt/homebrew
  export HOMEBREW_CELLAR=/opt/homebrew/Cellar
  export HOMEBREW_REPOSITORY=/opt/homebrew
  typeset -gU path PATH
  typeset -gTU INFOPATH infopath
  path=(/opt/homebrew/bin /opt/homebrew/sbin $path)
  infopath=(/opt/homebrew/share/info $infopath)
  export PATH INFOPATH
}

install_brew_packages() {
  log "Installing Homebrew packages"

  local bundle_cask_skip
  bundle_cask_skip="$(brew_bundle_cask_skip)"
  HOMEBREW_NO_ASK=1 HOMEBREW_BUNDLE_CASK_SKIP="$bundle_cask_skip" \
    brew bundle install --file="$DOTFILES_DIR/Brewfile"
  # `brew bundle install` skips up-to-date Brewfile formulae without upgrading
  # their non-Brewfile dependencies, which can leave older transitive formulae
  # linked against a dylib SONAME that another upgrade just replaced.
  HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ASK=1 brew upgrade --formula
  log "Checking Homebrew formula linkage"
  brew_check_linkage
}

link_dotfiles() {
  log "Linking dotfiles with Stow"

  if (( ! DOTFILES_PREFLIGHTED )); then
    preflight_dotfiles || return 1
  fi
  DOTFILES_PREFLIGHTED=0

  if [[ -f "$HOME/.zprofile" && ! -L "$HOME/.zprofile" ]]; then
    if cmp -s "$DOTFILES_DIR/home/.zprofile" "$HOME/.zprofile"; then
      rm -- "$HOME/.zprofile"
    else
      mv "$HOME/.zprofile" "$HOME/.zprofile.local"
      info "Preserved the existing .zprofile as .zprofile.local"
    fi
  fi

  # Stow plans every operation first and aborts on a conflict before
  # changing anything, so no separate --simulate pass is needed.
  if ! run_stow --dir="$DOTFILES_DIR" --restow --no-folding --target="$HOME" home; then
    printf "Stow found conflicting files. Back them up or remove them, then rerun setup.\n" >&2
    exit 1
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
  # `codex update` downloads and evaluates chatgpt.com/codex/install.sh under
  # the caller's real HOME without CODEX_INSTALL_DIR, so always run install.sh
  # inside a disposable HOME to keep dotfile symlinks untouched.
  log "Installing latest Codex CLI with the standalone installer"
  local install_dir="$HOME/.local/bin"
  local codex_home="$HOME/.codex"
  local installer_home
  local install_status=0
  installer_home="$(mktemp -d)"
  {
    curl -fsSL https://chatgpt.com/codex/install.sh \
      | HOME="$installer_home" PATH="$install_dir:$PATH" \
        CODEX_NON_INTERACTIVE=1 CODEX_HOME="$codex_home" \
        CODEX_INSTALL_DIR="$install_dir" /bin/sh -s -- --release latest
  } || install_status=$?
  rm -rf -- "$installer_home"
  (( install_status == 0 )) || return "$install_status"
  "$install_dir/codex" --version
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

install_zsh_plugins() {
  log "Installing latest zsh plugins"

  local data_dir="${XDG_DATA_HOME:-$HOME/.local/share}"
  local plugins_dir="$data_dir/zsh/plugins"
  local cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}"
  local state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/dotfiles"
  local spec repository name entry file
  local -A declared_plugins=()

  mkdir -p "$plugins_dir"
  for spec in "${ZSH_PLUGINS[@]}"; do
    repository="${spec%%:*}"
    name="${spec#*:}"
    declared_plugins[$name]=1
    ensure_latest_git_checkout "https://github.com/${repository}.git" \
      "$plugins_dir/$name" || return 1
  done

  for entry in "$plugins_dir"/*(DN); do
    (( ${+declared_plugins[${entry:t}]} )) || rm -rf -- "$entry"
  done
  rm -rf -- "$data_dir/zinit" "$cache_dir/zinit"
  rm -f -- "$state_dir/zinit-update.log"
  rmdir "$state_dir" 2>/dev/null || true

  for file in \
    "$plugins_dir"/fzf-tab/*.zsh(N) \
    "$plugins_dir"/fzf-tab/lib/**/*.zsh(N) \
    "$plugins_dir"/zsh-autosuggestions/zsh-autosuggestions.zsh(N) \
    "$plugins_dir"/zsh-autosuggestions/src/**/*.zsh(N) \
    "$plugins_dir"/zsh-syntax-highlighting/*.zsh(N) \
    "$plugins_dir"/zsh-syntax-highlighting/highlighters/*/*.zsh(N); do
    if ! [[ "$file.zwc" -nt "$file" ]]; then
      if zcompile -U "$file.$$.zwc" "$file" \
        && mv -f -- "$file.$$.zwc" "$file.zwc"; then
        :
      else
        rm -f -- "$file.$$.zwc"
        return 1
      fi
    fi
  done

  zsh -fc '
    set -euo pipefail
    plugins_dir="$1"
    typeset -U fpath FPATH
    if [[ -d "$plugins_dir/zsh-completions/src" ]]; then
      fpath=("$plugins_dir/zsh-completions/src" $fpath)
    fi
    fpath=(/opt/homebrew/share/zsh/site-functions $fpath)
    if [[ -d "$HOME/.docker/completions" ]]; then
      fpath=("$HOME/.docker/completions" $fpath)
    fi
    dump_dir="${ZDOTDIR:-$HOME}"
    [[ -d "$dump_dir" ]] || mkdir -p "$dump_dir"
    dump="$dump_dir/.zcompdump-${ZSH_VERSION}"
    rm -f -- "$dump_dir"/.zcompdump*(N)
    autoload -Uz compinit
    compinit -d "$dump"
    if zcompile -U "$dump.$$.zwc" "$dump" && mv -f -- "$dump.$$.zwc" "$dump.zwc"; then
      :
    else
      rm -f -- "$dump.$$.zwc"
      exit 1
    fi
  ' zsh "$plugins_dir" </dev/null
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
  local app_dir="${1:-/Applications/kitty.app}"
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
  elif [[ -n "$installed_version" && -z "$latest_version" ]]; then
    skip "Could not check the latest kitty release; keeping kitty $installed_version."
  else
    log "Installing latest kitty with the official installer"
    curl -fsSL https://sw.kovidgoyal.net/kitty/installer.sh | sh /dev/stdin launch=n
  fi

  mkdir -p "$HOME/.local/bin"
  ln -sfn "$kitty_bin" "$HOME/.local/bin/kitty"
  ln -sfn "$app_dir/Contents/MacOS/kitten" "$HOME/.local/bin/kitten"
}

install_zed_cli() {
  log "Linking Zed CLI"

  local brew_zed="${1:-/opt/homebrew/bin/zed}"
  local app_zed="${2:-/Applications/Zed.app/Contents/MacOS/cli}"
  local local_zed="$HOME/.local/bin/zed"

  # The Homebrew cask links /opt/homebrew/bin/zed, while a hand-installed
  # /Applications/Zed.app stays on the skip list and needs its own link.
  if [[ -x "$brew_zed" ]]; then
    if [[ -L "$local_zed" && "$(readlink "$local_zed")" == "$app_zed" ]]; then
      rm -- "$local_zed"
    fi
    "$brew_zed" --version
    return 0
  fi

  if [[ -x "$app_zed" ]]; then
    mkdir -p "$HOME/.local/bin"
    ln -sfn "$app_zed" "$local_zed"
    "$local_zed" --version
    return 0
  fi

  skip "Zed.app is not installed; skipped ~/.local/bin/zed"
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
  local tmp_dir latest_commit installed_commit lua_version build_status=0

  lua_version="$(lua -e 'io.write(_VERSION)')"
  [[ -n "$lua_version" ]] || return 1

  # One ls-remote request tells whether the stamped build is still current;
  # the clone below only happens when it is not.
  latest_commit="$(git ls-remote "$sbarlua_repository" HEAD)"
  latest_commit="${latest_commit%%$'\t'*}"
  if [[ -z "$latest_commit" ]]; then
    printf "Could not resolve the latest SbarLua commit.\n" >&2
    return 1
  fi
  if [[ -f "$sbarlua_dir/sketchybar.so" && -r "$sbarlua_stamp" \
    && "$(<"$sbarlua_stamp")" == "$latest_commit $lua_version" ]]; then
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
  mkdir -p "$sbarlua_dir"
  printf "%s %s\n" "$installed_commit" "$lua_version" >"$sbarlua_stamp"
}

install_tmux_plugins() {
  log "Installing latest Catppuccin tmux plugin"

  local entry
  mkdir -p "$HOME/.tmux/plugins"
  ensure_latest_git_checkout https://github.com/catppuccin/tmux.git \
    "$HOME/.tmux/plugins/tmux"

  for entry in "$HOME/.tmux/plugins"/*(DN); do
    [[ "${entry:t}" == "tmux" ]] || rm -rf -- "$entry"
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
  rules_hex="$(xxd -p -c 0 "$DOTFILES_DIR/home/.config/lockime/rules.json")"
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
    # Quitting AeroSpace drops every window's workspace assignment, so reload
    # in place unless the binary changed under the running server.
    local client_version="" server_version=""
    read_aerospace_versions
    if [[ -n "$client_version" && "$client_version" == "$server_version" ]]; then
      if ! preflight_aerospace_config --no-defer; then
        skip "AeroSpace configuration did not pass strict validation."
        return 1
      fi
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
  if ! preflight_aerospace_config --no-defer; then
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

# kitty reloads itself when a pull changes kitty.conf, which can happen before
# setup installs the fonts it names; those glyphs then stay blank boxes until
# the next reload. -a: see process_running.
reload_kitty() {
  process_running kitty || return 0
  log "Reloading kitty"
  pkill -USR1 -a -x kitty || skip "Could not reload kitty; restart it manually."
}

restart_services() {
  log "Restarting LockIME, AeroSpace, and SketchyBar"

  INSTALLER_WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-services.XXXXXX")"
  local lockime_out="$INSTALLER_WORK_DIR/lockime.out"
  local lockime_err="$INSTALLER_WORK_DIR/lockime.err"
  local lockime_skip="$INSTALLER_WORK_DIR/lockime.skip"
  local prior_skipped=${#SKIPPED[@]}

  (
    SKIP_LOG_FILE="$lockime_skip"
    restart_lockime
  ) >"$lockime_out" 2>"$lockime_err" &
  local lockime_pid="$!"
  INSTALLER_PIDS=("$lockime_pid")

  local failed=0
  if restart_aerospace; then
    restart_sketchybar || failed=1
  else
    failed=1
    skip "AeroSpace is not ready; SketchyBar was not restarted."
  fi

  local lockime_status=0
  wait "$lockime_pid" || lockime_status=$?
  INSTALLER_PIDS=()
  (( lockime_status == 0 )) || failed=1

  [[ -s "$lockime_out" ]] && cat "$lockime_out"
  [[ -s "$lockime_err" ]] && cat "$lockime_err" >&2
  if [[ -s "$lockime_skip" ]]; then
    local skipped_item
    local -a lockime_skipped=()
    while IFS= read -r skipped_item || [[ -n "$skipped_item" ]]; do
      lockime_skipped+=("$skipped_item")
      if [[ -n "$SKIP_LOG_FILE" ]]; then
        print -r -- "$skipped_item" >>"$SKIP_LOG_FILE"
      fi
    done <"$lockime_skip"
    SKIPPED=(
      "${SKIPPED[@]:0:$prior_skipped}"
      "${lockime_skipped[@]}"
      "${SKIPPED[@]:$prior_skipped}"
    )
  fi

  command rm -rf -- "$INSTALLER_WORK_DIR"
  INSTALLER_WORK_DIR=""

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

run_parallel_installers() {
  mkdir -p "$HOME/.local/bin"
  INSTALLER_WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-installers.XXXXXX")"
  INSTALLER_PIDS=()

  local -a steps=(
    install_claude_cli
    install_codex_cli
    install_agy_cli
    install_zsh_plugins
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
      export TMPDIR="$INSTALLER_WORK_DIR"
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
  if (( APPLY_SYSTEM_DEFAULTS )) && { needs_startup_mute || needs_ac_sleep_disabled; }; then
    ensure_sudo
  fi
  accept_xcode_license
  if (( APPLY_SYSTEM_DEFAULTS )); then
    setup_system_preferences
    setup_accessibility_display
  else
    info "Skipping macOS defaults"
  fi
  install_homebrew
  install_brew_packages
  link_dotfiles
  if (( APPLY_SYSTEM_DEFAULTS )); then
    setup_spotlight_exclusions
  fi
  run_parallel_installers
  reload_kitty
  local exit_code=0
  restart_services || exit_code=1
  print_summary "$exit_code"
  return "$exit_code"
}

if [[ "${ZSH_EVAL_CONTEXT:-}" == toplevel ]]; then
  main "$@"
fi
