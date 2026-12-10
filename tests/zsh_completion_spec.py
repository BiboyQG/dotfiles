"""Replay deferred plugin completions after fresh and cached compinit."""
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(sys.argv[1]).resolve()
zprofile_path = ROOT / "home/.zprofile"
source = (ROOT / "home/.zshrc").read_text()
zinit_block = "if [[ -r \"$ZINIT_HOME/zinit.zsh\" ]]; then\n" + source.split(
    "if [[ -r \"$ZINIT_HOME/zinit.zsh\" ]]; then\n", 1
)[1].split("autoload -Uz compinit\n", 1)[0]
completion_block = "autoload -Uz compinit\n" + source.split("autoload -Uz compinit\n", 1)[1].split(
    "bindkey -e", 1
)[0]
zstyle_block = "zstyle ':completion:*' matcher-list" + source.split(
    "zstyle ':completion:*' matcher-list", 1
)[1].split("\n\n", 1)[0] + "\n"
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

    # Verify default GNU list-colors fallback when LS_COLORS is unset or empty,
    # while still honoring an explicit LS_COLORS environment variable.
    default_list_colors = [
        "di=1;34", "ln=1;36", "so=1;35", "pi=33", "ex=1;32", "bd=34;46",
        "cd=34;43", "su=30;41", "sg=30;46", "tw=30;42", "ow=30;43",
    ]
    for ls_env, expected_colors in (
        (None, default_list_colors),
        ("", default_list_colors),
        ("di=94:ex=92", ["di=94", "ex=92"]),
    ):
        color_env = dict(env)
        if ls_env is None:
            color_env.pop("LS_COLORS", None)
        else:
            color_env["LS_COLORS"] = ls_env
        color_res = subprocess.run(
            [
                "zsh",
                "-dfc",
                zstyle_block
                + "zstyle -a ':completion:*' list-colors reply && print -rl -- \"${reply[@]}\"\n",
            ],
            env=color_env,
            capture_output=True,
            text=True,
            check=True,
        )
        assert not color_res.stderr, color_res.stderr
        assert color_res.stdout.splitlines() == expected_colors, (ls_env, color_res.stdout)

    # Verify deferred Turbo plugins in .zshrc: OMZP::git replays deferred
    # compdefs via atload"zicdreplay" after compinit, and fzf-tab runs before
    # autosuggestions/syntax-highlighting while deferring fzf --zsh out of the
    # synchronous startup path.
    zinit_home = work / "zinit.git"
    zinit_home.mkdir()
    zinit_completions = work / "zinit-completions"
    zinit_completions.mkdir()
    zsh_completions_repo = work / "plugins/zsh-users---zsh-completions"
    (zsh_completions_repo / "src").mkdir(parents=True)
    (zsh_completions_repo / "src/_oldcmd").write_text("#compdef oldcmd\n:\n")
    (zinit_completions / "_oldcmd").symlink_to(zsh_completions_repo / "src/_oldcmd")
    creinstall_log = work / "zinit-creinstall.log"
    fzf_calls = work / "fzf-calls.log"
    mock_fzf = mock_bin / "fzf"
    mock_fzf.write_text(
        "#!/bin/sh\n"
        f'printf "%s\\n" "$*" >> "{fzf_calls}"\n'
        'printf "FZF_LOADED_COMPLETION=\\$fzf_default_completion\\n"\n'
    )
    mock_fzf.chmod(0o755)
    (zinit_home / "zinit.zsh").write_text(
        f'''
typeset -gA ZINIT
ZINIT[COMPLETIONS_DIR]="{zinit_completions}"
fpath=("${{ZINIT[COMPLETIONS_DIR]}}" $fpath)
typeset -ga ZINIT_TURBO_QUEUE ZINIT_COMPDEF_REPLAY
zicdreplay() {{
  local definition
  for definition in "${{ZINIT_COMPDEF_REPLAY[@]}}"; do
    eval "compdef $definition" || return
  done
  ZINIT_COMPDEF_REPLAY=()
}}
zinit() {{
  if [[ "$*" == 'cdreplay -q' ]]; then
    zicdreplay
    return 0
  fi
  if [[ "$1" == "creinstall" ]]; then
    print -r -- "$*" >> "{creinstall_log}"
    local target_dir="${{@: -1}}" comp
    for comp in "$target_dir"/src/_*(N); do
      ln -sfn "${{comp:A}}" "${{ZINIT[COMPLETIONS_DIR]}}/${{comp:t}}"
    done
    return 0
  fi
  local wait_ice=0 blockf_ice=0 atload="" atclone="" atpull="" arg
  local seen_for=0 sep=$'\\x1f'
  for arg in "$@"; do
    if (( ! seen_for )); then
      case "$arg" in
        for) seen_for=1 ;;
        wait*) wait_ice=1 ;;
        blockf) blockf_ice=1 ;;
        atload*) atload="${{arg#atload}}" ;;
        atclone*) atclone="${{arg#atclone}}" ;;
        atpull*) atpull="${{arg#atpull}}" ;;
      esac
    else
      case "$arg" in
        atload*) atload="${{arg#atload}}" ;;
        atclone*) atclone="${{arg#atclone}}" ;;
        atpull*) atpull="${{arg#atpull}}" ;;
        wait* | lucid | blockf | light-mode | depth=*) ;;
        *)
          ZINIT_TURBO_QUEUE+=("${{wait_ice}}${{sep}}${{blockf_ice}}${{sep}}${{atload}}${{sep}}${{atclone}}${{sep}}${{atpull}}${{sep}}${{arg}}")
          atload=""
          ;;
      esac
    fi
  done
}}
run_turbo() {{
  local entry wait_ice blockf_ice atload atclone atpull target sep=$'\\x1f'
  for entry in "${{ZINIT_TURBO_QUEUE[@]}}"; do
    IFS="$sep" read -r wait_ice blockf_ice atload atclone atpull target <<<"$entry"
    if [[ "$target" == "OMZP::git" ]]; then
      ZINIT_COMPDEF_REPLAY+=("_git ggl=git-pull")
    elif [[ "$target" == "Aloxaf/fzf-tab" ]]; then
      fzf-tab-complete() {{ :; }}
    elif [[ "$target" == "zsh-users/zsh-autosuggestions" ]]; then
      _zsh_autosuggest_start() {{ :; }}
    fi
    if [[ -n "$atload" ]]; then
      eval "$atload" || return
    fi
  done
}}
run_atpull() {{
  local wanted="$1" dir="$2"
  local entry wait_ice blockf_ice atload atclone atpull target hook sep=$'\\x1f'
  for entry in "${{ZINIT_TURBO_QUEUE[@]}}"; do
    IFS="$sep" read -r wait_ice blockf_ice atload atclone atpull target <<<"$entry"
    if [[ "$target" == "$wanted" ]]; then
      hook="$atpull"
      [[ "$hook" == "%atclone" ]] && hook="$atclone"
      (cd "$dir" && eval "$hook") || return
      return 0
    fi
  done
  return 1
}}
'''
    )
    # Remove any compdumps from earlier subtests so this shell builds a dump
    # containing _oldcmd (and not yet _newcmd).
    for stale_dump in work.glob(".zcompdump*"):
        stale_dump.unlink()
    turbo_env = dict(
        cache_env,
        XDG_CACHE_HOME=str(work / "turbo-cache"),
    )
    turbo = subprocess.run(
        [
            "zsh",
            "-dfc",
            f'ZINIT_HOME="{zinit_home}"\n'
            + zinit_block
            + completion_block
            + cached_init_block
            + 'print -r -- "before_turbo:${_comps[oldcmd]:-missing}:${_comps[newcmd]:-missing}:${_comps[ggl]:-missing}:${FZF_LOADED_COMPLETION:-unset}"\n'
            + "run_turbo\n"
            + 'print -r -- "after_turbo:${_comps[ggl]:-missing}:${_services[ggl]:-missing}:${FZF_LOADED_COMPLETION:-unset}"\n'
            + 'print -rl -- "${ZINIT_TURBO_QUEUE[@]}"\n',
        ],
        env=turbo_env,
        capture_output=True,
        text=True,
        check=True,
    )
    assert not turbo.stderr, turbo.stderr
    turbo_lines = turbo.stdout.splitlines()
    assert turbo_lines[0] == "before_turbo:_oldcmd:missing:missing:unset", turbo_lines
    assert turbo_lines[1] == "after_turbo:_git:git-pull:fzf-tab-complete", turbo_lines
    queue_rows = [line.split("\x1f") for line in turbo_lines[2:]]
    turbo_targets = [row[5] for row in queue_rows]
    assert turbo_targets == [
        "zsh-users/zsh-completions",
        "OMZL::git.zsh",
        "OMZP::git",
        "Aloxaf/fzf-tab",
        "zsh-users/zsh-autosuggestions",
        "zsh-users/zsh-syntax-highlighting",
    ], turbo_targets
    assert all(row[0] == "1" for row in queue_rows), queue_rows
    assert queue_rows[0][:2] == ["1", "1"], f"zsh-completions missing blockf: {queue_rows[0]}"
    assert queue_rows[0][3] != "", f"zsh-completions missing atclone: {queue_rows[0]}"
    assert "creinstall -q ." in queue_rows[0][4], f"zsh-completions missing creinstall in atpull: {queue_rows[0]}"
    assert fzf_calls.read_text().splitlines() == ["--zsh"], fzf_calls.read_text()
    assert list(work.glob(".zcompdump*")), "compinit did not create .zcompdump before atpull"

    # Simulate an upstream zsh-completions update adding _newcmd: executing
    # atpull must run `zinit creinstall -q .` and remove .zcompdump* (including
    # .zwc) so the next shell's compinit discovers _newcmd despite blockf.
    (zsh_completions_repo / "src/_newcmd").write_text("#compdef newcmd\n:\n")
    pull_res = subprocess.run(
        [
            "zsh",
            "-dfc",
            f'ZINIT_HOME="{zinit_home}"\n'
            + zinit_block
            + f'run_atpull zsh-users/zsh-completions "{zsh_completions_repo}"\n',
        ],
        env=turbo_env,
        capture_output=True,
        text=True,
        check=True,
    )
    assert not pull_res.stderr, pull_res.stderr
    assert creinstall_log.read_text().splitlines() == ["creinstall -q ."], creinstall_log.read_text()
    assert (zinit_completions / "_newcmd").is_symlink(), "creinstall did not link _newcmd"
    assert list(work.glob(".zcompdump*")) == [], f"atpull left stale compdumps: {list(work.glob('.zcompdump*'))}"

    post_pull = subprocess.run(
        [
            "zsh",
            "-dfc",
            f'ZINIT_HOME="{zinit_home}"\n'
            + zinit_block
            + completion_block
            + 'print -r -- "${_comps[oldcmd]:-missing}:${_comps[newcmd]:-missing}"\n',
        ],
        env=turbo_env,
        capture_output=True,
        text=True,
        check=True,
    )
    assert not post_pull.stderr, post_pull.stderr
    assert post_pull.stdout.splitlines() == ["_oldcmd:_newcmd"], post_pull.stdout

    # Verify .zprofile nested login shell preservation of VIRTUAL_ENV,
    # CONDA_PREFIX, DIRENV_DIR (unsetting DIRENV_WATCHES), and INFOPATH dedup.
    conda_env = work / "conda-env"
    venv_dir = work / "venv"
    cargo_bin = work / ".cargo/bin"
    (conda_env / "bin").mkdir(parents=True)
    (venv_dir / "bin").mkdir(parents=True)
    cargo_bin.mkdir(parents=True)

    cold_login_env = dict(env)
    for key in ("INFOPATH", "CONDA_PREFIX", "VIRTUAL_ENV", "DIRENV_DIR"):
        cold_login_env.pop(key, None)
    cold_login_env["DIRENV_WATCHES"] = "keep-outside-direnv"
    cold_login = subprocess.run(
        [
            "zsh",
            "-dfc",
            'source "$1"\nprint -rl -- "${INFOPATH-}" "${+DIRENV_WATCHES}"\n',
            "zprofile-cold",
            str(zprofile_path),
        ],
        env=cold_login_env,
        capture_output=True,
        text=True,
        check=True,
    )
    assert not cold_login.stderr, cold_login.stderr
    cold_infopath, cold_watches = cold_login.stdout.splitlines()
    if os.access("/opt/homebrew/bin/brew", os.X_OK):
        assert cold_infopath == "/opt/homebrew/share/info", cold_infopath
    assert cold_watches == "1", cold_watches

    nested_login_env = dict(
        env,
        CONDA_PREFIX=str(conda_env),
        VIRTUAL_ENV=str(venv_dir),
        DIRENV_DIR=f"-{work}",
        DIRENV_WATCHES="stale-watch-state",
        INFOPATH="/opt/homebrew/share/info:/custom/info:/opt/homebrew/share/info:",
        PATH=f"{venv_dir}/bin:{conda_env}/bin:/usr/bin:/bin",
    )
    nested_login = subprocess.run(
        [
            "zsh",
            "-dfc",
            'source "$1"\nprint -rl -- "$PATH" "${INFOPATH-}" "${+DIRENV_WATCHES}"\n',
            "zprofile-nested",
            str(zprofile_path),
        ],
        env=nested_login_env,
        capture_output=True,
        text=True,
        check=True,
    )
    assert not nested_login.stderr, nested_login.stderr
    nested_path_str, nested_infopath, nested_watches = nested_login.stdout.splitlines()
    nested_path = nested_path_str.split(":")
    assert nested_path[:2] == [f"{venv_dir}/bin", f"{conda_env}/bin"], nested_path
    assert nested_path.count(f"{venv_dir}/bin") == 1, nested_path
    assert nested_path.count(f"{conda_env}/bin") == 1, nested_path
    assert nested_infopath == "/opt/homebrew/share/info:/custom/info", nested_infopath
    assert nested_watches == "0", nested_watches

    print("Zsh fresh/cached completion replay fixtures passed.")
