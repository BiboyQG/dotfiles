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
        ("mac studio", apps, "zed\nmos\n", "Mac Studio", 0, "", 0, "", 1),
        ("mac studio with preset skip", apps, "zed\nmos\n", "Mac Studio", 0, "arc", 0, "arc", 1),
        ("mac studio unmanaged zed", apps, "mos\n", "Mac Studio", 0, "", 0, "zed", 1),
        ("macbook pro", apps, "zed\nmos\n", "MacBook Pro", 0, "", 0, "mos", 1),
        ("macbook pro unmanaged both", apps, "", "MacBook Pro", 0, "", 0, "zed mos", 1),
        ("macbook pro with preset skip", apps, "zed\nmos\n", "MacBook Pro", 0, "arc", 0, "arc mos", 1),
        ("macbook pro already skipping mos", apps, "zed\nmos\n", "MacBook Pro", 0, "mos", 0, "mos", 1),
        ("no unmanaged app bundles", empty_apps, "", "Mac Studio", 0, "", 0, "", 0),
        ("empty model name", apps, "zed\nmos\n", "", 0, "", 1, "", 1),
        ("model lookup failure", apps, "zed\nmos\n", "Mac Studio", 4, "", 1, "", 1),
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
    extras_cases = (
        ("clean", 0, "", "", 0),
        ("extra formula", 1, "Would uninstall formulae:\nexample\n" + NOTICE, "", 0),
        ("extra tap", 1, "Would untap:\nexample/tap\n" + NOTICE, "", 0),
        ("load failure", 1, "", "Error: unable to load formula\n", 1),
        ("partial report", 1, "Would uninstall formulae:\nexample\n", "Error: interrupted\n", 1),
        ("unknown exit 1", 1, "unexpected output\n", "", 1),
        ("error after report", 1, "Would untap:\nexample/tap\n" + NOTICE, "Error: failed\n", 1),
        ("other failure", 2, "Would untap:\nexample/tap\n" + NOTICE, "", 2),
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
    for idx, (_name, code, output, error, _expected) in enumerate(extras_cases):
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

    for idx, (name, _code, _output, _error, expected) in enumerate(extras_cases):
        case_dir = section / f"extras-{idx}"
        rc = int((case_dir / "rc").read_text(encoding="utf-8").strip())
        err = (case_dir / "err").read_text(encoding="utf-8")
        assert rc == expected, (name, rc, err)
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
    casks_file.write_text("zed\nmos\n", encoding="utf-8")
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
        "codex-zinit",
    ):
        (section / sub).mkdir()

    mock_curl = section / "codex-zinit/bin/curl"
    mock_curl.parent.mkdir(parents=True)
    write_executable(
        mock_curl,
        "#!/bin/sh\n"
        "cat <<'INSTALLER'\n"
        "set -eu\n"
        'printf "# polluted\\n" >>"$HOME/.zprofile"\n'
        'mkdir -p "$CODEX_HOME" "$CODEX_INSTALL_DIR"\n'
        'printf "#!/bin/sh\\nprintf \\"codex 0.fixture\\\\n\\"\\n" >"$CODEX_INSTALL_DIR/codex"\n'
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
  export HOME={str(section / "codex-zinit")!r}
  export ZDOTDIR="$HOME/zdotdir"
  export XDG_DATA_HOME={str(section / "codex-zinit/xdg")!r}
  export XDG_STATE_HOME={str(section / "codex-zinit/state")!r}
  export PATH={str(mock_curl.parent)!r}":$PATH"
  [[ ! -e "$HOME/.docker/completions" ]]
  printf 'KEEP_ZPROFILE\n' >"$HOME/.zprofile"
  printf 'source "$XDG_DATA_HOME/zinit/zinit.git/zinit.zsh"\n' >"$HOME/.zshrc"
  install_codex_cli
  [[ "$(<"$HOME/.zprofile")" == "KEEP_ZPROFILE" ]]
  [[ -x "$HOME/.local/bin/codex" && -d "$HOME/.codex" ]]
  mkdir -p "$XDG_DATA_HOME/zinit/zinit.git" \
    "$XDG_DATA_HOME/zinit/plugins/zsh-users---zsh-syntax-highlighting/highlighters/main" \
    "$HOME/fpath"
  for fn in compinit compdump compaudit compinstall; do
    ln -s "/usr/share/zsh/$ZSH_VERSION/functions/$fn" "$HOME/fpath/$fn"
  done
  cat >"$XDG_DATA_HOME/zinit/zinit.git/zinit.zsh" <<'ZINIT'
typeset -gA ZINIT
() {{
  [[ -n ${{ZINIT[_unset_key]}} ]] && :
  [[ -n "" ]] && :
}}
@zinit-scheduler() {{ return 0; }}
zinit() {{
  () {{ [[ -n "" ]] && :; }}
  return 0
}}
ZINIT
  printf 'typeset -g ZSH_HIGHLIGHT_FIXTURE=1\n' \
    >"$XDG_DATA_HOME/zinit/plugins/zsh-users---zsh-syntax-highlighting/highlighters/main/main-highlighter.zsh"
  ensure_latest_git_checkout() {{ :; }}
  install_zinit
  [[ -f "$XDG_DATA_HOME/zinit/zinit.git/zinit.zsh.zwc" ]]
  zcompile() {{ exit 99; }}
  install_zinit
  unset -f zcompile
  zinit_update_succeeded() {{ return 0; }}
  verify_zinit_checkouts() {{ return 0; }}
  FPATH="$HOME/fpath" install_zsh_plugins
  dump="$ZDOTDIR/.zcompdump-$ZSH_VERSION"
  [[ -f "$dump" && -f "$dump.zwc" && ! -e "$HOME/.zcompdump-$ZSH_VERSION" ]]
  [[ -f "$XDG_DATA_HOME/zinit/plugins/zsh-users---zsh-syntax-highlighting/highlighters/main/main-highlighter.zsh.zwc" ]]
) >{str(section / "codex-zinit/out")!r} 2>{str(section / "codex-zinit/err")!r}
print -r -- "$?" >{str(section / "codex-zinit/rc")!r}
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
        f"bundle install --file={ROOT / 'Brewfile'} [ skip= no_au= no_ask= dev= ]",
        "upgrade --formula [ skip= no_au=1 no_ask=1 dev= ]",
        "linkage --test [ skip= no_au=1 no_ask= dev=1 ]",
    ], clean_calls

    upg_rc, _upg_out, _upg_err, upg_calls = read_case("upgrade-fail")
    assert upg_rc == 1, upg_rc
    assert upg_calls == [
        f"bundle install --file={ROOT / 'Brewfile'} [ skip= no_au= no_ask= dev= ]",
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

    cz_rc, cz_out, cz_err, _ = read_case("codex-zinit")
    assert cz_rc == 0 and cz_err == "", (cz_rc, cz_out, cz_err)
    assert "codex 0.fixture\n" in cz_out, cz_out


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
[[ "$*" == 'bundle cleanup --file=fixture.Brewfile --verbose' ]] || exit 91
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
