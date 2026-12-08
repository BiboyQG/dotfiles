"""Check Homebrew cask skips, dry-run cleanup reporting, and linkage guards."""
import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(sys.argv[1]).resolve()
NOTICE = "Run `brew bundle cleanup --force` to make these changes.\n"

with tempfile.TemporaryDirectory(prefix="dotfiles-brew-spec-") as directory:
    work = Path(directory)
    apps = work / "Applications"
    (apps / "Zed.app").mkdir(parents=True)
    (apps / "Mos.app").mkdir(parents=True)
    empty_apps = work / "EmptyApplications"
    empty_apps.mkdir()
    list_calls = work / "list-calls"
    brew_calls = work / "brew-calls"
    brew = work / "brew"
    brew.write_text("""#!/bin/zsh
if [[ -n "${FIXTURE_BREW_CALLS:-}" ]]; then
  print -r -- "$* [ skip=${HOMEBREW_BUNDLE_CASK_SKIP:-} no_au=${HOMEBREW_NO_AUTO_UPDATE:-} no_ask=${HOMEBREW_NO_ASK:-} dev=${HOMEBREW_DEV_CMD_RUN:-} ]" >>"$FIXTURE_BREW_CALLS"
fi
if [[ "$*" == 'list --cask' ]]; then
  [[ -n "${FIXTURE_LIST_CALLS:-}" ]] && print x >>"$FIXTURE_LIST_CALLS"
  print -rn -- "${FIXTURE_INSTALLED_CASKS:-}"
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
  print -rn -- "${FIXTURE_OUTPUT:-}"
  print -rn -- "${FIXTURE_ERROR:-}" >&2
  exit "${FIXTURE_EXIT:-0}"
fi
[[ "$*" == 'bundle cleanup --file=fixture.Brewfile --verbose' ]] || exit 91
read -r unexpected && exit 92
print -rn -- "$FIXTURE_OUTPUT"
print -rn -- "$FIXTURE_ERROR" >&2
exit "$FIXTURE_EXIT"
""")
    brew.chmod(0o755)
    system_profiler = work / "system_profiler"
    system_profiler.write_text("""#!/bin/zsh
[[ "$*" == 'SPHardwareDataType -json' ]] || exit 93
printf '{"SPHardwareDataType":[{"machine_name":"%s"}]}\\n' "$FIXTURE_MODEL"
exit "$FIXTURE_PROFILER_EXIT"
""")
    system_profiler.chmod(0o755)
    # The callers assign the result under set -euo pipefail, so a failed lookup
    # must stop the shell before anything is printed.
    skip_script = '''
set -euo pipefail
source "$1/lib/brew_bundle.zsh"
skip="$(brew_bundle_cask_skip "$2")"
print -r -- "$skip"
'''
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
    for (name, apps_dir, installed_casks, model, profiler_exit, preset,
         expected_code, expected_output, expected_list_calls) in skip_cases:
        list_calls.write_text("")
        env = dict(os.environ, PATH=f"{work}:/usr/bin:/bin", FIXTURE_MODEL=model,
                   FIXTURE_PROFILER_EXIT=str(profiler_exit),
                   FIXTURE_INSTALLED_CASKS=installed_casks,
                   FIXTURE_LIST_CALLS=str(list_calls),
                   HOMEBREW_BUNDLE_CASK_SKIP=preset)
        result = subprocess.run(
            ["zsh", "-dfc", skip_script, "brew-fixture", str(ROOT), str(apps_dir)],
            env=env, text=True, capture_output=True,
        )
        assert result.returncode == expected_code, (name, result)
        assert result.stdout == (expected_output + "\n" if expected_code == 0 else ""), (name, result)
        assert ("Could not read the Mac model name" in result.stderr) == (expected_code != 0), (name, result)
        assert len(list_calls.read_text().splitlines()) == expected_list_calls, (name, list_calls.read_text())
    script = '''
source "$1/lib/brew_bundle.zsh"
brew_bundle_report_extras fixture.Brewfile
'''
    cases = (
        ("clean", 0, "", "", 0),
        ("extra formula", 1, "Would uninstall formulae:\nexample\n" + NOTICE, "", 0),
        ("extra tap", 1, "Would untap:\nexample/tap\n" + NOTICE, "", 0),
        ("load failure", 1, "", "Error: unable to load formula\n", 1),
        ("partial report", 1, "Would uninstall formulae:\nexample\n", "Error: interrupted\n", 1),
        ("unknown exit 1", 1, "unexpected output\n", "", 1),
        ("error after report", 1, "Would untap:\nexample/tap\n" + NOTICE, "Error: failed\n", 1),
        ("other failure", 2, "Would untap:\nexample/tap\n" + NOTICE, "", 2),
    )
    for name, code, output, error, expected in cases:
        env = dict(os.environ, PATH=f"{work}:/usr/bin:/bin", FIXTURE_OUTPUT=output,
                   FIXTURE_ERROR=error, FIXTURE_EXIT=str(code))
        result = subprocess.run(["zsh", "-dfc", script, "brew-fixture", str(ROOT)],
                                env=env, text=True, capture_output=True, input="unexpected\n")
        assert result.returncode == expected, (name, result)
        assert ("audit did not complete" in result.stderr) == (expected != 0), (name, result)

    linkage_script = '''
set -euo pipefail
source "$1/lib/brew_bundle.zsh"
brew_check_linkage
'''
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
    for name, code, output, error, expected_code, expected_stderr in linkage_cases:
        env = dict(os.environ, PATH=f"{work}:/usr/bin:/bin", FIXTURE_OUTPUT=output,
                   FIXTURE_ERROR=error, FIXTURE_EXIT=str(code))
        result = subprocess.run(["zsh", "-dfc", linkage_script, "brew-fixture", str(ROOT)],
                                env=env, text=True, capture_output=True, input="unexpected\n")
        assert result.returncode == expected_code, (name, result)
        assert result.stdout == "", (name, result)
        assert result.stderr == expected_stderr, (name, result)

    install_script = '''
set -euo pipefail
source "$1/setup.sh"
install_brew_packages
'''
    base_install_env = dict(
        os.environ,
        PATH=f"{work}:/usr/bin:/bin",
        FIXTURE_BREW_CALLS=str(brew_calls),
        FIXTURE_BREWFILE=str(ROOT / "Brewfile"),
        FIXTURE_INSTALLED_CASKS="zed\nmos\n",
        FIXTURE_MODEL="Mac Studio",
        FIXTURE_PROFILER_EXIT="0",
        HOMEBREW_BUNDLE_CASK_SKIP="",
    )
    for key in ("HOMEBREW_NO_AUTO_UPDATE", "HOMEBREW_NO_ASK", "HOMEBREW_DEV_CMD_RUN"):
        base_install_env.pop(key, None)

    brew_calls.write_text("")
    clean_env = dict(base_install_env, FIXTURE_OUTPUT="==> Checking eza linkage\n", FIXTURE_EXIT="0")
    clean_result = subprocess.run(["zsh", "-dfc", install_script, "brew-fixture", str(ROOT)],
                                  env=clean_env, text=True, capture_output=True)
    assert clean_result.returncode == 0, clean_result
    assert clean_result.stderr == "", clean_result
    calls = [line for line in brew_calls.read_text().splitlines() if not line.startswith("list --cask ")]
    assert calls == [
        f"bundle install --file={ROOT / 'Brewfile'} [ skip= no_au= no_ask= dev= ]",
        "upgrade --formula [ skip= no_au=1 no_ask=1 dev= ]",
        "linkage --test [ skip= no_au=1 no_ask= dev=1 ]",
    ], calls

    brew_calls.write_text("")
    upgrade_fail_env = dict(base_install_env, FIXTURE_UPGRADE_EXIT="1")
    upgrade_fail = subprocess.run(["zsh", "-dfc", install_script, "brew-fixture", str(ROOT)],
                                  env=upgrade_fail_env, text=True, capture_output=True)
    assert upgrade_fail.returncode == 1, upgrade_fail
    calls = [line for line in brew_calls.read_text().splitlines() if not line.startswith("list --cask ")]
    assert calls == [
        f"bundle install --file={ROOT / 'Brewfile'} [ skip= no_au= no_ask= dev= ]",
        "upgrade --formula [ skip= no_au=1 no_ask=1 dev= ]",
    ], calls

    brew_calls.write_text("")
    broken_env = dict(
        base_install_env,
        FIXTURE_OUTPUT=(
            "==> Checking eza linkage\n"
            "==> Checking libgit2 linkage\n"
            "Broken dependencies:\n"
            "  /opt/homebrew/opt/llhttp/lib/libllhttp.9.4.dylib (llhttp)\n"
        ),
        FIXTURE_EXIT="1",
    )
    broken_result = subprocess.run(["zsh", "-dfc", install_script, "brew-fixture", str(ROOT)],
                                   env=broken_env, text=True, capture_output=True)
    assert broken_result.returncode == 1, broken_result
    assert broken_result.stderr == (
        "==> Checking libgit2 linkage\n"
        "Broken dependencies:\n"
        "  /opt/homebrew/opt/llhttp/lib/libllhttp.9.4.dylib (llhttp)\n"
    ), broken_result

    print("Homebrew cask skip, cleanup audit, and linkage guard fixtures passed.")
