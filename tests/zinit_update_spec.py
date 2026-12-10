"""zinit diagnostics and plugin revision postflight fixtures."""
import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(prefix="dotfiles-zinit-spec-") as directory:
    work = Path(directory)
    log = work / "update.log"
    cases = [
        ("Updating org/plugin\nThe update took 1 seconds\n", "0", True),
        ("Updating org/plugin\n", "1", True),
        ("Updating org/plugin\nThe update took 1 seconds\n", "2", False),
        ("Updating org/plugin\nfatal: Could not read from remote repository\n", "1", False),
        ("Updating org/plugin\ncurl: (28) Connection timed out\n", "0", False),
        ("Updating org/plugin\n\x1b[31mERROR:\x1b[0m Download failed.\n", "1", False),
        ("Updating org/plugin\n{u-warn}ERROR{b-warn}:{rst}No download tool detected\n", "1", False),
        ("Updating org/plugin\nWarning: org/plugin update returned 1\n", "0", False),
        # Upstream commit subjects printed by zinit's git log are not failures.
        ("Updating org/plugin\n2025-01-02 abc1234 Fix error: handle nil\n", "0", True),
        ("Updating org/plugin\n\x1b[32m2025-01-02 abc1234 \x1b[mpermission denied cleanup "
         "\x1b[31m\x1b[m || Avoid the download failed path\n", "0", True),
        ("Updating org/plugin\n2025-01-02 abc1234 Fix error: handle nil\n"
         "fatal: Could not read from remote repository\n", "1", False),
        ("Updating org/plugin\nabc1234 error: not a dated commit line\n", "0", False),
    ]
    case_args = []
    for index, (text, code, expected) in enumerate(cases):
        case_log = work / f"case-{index}.log"
        case_log.write_text(text)
        case_args.extend((str(case_log), code, "0" if expected else "1"))
    batch = subprocess.run(
        [
            "zsh",
            "-dfc",
            'source "$1"; shift\n'
            "while (( $# )); do\n"
            "  rc=0\n"
            '  zinit_update_succeeded "$1" "$2" || rc=$?\n'
            "  if (( (rc == 0 ? 0 : 1) != $3 )); then\n"
            '    printf "diagnostic case failed: %s (code=%s expected=%s got=%s)\\n" "$1" "$2" "$3" "$rc" >&2\n'
            "    exit 1\n"
            "  fi\n"
            "  shift 3\n"
            "done\n",
            "zinit-fixture",
            str(ROOT / "lib/zinit_update.zsh"),
            *case_args,
        ],
        capture_output=True,
        text=True,
    )
    assert batch.returncode == 0, batch.stderr

    plugins = work / "plugins"
    checkout = plugins / "org---plugin"
    checkout.mkdir(parents=True)
    git_env = dict(os.environ, GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1")

    def git(*args, input=None):
        return subprocess.run(
            ["git", "-C", str(checkout), *args], env=git_env,
            input=input, capture_output=True, text=True, check=True,
        ).stdout.strip()

    git("init", "-q", "-b", "main")
    git("config", "user.name", "Fixture")
    git("config", "user.email", "fixture@example.invalid")
    git("commit", "--allow-empty", "-qm", "initial")
    git("remote", "add", "origin", str(work / "unused-remote"))
    git("update-ref", "refs/remotes/origin/main", "HEAD")
    git("branch", "--set-upstream-to", "origin/main")

    def verified():
        result = subprocess.run(
            ["zsh", "-dfc", 'source "$1"; verify_zinit_checkouts "$2" "$3"',
             "zinit-fixture", str(ROOT / "lib/zinit_update.zsh"), str(plugins), str(log)],
            # setup.sh runs in the user's UTF-8 locale, where BSD sed treats
            # bracket ranges differently than in C.
            env=dict(git_env, LC_ALL="en_US.UTF-8"), capture_output=True, text=True,
        )
        return result.returncode == 0

    log.write_text("Updating org/plugin\n")
    assert verified(), "completed plugin failed postflight"
    log.write_text("\rUpdating \x1b[1;4m\x1b[38;5;207morg\x1b[0m/"
                   "\x1b[1;4m\x1b[38;5;39mplugin\x1b[0m\n")
    assert verified(), "colored plugin name failed postflight"
    log.write_text("Updating org/other\n")
    assert not verified(), "update which exited early passed postflight"
    log.write_text("Updating org/plugin-extra\n")
    assert not verified(), "prefix-sharing plugin name passed postflight"
    log.write_text("2026-12-04 abc1234 Updating org/plugin\n")
    assert not verified(), "dated commit line matching Updating line passed postflight"
    log.write_text("Updating org/plugin\n")
    ahead = git("commit-tree", "HEAD^{tree}", "-p", "HEAD", input="upstream\n")
    git("update-ref", "refs/remotes/origin/main", ahead)
    assert not verified(), "plugin behind fetched upstream passed postflight"
    git("branch", "--unset-upstream")
    assert not verified(), "plugin without upstream tracking branch passed postflight"
    print("zinit failure and postflight fixtures passed.")
