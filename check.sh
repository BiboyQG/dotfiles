#!/usr/bin/env zsh
set -euo pipefail

unset GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
# The Python specs check their results with assert, which PYTHONOPTIMIZE
# strips; run them with the option off whatever the caller's environment.
unset PYTHONOPTIMIZE

ROOT="${0:A:h}"
cd "$ROOT"
source "$ROOT/lib/process_tree.zsh"

RUN_LIVE_CHECKS=0
BREW_AUDIT_INCOMPLETE=0

usage() {
  printf "usage: zsh check.sh [--live]\n"
}

while (( $# )); do
  case "$1" in
    --live)
      RUN_LIVE_CHECKS=1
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

CHECK_WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-check.XXXXXX")"
CHECK_WORK_DIR="${CHECK_WORK_DIR:A}"
ISOLATED_HOME="$CHECK_WORK_DIR/isolated-home"
ISOLATED_TMP="$CHECK_WORK_DIR/tmp"
SPEC_TMP="$CHECK_WORK_DIR/spec-tmp"
ISOLATED_ZDOTDIR="$CHECK_WORK_DIR/zdotdir"
STOW_CONFIG_HOME="$CHECK_WORK_DIR/stow-home"
CANDIDATE_ROOT="$CHECK_WORK_DIR/candidate"
TEMP_GIT_INDEX="$CHECK_WORK_DIR/git-index"
TEMP_GIT_OBJECTS="$CHECK_WORK_DIR/git-objects"
REAL_GIT_INDEX_SNAPSHOT="$CHECK_WORK_DIR/real-git-index"
TMUX_SOCKET="$CHECK_WORK_DIR/tmux.sock"
CLEANED_UP=0
typeset -A BACKGROUND_PIDS=()

mkdir -p \
  "$ISOLATED_HOME" \
  "$ISOLATED_TMP" \
  "$SPEC_TMP" \
  "$ISOLATED_ZDOTDIR" \
  "$STOW_CONFIG_HOME" \
  "$CANDIDATE_ROOT" \
  "$TEMP_GIT_OBJECTS"

ISOLATED_ENV=(
  "HOME=$ISOLATED_HOME"
  "XDG_CONFIG_HOME=$ISOLATED_HOME/.config"
  "XDG_DATA_HOME=$ISOLATED_HOME/.local/share"
  "XDG_CACHE_HOME=$ISOLATED_HOME/.cache"
  "XDG_STATE_HOME=$ISOLATED_HOME/.local/state"
  "PYTHONDONTWRITEBYTECODE=1"
  "TMPDIR=$ISOLATED_TMP"
  "TMUX="
  "ZDOTDIR=$ISOLATED_ZDOTDIR"
)

reap_background_pid() {
  local pid="$1" exit_status=0
  wait "$pid" || exit_status=$?
  unset "BACKGROUND_PIDS[$pid]"
  return "$exit_status"
}

cleanup() {
  (( CLEANED_UP )) && return 0
  CLEANED_UP=1
  local -a active_pids=("${(@k)BACKGROUND_PIDS}")
  if (( ${#active_pids[@]} )); then
    kill_process_trees "${active_pids[@]}"
    BACKGROUND_PIDS=()
  fi
  if [[ -S "$TMUX_SOCKET" ]]; then
    env "${ISOLATED_ENV[@]}" tmux -S "$TMUX_SOCKET" \
      kill-server >/dev/null 2>&1 || true
  fi
  rm -rf -- "$CHECK_WORK_DIR"
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

log() {
  printf "==> %s\n" "$*"
}

require() {
  command -v "$1" >/dev/null 2>&1 || {
    printf "Missing checker dependency: %s\n" "$1" >&2
    exit 1
  }
}

assert_line() {
  local output="$1"
  local expected="$2"
  [[ $'\n'"$output"$'\n' == *$'\n'"$expected"$'\n'* ]] || {
    printf "Missing expected output: %s\n" "$expected" >&2
    exit 1
  }
}

write_stow_plan() {
  local source_root="$1"
  local target_root="$2"
  local output_file="$3"

  (
    cd "$ISOLATED_TMP"
    env HOME="$STOW_CONFIG_HOME" LC_ALL=C stow \
      --dir="$source_root" --simulate --verbose=2 --no-folding \
      --target="$target_root" home
  ) 2>&1 \
    | sed -nE \
      -e 's/^[[:space:]]*LINK: (.*) => .*/LINK \1/p' \
      -e 's/^[[:space:]]*MKDIR: (.*)$/MKDIR \1/p' \
    | LC_ALL=C sort >"$output_file"
}

# Tracked plus untracked (not ignored) repository files matching the pathspecs.
repo_files() {
  git ls-files -co --exclude-standard -- "$@"
}

for command in lua luac python3 rg ruby stow tmux; do
  require "$command"
done

[[ -z "$(git ls-files --unmerged)" ]] || {
  printf "Cannot snapshot a Git index with unresolved merges.\n" >&2
  exit 1
}
real_git_index="$(git rev-parse --path-format=absolute --git-path index)"
real_git_objects="$(git rev-parse --path-format=absolute --git-path objects)"
cp "$real_git_index" "$TEMP_GIT_INDEX"
cp "$real_git_index" "$REAL_GIT_INDEX_SNAPSHOT"
SNAPSHOT_GIT_ENV=(
  "GIT_INDEX_FILE=$TEMP_GIT_INDEX"
  "GIT_OBJECT_DIRECTORY=$TEMP_GIT_OBJECTS"
  "GIT_ALTERNATE_OBJECT_DIRECTORIES=$real_git_objects"
)
snapshot_git() {
  env "${SNAPSHOT_GIT_ENV[@]}" git "$@"
}
snapshot_git add -A -- :/
snapshot_git checkout-index --all --prefix="$CANDIDATE_ROOT/"

# Several background specs and live/preflight checks source setup.sh and
# replace or call individual helpers; verify its source-safe entry guard first
# so a broken guard aborts before any subshell can trigger main.
[[ "$(tail -n 3 setup.sh)" == 'if [[ "${ZSH_EVAL_CONTEXT:-}" == toplevel ]]; then
  main "$@"
fi' ]] || {
  printf "setup.sh must keep main behind its source-safe entry guard\n" >&2
  exit 1
}

# The Python specs, SketchyBar helper build, setup preflight fixtures, and
# isolated/read-only live checks write only into disjoint directories under
# $CHECK_WORK_DIR, so overlap them in the background across the foreground
# checks and report their buffered output in deterministic order below.
RUNTIME_SPECS=(
  shell_syntax aerospace_resize zsh_completion brew_bundle ws_sync
)
typeset -A RUNTIME_SPEC_PIDS
for spec in "${RUNTIME_SPECS[@]}"; do
  TMPDIR="$SPEC_TMP" python3 -B "tests/${spec}_spec.py" "$ROOT" >"$CHECK_WORK_DIR/spec-$spec.log" 2>&1 &
  RUNTIME_SPEC_PIDS[$spec]="$!"
  BACKGROUND_PIDS[$!]=1
done

SKETCHYBAR_BUILD_LOG="$CHECK_WORK_DIR/sketchybar-helpers.log"
(
  export TMPDIR="$SPEC_TMP"
  helper_bin_dir="$CHECK_WORK_DIR/helpers"
  # Build with the shared helpers/common.mk flags that setup.sh deploys, plus
  # -Werror, so the flags under test are the flags in use.
  make -C home/.config/sketchybar/helpers/menus \
    EXTRA_CFLAGS=-Werror BINDIR="$helper_bin_dir"
  clang --analyze -std=c99 -Wall -Wextra \
    -Xanalyzer -analyzer-output=text -Xanalyzer -analyzer-werror \
    home/.config/sketchybar/helpers/menus/menus.c
  for bad_args in \
    "" \
    "-x" \
    "-s" \
    "-s -1" \
    "-s 0abc" \
    "-s 99999999999999999999"; do
    status_code=0
    "$helper_bin_dir/menus" ${=bad_args} >/dev/null 2>&1 || status_code=$?
    (( status_code == 2 )) || {
      printf "menus %s exited %d (expected 2)\n" "$bad_args" "$status_code" >&2
      exit 1
    }
  done
) >"$SKETCHYBAR_BUILD_LOG" 2>&1 &
SKETCHYBAR_BUILD_PID="$!"
BACKGROUND_PIDS[$SKETCHYBAR_BUILD_PID]=1

if (( RUN_LIVE_CHECKS )); then
  for command in aerospace brew fc-match fc-scan; do
    require "$command"
  done

  typeset -A LIVE_CHECK_PIDS

  (
    python3 -B - home/.config/kitty/kitty.conf <<'PY'
import shlex
import subprocess
import sys
from pathlib import Path

FACE_KEYS = ("font_family", "bold_font", "italic_font", "bold_italic_font")
REQUIRED_FAMILIES = {"Symbols Nerd Font Mono", "SF Mono"}
MATCH_FORMAT = "%{file}\t%{index}\t%{postscriptname}\t%{family}\n"
SCAN_FORMAT = "%{file}\t%{index}\t%{postscriptname}\t%{family}\n"


def aliases(value: str) -> set[str]:
    return {item.strip() for item in value.split(",") if item.strip()}


def run(command: list[str]) -> str:
    result = subprocess.run(command, check=True, text=True, capture_output=True)
    return result.stdout


def font_match(pattern: str) -> tuple[str, str, str, str]:
    file_name, index, postscript_names, families = (
        run(["fc-match", "-f", MATCH_FORMAT, pattern]).splitlines()[0].split("\t")
    )
    return file_name, index, postscript_names, families


faces: dict[str, str] = {}
symbol_families: set[str] = set()
for raw_line in Path(sys.argv[1]).read_text().splitlines():
    tokens = shlex.split(raw_line, comments=True)
    if not tokens:
        continue
    if tokens[0] in FACE_KEYS:
        faces[tokens[0]] = " ".join(tokens[1:])
    elif tokens[0] == "symbol_map" and len(tokens) >= 3:
        symbol_families.add(" ".join(tokens[2:]))

missing = [key for key in FACE_KEYS if not faces.get(key)]
if missing:
    raise SystemExit(f"Kitty font settings are missing: {', '.join(missing)}")

pending_scans: list[tuple[str, str, str, int, str]] = []
for key in FACE_KEYS:
    configured = faces[key]
    if not configured.startswith("postscript_name="):
        raise SystemExit(f"{key} must use postscript_name=: {configured}")
    name = configured.removeprefix("postscript_name=")
    file_name, index, postscript_names, _ = font_match(f":postscriptname={name}")
    if name not in aliases(postscript_names):
        raise SystemExit(f"Missing PostScript face: {name}")
    pending_scans.append((file_name, index, name, 0, f"PostScript face {name!r}"))

if not symbol_families:
    raise SystemExit("Kitty configuration has no symbol_map families")
for family in sorted(symbol_families | REQUIRED_FAMILIES):
    file_name, index, _, families = font_match(family)
    if family not in aliases(families):
        raise SystemExit(f"fontconfig fell back while resolving family {family!r}")
    pending_scans.append((file_name, index, family, 1, f"font family {family!r}"))

unique_files = sorted({item[0] for item in pending_scans})
scanned: dict[tuple[str, str], tuple[set[str], set[str]]] = {}
for line in run(["fc-scan", "-f", SCAN_FORMAT, *unique_files]).splitlines():
    fields = line.split("\t")
    if len(fields) == 4:
        scan_file, scan_index, ps_names, fam_names = fields
        scan_key = (str(Path(scan_file).resolve()), scan_index)
        prev_ps, prev_fam = scanned.get(scan_key, (set(), set()))
        scanned[scan_key] = (prev_ps | aliases(ps_names), prev_fam | aliases(fam_names))

for file_name, index, expected, field_index, label in pending_scans:
    entry = scanned.get((str(Path(file_name).resolve()), index))
    if not entry or expected not in entry[field_index]:
        raise SystemExit(f"fc-scan did not confirm {label}")
PY
  ) >"$CHECK_WORK_DIR/live-kitty-fonts.log" 2>&1 &
  LIVE_CHECK_PIDS[kitty_fonts]="$!"
  BACKGROUND_PIDS[$!]=1

  (
    stderr_file="$CHECK_WORK_DIR/sketchybar-font.stderr"
    if ! lua - "$ROOT/home/.config/sketchybar/helpers/app_icons.lua" \
      2>"$stderr_file" <<'LUA'; then
local icons = dofile(assert(arg[1]))
local function is_pua(glyph)
  if type(glyph) ~= "string" or utf8.len(glyph) ~= 1 then return false end
  local code = utf8.codepoint(glyph)
  return (code >= 0xE000 and code <= 0xF8FF)
    or (code >= 0xF0000 and code <= 0xFFFFD)
    or (code >= 0x100000 and code <= 0x10FFFD)
end
assert(type(icons) == "table", "app_icons did not return a table")
assert(icons.Default ~= ":default:", "Default fell back to :default:")
assert(is_pua(icons.Default), "Default did not resolve to a PUA codepoint")
assert(is_pua(icons.Antigravity), "Antigravity did not resolve to a PUA codepoint")
assert(icons.Antigravity ~= icons.Default, "Antigravity resolved to Default")
LUA
      cat "$stderr_file" >&2
      exit 1
    fi
    if [[ -s "$stderr_file" ]]; then
      printf "app_icons.lua wrote unexpected stderr output:\n" >&2
      cat "$stderr_file" >&2
      exit 1
    fi
  ) >"$CHECK_WORK_DIR/live-sketchybar-font.log" 2>&1 &
  LIVE_CHECK_PIDS[sketchybar_font]="$!"
  BACKGROUND_PIDS[$!]=1

  (
    # setup.sh's preflight already compares the active config with the
    # repository copy and runs the strict dry-run reload. It defers both when
    # AeroSpace is not running, which the live check treats as a failure.
    # The aerospace CLI needs the real user session, so no ISOLATED_ENV here.
    zsh -fc '
      source "$1"
      log() { :; }
      preflight_aerospace_config --no-defer
    ' setup-aerospace "$ROOT/setup.sh"
  ) >"$CHECK_WORK_DIR/live-aerospace.log" 2>&1 &
  LIVE_CHECK_PIDS[aerospace]="$!"
  BACKGROUND_PIDS[$!]=1

  (
    installed_tmux_plugins="$HOME/.tmux/plugins"
    [[ -r "$installed_tmux_plugins/tmux/catppuccin_options_tmux.conf" \
      && -r "$installed_tmux_plugins/tmux/catppuccin_tmux.conf" ]] || {
      printf "Installed Catppuccin tmux plugin files are missing: %s\n" \
        "$installed_tmux_plugins/tmux" >&2
      exit 1
    }
    tmux_live_home="$CHECK_WORK_DIR/tmux-live-home"
    tmux_live_env=(
      "${ISOLATED_ENV[@]}"
      "HOME=$tmux_live_home"
      "XDG_CONFIG_HOME=$tmux_live_home/.config"
      "XDG_DATA_HOME=$tmux_live_home/.local/share"
      "XDG_CACHE_HOME=$tmux_live_home/.cache"
      "XDG_STATE_HOME=$tmux_live_home/.local/state"
    )
    mkdir -p "$tmux_live_home"
    (
      cd "$ISOLATED_TMP"
      env HOME="$STOW_CONFIG_HOME" LC_ALL=C \
        stow --dir="$ROOT" --no-folding --target="$tmux_live_home" home
    )
    mkdir -p "$tmux_live_home/.tmux"
    ln -s "$installed_tmux_plugins" "$tmux_live_home/.tmux/plugins"
    tmux_config_output="$CHECK_WORK_DIR/tmux-config.out"
    if ! env "${tmux_live_env[@]}" tmux -S "$TMUX_SOCKET" \
      -f /dev/null \
      new-session -d -s dotfiles-check /usr/bin/tail -f /dev/null \
      >"$tmux_config_output" 2>&1; then
      sed 's/^/  /' "$tmux_config_output" >&2
      exit 1
    fi
    if ! env "${tmux_live_env[@]}" tmux -S "$TMUX_SOCKET" \
      source-file "$tmux_live_home/.tmux.conf" \
      >>"$tmux_config_output" 2>&1; then
      printf "tmux rejected the configuration:\n" >&2
      sed 's/^/  /' "$tmux_config_output" >&2
      exit 1
    fi
    [[ ! -s "$tmux_config_output" ]] || {
      printf "tmux reported configuration diagnostics:\n" >&2
      sed 's/^/  /' "$tmux_config_output" >&2
      exit 1
    }
    [[ -z "$(env "${tmux_live_env[@]}" tmux -S "$TMUX_SOCKET" show-options -gv status-left)" ]]
    env "${tmux_live_env[@]}" tmux -S "$TMUX_SOCKET" kill-server
  ) >"$CHECK_WORK_DIR/live-tmux.log" 2>&1 &
  LIVE_CHECK_PIDS[tmux]="$!"
  BACKGROUND_PIDS[$!]=1

  (
    source "$ROOT/lib/brew_bundle.zsh"
    export HOMEBREW_NO_AUTO_UPDATE=1
    # Missing packages fail the check; merely outdated ones are setup.sh's job.
    export HOMEBREW_BUNDLE_NO_UPGRADE=1
    bundle_cask_skip="$(brew_bundle_cask_skip)"
    HOMEBREW_BUNDLE_CASK_SKIP="$bundle_cask_skip" \
      brew bundle check --file="$ROOT/Brewfile" --verbose
  ) >"$CHECK_WORK_DIR/live-brew-check.log" 2>&1 &
  LIVE_CHECK_PIDS[brew_check]="$!"
  BACKGROUND_PIDS[$!]=1

  (
    source "$ROOT/lib/brew_bundle.zsh"
    export HOMEBREW_NO_AUTO_UPDATE=1
    export HOMEBREW_BUNDLE_NO_UPGRADE=1
    brew_check_linkage
  ) >"$CHECK_WORK_DIR/live-brew-linkage.log" 2>&1 &
  LIVE_CHECK_PIDS[brew_linkage]="$!"
  BACKGROUND_PIDS[$!]=1

  (
    source "$ROOT/lib/brew_bundle.zsh"
    export HOMEBREW_NO_AUTO_UPDATE=1
    export HOMEBREW_BUNDLE_NO_UPGRADE=1
    brew_bundle_report_extras "$ROOT/Brewfile"
  ) >"$CHECK_WORK_DIR/live-brew-cleanup.log" 2>&1 &
  LIVE_CHECK_PIDS[brew_cleanup]="$!"
  BACKGROUND_PIDS[$!]=1
fi

SETUP_PREFLIGHT_LOG="$CHECK_WORK_DIR/setup-preflight.log"
(
SETUP_FIXTURE_ROOT="$CHECK_WORK_DIR/setup-preflight"
SETUP_FIXTURE_SOURCE="$SETUP_FIXTURE_ROOT/source"
SETUP_FIXTURE_HOME="$SETUP_FIXTURE_ROOT/home"
SETUP_FIXTURE_TMP="$SETUP_FIXTURE_ROOT/tmp"
SETUP_SNAPSHOT_DIR="$CHECK_WORK_DIR/setup-snapshots"
SETUP_POISON_MARKER="$SETUP_SNAPSHOT_DIR/poison"
mkdir -p \
  "$SETUP_FIXTURE_SOURCE/home/.claude/skills" \
  "$SETUP_FIXTURE_SOURCE/home/.codex" \
  "$SETUP_FIXTURE_SOURCE/home/.config/kitty" \
  "$SETUP_FIXTURE_SOURCE/home/.config/yazi" \
  "$SETUP_FIXTURE_SOURCE/home/.config/zed" \
  "$SETUP_FIXTURE_SOURCE/home/.config/preflight-boundary" \
  "$SETUP_FIXTURE_SOURCE/home/.gemini/config/rules" \
  "$SETUP_FIXTURE_SOURCE/home/.gemini/config/skills/dual-review" \
  "$SETUP_FIXTURE_HOME/.config/preflight-boundary" \
  "$SETUP_FIXTURE_TMP" \
  "$SETUP_SNAPSHOT_DIR"
cp home/.stow-local-ignore \
  "$SETUP_FIXTURE_SOURCE/home/.stow-local-ignore"
printf 'fixture-ignored\n' \
  >>"$SETUP_FIXTURE_SOURCE/home/.stow-local-ignore"
printf '# fixture zprofile\n' \
  >"$SETUP_FIXTURE_SOURCE/home/.zprofile"
printf 'font_family fixture\n' \
  >"$SETUP_FIXTURE_SOURCE/home/.config/kitty/kitty.conf"
printf '%s\n' --adopt '--ignore=^never-match-home$' \
  >"$SETUP_FIXTURE_HOME/.stowrc"
printf '%s\n' --no-folding '--ignore=^never-match-cwd$' \
  >"$SETUP_FIXTURE_TMP/.stowrc"

SNAPSHOT_WORKER='
import hashlib
import os
import stat
import sys
from pathlib import Path


def snapshot(root: Path, destination: Path) -> None:
    lines: list[str] = []

    def describe(path: Path, relative: str, kind: str, payload: str) -> None:
        metadata = path.lstat()
        mode = f"{stat.S_IMODE(metadata.st_mode):04o}"
        lines.append(
            f"{relative}\t{kind}\t{mode}\t{metadata.st_uid}\t{metadata.st_gid}"
            f"\t{metadata.st_flags}\t{metadata.st_mtime_ns}\t{payload}\n"
        )

    def visit(directory: Path) -> None:
        with os.scandir(directory) as entries:
            ordered = sorted(entries, key=lambda item: item.name)
        for entry in ordered:
            path = Path(entry.path)
            relative = path.relative_to(root).as_posix()
            if entry.is_symlink():
                describe(path, relative, "L", os.readlink(path))
            elif entry.is_dir(follow_symlinks=False):
                describe(path, relative, "D", "")
                visit(path)
            elif entry.is_file(follow_symlinks=False):
                digest = hashlib.sha256(path.read_bytes()).hexdigest()
                describe(path, relative, "F", digest)
            else:
                describe(path, relative, "O", "")

    describe(root, ".", "D", "")
    visit(root)
    destination.write_text("".join(lines), encoding="utf-8")


while True:
    root_line = sys.stdin.readline()
    if not root_line:
        break
    dest_line = sys.stdin.readline()
    if not dest_line:
        raise SystemExit("Incomplete snapshot request")
    snapshot(Path(root_line.rstrip("\n")), Path(dest_line.rstrip("\n")))
    sys.stdout.write("OK\n")
    sys.stdout.flush()
'
coproc python3 -B -c "$SNAPSHOT_WORKER"
SNAPSHOT_PID="$!"
exec {SNAPSHOT_IN}>&p {SNAPSHOT_OUT}<&p
coproc :

write_tree_snapshot() {
  local root="$1"
  local destination="$2"
  local reply=""
  print -ru "$SNAPSHOT_IN" -- "$root"
  print -ru "$SNAPSHOT_IN" -- "$destination"
  IFS= read -ru "$SNAPSHOT_OUT" reply
  [[ "$reply" == "OK" ]]
}

run_setup_preflight() {
  local output_file="$1"
  local action="${2:-dotfiles}"
  local checkout="${3:-}"

  rm -f -- "$SETUP_POISON_MARKER"
  env \
    HOME="$SETUP_FIXTURE_HOME" \
    XDG_CONFIG_HOME="$SETUP_FIXTURE_HOME/.config" \
    XDG_DATA_HOME="$SETUP_FIXTURE_HOME/.local/share" \
    XDG_CACHE_HOME="$SETUP_FIXTURE_HOME/.cache" \
    XDG_STATE_HOME="$SETUP_FIXTURE_HOME/.local/state" \
    TMPDIR="$SETUP_FIXTURE_TMP" \
    zsh -fc '
      cd "$6"
      source "$1"
      DOTFILES_DIR="${2:A}"
      POISON_MARKER="$3"
      PREFLIGHT_ACTION="$4"
      REAL_GIT="$(command -v git)"
      REAL_STOW="$(command -v stow)"
      poison() { print -r -- "$1" >>"$POISON_MARKER"; return 97; }
      main() { poison main; }
      ensure_latest_git_checkout() { poison clone; }
      install_homebrew() { poison homebrew; }
      install_brew_packages() { poison brew; }
      link_dotfiles() { poison link; }
      git() {
        if (( $# == 4 )) && [[ "$1" == -C && "$3" == status \
          && "$4" == --porcelain ]]; then
          command "$REAL_GIT" "$@"
        elif (( $# == 5 )) && [[ "$1" == -C && "$3" == remote \
          && "$4" == get-url && "$5" == origin ]]; then
          command "$REAL_GIT" "$@"
        else
          poison git
        fi
      }
      stow() {
        local argument
        local simulated=0
        if [[ "$PWD" != "$STOW_CONFIG_CWD" || "$HOME" != "$STOW_CONFIG_HOME" ]]; then
          poison stow-environment
          return 97
        fi
        for argument in "$@"; do
          [[ "$argument" == --simulate ]] && simulated=1
        done
        if [[ "$PREFLIGHT_ACTION" != stow-real-conflict ]]; then
          (( simulated )) || { poison stow; return 97; }
        fi
        command "$REAL_STOW" "$@"
      }
      brew() { poison brew; }
      curl() { poison curl; }
      defaults() { poison defaults; }
      killall() { poison killall; }
      mkdir() { poison mkdir; }
      mv() { poison mv; }
      nvram() { poison nvram; }
      open() { poison open; }
      osascript() { poison osascript; }
      pmset() { poison pmset; }
      python3() { poison python3; }
      rm() { poison rm; }
      sudo() { poison sudo; }
      xcodebuild() { poison xcodebuild; }
      case "$4" in
        dotfiles)
          preflight_dotfiles
          ;;
        git-checkout)
          preflight_git_checkout "$5"
          ;;
        github-checkout)
          preflight_github_checkout "zsh-users/zsh-completions" "$5"
          ;;
        existing-checkouts)
          preflight_existing_git_checkouts
          ;;
        stow-real-conflict)
          run_stow --dir="$DOTFILES_DIR" --restow --no-folding --target="$HOME" home
          ;;
        *)
          exit 64
          ;;
      esac
    ' setup-preflight "$ROOT/setup.sh" "$SETUP_FIXTURE_SOURCE" \
      "$SETUP_POISON_MARKER" "$action" "$checkout" "$SETUP_FIXTURE_TMP" \
      >"$output_file" 2>&1
}

assert_setup_preflight() {
  local name="$1"
  local expectation="$2"
  shift 2
  local -a patterns=()
  while (( $# )) && [[ "$1" != -- ]]; do
    patterns+=("$1")
    shift
  done
  (( $# )) && shift
  local before="$SETUP_SNAPSHOT_DIR/$name.before"
  local after="$SETUP_SNAPSHOT_DIR/$name.after"
  local output="$SETUP_SNAPSHOT_DIR/$name.out"
  local exit_status=0 pattern

  write_tree_snapshot "$SETUP_FIXTURE_ROOT" "$before"
  run_setup_preflight "$output" "$@" || exit_status=$?
  if [[ "$expectation" == accept ]] && (( exit_status != 0 )); then
    printf "Setup preflight fixture %s failed:\n" "$name" >&2
    sed 's/^/  /' "$output" >&2
    exit 1
  fi
  if [[ "$expectation" == reject ]] && (( exit_status == 0 )); then
    printf "Setup preflight fixture %s was accepted.\n" "$name" >&2
    exit 1
  fi
  for pattern in "${patterns[@]}"; do
    grep -Fq -- "$pattern" "$output" || {
      printf "Setup preflight fixture %s is missing output: %s\n" "$name" "$pattern" >&2
      exit 1
    }
  done
  write_tree_snapshot "$SETUP_FIXTURE_ROOT" "$after"
  cmp -s "$before" "$after" || {
    printf "Setup preflight fixture %s mutated its target:\n" "$name" >&2
    diff -u "$before" "$after" >&2 || true
    exit 1
  }
  [[ ! -e "$SETUP_POISON_MARKER" ]] || {
    printf "Setup preflight fixture %s ran a poisoned command.\n" "$name" >&2
    exit 1
  }
}

assert_setup_preflight clean accept

# A managed directory symlink and ignored source entries must pass preflight
# without forking realpath or failing Stow simulation.
: >"$SETUP_FIXTURE_SOURCE/home/.config/yazi/fixture-ignored"
: >"$SETUP_FIXTURE_SOURCE/home/.config/yazi/.DS_Store"
ln -s ../../source/home/.config/yazi "$SETUP_FIXTURE_HOME/.config/yazi"
assert_setup_preflight folded-managed accept
rm -- "$SETUP_FIXTURE_HOME/.config/yazi" \
  "$SETUP_FIXTURE_SOURCE/home/.config/yazi/fixture-ignored" \
  "$SETUP_FIXTURE_SOURCE/home/.config/yazi/.DS_Store"

ln -s "$SETUP_FIXTURE_HOME/missing-yazi" "$SETUP_FIXTURE_HOME/.config/yazi"
assert_setup_preflight dangling-symlink reject \
  "Stow conflict: $SETUP_FIXTURE_HOME/.config/yazi is not managed by this repository."
rm -- "$SETUP_FIXTURE_HOME/.config/yazi"

ln -s "$SETUP_FIXTURE_SOURCE/home/.zprofile" "$SETUP_FIXTURE_HOME/.zprofile"
assert_setup_preflight abs-zprofile reject \
  "Stow conflict: $SETUP_FIXTURE_HOME/.zprofile is not managed by this repository."
rm -- "$SETUP_FIXTURE_HOME/.zprofile"

ln -s "$SETUP_FIXTURE_SOURCE/home/.config/yazi" "$SETUP_FIXTURE_HOME/.config/yazi"
assert_setup_preflight abs-dir reject \
  "Stow conflict: $SETUP_FIXTURE_HOME/.config/yazi is not managed by this repository."
rm -- "$SETUP_FIXTURE_HOME/.config/yazi"

printf '# local login profile\n' >"$SETUP_FIXTURE_HOME/.zprofile"
assert_setup_preflight plain-zprofile accept
rm -- "$SETUP_FIXTURE_HOME/.zprofile"

mkdir -p "$SETUP_FIXTURE_HOME/.config/kitty"
printf 'foreign managed state\n' \
  >"$SETUP_FIXTURE_HOME/.config/kitty/kitty.conf"
assert_setup_preflight conflict reject \
  "Stow conflict: $SETUP_FIXTURE_HOME/.config/kitty/kitty.conf already exists."

assert_setup_preflight stow-real reject \
  '../source/home/.config/kitty/kitty.conf' '--adopt not specified' \
  -- stow-real-conflict

corrupt_checkout="$SETUP_FIXTURE_HOME/zsh-completions"
mkdir -p "$corrupt_checkout/.git/objects"
printf 'not-a-valid-head\n' >"$corrupt_checkout/.git/HEAD"
assert_setup_preflight corrupt-git reject \
  "Could not inspect Git checkout $corrupt_checkout:" \
  -- git-checkout "$corrupt_checkout"

wrong_origin_checkout="$SETUP_FIXTURE_HOME/wrong-zsh-completions"
git init --quiet "$wrong_origin_checkout"
printf '[remote "origin"]\n\turl = https://github.com/example/not-zsh-completions.git\n' \
  >>"$wrong_origin_checkout/.git/config"
assert_setup_preflight wrong-origin reject \
  "Unexpected origin for Git checkout zsh-users/zsh-completions at $wrong_origin_checkout: https://github.com/example/not-zsh-completions.git" \
  -- github-checkout "$wrong_origin_checkout"

zsh_plugins_root="$SETUP_FIXTURE_HOME/.local/share/zsh/plugins"
for plugin_spec in \
  "zsh-users/zsh-completions:zsh-completions" \
  "Aloxaf/fzf-tab:fzf-tab" \
  "zsh-users/zsh-autosuggestions:zsh-autosuggestions" \
  "zsh-users/zsh-syntax-highlighting:zsh-syntax-highlighting"; do
  plugin_repo="${plugin_spec%%:*}"
  plugin_dir="$zsh_plugins_root/${plugin_spec#*:}"
  mkdir -p "${plugin_dir:h}"
  git init --quiet "$plugin_dir"
  printf '[remote "origin"]\n\turl = https://github.com/%s.git\n' "$plugin_repo" \
    >>"$plugin_dir/.git/config"
done
assert_setup_preflight valid-zsh-plugin-origins accept \
  -- existing-checkouts
git -C "$zsh_plugins_root/fzf-tab" remote set-url origin \
  https://github.com/example/not-fzf-tab.git
assert_setup_preflight wrong-zsh-plugin-origin reject \
  "Unexpected origin for Git checkout Aloxaf/fzf-tab at $zsh_plugins_root/fzf-tab: https://github.com/example/not-fzf-tab.git" \
  -- existing-checkouts
rm -rf -- "$SETUP_FIXTURE_HOME/.local"

wrong_tmux_checkout="$SETUP_FIXTURE_HOME/.tmux/plugins/tmux"
mkdir -p "${wrong_tmux_checkout:h}"
git init --quiet "$wrong_tmux_checkout"
printf '[remote "origin"]\n\turl = https://github.com/example/not-catppuccin.git\n' \
  >>"$wrong_tmux_checkout/.git/config"
assert_setup_preflight wrong-tmux-origin reject \
  "Unexpected origin for Git checkout catppuccin/tmux at $wrong_tmux_checkout: https://github.com/example/not-catppuccin.git" \
  -- existing-checkouts
rm -rf -- "$SETUP_FIXTURE_HOME/.tmux"

env "${ISOLATED_ENV[@]}" HOME="$CHECK_WORK_DIR/link-dotfiles-work/home" zsh -fc '
  set -euo pipefail
  source "$1"
  DOTFILES_DIR="${2:A}/src"
  mkdir -p "$DOTFILES_DIR/home/.config/yazi" "$HOME/.config"
  cp "$3/home/.stow-local-ignore" "$DOTFILES_DIR/home/.stow-local-ignore"
  printf "# managed zprofile\n" >"$DOTFILES_DIR/home/.zprofile"
  printf "[mgr]\n" >"$DOTFILES_DIR/home/.config/yazi/yazi.toml"
  ln -s ../../src/home/.config/yazi "$HOME/.config/yazi"
  printf "# custom zprofile\n" >"$HOME/.zprofile"
  saved_have="${functions[have]}"
  have() {
    [[ "$1" != stow ]] && command -v "$1" >/dev/null 2>&1
  }
  preflight_dotfiles >/dev/null 2>&1
  (( DOTFILES_PREFLIGHTED == 0 ))
  functions[have]="$saved_have"
  preflight_dotfiles >/dev/null 2>&1
  (( DOTFILES_PREFLIGHTED == 1 ))
  saved_preflight="${functions[preflight_dotfiles]}"
  preflight_dotfiles() { exit 95; }
  link_dotfiles >/dev/null 2>&1
  (( DOTFILES_PREFLIGHTED == 0 ))
  [[ ! -L "$HOME/.config/yazi" && -d "$HOME/.config/yazi" ]]
  [[ -L "$HOME/.config/yazi/yazi.toml" ]]
  [[ -L "$HOME/.zprofile" && -f "$HOME/.zprofile.local" ]]
  [[ -f "$HOME/.gitconfig" && ! -L "$HOME/.gitconfig" ]]
  standalone_calls=0
  preflight_dotfiles() {
    standalone_calls=$(( standalone_calls + 1 ))
    eval "$saved_preflight"
  }
  link_dotfiles >/dev/null 2>&1
  (( standalone_calls == 1 && DOTFILES_PREFLIGHTED == 0 ))
' setup-link-dotfiles "$ROOT/setup.sh" "$CHECK_WORK_DIR/link-dotfiles-work" "$ROOT"

env "${ISOLATED_ENV[@]}" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 zsh -fc '
  set -euo pipefail
  source "$1"
  work="$2"
  mkdir -p "$work"
  git init --quiet --initial-branch=main "$work/upstream1"
  git -C "$work/upstream1" config user.email test@example.com
  git -C "$work/upstream1" config user.name Test
  printf "v1\n" >"$work/upstream1/version.txt"
  git -C "$work/upstream1" add version.txt
  git -C "$work/upstream1" commit --quiet -m "v1"
  git -C "$work/upstream1" tag v2.1.3

  ensure_latest_git_checkout "file://$work/upstream1" "$work/checkout" >/dev/null 2>&1
  [[ "$(<"$work/checkout/version.txt")" == "v1" ]]
  git clone --quiet --depth=1 -b v2.1.3 "file://$work/upstream1" "$work/tag-checkout" 2>/dev/null
  ! git -C "$work/tag-checkout" show-ref --verify --quiet refs/remotes/origin/HEAD
  ! git -C "$work/tag-checkout" show-ref --verify --quiet refs/remotes/origin/main

  cp -R "$work/upstream1" "$work/upstream2"
  printf "v2\n" >"$work/upstream2/version.txt"
  git -C "$work/upstream2" commit --quiet --amend -am "v2-force"
  git -C "$work/checkout" remote set-head origin --delete

  ensure_latest_git_checkout "file://$work/upstream2" "$work/checkout" >/dev/null 2>&1
  [[ "$(git -C "$work/checkout" remote get-url origin)" == "file://$work/upstream2" ]]
  [[ "$(git -C "$work/checkout" symbolic-ref --short refs/remotes/origin/HEAD)" == "origin/main" ]]
  [[ "$(<"$work/checkout/version.txt")" == "v2" ]]

  ensure_latest_git_checkout "file://$work/upstream2" "$work/tag-checkout" >/dev/null 2>&1
  [[ "$(git -C "$work/tag-checkout" remote get-url origin)" == "file://$work/upstream2" ]]
  [[ "$(git -C "$work/tag-checkout" symbolic-ref --short refs/remotes/origin/HEAD)" == "origin/main" ]]
  [[ "$(<"$work/tag-checkout/version.txt")" == "v2" ]]
' setup-git-checkout "$ROOT/setup.sh" "$CHECK_WORK_DIR/git-checkout-fixture"

env "${ISOLATED_ENV[@]}" HOME="$CHECK_WORK_DIR/tmux-plugin-home" zsh -fc '
  set -euo pipefail
  source "$1"
  ensure_latest_git_checkout() { mkdir -p "$2/.git"; }
  mkdir -p "$HOME/.tmux/plugins/tpm/.git" "$HOME/.tmux/plugins/tmux-extra/.git"
  : >"$HOME/.tmux/plugins/.stale"
  install_tmux_plugins >/dev/null
  [[ -d "$HOME/.tmux/plugins/tmux/.git" ]]
  [[ ! -e "$HOME/.tmux/plugins/tpm" ]]
  [[ ! -e "$HOME/.tmux/plugins/tmux-extra" ]]
  [[ ! -e "$HOME/.tmux/plugins/.stale" ]]
' setup-tmux-plugins "$ROOT/setup.sh"

rg -Fq 'use = "yazi-rs/flavors:catppuccin-mocha"' home/.config/yazi/package.toml
if rg 'pgrep -' setup.sh | rg -vqF 'pgrep -a -x "$1"'; then
  printf "Setup must check processes with process_running, which includes pgrep's ancestors.\n" >&2
  exit 1
fi

exec {SNAPSHOT_IN}>&- {SNAPSHOT_OUT}<&-
wait "$SNAPSHOT_PID"
) >"$SETUP_PREFLIGHT_LOG" 2>&1 &
SETUP_PREFLIGHT_PID="$!"
BACKGROUND_PIDS[$SETUP_PREFLIGHT_PID]=1

log "Checking shell syntax"
for file in setup.sh check.sh lib/*.zsh home/.zprofile home/.zshrc \
  home/.config/aerospace/scripts/resize-edge; do
  zsh -n "$file"
done
for file in \
  home/bin/abs \
  home/bin/ip; do
  /bin/bash -n "$file"
done

log "Checking public IP helper behavior"
IP_FIXTURE_DIR="$CHECK_WORK_DIR/ip-fixtures"
mkdir -p "$IP_FIXTURE_DIR"
cat >"$IP_FIXTURE_DIR/curl" <<'BASH'
#!/bin/bash
set -euo pipefail
[[ "$*" == *"--connect-timeout 1"* && "$*" == *"--max-time 2"* ]] || exit 91
url="${@: -1}"
case "$IP_MOCK_SCENARIO:$url" in
  primary_success:https://api.ipify.org) printf '203.0.113.7\n' ;;
  fallback:https://api.ipify.org) printf '999.1.2.3\n' ;;
  fallback:https://ipv4.icanhazip.com) printf '198.51.100.17\n' ;;
  leading_zero:https://api.ipify.org) printf '01.02.03.04\n' ;;
  leading_zero:https://ipv4.icanhazip.com) printf '0.0.0.0\n' ;;
  leading_zero:https://checkip.amazonaws.com) printf '198.51.100.23\n' ;;
  invalid_ipv4:https://api.ipify.org) printf '0.0.0.0\n' ;;
  invalid_ipv4:https://ipv4.icanhazip.com) printf '01.02.03.04\n' ;;
  invalid_ipv4:https://checkip.amazonaws.com) printf '00.1.2.3\n' ;;
  *) exit 22 ;;
esac
BASH
chmod +x "$IP_FIXTURE_DIR/curl"

[[ "$(env "${ISOLATED_ENV[@]}" PATH="$IP_FIXTURE_DIR:$PATH" IP_MOCK_SCENARIO=primary_success "$ROOT/home/bin/ip")" == "203.0.113.7" ]]
[[ "$(env "${ISOLATED_ENV[@]}" PATH="$IP_FIXTURE_DIR:$PATH" IP_MOCK_SCENARIO=fallback "$ROOT/home/bin/ip")" == "198.51.100.17" ]]
[[ "$(env "${ISOLATED_ENV[@]}" PATH="$IP_FIXTURE_DIR:$PATH" IP_MOCK_SCENARIO=leading_zero "$ROOT/home/bin/ip")" == "198.51.100.23" ]]
for fail_scenario in all_fail invalid_ipv4; do
  if env "${ISOLATED_ENV[@]}" PATH="$IP_FIXTURE_DIR:$PATH" IP_MOCK_SCENARIO="$fail_scenario" "$ROOT/home/bin/ip" >/dev/null 2>"$IP_FIXTURE_DIR/stderr"; then
    printf "home/bin/ip succeeded for failing scenario: %s\n" "$fail_scenario" >&2
    exit 1
  fi
  [[ "$(<"$IP_FIXTURE_DIR/stderr")" == "unable to determine public IPv4" ]]
done

log "Checking absolute path helper behavior"
ABS_FIXTURE_DIR="$CHECK_WORK_DIR/abs-fixtures"
mkdir -p "$ABS_FIXTURE_DIR/bin" "$ABS_FIXTURE_DIR/dir"
: >"$ABS_FIXTURE_DIR/dir/target.txt"
ln -s dir/target.txt "$ABS_FIXTURE_DIR/link.txt"
cat >"$ABS_FIXTURE_DIR/bin/pbcopy" <<'BASH'
#!/bin/bash
set -euo pipefail
if [[ "${ABS_PBCOPY_FAIL:-0}" == "1" ]]; then
  printf 'pbcopy unavailable in headless session\n' >&2
  exit 1
fi
cat >"$ABS_COPIED_FILE"
BASH
chmod +x "$ABS_FIXTURE_DIR/bin/pbcopy"

expected_abs="${ABS_FIXTURE_DIR:A}/dir/target.txt"
abs_stdout="$(
  cd "$ABS_FIXTURE_DIR"
  env "${ISOLATED_ENV[@]}" PATH="$ABS_FIXTURE_DIR/bin:$PATH" \
    ABS_COPIED_FILE="$ABS_FIXTURE_DIR/copied" \
    "$ROOT/home/bin/abs" link.txt 2>"$ABS_FIXTURE_DIR/stderr-ok"
)"
[[ "$abs_stdout" == "$expected_abs" ]]
[[ ! -s "$ABS_FIXTURE_DIR/stderr-ok" ]]
[[ "$(<"$ABS_FIXTURE_DIR/copied")" == "$expected_abs" ]]
(( $(wc -c <"$ABS_FIXTURE_DIR/copied") == ${#expected_abs} ))

abs_fail_stdout="$(
  cd "$ABS_FIXTURE_DIR"
  env "${ISOLATED_ENV[@]}" PATH="$ABS_FIXTURE_DIR/bin:$PATH" \
    ABS_PBCOPY_FAIL=1 \
    "$ROOT/home/bin/abs" link.txt 2>"$ABS_FIXTURE_DIR/stderr-fail"
)"
[[ "$abs_fail_stdout" == "$expected_abs" ]]
[[ "$(<"$ABS_FIXTURE_DIR/stderr-fail")" == "warning: pbcopy failed" ]]

log "Checking setup command-line behavior"
SETUP_CLI_POISON="$CHECK_WORK_DIR/setup-cli-poison"
# Only main and argument parsing run for real. Every other setup.sh function,
# and the listed commands, records its name instead, so a setup.sh that
# ignores its options fails here instead of setting up this Mac, whatever its
# steps are named. cleanup_sudo stays real because it is the EXIT trap.
run_setup_cli() {
  local setup_script="$1"
  shift
  env "${ISOLATED_ENV[@]}" zsh -fc '
    source "$1"
    POISON_MARKER="$2"
    shift 2
    poison() { print -r -- "$1" >>"$POISON_MARKER"; return 97; }
    for name in brew curl defaults git killall make nvram open osascript pmset python3 stow sudo ya \
      ${(k)functions:#(main|parse_args|usage|cleanup_sudo|kill_process_trees|poison)}; do
      functions[$name]="poison $name"
    done
    main "$@"
  ' setup-cli "$setup_script" "$SETUP_CLI_POISON" "$@"
}

help_status=0
setup_help="$(run_setup_cli setup.sh --help)" || help_status=$?
setup_status=0
run_setup_cli setup.sh --invalid-check-option >/dev/null 2>&1 || setup_status=$?
[[ ! -e "$SETUP_CLI_POISON" ]] || {
  printf "setup.sh ran setup steps for --help or an invalid option:\n" >&2
  sed 's/^/  /' "$SETUP_CLI_POISON" >&2
  exit 1
}
(( help_status == 0 ))
grep -Fq 'usage:' <<<"$setup_help"
grep -Fq -- '--update' <<<"$setup_help"
(( setup_status == 2 )) || {
  printf "setup.sh returned %d for an invalid option; expected 2.\n" "$setup_status" >&2
  exit 1
}

log "Checking Lua syntax"
lua_files=()
while IFS= read -r file; do
  [[ -f "$file" ]] && lua_files+=("$file")
done < <(repo_files '*.lua'; print -r -- home/.config/sketchybar/sketchybarrc)
(( ${#lua_files[@]} )) && luac -p "${lua_files[@]}"

log "Checking Lua runtime regression fixtures"
lua tests/sketchybar_runtime_spec.lua "$ROOT"
lua tests/app_icons_spec.lua "$ROOT"

log "Checking TOML"
config_files=("${(@f)$(repo_files '*.toml' '*.json' '*.jsonc')}")
python3 -B - "${config_files[@]}" <<'PY'
import json
import sys
import tomllib
from pathlib import Path

JSONC_PATHS = {
    "home/.config/zed/keymap.json",
    "home/.config/zed/settings.json",
}


def reject_constant(token: str) -> None:
    raise ValueError(f"Invalid JSON constant: {token}")


def parse_strict_json(text: str) -> object:
    return json.loads(text, parse_constant=reject_constant)


def strip_jsonc(source: str) -> str:
    out: list[str] = []
    prev_sig = ""
    trailing_comma: int | None = None
    i = 0
    n = len(source)
    while i < n:
        ch = source[i]
        if ch in " \t\r\n":
            out.append(ch)
            i += 1
        elif ch == "/" and i + 1 < n and source[i + 1] == "/":
            i += 2
            while i < n and source[i] not in "\r\n":
                i += 1
            out.append(" ")
        elif ch == "/" and i + 1 < n and source[i + 1] == "*":
            end = source.find("*/", i + 2)
            if end == -1:
                raise ValueError("Unclosed block comment")
            newlines = source.count("\n", i + 2, end)
            out.append("\n" * newlines if newlines else " ")
            i = end + 2
        elif ch == '"':
            start = i
            i += 1
            closed = False
            while i < n:
                c = source[i]
                if c == "\\":
                    if i + 1 >= n:
                        raise ValueError("Unterminated string escape")
                    i += 2
                    continue
                if c == '"':
                    i += 1
                    closed = True
                    break
                i += 1
            if not closed:
                raise ValueError("Unterminated string literal")
            out.append(source[start:i])
            prev_sig = '"'
            trailing_comma = None
        elif ch == ",":
            out.append(",")
            if prev_sig not in ("", "{", "[", ":", ","):
                trailing_comma = len(out) - 1
            else:
                trailing_comma = None
            prev_sig = ","
            i += 1
        elif ch in ("}", "]"):
            if trailing_comma is not None:
                out[trailing_comma] = " "
                trailing_comma = None
            out.append(ch)
            prev_sig = ch
            i += 1
        elif ch in ("{", "[", ":"):
            out.append(ch)
            prev_sig = ch
            trailing_comma = None
            i += 1
        else:
            out.append(ch)
            prev_sig = "v"
            trailing_comma = None
            i += 1
    return "".join(out)


def parse_jsonc(text: str) -> object:
    return parse_strict_json(strip_jsonc(text))


assert parse_jsonc(
    '{\n  // comment\n  "u": "https://a.b/*x*/", /* block */\n  "v": [1, /* c */],\n}\n'
) == {"u": "https://a.b/*x*/", "v": [1]}
for invalid in (
    "{a:1}",
    "{'a':1}",
    "{,}",
    '{"a":[,]}',
    '{"a":,}',
    "[1,,]",
    "[1/*c*/2]",
    '{"a": 1 /* unclosed',
    '"\\',
):
    try:
        parse_jsonc(invalid)
    except ValueError:
        pass
    else:
        raise AssertionError(f"JSONC stripper accepted invalid input: {invalid!r}")


LOCKIME_TOP_KEYS = {
    "isEnabled",
    "enhancedModeEnabled",
    "defaultSourceID",
    "defaultAction",
    "appRules",
}
LOCKIME_DEFAULT_ACTIONS = {"lock", "switchOnce"}
LOCKIME_RULE_KEYS = {"bundleID", "mode", "lockedSourceID"}
LOCKIME_RULE_MODES = {"locked", "switched", "ignored", "useDefault"}


def validate_lockime_rules(data: object) -> None:
    if not isinstance(data, dict):
        raise ValueError("LockIME configuration must be a JSON object")
    unknown_keys = set(data) - LOCKIME_TOP_KEYS
    if unknown_keys:
        raise ValueError(f"Unknown LockIME keys: {', '.join(sorted(unknown_keys))}")
    if not isinstance(data.get("isEnabled"), bool):
        raise ValueError("LockIME isEnabled must be a boolean")
    if not isinstance(data.get("enhancedModeEnabled"), bool):
        raise ValueError("LockIME enhancedModeEnabled must be a boolean")
    if "defaultSourceID" in data:
        source_id = data["defaultSourceID"]
        if not isinstance(source_id, str) or not source_id.strip():
            raise ValueError("LockIME defaultSourceID must be a non-empty string")
    if "defaultAction" in data and data["defaultAction"] not in LOCKIME_DEFAULT_ACTIONS:
        raise ValueError(f"Invalid LockIME defaultAction: {data['defaultAction']!r}")
    app_rules = data.get("appRules")
    if not isinstance(app_rules, list):
        raise ValueError("LockIME appRules must be a list")
    seen_bundles: set[str] = set()
    for index, rule in enumerate(app_rules):
        if not isinstance(rule, dict):
            raise ValueError(f"LockIME appRules[{index}] must be an object")
        unknown_rule_keys = set(rule) - LOCKIME_RULE_KEYS
        if unknown_rule_keys:
            raise ValueError(
                f"Unknown LockIME appRules[{index}] keys: {', '.join(sorted(unknown_rule_keys))}"
            )
        bundle_id = rule.get("bundleID")
        if not isinstance(bundle_id, str) or not bundle_id.strip():
            raise ValueError(f"LockIME appRules[{index}].bundleID must be a non-empty string")
        if bundle_id in seen_bundles:
            raise ValueError(f"Duplicate LockIME bundleID: {bundle_id}")
        seen_bundles.add(bundle_id)
        mode = rule.get("mode")
        if mode not in LOCKIME_RULE_MODES:
            raise ValueError(f"Invalid LockIME appRules[{index}].mode: {mode!r}")
        if mode in {"locked", "switched"}:
            locked_source = rule.get("lockedSourceID")
            if not isinstance(locked_source, str) or not locked_source.strip():
                raise ValueError(
                    f"LockIME appRules[{index}].lockedSourceID is required for mode {mode!r}"
                )
        elif "lockedSourceID" in rule:
            locked_source = rule["lockedSourceID"]
            if not isinstance(locked_source, str) or not locked_source.strip():
                raise ValueError(
                    f"LockIME appRules[{index}].lockedSourceID must be a non-empty string"
                )


validate_lockime_rules(
    {
        "isEnabled": True,
        "enhancedModeEnabled": False,
        "appRules": [
            {"bundleID": "a.b", "mode": "ignored"},
            {"bundleID": "c.d", "mode": "useDefault"},
            {"bundleID": "e.f", "mode": "locked", "lockedSourceID": "com.apple.keylayout.US"},
        ],
    }
)
for invalid_lockime in (
    [],
    {"enhancedModeEnabled": False, "appRules": []},
    {"isEnabled": 1, "enhancedModeEnabled": False, "appRules": []},
    {"isEnabled": True, "enhancedModeEnabled": "false", "appRules": []},
    {"isEnabled": True, "enhancedModeEnabled": False, "appRules": [], "extra": True},
    {"isEnabled": True, "enhancedModeEnabled": False, "defaultSourceID": "", "appRules": []},
    {"isEnabled": True, "enhancedModeEnabled": False, "defaultSourceID": None, "appRules": []},
    {"isEnabled": True, "enhancedModeEnabled": False, "defaultAction": "switched", "appRules": []},
    {"isEnabled": True, "enhancedModeEnabled": False, "appRules": {}},
    {"isEnabled": True, "enhancedModeEnabled": False, "appRules": ["bad"]},
    {
        "isEnabled": True,
        "enhancedModeEnabled": False,
        "appRules": [{"bundleID": "a.b", "mode": "ignored", "extra": 1}],
    },
    {
        "isEnabled": True,
        "enhancedModeEnabled": False,
        "appRules": [{"bundleID": " ", "mode": "ignored"}],
    },
    {
        "isEnabled": True,
        "enhancedModeEnabled": False,
        "appRules": [{"bundleID": "a.b", "mode": "switchOnce"}],
    },
    {
        "isEnabled": True,
        "enhancedModeEnabled": False,
        "appRules": [{"bundleID": "a.b", "mode": "switched"}],
    },
    {
        "isEnabled": True,
        "enhancedModeEnabled": False,
        "appRules": [{"bundleID": "a.b", "mode": "locked", "lockedSourceID": ""}],
    },
    {
        "isEnabled": True,
        "enhancedModeEnabled": False,
        "appRules": [{"bundleID": "a.b", "mode": "ignored", "lockedSourceID": ""}],
    },
    {
        "isEnabled": True,
        "enhancedModeEnabled": False,
        "appRules": [
            {"bundleID": "a.b", "mode": "ignored"},
            {"bundleID": "a.b", "mode": "useDefault"},
        ],
    },
):
    try:
        validate_lockime_rules(invalid_lockime)
    except ValueError:
        pass
    else:
        raise AssertionError(f"LockIME validator accepted invalid input: {invalid_lockime!r}")

toml_paths: list[tuple[str, Path]] = []
json_paths: list[tuple[str, Path]] = []
for name in sys.argv[1:]:
    if not name:
        continue
    path = Path(name)
    if not path.is_file():
        continue
    if path.suffix == ".toml":
        toml_paths.append((name, path))
    else:
        json_paths.append((name, path))

for name, path in toml_paths:
    try:
        with path.open("rb") as handle:
            tomllib.load(handle)
    except Exception as exc:
        sys.stderr.write(f"{name}: {exc}\n")
        sys.exit(1)

print("==> Checking JSON and JSONC", flush=True)
for name, path in json_paths:
    try:
        text = path.read_text(encoding="utf-8")
        if path.suffix == ".jsonc" or name in JSONC_PATHS:
            parsed = parse_jsonc(text)
        else:
            parsed = parse_strict_json(text)
        if name == "home/.config/lockime/rules.json":
            validate_lockime_rules(parsed)
    except Exception as exc:
        sys.stderr.write(f"{name}: {exc}\n")
        sys.exit(1)
PY

log "Checking Brewfile"
(source "$ROOT/lib/brew_bundle.zsh" && brew_bundle_taps "$ROOT/Brewfile" >/dev/null)

log "Checking generated-state boundaries"
[[ -s home/.codex/AGENTS.md ]]
expected_git_ignored=(
  .DS_Store
  home/.DS_Store
  home/.config/.DS_Store
  .codex/config.toml
  __pycache__/
  tests/__pycache__/brew_bundle_spec.cpython-313.pyc
  tests/fixture.pyc
  tests/fixture.pyo
  tests/fixture.pyd
)
git_ignore_probe=(
  home/.codex/AGENTS.md
  setup.sh
  tests/brew_bundle_spec.py
  "${expected_git_ignored[@]}"
)
actual_git_ignored="$(
  printf '%s\n' "${git_ignore_probe[@]}" \
    | git check-ignore --no-index --stdin
)"
[[ "$actual_git_ignored" == "${(F)expected_git_ignored}" ]] || {
  printf "Unexpected .gitignore behavior:\n%s\n" "$actual_git_ignored" >&2
  exit 1
}
env "${ISOLATED_ENV[@]}" zsh -fc '
  set -euo pipefail
  source "$1"
  load_stow_ignore_patterns
  stow_path_is_ignored .stow-local-ignore
  stow_path_is_ignored .DS_Store
  stow_path_is_ignored .config/.DS_Store
  stow_path_is_ignored .codex/.DS_Store
  ! stow_path_is_ignored .codex/AGENTS.md
  ! stow_path_is_ignored .zshrc
' setup-stow-ignore "$ROOT/setup.sh"

log "Checking tmux configuration"
[[ ! -e home/.config/tmux/plugins.conf ]]
tmux_conf="$(<home/.tmux.conf)"
assert_line "$tmux_conf" 'set -g status-left ""'
assert_line "$tmux_conf" 'source-file ~/.tmux/plugins/tmux/catppuccin_options_tmux.conf'
assert_line "$tmux_conf" 'source-file ~/.tmux/plugins/tmux/catppuccin_tmux.conf'
for tmux_line in "${(@f)tmux_conf}"; do
  if [[ "${tmux_line#"${tmux_line%%[![:space:]]*}"}" == "set -g @plugin"* ]]; then
    printf "tmux plugins are managed by setup.sh, not @plugin lines.\n" >&2
    exit 1
  fi
done

log "Checking home package source boundaries"
boundary_failed=0
stow_target="$CHECK_WORK_DIR/stow-target"
mkdir -p "$stow_target"

worktree_leaf_plan="$CHECK_WORK_DIR/stow-worktree-leaf.plan"
candidate_leaf_plan="$CHECK_WORK_DIR/stow-candidate-leaf.plan"
write_stow_plan "$ROOT" "$stow_target" "$worktree_leaf_plan"
write_stow_plan "$CANDIDATE_ROOT" "$stow_target" "$candidate_leaf_plan"

ignored_plan="$CHECK_WORK_DIR/stow-ignored.plan"
for ds_store_dir in \
  "$CANDIDATE_ROOT/home" \
  "$CANDIDATE_ROOT/home/.codex" \
  "$CANDIDATE_ROOT/home/.config" \
  "$CANDIDATE_ROOT/home/.config/kitty" \
  "$CANDIDATE_ROOT/home/.config/yazi"; do
  : >"$ds_store_dir/.DS_Store"
done
write_stow_plan "$CANDIDATE_ROOT" "$stow_target" "$ignored_plan"
if ! cmp -s "$candidate_leaf_plan" "$ignored_plan"; then
  printf "Stow local-ignore rules expose generated fixture paths:\n" >&2
  diff -u "$candidate_leaf_plan" "$ignored_plan" >&2 || true
  boundary_failed=1
fi

if ! cmp -s "$worktree_leaf_plan" "$candidate_leaf_plan"; then
  printf "Worktree has Stow-visible paths absent from its Git snapshot:\n" >&2
  diff -u "$candidate_leaf_plan" "$worktree_leaf_plan" >&2 || true
  boundary_failed=1
fi

(( boundary_failed == 0 )) || exit 1

worktree_leaf_plan_lines="$(cat "$worktree_leaf_plan")"
assert_line "$worktree_leaf_plan_lines" "LINK .codex/AGENTS.md"
assert_line "$worktree_leaf_plan_lines" "LINK .config/zed/keymap.json"
assert_line "$worktree_leaf_plan_lines" "LINK .config/zed/settings.json"
assert_line "$worktree_leaf_plan_lines" "LINK .gemini/config/rules/engineering.md"
assert_line "$worktree_leaf_plan_lines" "LINK .gemini/config/skills/dual-review/SKILL.md"

log "Checking patch whitespace"
snapshot_git diff --cached --check HEAD -- :/

log "Checking setup preflight isolation and conflict behavior"
setup_preflight_failed=0
reap_background_pid "$SETUP_PREFLIGHT_PID" || setup_preflight_failed=1
if (( setup_preflight_failed )); then
  cat "$SETUP_PREFLIGHT_LOG" >&2
  exit 1
fi
cat "$SETUP_PREFLIGHT_LOG"

log "Checking shell runtime regression fixtures"
runtime_spec_failed=0
for spec in "${RUNTIME_SPECS[@]}"; do
  reap_background_pid "${RUNTIME_SPEC_PIDS[$spec]}" || runtime_spec_failed=1
  cat "$CHECK_WORK_DIR/spec-$spec.log"
done
if (( runtime_spec_failed )); then
  printf "Runtime regression fixtures failed.\n" >&2
  exit 1
fi

log "Building and analyzing SketchyBar helpers"
sketchybar_build_failed=0
reap_background_pid "$SKETCHYBAR_BUILD_PID" || sketchybar_build_failed=1
cat "$SKETCHYBAR_BUILD_LOG"
if (( sketchybar_build_failed )); then
  printf "SketchyBar helper build or static analysis failed.\n" >&2
  exit 1
fi

if (( RUN_LIVE_CHECKS )); then
  live_check_failed=0
  for entry in \
    "kitty_fonts:Checking installed font faces:live-kitty-fonts.log" \
    "sketchybar_font:Checking installed SketchyBar app font mapping:live-sketchybar-font.log" \
    "aerospace:Checking live AeroSpace configuration:live-aerospace.log" \
    "tmux:Checking tmux configuration in an isolated live server:live-tmux.log" \
    "brew_check:Checking live Brew bundle state:live-brew-check.log" \
    "brew_linkage:Checking live Brew formula linkage:live-brew-linkage.log"; do
    live_key="${entry%%:*}"
    live_rest="${entry#*:}"
    live_title="${live_rest%:*}"
    live_log="${live_rest##*:}"
    log "$live_title"
    reap_background_pid "${LIVE_CHECK_PIDS[$live_key]}" || live_check_failed=1
    cat "$CHECK_WORK_DIR/$live_log"
  done

  log "Reporting unmanaged Brew dependencies"
  reap_background_pid "${LIVE_CHECK_PIDS[brew_cleanup]}" || BREW_AUDIT_INCOMPLETE=1
  cat "$CHECK_WORK_DIR/live-brew-cleanup.log"

  (( live_check_failed == 0 )) || exit 1
else
  printf "  Live font, AeroSpace, tmux, and Homebrew checks skipped; rerun with --live.\n"
fi

final_worktree_changes="$(
  snapshot_git diff --name-status --no-ext-diff -- :/
)"
final_untracked_paths="$(
  snapshot_git ls-files --others --exclude-standard -- :/
)"
if [[ -n "$final_worktree_changes" || -n "$final_untracked_paths" ]]; then
  printf "Worktree changed after the temporary Git snapshot was created:\n%s\n" \
    "$final_worktree_changes${final_worktree_changes:+$'\n'}$final_untracked_paths" \
    >&2
  exit 1
fi

final_worktree_leaf_plan="$CHECK_WORK_DIR/stow-worktree-final-leaf.plan"
write_stow_plan "$ROOT" "$stow_target" "$final_worktree_leaf_plan"
if ! cmp -s "$candidate_leaf_plan" "$final_worktree_leaf_plan"; then
  printf "Stow-visible worktree paths changed while checks were running:\n" >&2
  diff -u "$candidate_leaf_plan" "$final_worktree_leaf_plan" >&2 || true
  exit 1
fi

cmp -s "$real_git_index" "$REAL_GIT_INDEX_SNAPSHOT" || {
  printf "The real Git index changed while checks were running.\n" >&2
  exit 1
}

if (( BREW_AUDIT_INCOMPLETE )); then
  printf "Required checks passed with warnings:\n  Optional Homebrew cleanup audit did not complete.\n"
else
  printf "All checks passed.\n"
fi
