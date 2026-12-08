"""Replay deferred plugin completions after fresh and cached compinit."""
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(sys.argv[1]).resolve()
source = (ROOT / "home/.zshrc").read_text()
completion_block = "autoload -Uz compinit\n" + source.split("autoload -Uz compinit\n", 1)[1].split(
    "bindkey -e", 1
)[0]
cached_init_block = "_cached_init() {\n" + source.split("_cached_init() {\n", 1)[1].split(
    "\nalias ll=", 1
)[0] + "\n"

# Model Zinit's deferred-compdef contract while using real compinit/compdef.
# This keeps the fixture independent of installed plugins and network access.
deferred_plugin = '''
typeset -ga ZINIT_COMPDEF_REPLAY
compdef() { ZINIT_COMPDEF_REPLAY+=("${(j: :)${(q)@}}"); }
compdef _git ggp=git-push
unfunction compdef
zinit() {
  [[ "$*" == 'cdreplay -q' ]] || return 1
  local definition
  for definition in "${ZINIT_COMPDEF_REPLAY[@]}"; do
    eval "compdef $definition" || return
  done
}
'''
inspect_completions = 'print -r -- "${_comps[ggp]:-missing}:${_services[ggp]:-missing}"\n'

with tempfile.TemporaryDirectory(prefix="dotfiles-completion-spec-") as directory:
    work = Path(directory)
    env = dict(os.environ, HOME=str(work), ZDOTDIR=str(work), PATH="/usr/bin:/bin")
    env.pop("FPATH", None)

    def run(prefix, suffix):
        result = subprocess.run(
            ["zsh", "-dfc", prefix + completion_block + suffix],
            env=env, capture_output=True, text=True, check=True,
        )
        assert not result.stderr, result.stderr
        return result.stdout.splitlines()

    expected = ["_git:git-push"]
    assert run(deferred_plugin, inspect_completions) == expected, "fresh compinit lost deferred completions"
    dump, = (
        path for path in work.glob(".zcompdump-[0-9]*")
        if not path.name.endswith((".fpath", ".zwc"))
    )
    zwc = dump.with_name(dump.name + ".zwc")
    assert zwc.is_file(), "fresh compinit did not compile .zcompdump.zwc"
    dump_state = (dump.stat().st_ino, dump.stat().st_mtime_ns, dump.read_bytes())
    zwc_state = (zwc.stat().st_ino, zwc.stat().st_mtime_ns)
    assert run(deferred_plugin, inspect_completions) == expected, "cached compinit lost deferred completions"
    assert (dump.stat().st_ino, dump.stat().st_mtime_ns, dump.read_bytes()) == dump_state, "warm shell rebuilt compinit"
    assert (zwc.stat().st_ino, zwc.stat().st_mtime_ns) == zwc_state, "warm shell recompiled fresh .zcompdump.zwc"

    zwc.unlink()
    assert run(deferred_plugin, inspect_completions) == expected, "cached compinit failed when .zwc was missing"
    assert (dump.stat().st_ino, dump.stat().st_mtime_ns, dump.read_bytes()) == dump_state, "missing .zwc rebuilt compinit"
    assert zwc.is_file(), "cached compinit did not compile missing .zcompdump.zwc"

    stale_ns = time.time_ns() - 25 * 3600 * 1_000_000_000
    os.utime(dump, ns=(stale_ns, stale_ns))
    os.utime(zwc, ns=(stale_ns, stale_ns))
    refresh_floor_ns = time.time_ns() - 60 * 1_000_000_000
    assert run(deferred_plugin, inspect_completions) == expected, "expired compinit lost deferred completions"
    assert dump.stat().st_mtime_ns >= refresh_floor_ns, "expired .zcompdump mtime was not refreshed"
    assert zwc.is_file() and zwc.stat().st_mtime_ns >= dump.stat().st_mtime_ns, "expired .zcompdump.zwc was not rebuilt"

    refreshed_state = (dump.stat().st_ino, dump.stat().st_mtime_ns, dump.read_bytes())
    assert run(deferred_plugin, inspect_completions) == expected, "post-refresh cached compinit lost deferred completions"
    assert (dump.stat().st_ino, dump.stat().st_mtime_ns, dump.read_bytes()) == refreshed_state, "post-refresh warm shell rebuilt compinit"

    assert run("", 'print -r -- "${_comps[git]:-missing}"\n') == ["_git"], "compinit requires Zinit"

    mock_bin = work / "mock-bin"
    mock_bin.mkdir()
    starship_calls = work / "starship-calls.log"
    mock_starship = mock_bin / "starship"
    mock_starship.write_text(
        "#!/bin/sh\n"
        f'printf "%s\\n" "$*" >> "{starship_calls}"\n'
        'if [ "$1" = "init" ] && [ "$2" = "zsh" ]; then\n'
        "  cat <<'EOF'\n"
        "setopt promptsubst\n"
        f"PROMPT='$({mock_starship} prompt)'\n"
        f'PROMPT2="$({mock_starship} prompt --continuation)"\n'
        "EOF\n"
        'elif [ "$1" = "prompt" ] && [ "$2" = "--continuation" ]; then\n'
        '  printf "CONT>"\n'
        'elif [ "$1" = "prompt" ]; then\n'
        '  printf "MAIN>"\n'
        "fi\n"
    )
    mock_starship.chmod(0o755)
    cache_env = dict(
        env,
        XDG_CACHE_HOME=str(work / "cache"),
        PATH=f"{mock_bin}:/usr/bin:/bin",
    )

    cold = subprocess.run(
        [
            "zsh",
            "-dfc",
            cached_init_block
            + 'print -rl -- "${options[promptsubst]}" "${options[extendedglob]}" "$PROMPT2"\n'
            + 'print -P -- "$PROMPT"\nprint -P -- "$PROMPT2"\n',
        ],
        env=cache_env,
        capture_output=True,
        text=True,
        check=True,
    )
    assert not cold.stderr, cold.stderr
    assert cold.stdout.splitlines() == [
        "on",
        "off",
        f"$({mock_starship} prompt --continuation)",
        "MAIN>",
        "CONT>",
    ], f"cold starship cache broke promptsubst or PROMPT2: {cold.stdout!r}"
    assert starship_calls.read_text().splitlines() == [
        "init zsh",
        "prompt",
        "prompt --continuation",
    ], f"cold starship cache forked unexpected commands: {starship_calls.read_text()!r}"

    starship_cache = work / "cache/zsh/starship-init.zsh"
    assert starship_cache.is_file() and (work / "cache/zsh/starship-init.zsh.zwc").is_file()
    cached_text = starship_cache.read_text()
    assert cached_text.startswith("# v2 "), cached_text
    assert f"PROMPT2='$({mock_starship} prompt --continuation)'\n" in cached_text, cached_text

    starship_calls.write_text("")
    warm = subprocess.run(
        [
            "zsh",
            "-dfc",
            cached_init_block + 'print -r -- "${options[promptsubst]}"\n',
        ],
        env=cache_env,
        capture_output=True,
        text=True,
        check=True,
    )
    assert not warm.stderr, warm.stderr
    assert warm.stdout.splitlines() == ["on"], warm.stdout
    assert starship_calls.read_text() == "", (
        f"warm starship cache forked during startup: {starship_calls.read_text()!r}"
    )

    print("Zsh fresh/cached completion replay fixtures passed.")
