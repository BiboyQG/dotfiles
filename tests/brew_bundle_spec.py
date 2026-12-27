"""Check Homebrew cask skips, dry-run cleanup reporting, and linkage guards."""
from concurrent.futures import ThreadPoolExecutor
import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(sys.argv[1]).resolve()
NOTICE = "Run `brew bundle cleanup --force` to make these changes.\n"


def write_executable(path: Path, content: str) -> None:
    path.write_text(content, encoding="utf-8")
    path.chmod(0o755)


def check_skip_cases(work: Path, mock_bin: Path, apps: Path, empty_apps: Path) -> None:
    section = work / "skip"
    section.mkdir()
    skip_cases = (
        ("mac studio", apps, "zed\nmos\norbstack\n", "Mac Studio", 0, "", 0, "", 1),
        ("mac studio with preset skip", apps, "zed\nmos\norbstack\n", "Mac Studio", 0, "arc", 0, "arc", 1),
        ("mac studio unmanaged zed", apps, "mos\norbstack\n", "Mac Studio", 0, "", 0, "zed", 1),
        ("mac studio unmanaged orbstack", apps, "zed\nmos\n", "Mac Studio", 0, "", 0, "orbstack", 1),
        ("macbook pro", apps, "zed\nmos\norbstack\n", "MacBook Pro", 0, "", 0, "mos", 1),
        ("macbook pro unmanaged orbstack", apps, "zed\nmos\n", "MacBook Pro", 0, "", 0, "orbstack mos", 1),
        ("macbook pro unmanaged all", apps, "", "MacBook Pro", 0, "", 0, "zed mos orbstack", 1),
        ("macbook pro with preset skip", apps, "zed\nmos\norbstack\n", "MacBook Pro", 0, "arc", 0, "arc mos", 1),
        ("macbook pro already skipping mos", apps, "zed\nmos\norbstack\n", "MacBook Pro", 0, "mos", 0, "mos", 1),
        ("no unmanaged app bundles", empty_apps, "", "Mac Studio", 0, "", 0, "", 0),
        ("empty model name", apps, "zed\nmos\norbstack\n", "", 0, "", 1, "", 1),
        ("model lookup failure", apps, "zed\nmos\norbstack\n", "Mac Studio", 4, "", 1, "", 1),
    )

    lines = [
        'source "$1/lib/brew_bundle.zsh"',
        "set +e",
    ]
    for idx, (
        _name,
        apps_dir,
        installed_casks,
        model,
        profiler_exit,
        preset,
        _expected_code,
        _expected_output,
        _expected_list_calls,
    ) in enumerate(skip_cases):
        case_dir = section / f"case-{idx}"
        case_dir.mkdir()
        casks_file = case_dir / "installed-casks"
        casks_file.write_text(installed_casks, encoding="utf-8")
        list_calls = case_dir / "list-calls"
        list_calls.write_text("", encoding="utf-8")
        # Run each subcase as a standalone subshell (not on the LHS of || or if)
        # so zsh's set -euo pipefail genuinely aborts on failed command substitution.
        lines.append(
            f'(\n'
            f'  set -euo pipefail\n'
            f'  export FIXTURE_MODEL={model!r}\n'
            f'  export FIXTURE_PROFILER_EXIT={str(profiler_exit)!r}\n'
            f'  export FIXTURE_INSTALLED_CASKS_FILE={str(casks_file)!r}\n'
            f'  export FIXTURE_LIST_CALLS={str(list_calls)!r}\n'
            f'  export HOMEBREW_BUNDLE_CASK_SKIP={preset!r}\n'
            f'  skip="$(brew_bundle_cask_skip {str(apps_dir)!r})"\n'
            f'  print -r -- "$skip"\n'
            f') >{str(case_dir / "out")!r} 2>{str(case_dir / "err")!r}\n'
            f'print -r -- "$?" >{str(case_dir / "rc")!r}'
        )

    env = dict(os.environ, PATH=f"{mock_bin}:/usr/bin:/bin")
    batch = subprocess.run(
        ["zsh", "-dfc", "\n".join(lines), "brew-skip-batch", str(ROOT)],
        env=env,
        text=True,
        capture_output=True,
        check=True,
    )
    assert batch.stdout == "" and batch.stderr == "", batch

    for idx, (
        name,
        _apps_dir,
        _installed_casks,
        _model,
        _profiler_exit,
        _preset,
        expected_code,
        expected_output,
        expected_list_calls,
    ) in enumerate(skip_cases):
        case_dir = section / f"case-{idx}"
        rc = int((case_dir / "rc").read_text(encoding="utf-8").strip())
        out = (case_dir / "out").read_text(encoding="utf-8")
        err = (case_dir / "err").read_text(encoding="utf-8")
        calls = (case_dir / "list-calls").read_text(encoding="utf-8").splitlines()
        assert rc == expected_code, (name, rc, out, err)
        assert out == (expected_output + "\n" if expected_code == 0 else ""), (name, out, err)
        assert ("Could not read the Mac model name" in err) == (expected_code != 0), (name, err)
        assert len(calls) == expected_list_calls, (name, calls)


def check_extras_and_linkage(work: Path, mock_bin: Path) -> None:
    section = work / "extras-linkage"
    section.mkdir()
    cache_block = (
        "Would `brew cleanup`:\n"
        "Would remove: /opt/homebrew/Cellar/xz/5.8.4 (96 files, 2.7MB)\n"
        "Would remove: /Users/example/Library/Caches/Homebrew/foo--1.0.tar.gz (1MB)\n"
        "Would remove (empty directory): /opt/homebrew/lib/gio\n"
    )
    extras_cases = (
        ("clean", 0, "", "", 0, ""),
        ("clean with cache cleanup block", 0, cache_block + NOTICE, "", 0, ""),
        (
            "extra formula",
            1,
            "Would uninstall formulae:\nexample\n" + NOTICE,
            "",
            0,
            "Would uninstall formulae:\nexample\n" + NOTICE,
        ),
        (
            "extra cask and formula with cache cleanup block",
            1,
            "Would uninstall casks:\nlibreoffice\nWould uninstall formulae:\nexample\n"
            + cache_block
            + NOTICE,
            "",
            0,
            "Would uninstall casks:\nlibreoffice\nWould uninstall formulae:\nexample\n" + NOTICE,
        ),
        (
            "extra tap with cache cleanup block",
            1,
            "Would untap:\nexample/tap\n" + cache_block + NOTICE,
            "",
            0,
            "Would untap:\nexample/tap\n" + NOTICE,
        ),
        ("load failure", 1, "", "Error: unable to load formula\n", 1, "Error: unable to load formula\n"),
        ("partial report", 1, "Would uninstall formulae:\nexample\n", "Error: interrupted\n", 1, None),
        ("unknown exit 1", 1, "unexpected output\n", "", 1, "unexpected output\n"),
        ("error after report", 1, "Would untap:\nexample/tap\n" + NOTICE, "Error: failed\n", 1, None),
        ("error inside cache cleanup block", 1, cache_block, "Error: permission denied\n", 1, None),
        (
            "other failure",
            2,
            "Would untap:\nexample/tap\n" + NOTICE,
            "",
            2,
            "Would untap:\nexample/tap\n" + NOTICE,
        ),
    )
    broken_block = (
        "==> Checking libgit2 linkage\n"
        "Broken dependencies:\n"
        "  /opt/homebrew/opt/llhttp/lib/libllhttp.9.4.dylib (llhttp)\n"
        "==> Checking webp linkage\n"
        "Undeclared dependencies with linkage:\n"
        "  libtiff\n"
    )
    linkage_cases = (
        ("clean multi-keg", 0, "==> Checking eza linkage\n==> Checking libgit2 linkage\n", "", 0, ""),
        (
            "broken kegs among clean kegs",
            1,
            "==> Checking eza linkage\n"
            "==> Checking libgit2 linkage\n"
            "Broken dependencies:\n"
            "  /opt/homebrew/opt/llhttp/lib/libllhttp.9.4.dylib (llhttp)\n"
            "==> Checking node linkage\n"
            "==> Checking webp linkage\n"
            "Undeclared dependencies with linkage:\n"
            "  libtiff\n"
            "==> Checking zstd linkage\n",
            "",
            1,
            broken_block,
        ),
        (
            "single broken keg without header",
            1,
            "Missing libraries:\n  /opt/homebrew/lib/libfoo.dylib\n",
            "",
            1,
            "Missing libraries:\n  /opt/homebrew/lib/libfoo.dylib\n",
        ),
        ("fatal error without headers", 2, "", "Error: linkage failed\n", 2, "Error: linkage failed\n"),
        ("crash after header only", 1, "==> Checking git linkage\n", "", 1, "==> Checking git linkage\n"),
        ("empty output failure", 1, "", "", 1, ""),
    )

    lines = [
        'source "$1/lib/brew_bundle.zsh"',
        "set +e",
    ]
    for idx, (_name, code, output, error, _expected, _expected_out) in enumerate(extras_cases):
        case_dir = section / f"extras-{idx}"
        case_dir.mkdir()
        (case_dir / "fixture-out").write_text(output, encoding="utf-8")
        (case_dir / "fixture-err").write_text(error, encoding="utf-8")
        lines.append(
            f'(\n'
            f'  export FIXTURE_OUTPUT_FILE={str(case_dir / "fixture-out")!r}\n'
            f'  export FIXTURE_ERROR_FILE={str(case_dir / "fixture-err")!r}\n'
            f'  export FIXTURE_EXIT={str(code)!r}\n'
            f'  brew_bundle_report_extras fixture.Brewfile\n'
            f') <<<"unexpected" >{str(case_dir / "out")!r} 2>{str(case_dir / "err")!r}\n'
            f'print -r -- "$?" >{str(case_dir / "rc")!r}'
        )

    for idx, (_name, code, output, error, _expected_code, _expected_stderr) in enumerate(linkage_cases):
        case_dir = section / f"linkage-{idx}"
        case_dir.mkdir()
        (case_dir / "fixture-out").write_text(output, encoding="utf-8")
        (case_dir / "fixture-err").write_text(error, encoding="utf-8")
        lines.append(
            f'(\n'
            f'  set -euo pipefail\n'
            f'  export FIXTURE_OUTPUT_FILE={str(case_dir / "fixture-out")!r}\n'
            f'  export FIXTURE_ERROR_FILE={str(case_dir / "fixture-err")!r}\n'
            f'  export FIXTURE_EXIT={str(code)!r}\n'
            f'  brew_check_linkage\n'
            f') <<<"unexpected" >{str(case_dir / "out")!r} 2>{str(case_dir / "err")!r}\n'
            f'print -r -- "$?" >{str(case_dir / "rc")!r}'
        )

    env = dict(os.environ, PATH=f"{mock_bin}:/usr/bin:/bin")
    batch = subprocess.run(
        ["zsh", "-dfc", "\n".join(lines), "brew-extras-linkage-batch", str(ROOT)],
        env=env,
        text=True,
        capture_output=True,
        check=True,
    )
    assert batch.stdout == "" and batch.stderr == "", batch

    for idx, (name, _code, _output, _error, expected, expected_out) in enumerate(extras_cases):
        case_dir = section / f"extras-{idx}"
        rc = int((case_dir / "rc").read_text(encoding="utf-8").strip())
        out = (case_dir / "out").read_text(encoding="utf-8")
        err = (case_dir / "err").read_text(encoding="utf-8")
        assert rc == expected, (name, rc, out, err)
        if expected_out is not None:
            assert out == expected_out, (name, out, err)
        assert ("audit did not complete" in err) == (expected != 0), (name, err)

    for idx, (name, _code, _output, _error, expected_code, expected_stderr) in enumerate(linkage_cases):
        case_dir = section / f"linkage-{idx}"
        rc = int((case_dir / "rc").read_text(encoding="utf-8").strip())
        out = (case_dir / "out").read_text(encoding="utf-8")
        err = (case_dir / "err").read_text(encoding="utf-8")
        assert rc == expected_code, (name, rc, out, err)
        assert out == "", (name, out)
        assert err == expected_stderr, (name, err)


def check_install_and_setup_helpers(work: Path, mock_bin: Path) -> None:
    section = work / "install"
    section.mkdir()
    casks_file = section / "installed-casks"
    casks_file.write_text("zed\nmos\norbstack\n", encoding="utf-8")
    clean_out = section / "clean-linkage-out"
    clean_out.write_text("==> Checking eza linkage\n", encoding="utf-8")
    broken_out = section / "broken-linkage-out"
    broken_out.write_text(
        "==> Checking eza linkage\n"
        "==> Checking libgit2 linkage\n"
        "Broken dependencies:\n"
        "  /opt/homebrew/opt/llhttp/lib/libllhttp.9.4.dylib (llhttp)\n",
        encoding="utf-8",
    )
    empty_err = section / "empty-err"
    empty_err.write_text("", encoding="utf-8")

    mock_brew_zed = section / "opt-homebrew-zed"
    write_executable(mock_brew_zed, "#!/bin/sh\nprintf 'Zed 0.brew\\n'\n")
    mock_app_zed = section / "Zed.app/Contents/MacOS/cli"
    mock_app_zed.parent.mkdir(parents=True)
    write_executable(mock_app_zed, "#!/bin/sh\nprintf 'Zed 0.app\\n'\n")
    custom_zed = section / "custom-zed"
    write_executable(custom_zed, "#!/bin/sh\nprintf 'Zed 0.custom\\n'\n")
    missing_brew_zed = section / "missing-brew-zed"
    missing_app_zed = section / "missing-app-zed"

    for sub in (
        "clean",
        "upgrade-fail",
        "broken",
        "zed-missing",
        "zed-app",
        "zed-brew-stale",
        "zed-brew-custom",
        "services",
        "codex-zsh-plugins",
    ):
        (section / sub).mkdir()

    mock_curl = section / "codex-zsh-plugins/bin/curl"
    mock_curl.parent.mkdir(parents=True)
    write_executable(
        mock_curl,
        "#!/bin/sh\n"
        "cat <<'INSTALLER'\n"
        "set -eu\n"
        'printf "# polluted\\n" >>"$HOME/.zprofile"\n'
        'mkdir -p "$CODEX_HOME" "$CODEX_INSTALL_DIR"\n'
        'cat >"$CODEX_INSTALL_DIR/codex" <<\x27CODEX\x27\n'
        "#!/bin/sh\n"
        'printf "%s\\n" "$*" >>"${CODEX_CALLS_FILE:?}"\n'
        'printf "codex 0.fixture\\n"\n'
        "CODEX\n"
        'chmod +x "$CODEX_INSTALL_DIR/codex"\n'
        "INSTALLER\n",
    )

    script = f'''
source "$1/setup.sh"
set +e

(
  set -euo pipefail
  export FIXTURE_BREW_CALLS={str(section / "clean/calls")!r}
  export FIXTURE_OUTPUT_FILE={str(clean_out)!r}
  export FIXTURE_ERROR_FILE={str(empty_err)!r}
  export FIXTURE_EXIT=0
  install_brew_packages
) >{str(section / "clean/out")!r} 2>{str(section / "clean/err")!r}
print -r -- "$?" >{str(section / "clean/rc")!r}

(
  set -euo pipefail
  export FIXTURE_BREW_CALLS={str(section / "upgrade-fail/calls")!r}
  export FIXTURE_UPGRADE_EXIT=1
  install_brew_packages
) >{str(section / "upgrade-fail/out")!r} 2>{str(section / "upgrade-fail/err")!r}
print -r -- "$?" >{str(section / "upgrade-fail/rc")!r}

(
  set -euo pipefail
  export FIXTURE_BREW_CALLS={str(section / "broken/calls")!r}
  export FIXTURE_OUTPUT_FILE={str(broken_out)!r}
  export FIXTURE_ERROR_FILE={str(empty_err)!r}
  export FIXTURE_EXIT=1
  install_brew_packages
) >{str(section / "broken/out")!r} 2>{str(section / "broken/err")!r}
print -r -- "$?" >{str(section / "broken/rc")!r}

(
  set -euo pipefail
  export HOME={str(section / "zed-missing")!r}
  SKIP_LOG_FILE={str(section / "zed-missing/skip")!r}
  install_zed_cli {str(missing_brew_zed)!r} {str(missing_app_zed)!r}
  [[ ! -e "$HOME/.local/bin/zed" && ! -L "$HOME/.local/bin/zed" ]]
) >{str(section / "zed-missing/out")!r} 2>{str(section / "zed-missing/err")!r}
print -r -- "$?" >{str(section / "zed-missing/rc")!r}

(
  set -euo pipefail
  export HOME={str(section / "zed-app")!r}
  SKIP_LOG_FILE={str(section / "zed-app/skip")!r}
  install_zed_cli {str(missing_brew_zed)!r} {str(mock_app_zed)!r}
  [[ -L "$HOME/.local/bin/zed" && "$(readlink "$HOME/.local/bin/zed")" == {str(mock_app_zed)!r} ]]
) >{str(section / "zed-app/out")!r} 2>{str(section / "zed-app/err")!r}
print -r -- "$?" >{str(section / "zed-app/rc")!r}

(
  set -euo pipefail
  export HOME={str(section / "zed-brew-stale")!r}
  mkdir -p "$HOME/.local/bin"
  ln -s {str(mock_app_zed)!r} "$HOME/.local/bin/zed"
  install_zed_cli {str(mock_brew_zed)!r} {str(mock_app_zed)!r}
  [[ ! -e "$HOME/.local/bin/zed" && ! -L "$HOME/.local/bin/zed" ]]
) >{str(section / "zed-brew-stale/out")!r} 2>{str(section / "zed-brew-stale/err")!r}
print -r -- "$?" >{str(section / "zed-brew-stale/rc")!r}

(
  set -euo pipefail
  export HOME={str(section / "zed-brew-custom")!r}
  mkdir -p "$HOME/.local/bin"
  ln -s {str(custom_zed)!r} "$HOME/.local/bin/zed"
  install_zed_cli {str(mock_brew_zed)!r} {str(mock_app_zed)!r}
  [[ -L "$HOME/.local/bin/zed" && "$(readlink "$HOME/.local/bin/zed")" == {str(custom_zed)!r} ]]
) >{str(section / "zed-brew-custom/out")!r} 2>{str(section / "zed-brew-custom/err")!r}
print -r -- "$?" >{str(section / "zed-brew-custom/rc")!r}

(
  set -euo pipefail
  SKIPPED=("prior-skip")
  restart_lockime() {{ skip "Could not open LockIME."; return 1; }}
  restart_aerospace() {{ return 1; }}
  if restart_services; then
    exit 91
  fi
  print -rl -- "${{SKIPPED[@]}}"
) >{str(section / "services/out")!r} 2>{str(section / "services/err")!r}
print -r -- "$?" >{str(section / "services/rc")!r}

(
  set -euo pipefail
  export HOME={str(section / "codex-zsh-plugins")!r}
  export CODEX_CALLS_FILE="$HOME/codex-calls"
  export ZDOTDIR="$HOME/zdotdir"
  export XDG_DATA_HOME={str(section / "codex-zsh-plugins/xdg")!r}
  export XDG_CACHE_HOME={str(section / "codex-zsh-plugins/cache")!r}
  export XDG_STATE_HOME={str(section / "codex-zsh-plugins/state")!r}
  export PATH={str(mock_curl.parent)!r}":$PATH"
  [[ ! -e "$HOME/.docker/completions" ]]
  printf 'KEEP_ZPROFILE\n' >"$HOME/.zprofile"
  install_codex_cli
  [[ "$(<"$HOME/.zprofile")" == "KEEP_ZPROFILE" ]]
  [[ -x "$HOME/.local/bin/codex" && -d "$HOME/.codex" ]]
  install_codex_cli
  [[ "$(<"$HOME/.zprofile")" == "KEEP_ZPROFILE" ]]

  mkdir -p \
    "$XDG_DATA_HOME/zinit/zinit.git" \
    "$XDG_CACHE_HOME/zinit" \
    "$XDG_STATE_HOME/dotfiles" \
    "$XDG_DATA_HOME/zsh/plugins/undeclared-plugin/.git" \
    "$ZDOTDIR" \
    "$HOME/fpath"
  : >"$XDG_DATA_HOME/zinit/zinit.git/zinit.zsh"
  : >"$XDG_CACHE_HOME/zinit/stale-cache"
  : >"$XDG_STATE_HOME/dotfiles/zinit-update.log"
  : >"$XDG_DATA_HOME/zsh/plugins/.stale"
  : >"$ZDOTDIR/.zcompdump-stale"
  : >"$ZDOTDIR/.zcompdump-stale.zwc"
  for fn in compinit compdump compaudit compinstall; do
    ln -s "/usr/share/zsh/$ZSH_VERSION/functions/$fn" "$HOME/fpath/$fn"
  done
  ensure_latest_git_checkout() {{
    print -r -- "$1 -> $2" >>"$HOME/plugin-checkouts"
    [[ -d "$2/.git" ]] && return 0
    mkdir -p "$2/.git"
    case "${{2:t}}" in
      zsh-completions)
        mkdir -p "$2/src"
        printf '#compdef plugincmd\n_plugincmd() {{ :; }}\n' >"$2/src/_plugincmd"
        ;;
      fzf-tab)
        mkdir -p "$2/lib/zsh-ls-colors"
        printf 'typeset -g FZF_TAB_FIXTURE=1\n' >"$2/fzf-tab.zsh"
        printf 'typeset -g FZF_TAB_LIB_FIXTURE=1\n' >"$2/lib/top-helper.zsh"
        printf 'typeset -g FZF_TAB_LSCOLORS_FIXTURE=1\n' >"$2/lib/zsh-ls-colors/ls-colors.zsh"
        ;;
      zsh-autosuggestions)
        mkdir -p "$2/src/strategies"
        printf 'typeset -g ZSH_AUTOSUGGEST_FIXTURE=1\n' >"$2/zsh-autosuggestions.zsh"
        printf 'typeset -g ZSH_AUTOSUGGEST_START_FIXTURE=1\n' >"$2/src/start.zsh"
        printf 'typeset -g ZSH_AUTOSUGGEST_HIST_FIXTURE=1\n' >"$2/src/strategies/history.zsh"
        ;;
      zsh-syntax-highlighting)
        mkdir -p "$2/highlighters/main"
        printf 'typeset -g ZSH_HIGHLIGHT_ROOT_FIXTURE=1\n' >"$2/zsh-syntax-highlighting.zsh"
        printf 'typeset -g ZSH_HIGHLIGHT_FIXTURE=1\n' >"$2/highlighters/main/main-highlighter.zsh"
        ;;
    esac
  }}
  FPATH="$HOME/fpath" install_zsh_plugins
  plugins_dir="$XDG_DATA_HOME/zsh/plugins"
  [[ ! -e "$plugins_dir/undeclared-plugin" && ! -e "$plugins_dir/.stale" ]]
  [[ ! -e "$XDG_DATA_HOME/zinit" && ! -e "$XDG_CACHE_HOME/zinit" ]]
  [[ ! -e "$XDG_STATE_HOME/dotfiles/zinit-update.log" && ! -e "$XDG_STATE_HOME/dotfiles" ]]
  [[ -f "$plugins_dir/fzf-tab/fzf-tab.zsh.zwc" ]]
  [[ -f "$plugins_dir/fzf-tab/lib/top-helper.zsh.zwc" ]]
  [[ -f "$plugins_dir/fzf-tab/lib/zsh-ls-colors/ls-colors.zsh.zwc" ]]
  [[ -f "$plugins_dir/zsh-autosuggestions/zsh-autosuggestions.zsh.zwc" ]]
  [[ -f "$plugins_dir/zsh-autosuggestions/src/start.zsh.zwc" ]]
  [[ -f "$plugins_dir/zsh-autosuggestions/src/strategies/history.zsh.zwc" ]]
  [[ -f "$plugins_dir/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh.zwc" ]]
  [[ -f "$plugins_dir/zsh-syntax-highlighting/highlighters/main/main-highlighter.zsh.zwc" ]]
  dump="$ZDOTDIR/.zcompdump-$ZSH_VERSION"
  [[ ! -e "$ZDOTDIR/.zcompdump-stale" && ! -e "$ZDOTDIR/.zcompdump-stale.zwc" ]]
  [[ -f "$dump" && -f "$dump.zwc" && ! -e "$HOME/.zcompdump-$ZSH_VERSION" ]]
  [[ "$(<"$dump")" == *"_plugincmd"* ]]
  zcompile() {{ exit 99; }}
  FPATH="$HOME/fpath" install_zsh_plugins
) >{str(section / "codex-zsh-plugins/out")!r} 2>{str(section / "codex-zsh-plugins/err")!r}
print -r -- "$?" >{str(section / "codex-zsh-plugins/rc")!r}
'''

    env = dict(
        os.environ,
        PATH=f"{mock_bin}:/usr/bin:/bin",
        FIXTURE_BREWFILE=str(ROOT / "Brewfile"),
        FIXTURE_INSTALLED_CASKS_FILE=str(casks_file),
        FIXTURE_MODEL="Mac Studio",
        FIXTURE_PROFILER_EXIT="0",
        HOMEBREW_BUNDLE_CASK_SKIP="",
    )
    for key in ("HOMEBREW_NO_AUTO_UPDATE", "HOMEBREW_NO_ASK", "HOMEBREW_DEV_CMD_RUN"):
        env.pop(key, None)

    batch = subprocess.run(
        ["zsh", "-dfc", script, "brew-install-batch", str(ROOT)],
        env=env,
        text=True,
        capture_output=True,
        check=True,
    )
    assert batch.stdout == "" and batch.stderr == "", batch

    def read_case(sub: str) -> tuple[int, str, str, list[str]]:
        case_dir = section / sub
        rc = int((case_dir / "rc").read_text(encoding="utf-8").strip())
        out = (case_dir / "out").read_text(encoding="utf-8")
        err = (case_dir / "err").read_text(encoding="utf-8")
        calls_path = case_dir / "calls"
        calls = [
            line
            for line in (calls_path.read_text(encoding="utf-8").splitlines() if calls_path.exists() else [])
            if not line.startswith("list --cask ")
        ]
        return rc, out, err, calls

    clean_rc, _clean_out, clean_err, clean_calls = read_case("clean")
    assert clean_rc == 0, (clean_rc, clean_err)
    assert clean_err == "", clean_err
    assert clean_calls == [
        f"bundle install --file={ROOT / 'Brewfile'} [ skip= no_au= no_ask=1 dev= ]",
        "upgrade --formula [ skip= no_au=1 no_ask=1 dev= ]",
        "linkage --test [ skip= no_au=1 no_ask= dev=1 ]",
    ], clean_calls

    upg_rc, _upg_out, _upg_err, upg_calls = read_case("upgrade-fail")
    assert upg_rc == 1, upg_rc
    assert upg_calls == [
        f"bundle install --file={ROOT / 'Brewfile'} [ skip= no_au= no_ask=1 dev= ]",
        "upgrade --formula [ skip= no_au=1 no_ask=1 dev= ]",
    ], upg_calls

    brk_rc, _brk_out, brk_err, _brk_calls = read_case("broken")
    assert brk_rc == 1, brk_rc
    assert brk_err == (
        "==> Checking libgit2 linkage\n"
        "Broken dependencies:\n"
        "  /opt/homebrew/opt/llhttp/lib/libllhttp.9.4.dylib (llhttp)\n"
    ), brk_err

    zed_miss_rc, _zed_miss_out, zed_miss_err, _ = read_case("zed-missing")
    assert zed_miss_rc == 0, (zed_miss_rc, zed_miss_err)
    assert (section / "zed-missing/skip").read_text(encoding="utf-8") == (
        "Zed.app is not installed; skipped ~/.local/bin/zed\n"
    )
    assert "WARN: Zed.app is not installed; skipped ~/.local/bin/zed" in zed_miss_err, zed_miss_err

    zed_app_rc, zed_app_out, zed_app_err, _ = read_case("zed-app")
    assert zed_app_rc == 0 and zed_app_err == "", (zed_app_rc, zed_app_out, zed_app_err)
    assert "Zed 0.app\n" in zed_app_out, zed_app_out
    assert not (section / "zed-app/skip").exists()

    zed_stale_rc, zed_stale_out, zed_stale_err, _ = read_case("zed-brew-stale")
    assert zed_stale_rc == 0 and zed_stale_err == "", (zed_stale_rc, zed_stale_out, zed_stale_err)
    assert "Zed 0.brew\n" in zed_stale_out, zed_stale_out

    zed_custom_rc, zed_custom_out, zed_custom_err, _ = read_case("zed-brew-custom")
    assert zed_custom_rc == 0 and zed_custom_err == "", (zed_custom_rc, zed_custom_out, zed_custom_err)
    assert "Zed 0.brew\n" in zed_custom_out, zed_custom_out

    svc_rc, svc_out, svc_err, _ = read_case("services")
    assert svc_rc == 0, (svc_rc, svc_out, svc_err)
    assert svc_out.splitlines()[-3:] == [
        "prior-skip",
        "Could not open LockIME.",
        "AeroSpace is not ready; SketchyBar was not restarted.",
    ], svc_out
    assert "One or more required services failed postflight checks." in svc_err, svc_err

    cz_rc, cz_out, cz_err, _ = read_case("codex-zsh-plugins")
    assert cz_rc == 0 and cz_err == "", (cz_rc, cz_out, cz_err)
    assert "codex 0.fixture\n" in cz_out, cz_out
    assert (section / "codex-zsh-plugins/codex-calls").read_text(encoding="utf-8").splitlines() == [
        "--version",
        "--version",
    ]
    plugins_base = section / "codex-zsh-plugins/xdg/zsh/plugins"
    expected_checkouts = [
        f"https://github.com/zsh-users/zsh-completions.git -> {plugins_base / 'zsh-completions'}",
        f"https://github.com/Aloxaf/fzf-tab.git -> {plugins_base / 'fzf-tab'}",
        f"https://github.com/zsh-users/zsh-autosuggestions.git -> {plugins_base / 'zsh-autosuggestions'}",
        f"https://github.com/zsh-users/zsh-syntax-highlighting.git -> {plugins_base / 'zsh-syntax-highlighting'}",
    ]
    assert (section / "codex-zsh-plugins/plugin-checkouts").read_text(
        encoding="utf-8"
    ).splitlines() == expected_checkouts * 2


def check_hardened_helpers(work: Path, mock_bin: Path) -> None:
    section = work / "hardened"
    section.mkdir()
    script = '''
set -euo pipefail
work="$2"

# 1. kill_process_trees signals deepest children before root PIDs without duplicating roots.
(
  source "$1/lib/process_tree.zsh"
  pid_dir="$work/ptree"
  mkdir -p "$pid_dir"
  (
    sleep 30 &
    print -r -- "$!" >"$pid_dir/child"
    wait
  ) &
  root_pid="$!"
  for _ in {1..40}; do
    [[ -s "$pid_dir/child" ]] && break
    sleep 0.05
  done
  child_pid="$(<"$pid_dir/child")"
  [[ -n "$child_pid" ]]
  kill_order=()
  kill() {
    kill_order+=("$1")
    builtin kill "$@"
  }
  kill_process_trees "$root_pid" "$root_pid"
  unset -f kill
  [[ "${kill_order[*]}" == "$child_pid $root_pid" ]]
  ! builtin kill -0 "$child_pid" 2>/dev/null
  ! builtin kill -0 "$root_pid" 2>/dev/null
)

# 2. cleanup_sudo reaps SUDO_KEEPALIVE_PID + child sleep, guards re-entrancy, and run_parallel_installers sets TMPDIR.
(
  source "$1/setup.sh"
  keepalive_dir="$work/keepalive"
  mkdir -p "$keepalive_dir"
  (
    sleep 30 &
    print -r -- "$!" >"$keepalive_dir/sleep"
    wait
  ) &
  SUDO_KEEPALIVE_PID="$!"
  for _ in {1..40}; do
    [[ -s "$keepalive_dir/sleep" ]] && break
    sleep 0.05
  done
  sleep_pid="$(<"$keepalive_dir/sleep")"
  INSTALLER_WORK_DIR="$keepalive_dir/work"
  mkdir -p "$INSTALLER_WORK_DIR"
  cleanup_sudo
  (( CLEANED_UP == 1 ))
  ! builtin kill -0 "$sleep_pid" 2>/dev/null
  ! builtin kill -0 "$SUDO_KEEPALIVE_PID" 2>/dev/null 2>&1 || [[ -z "$SUDO_KEEPALIVE_PID" ]]
  [[ ! -e "$keepalive_dir/work" ]]
  kill_process_trees() { exit 97; }
  cleanup_sudo
)

(
  source "$1/setup.sh"
  export HOME="$work/parallel-home"
  for step in install_claude_cli install_codex_cli install_agy_cli install_zsh_plugins \
    install_kitty install_zed_cli install_sketchybar_assets install_tmux_plugins install_yazi_flavor; do
    functions[$step]='[[ "$TMPDIR" == "$INSTALLER_WORK_DIR" ]]'
  done
  run_parallel_installers >/dev/null
)

# 3. install_kitty offline fallback skip and ln -sfn directory-symlink safety.
(
  source "$1/setup.sh"
  export HOME="$work/kitty-home"
  kitty_app="$work/kitty.app"
  mkdir -p "$kitty_app/Contents/MacOS" "$HOME/.local/bin" "$work/existing-dir"
  printf '#!/bin/sh\nprintf "kitty 0.41.0 created by Kovid Goyal\\n"\n' >"$kitty_app/Contents/MacOS/kitty"
  printf '#!/bin/sh\nexit 0\n' >"$kitty_app/Contents/MacOS/kitten"
  chmod +x "$kitty_app/Contents/MacOS/kitty" "$kitty_app/Contents/MacOS/kitten"
  ln -s "$work/existing-dir" "$HOME/.local/bin/kitty"
  curl() {
    [[ "$*" == *current-version.txt* ]] && return 22
    exit 96
  }
  SKIP_LOG_FILE="$work/kitty.skip"
  install_kitty "$kitty_app" >/dev/null 2>&1
  [[ "$(<"$work/kitty.skip")" == "Could not check the latest kitty release; keeping kitty 0.41.0." ]]
  [[ -L "$HOME/.local/bin/kitty" && "$(readlink "$HOME/.local/bin/kitty")" == "$kitty_app/Contents/MacOS/kitty" ]]
  [[ ! -e "$work/existing-dir/kitty" ]]
)

# 4. install_sketchybar_assets stamps commit + Lua _VERSION and rejects empty commit.
(
  source "$1/setup.sh"
  export HOME="$work/sbar-home"
  install_sketchybar_helpers() { :; }
  mock_lua_ver="Lua 5.5"
  mock_remote_head=""
  clone_count=0
  lua() { print -rn -- "$mock_lua_ver"; }
  git() {
    if [[ "$1" == ls-remote ]]; then
      [[ -n "$mock_remote_head" ]] && printf "%s\tHEAD\n" "$mock_remote_head"
      return 0
    elif [[ "$1" == clone ]]; then
      clone_count=$(( clone_count + 1 ))
      mkdir -p "${@: -1}"
      return 0
    elif [[ "$1" == -C && "$3" == rev-parse ]]; then
      printf "%s\n" "$mock_remote_head"
      return 0
    fi
    exit 95
  }
  make() {
    mkdir -p "$HOME/.local/share/sketchybar_lua"
    : >"$HOME/.local/share/sketchybar_lua/sketchybar.so"
  }
  if install_sketchybar_assets >/dev/null 2>&1; then
    exit 94
  fi
  mock_remote_head="0123456789abcdef0123456789abcdef01234567"
  install_sketchybar_assets >/dev/null
  (( clone_count == 1 ))
  [[ "$(<"$HOME/.local/share/sketchybar_lua/.dotfiles-ref")" == "$mock_remote_head Lua 5.5" ]]
  install_sketchybar_assets >/dev/null
  (( clone_count == 1 ))
  mock_lua_ver="Lua 5.6"
  install_sketchybar_assets >/dev/null
  (( clone_count == 2 ))
  [[ "$(<"$HOME/.local/share/sketchybar_lua/.dotfiles-ref")" == "$mock_remote_head Lua 5.6" ]]
)

# 5. AeroSpace version mismatch deferral, restart before strict validation, and hung server detection.
(
  source "$1/setup.sh"
  DOTFILES_DIR="$1"
  process_running() { return 0; }
  mock_client="0.21.3 abc"
  mock_server="0.21.2 def"
  list_ok=0
  aero_events=()
  aerospace() {
    case "$1" in
      --version)
        printf "aerospace CLI client version: %s\nAeroSpace.app server version: %s\n" "$mock_client" "$mock_server"
        ;;
      list-workspaces)
        (( list_ok ))
        ;;
      config)
        printf "%s\n" "$DOTFILES_DIR/home/.config/aerospace/aerospace.toml"
        ;;
      reload-config)
        aero_events+=("reload:$*")
        ;;
      *)
        exit 93
        ;;
    esac
  }
  preflight_out="$(preflight_aerospace_config)"
  [[ "$preflight_out" == *"Deferring AeroSpace validation until the upgraded server restarts"* ]]
  if preflight_aerospace_config --no-defer >/dev/null 2>"$work/aero-mismatch.err"; then
    exit 90
  fi
  [[ "$(<"$work/aero-mismatch.err")" == *"does not match running server"* ]]

  relaunch_updates_server=0
  osascript() {
    aero_events+=("quit")
    if (( relaunch_updates_server )); then
      mock_server="$mock_client"
    fi
    list_ok=1
  }
  wait_for_process_exit() { aero_events+=("wait-exit"); }
  open() { aero_events+=("open"); }
  wait_for_aerospace() { aero_events+=("wait-ready"); }
  SKIP_LOG_FILE="$work/aero-postlaunch.skip"
  if restart_aerospace >/dev/null 2>&1; then
    exit 89
  fi
  [[ "$(<"$work/aero-postlaunch.skip")" == "AeroSpace configuration did not pass strict validation after launch." ]]
  SKIP_LOG_FILE=""

  aero_events=()
  list_ok=0
  relaunch_updates_server=1
  restart_aerospace >/dev/null
  [[ "${aero_events[*]}" == "quit wait-exit open wait-ready reload:reload-config --dry-run --warnings-as-errors --no-gui" ]]

  aero_events=()
  restart_aerospace >/dev/null
  [[ "${aero_events[*]}" == "reload:reload-config --dry-run --warnings-as-errors --no-gui reload:reload-config --no-gui" ]]

  mock_server="Unknown. The server is not responding"
  list_ok=0
  if preflight_aerospace_config >/dev/null 2>"$work/aero-hung.err"; then
    exit 92
  fi
  [[ "$(<"$work/aero-hung.err")" == *"AeroSpace is running, but its CLI is not responding."* ]]
)

# 5b. reload_kitty signals only a running kitty and never aborts setup.
(
  source "$1/setup.sh"
  kitty_running=0
  kitty_calls=()
  pkill_status=0
  process_running() { [[ "$1" == kitty ]] && (( kitty_running )); }
  pkill() { kitty_calls+=("$*"); return "$pkill_status"; }
  reload_kitty >/dev/null
  (( ${#kitty_calls[@]} == 0 ))
  kitty_running=1
  reload_kitty >/dev/null
  [[ "${kitty_calls[*]}" == "-USR1 -a -x kitty" ]]
  (( ${#SKIPPED[@]} == 0 ))
  pkill_status=1
  reload_kitty >/dev/null 2>&1
  [[ "${SKIPPED[*]}" == "Could not reload kitty; restart it manually." ]]
)

# 6. setup_system_preferences conditional killall, mocked activateSettings, UI defaults, pmset, and conditional nvram/sudo.
(
  source "$1/setup.sh"
  state_dir="$work/prefs"
  mkdir -p "$state_dir"
  mock_activate="$state_dir/activateSettings"
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"%s/activate-calls"\n' "$state_dir" >"$mock_activate"
  chmod +x "$mock_activate"
  printf "dock-v1\n" >"$state_dir/com.apple.dock"
  printf "finder-v1\n" >"$state_dir/com.apple.finder"
  printf "0\n" >"$state_dir/tsm"
  nvram_val=$'StartupMute\t%01'
  pmset_output=$'Battery Power:\n Sleep On Power Button 1\n displaysleep         2\n sleep                1\nAC Power:   \n Sleep On Power Button 1\n displaysleep         0\n disksleep            10\n networkoversleep     0\n sleep                0\nUPS Power:\n sleep                1'
  pmset_exit=0
  sudo_status=0
  mutate_domains=0
  killed=()
  sudo_calls=()
  osascript() { :; }
  nvram() {
    if [[ "$*" == "StartupMute" ]]; then
      [[ -n "$nvram_val" ]] || return 1
      printf "%s\n" "$nvram_val"
      return 0
    fi
    exit 91
  }
  pmset() {
    [[ "$*" == "-g custom" ]] || exit 91
    (( pmset_exit == 0 )) || return "$pmset_exit"
    printf "%s\n" "$pmset_output"
  }
  sudo() {
    sudo_calls+=("$*")
    return "$sudo_status"
  }
  ensure_sudo() {
    CAN_SUDO=1
    sudo_calls+=("ensure_sudo")
  }
  defaults() {
    if [[ "$1" == export ]]; then
      cat "$state_dir/$2"
    elif [[ "$1" == read && "$2" == NSGlobalDomain && "$3" == TSMLanguageIndicatorEnabled ]]; then
      cat "$state_dir/tsm"
    else
      if [[ "$1" == write || "$2" == write ]]; then
        print -r -- "$*" >>"$state_dir/defaults-writes"
      fi
      if (( mutate_domains )); then
        if [[ "$1" == write && "$2" == com.apple.dock ]]; then
          printf "dock-v2\n" >"$state_dir/com.apple.dock"
        elif [[ "$1" == write && "$2" == com.apple.finder ]]; then
          printf "finder-v2\n" >"$state_dir/com.apple.finder"
        elif [[ "$1" == write && "$2" == NSGlobalDomain && "$3" == TSMLanguageIndicatorEnabled ]]; then
          printf "false\n" >"$state_dir/tsm"
        fi
      fi
    fi
  }
  killall() {
    killed+=("$1")
  }

  ! needs_startup_mute
  ! needs_ac_sleep_disabled
  : >"$state_dir/defaults-writes"
  setup_system_preferences "$mock_activate" >/dev/null
  (( ${#killed[@]} == 0 && ${#sudo_calls[@]} == 0 ))
  [[ "$(<"$state_dir/activate-calls")" == "-u" ]]

  defaults_log="$(<"$state_dir/defaults-writes")"
  for expected_write in \
    "write NSGlobalDomain NSGlassTintAmount -float 1" \
    "write NSGlobalDomain NSAutomaticWindowAnimationsEnabled -bool false" \
    "write NSGlobalDomain NSWindowResizeTime -float 0.001" \
    "write NSGlobalDomain QLPanelAnimationDuration -float 0" \
    "write com.apple.finder DisableAllAnimations -bool true" \
    "write com.apple.dock autohide-time-modifier -float 0" \
    "write com.apple.dock launchanim -bool false" \
    "write com.apple.dock mineffect -string scale"; do
    [[ $'\n'"$defaults_log"$'\n' == *$'\n'"$expected_write"$'\n'* ]]
  done
  for forbidden_key in \
    "NSScrollAnimationEnabled" \
    "expose-animation-duration" \
    "com.apple.universalaccess" \
    "com.apple.Accessibility"; do
    [[ "$defaults_log" != *"$forbidden_key"* ]]
  done

  fallback_out="$(setup_system_preferences "$state_dir/missing-activateSettings")"
  [[ "$fallback_out" == *"Key repeat defaults take effect after the next login."* ]]

  # AC sleep=1 alone triggers ensure_sudo and pmset -c sleep 0 without nvram.
  pmset_output=$'Battery Power:\n sleep                0\nAC Power:\n displaysleep         0\n sleep                1'
  needs_ac_sleep_disabled
  CAN_SUDO=0
  SUDO_CHECKED=0
  sudo_calls=()
  setup_system_preferences "$mock_activate" >/dev/null
  [[ "${sudo_calls[*]}" == "ensure_sudo pmset -c sleep 0" ]]

  # pmset failure or missing sleep key falls back to enabling AC sleep block; sudo failure logs skip.
  pmset_exit=1
  needs_ac_sleep_disabled
  pmset_exit=0
  pmset_output=$'AC Power:\n displaysleep         0'
  needs_ac_sleep_disabled
  CAN_SUDO=0
  SUDO_CHECKED=0
  SKIPPED=()
  sudo_calls=()
  sudo_status=1
  setup_system_preferences "$mock_activate" >/dev/null 2>&1
  [[ "${SKIPPED[*]}" == "Could not disable automatic sleep on AC power." ]]
  sudo_status=0

  # Both StartupMute and AC sleep missing request sudo once and apply both.
  mutate_domains=1
  nvram_val=""
  pmset_output=$'AC Power:\n sleep                1'
  needs_startup_mute
  needs_ac_sleep_disabled
  CAN_SUDO=0
  SUDO_CHECKED=0
  SKIPPED=()
  sudo_calls=()
  setup_system_preferences "$mock_activate" >/dev/null
  [[ "${killed[*]}" == "Dock Finder TextInputMenuAgent" ]]
  [[ "${sudo_calls[*]}" == "ensure_sudo nvram StartupMute=%01 pmset -c sleep 0" ]]

  # main pre-authenticates sudo when only AC sleep needs updating, and runs
  # setup_spotlight_exclusions after link_dotfiles unless --skip-system-defaults.
  nvram_val=$'StartupMute\t%01'
  pmset_output=$'AC Power:\n sleep                1'
  main_events=()
  preflight_setup() { main_events+=("preflight"); }
  accept_xcode_license() { main_events+=("xcode"); }
  setup_system_preferences() { main_events+=("prefs"); }
  setup_accessibility_display() { main_events+=("ax"); }
  install_homebrew() { main_events+=("homebrew"); }
  install_brew_packages() { main_events+=("brew"); }
  link_dotfiles() { main_events+=("link"); }
  setup_spotlight_exclusions() { main_events+=("spotlight"); }
  run_parallel_installers() { main_events+=("installers"); }
  reload_kitty() { main_events+=("kitty"); }
  restart_services() { main_events+=("services"); }
  print_summary() { :; }
  CAN_SUDO=0
  SUDO_CHECKED=0
  sudo_calls=()
  APPLY_SYSTEM_DEFAULTS=1
  main --skip-system-defaults >/dev/null
  (( ${#sudo_calls[@]} == 0 ))
  [[ "${main_events[*]}" == "preflight xcode homebrew brew link installers kitty services" ]]
  main_events=()
  APPLY_SYSTEM_DEFAULTS=1
  main >/dev/null
  [[ "${sudo_calls[*]}" == "ensure_sudo" ]]
  [[ "${main_events[*]}" == "preflight xcode prefs ax homebrew brew link spotlight installers kitty services" ]]
)

# 7. setup_spotlight_exclusions idempotent CoreServices RPCs, symlink/NFD canonicalization, and graceful skip.
(
  source "$1/setup.sh"
  spot_dir="$work/spotlight-caf\u00e9"
  mkdir -p "$spot_dir/real-ws" "$spot_dir/home/.claude" "$spot_dir/home/.codex"
  ln -s "$spot_dir/real-ws" "$spot_dir/home/workspace"
  export HOME="$spot_dir/home"

  cat >"$spot_dir/mock_cs.c" <<'C'
#include <CoreFoundation/CoreFoundation.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

CFArrayRef _MDCopyExclusionList(void) {
  const char *mode = getenv("MOCK_MD_COPY_MODE");
  if (mode && strcmp(mode, "null") == 0) {
    return NULL;
  }
  if (mode && strcmp(mode, "badtype") == 0) {
    return (CFArrayRef)CFStringCreateWithCString(NULL, "not-an-array", kCFStringEncodingUTF8);
  }
  const char *db = getenv("MOCK_MD_DB");
  CFMutableArrayRef arr = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
  if (!db) {
    return arr;
  }
  FILE *fp = fopen(db, "r");
  if (!fp) {
    return arr;
  }
  char line[4096];
  while (fgets(line, sizeof(line), fp)) {
    size_t len = strlen(line);
    while (len > 0 && (line[len - 1] == '\\n' || line[len - 1] == '\\r')) {
      line[--len] = '\\0';
    }
    if (len == 0) {
      continue;
    }
    CFStringRef s = CFStringCreateWithCString(NULL, line, kCFStringEncodingUTF8);
    if (s) {
      CFArrayAppendValue(arr, s);
      CFRelease(s);
    }
  }
  fclose(fp);
  return arr;
}

int _MDSetExclusion(CFStringRef path, Boolean exclude) {
  const char *rc_env = getenv("MOCK_MD_SET_RC");
  if (rc_env && atoi(rc_env) != 0) {
    return atoi(rc_env);
  }
  char buf[4096];
  if (!path || !CFStringGetCString(path, buf, sizeof(buf), kCFStringEncodingUTF8)) {
    return -1;
  }
  const char *calls = getenv("MOCK_MD_CALLS");
  if (calls) {
    FILE *cf = fopen(calls, "a");
    if (cf) {
      fprintf(cf, "%d:%s\\n", (int)exclude, buf);
      fclose(cf);
    }
  }
  const char *db = getenv("MOCK_MD_DB");
  if (db && exclude) {
    FILE *df = fopen(db, "a");
    if (df) {
      fprintf(df, "%s\\n", buf);
      fclose(df);
    }
  }
  return 0;
}
C
  cat >"$spot_dir/empty_cs.c" <<'C'
int placeholder_symbol(void) { return 0; }
C
  cc -std=c99 -Wall -Wextra -Werror -dynamiclib -framework CoreFoundation \
    "$spot_dir/mock_cs.c" -o "$spot_dir/mock_cs.dylib"
  cc -std=c99 -Wall -Wextra -Werror -dynamiclib \
    "$spot_dir/empty_cs.c" -o "$spot_dir/empty_cs.dylib"

  export MOCK_MD_DB="$spot_dir/exclusions.txt"
  export MOCK_MD_CALLS="$spot_dir/calls.txt"
  printf "%s\\n" "${work:A}/spotlight-cafe\u0301/home/.claude" >"$MOCK_MD_DB"
  : >"$MOCK_MD_CALLS"
  SKIPPED=()

  # Existing NFD .claude matches NFC disk path; symlinked workspace resolves to real-ws; absent .gemini is omitted.
  setup_spotlight_exclusions "$spot_dir/mock_cs.dylib" >/dev/null
  (( ${#SKIPPED[@]} == 0 ))
  [[ "$(<"$MOCK_MD_CALLS")" == $'1:'"${spot_dir:A}/real-ws"$'\\n1:'"${HOME:A}/.codex" ]]

  # Second run is a pure read-only no-op even when mds returns all paths in NFD.
  python3 -c 'import pathlib, sys, unicodedata; p = pathlib.Path(sys.argv[1]); p.write_text(unicodedata.normalize("NFD", p.read_text(encoding="utf-8")), encoding="utf-8")' "$MOCK_MD_DB"
  : >"$MOCK_MD_CALLS"
  setup_spotlight_exclusions "$spot_dir/mock_cs.dylib" >/dev/null
  (( ${#SKIPPED[@]} == 0 ))
  [[ ! -s "$MOCK_MD_CALLS" ]]

  # NULL list from _MDCopyExclusionList still adds targets when _MDSetExclusion succeeds.
  mkdir -p "$HOME/.gemini"
  MOCK_MD_COPY_MODE=null setup_spotlight_exclusions "$spot_dir/mock_cs.dylib" >/dev/null
  (( ${#SKIPPED[@]} == 0 ))
  grep -Fq "1:${HOME:A}/.gemini" "$MOCK_MD_CALLS"

  # Non-zero _MDSetExclusion, bad CFType, missing private symbols, and missing python3 all skip cleanly.
  SKIPPED=()
  rm -f "$MOCK_MD_DB"
  MOCK_MD_SET_RC=4 setup_spotlight_exclusions "$spot_dir/mock_cs.dylib" >/dev/null 2>&1
  [[ "${SKIPPED[*]}" == "Could not configure Spotlight Search Privacy exclusions; add them in System Settings > Spotlight." ]]

  SKIPPED=()
  MOCK_MD_COPY_MODE=badtype setup_spotlight_exclusions "$spot_dir/mock_cs.dylib" >/dev/null 2>&1
  [[ "${SKIPPED[*]}" == "Could not configure Spotlight Search Privacy exclusions; add them in System Settings > Spotlight." ]]

  SKIPPED=()
  setup_spotlight_exclusions "$spot_dir/empty_cs.dylib" >/dev/null 2>&1
  [[ "${SKIPPED[*]}" == "Could not configure Spotlight Search Privacy exclusions; add them in System Settings > Spotlight." ]]

  SKIPPED=()
  saved_have="${functions[have]}"
  have() { [[ "$1" != python3 ]] && command -v "$1" >/dev/null 2>&1; }
  setup_spotlight_exclusions "$spot_dir/mock_cs.dylib" >/dev/null 2>&1
  functions[have]="$saved_have"
  [[ "${SKIPPED[*]}" == "python3 is unavailable; add Spotlight exclusions in System Settings > Spotlight." ]]
)

# 8. setup_accessibility_display HIServices setters, cross-process TCC verification, idempotency, and skip.
(
  source "$1/setup.sh"
  ax_dir="$work/ax-display"
  mkdir -p "$ax_dir"

  cat >"$ax_dir/mock_ax.c" <<'C'
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef unsigned char Boolean;
static int in_proc_motion = -1;
static int in_proc_transp = -1;

static void read_persisted(int *motion, int *transp) {
  *motion = 0;
  *transp = 0;
  const char *state = getenv("MOCK_AX_STATE");
  if (!state) {
    return;
  }
  FILE *fp = fopen(state, "r");
  if (!fp) {
    return;
  }
  if (fscanf(fp, "%d %d", motion, transp) != 2) {
    *motion = 0;
    *transp = 0;
  }
  fclose(fp);
}

static void write_persisted(int motion, int transp) {
  const char *state = getenv("MOCK_AX_STATE");
  if (!state) {
    return;
  }
  FILE *fp = fopen(state, "w");
  if (fp) {
    fprintf(fp, "%d %d\\n", motion, transp);
    fclose(fp);
  }
}

static void log_call(const char *name, int val) {
  const char *calls = getenv("MOCK_AX_CALLS");
  if (!calls) {
    return;
  }
  FILE *fp = fopen(calls, "a");
  if (fp) {
    fprintf(fp, "%s:%d\\n", name, val);
    fclose(fp);
  }
}

Boolean _AXInterfaceGetReduceMotionEnabled(void) {
  if (in_proc_motion != -1) {
    return (Boolean)in_proc_motion;
  }
  int m = 0, t = 0;
  read_persisted(&m, &t);
  return (Boolean)(m != 0);
}

Boolean _AXInterfaceGetReduceTransparencyEnabled(void) {
  if (in_proc_transp != -1) {
    return (Boolean)in_proc_transp;
  }
  int m = 0, t = 0;
  read_persisted(&m, &t);
  return (Boolean)(t != 0);
}

void _AXInterfaceSetReduceMotionEnabled(Boolean enabled) {
  int val = enabled ? 1 : 0;
  log_call("motion", val);
  in_proc_motion = val;
  const char *reject = getenv("MOCK_AX_REJECT_WRITE");
  if (reject && strcmp(reject, "1") == 0) {
    return;
  }
  int m = 0, t = 0;
  read_persisted(&m, &t);
  write_persisted(val, t);
}

void _AXInterfaceSetReduceTransparencyEnabled(Boolean enabled) {
  int val = enabled ? 1 : 0;
  log_call("transp", val);
  in_proc_transp = val;
  const char *reject = getenv("MOCK_AX_REJECT_WRITE");
  if (reject && strcmp(reject, "1") == 0) {
    return;
  }
  int m = 0, t = 0;
  read_persisted(&m, &t);
  write_persisted(m, val);
}
C
  cat >"$ax_dir/empty_ax.c" <<'C'
int placeholder_ax(void) { return 0; }
C
  cc -std=c99 -Wall -Wextra -Werror -dynamiclib \
    "$ax_dir/mock_ax.c" -o "$ax_dir/mock_ax.dylib"
  cc -std=c99 -Wall -Wextra -Werror -dynamiclib \
    "$ax_dir/empty_ax.c" -o "$ax_dir/empty_ax.dylib"

  export MOCK_AX_STATE="$ax_dir/state.txt"
  export MOCK_AX_CALLS="$ax_dir/calls.txt"

  # 1. Simulated TCC rejection: in-process cache flips to 1, but fresh child readback catches unpersisted state.
  printf "0 0\\n" >"$MOCK_AX_STATE"
  : >"$MOCK_AX_CALLS"
  SKIPPED=()
  MOCK_AX_REJECT_WRITE=1 setup_accessibility_display "$ax_dir/mock_ax.dylib" >/dev/null 2>&1
  [[ "$(<"$MOCK_AX_CALLS")" == $'motion:1\\ntransp:1' ]]
  [[ "${SKIPPED[*]}" == "Could not enable Reduce motion and Reduce transparency; grant Full Disk Access to your terminal or set them in System Settings > Accessibility > Display." ]]

  # 2. Partial state (motion already 1, transp 0) with FDA permitted: only transp is written and verified.
  printf "1 0\\n" >"$MOCK_AX_STATE"
  : >"$MOCK_AX_CALLS"
  SKIPPED=()
  setup_accessibility_display "$ax_dir/mock_ax.dylib" >/dev/null
  (( ${#SKIPPED[@]} == 0 ))
  [[ "$(<"$MOCK_AX_CALLS")" == "transp:1" ]]
  [[ "$(<"$MOCK_AX_STATE")" == "1 1" ]]

  # 3. Both already enabled: pure read-only no-op.
  : >"$MOCK_AX_CALLS"
  SKIPPED=()
  setup_accessibility_display "$ax_dir/mock_ax.dylib" >/dev/null
  (( ${#SKIPPED[@]} == 0 ))
  [[ ! -s "$MOCK_AX_CALLS" ]]

  # 4. Missing symbols and missing python3 both skip cleanly.
  SKIPPED=()
  setup_accessibility_display "$ax_dir/empty_ax.dylib" >/dev/null 2>&1
  [[ "${SKIPPED[*]}" == "Could not enable Reduce motion and Reduce transparency; grant Full Disk Access to your terminal or set them in System Settings > Accessibility > Display." ]]

  SKIPPED=()
  saved_have="${functions[have]}"
  have() { [[ "$1" != python3 ]] && command -v "$1" >/dev/null 2>&1; }
  setup_accessibility_display "$ax_dir/mock_ax.dylib" >/dev/null 2>&1
  functions[have]="$saved_have"
  [[ "${SKIPPED[*]}" == "python3 is unavailable; enable Reduce motion and Reduce transparency in System Settings > Accessibility > Display." ]]
)
'''
    res = subprocess.run(
        ["zsh", "-dfc", script, "hardened-helpers", str(ROOT), str(section)],
        env=dict(os.environ, PATH=f"{mock_bin}:/usr/bin:/bin"),
        text=True,
        capture_output=True,
    )
    assert res.returncode == 0, (res.returncode, res.stdout, res.stderr)


def check_tap_case(
    work: Path,
    mock_bin: Path,
    idx: int,
    name: str,
    content: str,
    should_pass: bool,
    expected_lines: list[str],
    expected_err: str,
) -> None:
    fixture_brewfile = work / f"tap-case-{idx}.Brewfile"
    fixture_brewfile.write_text(content, encoding="utf-8")
    taps_script = '''
set -euo pipefail
source "$1/lib/brew_bundle.zsh"
taps="$(brew_bundle_taps "$2")"
print -r -- "$taps"
'''
    tap_res = subprocess.run(
        ["zsh", "-dfc", taps_script, "brew-fixture", str(ROOT), str(fixture_brewfile)],
        env=dict(os.environ, PATH=f"{mock_bin}:/usr/bin:/bin"),
        text=True,
        capture_output=True,
    )
    assert (tap_res.returncode == 0) == should_pass, (name, tap_res)
    if should_pass:
        assert tap_res.stdout.splitlines() == expected_lines, (name, tap_res)
        assert tap_res.stderr == "", (name, tap_res)
    else:
        assert tap_res.stdout == "", (name, tap_res)
        assert expected_err in tap_res.stderr, (name, tap_res)


def check_preflight_brew_taps(work: Path, mock_bin: Path) -> None:
    # Verify preflight_brew_taps resolves user/repo, user/homebrew-repo, and
    # uppercase owner/repo checkouts directly without spawning brew.
    section = work / "preflight-taps"
    tap_dotfiles = section / "tap-dotfiles"
    tap_dotfiles.mkdir(parents=True)
    (tap_dotfiles / "Brewfile").write_text(
        'tap "alice/tools"\n'
        'tap "bob/homebrew-utils"\n'
        'tap "UpperOrg/Homebrew-MixedCase"\n',
        encoding="utf-8",
    )
    taps_root = section / "Taps"
    git_env = dict(os.environ, GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1")
    for rel_dir, origin_url in (
        ("alice/homebrew-tools", "https://github.com/alice/homebrew-tools.git"),
        ("bob/homebrew-utils", "https://github.com/bob/homebrew-utils.git"),
        ("upperorg/homebrew-mixedcase", "https://github.com/upperorg/homebrew-mixedcase.git"),
    ):
        checkout = taps_root / rel_dir
        checkout.mkdir(parents=True)
        subprocess.run(["git", "-C", str(checkout), "init", "-q"], env=git_env, check=True)
        with (checkout / ".git/config").open("a", encoding="utf-8") as cfg:
            cfg.write(f'[remote "origin"]\n\turl = {origin_url}\n')

    brew_calls = section / "brew-calls"
    brew_calls.write_text("", encoding="utf-8")
    mixed_cfg = taps_root / "upperorg/homebrew-mixedcase/.git/config"
    bad_cfg = section / "bad-mixedcase-config"
    bad_cfg.write_text(
        mixed_cfg.read_text(encoding="utf-8").replace(
            "https://github.com/upperorg/homebrew-mixedcase.git",
            "https://github.com/wrong/repo.git",
        ),
        encoding="utf-8",
    )

    preflight_taps_script = f'''
source "$1/setup.sh"
brew() {{ exit 96; }}
DOTFILES_DIR="$2"
set +e

(
  set -euo pipefail
  preflight_brew_taps "$3"
) >{str(section / "ok.out")!r} 2>{str(section / "ok.err")!r}
print -r -- "$?" >{str(section / "ok.rc")!r}

cp {str(bad_cfg)!r} {str(mixed_cfg)!r}
(
  set -euo pipefail
  preflight_brew_taps "$3"
) >{str(section / "bad.out")!r} 2>{str(section / "bad.err")!r}
print -r -- "$?" >{str(section / "bad.rc")!r}
'''
    preflight_env = dict(
        git_env,
        PATH=f"{mock_bin}:/usr/bin:/bin",
        FIXTURE_BREW_CALLS=str(brew_calls),
    )
    batch = subprocess.run(
        [
            "zsh",
            "-dfc",
            preflight_taps_script,
            "brew-fixture",
            str(ROOT),
            str(tap_dotfiles),
            str(taps_root),
        ],
        env=preflight_env,
        text=True,
        capture_output=True,
        check=True,
    )
    assert batch.stdout == "" and batch.stderr == "", batch
    assert int((section / "ok.rc").read_text(encoding="utf-8").strip()) == 0, (
        (section / "ok.err").read_text(encoding="utf-8")
    )
    assert int((section / "bad.rc").read_text(encoding="utf-8").strip()) == 1
    bad_err = (section / "bad.err").read_text(encoding="utf-8")
    assert "Unexpected origin for Git checkout UpperOrg/homebrew-MixedCase" in bad_err, bad_err
    assert brew_calls.read_text(encoding="utf-8") == "", brew_calls.read_text(encoding="utf-8")


with tempfile.TemporaryDirectory(prefix="dotfiles-brew-spec-") as directory:
    work = Path(directory)
    mock_bin = work / "bin"
    mock_bin.mkdir()
    apps = work / "Applications"
    (apps / "Zed.app").mkdir(parents=True)
    (apps / "Mos.app").mkdir(parents=True)
    (apps / "OrbStack.app").mkdir(parents=True)
    empty_apps = work / "EmptyApplications"
    empty_apps.mkdir()

    write_executable(
        mock_bin / "brew",
        """#!/bin/zsh
if [[ -n "${FIXTURE_BREW_CALLS:-}" ]]; then
  print -r -- "$* [ skip=${HOMEBREW_BUNDLE_CASK_SKIP:-} no_au=${HOMEBREW_NO_AUTO_UPDATE:-} no_ask=${HOMEBREW_NO_ASK:-} dev=${HOMEBREW_DEV_CMD_RUN:-} ]" >>"$FIXTURE_BREW_CALLS"
fi
if [[ "$*" == 'list --cask' ]]; then
  [[ -n "${FIXTURE_LIST_CALLS:-}" ]] && print x >>"$FIXTURE_LIST_CALLS"
  if [[ -n "${FIXTURE_INSTALLED_CASKS_FILE:-}" ]]; then
    cat "$FIXTURE_INSTALLED_CASKS_FILE"
  else
    print -rn -- "${FIXTURE_INSTALLED_CASKS:-}"
  fi
  exit "${FIXTURE_LIST_EXIT:-0}"
fi
if [[ "$*" == "bundle install --file=$FIXTURE_BREWFILE" ]]; then
  [[ "${HOMEBREW_NO_ASK:-}" == 1 ]] || exit 94
  exit "${FIXTURE_BUNDLE_INSTALL_EXIT:-0}"
fi
if [[ "$*" == 'upgrade --formula' ]]; then
  [[ "${HOMEBREW_NO_AUTO_UPDATE:-}" == 1 && "${HOMEBREW_NO_ASK:-}" == 1 ]] || exit 94
  exit "${FIXTURE_UPGRADE_EXIT:-0}"
fi
if [[ "$*" == 'linkage --test' ]]; then
  [[ "${HOMEBREW_NO_AUTO_UPDATE:-}" == 1 && "${HOMEBREW_DEV_CMD_RUN:-}" == 1 ]] || exit 95
  read -r unexpected && exit 92
  [[ -n "${FIXTURE_OUTPUT_FILE:-}" ]] && cat "$FIXTURE_OUTPUT_FILE"
  [[ -n "${FIXTURE_ERROR_FILE:-}" ]] && cat "$FIXTURE_ERROR_FILE" >&2
  exit "${FIXTURE_EXIT:-0}"
fi
[[ "$*" == 'bundle cleanup --file=fixture.Brewfile --formula --cask --tap' ]] || exit 91
read -r unexpected && exit 92
[[ -n "${FIXTURE_OUTPUT_FILE:-}" ]] && cat "$FIXTURE_OUTPUT_FILE"
[[ -n "${FIXTURE_ERROR_FILE:-}" ]] && cat "$FIXTURE_ERROR_FILE" >&2
exit "$FIXTURE_EXIT"
""",
    )
    write_executable(
        mock_bin / "system_profiler",
        """#!/bin/zsh
[[ "$*" == 'SPHardwareDataType -json' ]] || exit 93
printf '{"SPHardwareDataType":[{"machine_name":"%s"}]}\\n' "$FIXTURE_MODEL"
exit "$FIXTURE_PROFILER_EXIT"
""",
    )

    tap_cases = (
        (
            "valid mixed tap forms",
            'tap "alice/tools"\n'
            'tap "bob/homebrew-utils", "https://github.com/bob/homebrew-utils.git"\n'
            'tap "UpperOrg/Homebrew-MixedCase"\n'
            'brew "git"\n'
            'brew "alice/tools/helper", trusted: true\n'
            'cask "bob/utils/app", trusted: true\n'
            'cask "upperorg/mixedcase/gui", trusted: true\n',
            True,
            ["alice/tools", "bob/homebrew-utils", "UpperOrg/Homebrew-MixedCase"],
            "",
        ),
        (
            "undeclared brew tap",
            'tap "alice/tools"\nbrew "missing/tap/pkg", trusted: true\n',
            False,
            [],
            "Brewfile entries with undeclared taps: brew missing/tap/pkg",
        ),
        (
            "undeclared cask tap",
            'tap "alice/tools"\ncask "missing/tap/app", trusted: true\n',
            False,
            [],
            "Brewfile entries with undeclared taps: cask missing/tap/app",
        ),
        (
            "missing trusted true",
            'tap "alice/tools"\n'
            'brew "alice/tools/pkg"\n'
            'cask "alice/tools/app", trusted: false\n',
            False,
            [],
            "Tap-qualified Brewfile entries missing trusted: true: "
            "brew alice/tools/pkg, cask alice/tools/app",
        ),
        (
            "invalid tap format",
            'tap "invalid-single-segment"\n',
            False,
            [],
            "Invalid Brewfile tap name: invalid-single-segment",
        ),
    )

    with ThreadPoolExecutor(max_workers=6) as executor:
        futures = [
            executor.submit(check_skip_cases, work, mock_bin, apps, empty_apps),
            executor.submit(check_extras_and_linkage, work, mock_bin),
            executor.submit(check_install_and_setup_helpers, work, mock_bin),
            executor.submit(check_preflight_brew_taps, work, mock_bin),
            executor.submit(check_hardened_helpers, work, mock_bin),
        ]
        for idx, (name, content, should_pass, expected_lines, expected_err) in enumerate(tap_cases):
            futures.append(
                executor.submit(
                    check_tap_case,
                    work,
                    mock_bin,
                    idx,
                    name,
                    content,
                    should_pass,
                    expected_lines,
                    expected_err,
                )
            )
        for future in futures:
            future.result()

    print("Homebrew cask skip, cleanup audit, and linkage guard fixtures passed.")
