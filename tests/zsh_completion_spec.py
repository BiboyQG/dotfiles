"""Verify direct Zsh plugin loading, completion caching, and shell helpers."""
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(sys.argv[1]).resolve()
zshrc_path = ROOT / "home/.zshrc"
zprofile_path = ROOT / "home/.zprofile"
MISSING_PLUGINS_MSG = "zsh plugins are not installed; rerun the dotfiles setup script"

with tempfile.TemporaryDirectory(prefix="dotfiles-completion-spec-") as directory:
    work = Path(directory).resolve()
    default_fpath = [
        Path(entry)
        for entry in subprocess.run(
            ["zsh", "-dfc", "print -rl -- $fpath"],
            capture_output=True,
            text=True,
            check=True,
        ).stdout.splitlines()
        if entry
    ]
    base_fpath = work / "base-fpath"
    base_fpath.mkdir(mode=0o755)
    for fn_name in (
        "compinit",
        "compdump",
        "compaudit",
        "compinstall",
        "_caffeinate",
        "_git",
        "add-zsh-hook",
        "edit-command-line",
    ):
        source_fn = next(
            (entry / fn_name for entry in default_fpath if (entry / fn_name).is_file()),
            None,
        )
        assert source_fn is not None, f"missing system zsh function: {fn_name}"
        (base_fpath / fn_name).symlink_to(source_fn)

    data_home = work / "data"
    plugins_dir = data_home / "zsh/plugins"
    completions_src = plugins_dir / "zsh-completions/src"
    completions_src.mkdir(parents=True)
    (completions_src / "_oldcmd").write_text("#compdef oldcmd\n:\n", encoding="utf-8")

    (plugins_dir / "fzf-tab").mkdir(parents=True)
    (plugins_dir / "fzf-tab/fzf-tab.zsh").write_text(
        "typeset -ga LOAD_EVENTS\n"
        'zstyle -s ":fzf-tab:complete:cd:*" fzf-preview _ftb_cd_preview\n'
        'LOAD_EVENTS+=("fzf-tab:compdef=${+functions[compdef]}:preview=${_ftb_cd_preview}")\n'
        "fzf-tab-complete() { :; }\n",
        encoding="utf-8",
    )
    (plugins_dir / "zsh-autosuggestions").mkdir(parents=True)
    (plugins_dir / "zsh-autosuggestions/zsh-autosuggestions.zsh").write_text(
        "typeset -ga LOAD_EVENTS\n"
        'LOAD_EVENTS+=("zsh-autosuggestions:rebind=${ZSH_AUTOSUGGEST_MANUAL_REBIND:-unset}:y=${+functions[y]}")\n',
        encoding="utf-8",
    )
    (plugins_dir / "zsh-syntax-highlighting").mkdir(parents=True)
    (plugins_dir / "zsh-syntax-highlighting/zsh-syntax-highlighting.zsh").write_text(
        "typeset -ga LOAD_EVENTS\n"
        'LOAD_EVENTS+=("zsh-syntax-highlighting")\n',
        encoding="utf-8",
    )

    zdotdir = work / "zdotdir"
    zdotdir.mkdir()
    env = dict(
        os.environ,
        HOME=str(work),
        ZDOTDIR=str(zdotdir),
        XDG_DATA_HOME=str(data_home),
        XDG_CACHE_HOME=str(work / "base-cache"),
        PATH="/usr/bin:/bin",
        FPATH=str(base_fpath),
        TERM="xterm-256color",
    )
    for prompt_var in (
        "DIRENV_DIR",
        "YAZI_LEVEL",
        "VIRTUAL_ENV",
        "CONDA_DEFAULT_ENV",
        "PIXI_ENVIRONMENT_NAME",
        "STARSHIP_CMD_STATUS",
        "STARSHIP_DURATION",
        "STARSHIP_JOBS_COUNT",
    ):
        env.pop(prompt_var, None)

    def run_zshrc(suffix: str, custom_env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["zsh", "-dfc", f'source "{zshrc_path}"\n' + suffix],
            env=env if custom_env is None else custom_env,
            capture_output=True,
            text=True,
            check=True,
        )

    inspect_completions = (
        'print -r -- "${_comps[git]:-missing}:${_comps[oldcmd]:-missing}:${_comps[newcmd]:-missing}"\n'
    )

    # 1. Direct zsh-completions/src fpath discovery + fresh/cached/expired .zcompdump.
    fresh = run_zshrc(inspect_completions)
    assert not fresh.stderr, fresh.stderr
    assert fresh.stdout.splitlines() == ["_git:_oldcmd:missing"], fresh.stdout

    (dump,) = (
        path
        for path in zdotdir.glob(".zcompdump-[0-9]*")
        if not path.name.endswith((".fpath", ".zwc"))
    )
    zwc = dump.with_name(dump.name + ".zwc")
    assert zwc.is_file(), "fresh compinit did not compile .zcompdump.zwc"
    dump_state = (dump.stat().st_ino, dump.stat().st_mtime_ns, dump.read_bytes())
    zwc_state = (zwc.stat().st_ino, zwc.stat().st_mtime_ns)

    (completions_src / "_newcmd").write_text("#compdef newcmd\n:\n", encoding="utf-8")
    warm_cached = run_zshrc(inspect_completions)
    assert not warm_cached.stderr, warm_cached.stderr
    assert warm_cached.stdout.splitlines() == ["_git:_oldcmd:missing"], warm_cached.stdout
    assert (dump.stat().st_ino, dump.stat().st_mtime_ns, dump.read_bytes()) == dump_state, (
        "warm shell rebuilt compinit within 24h cache window"
    )
    assert (zwc.stat().st_ino, zwc.stat().st_mtime_ns) == zwc_state, (
        "warm shell recompiled fresh .zcompdump.zwc"
    )

    zwc.unlink()
    missing_zwc = run_zshrc(inspect_completions)
    assert not missing_zwc.stderr, missing_zwc.stderr
    assert missing_zwc.stdout.splitlines() == ["_git:_oldcmd:missing"], missing_zwc.stdout
    assert (dump.stat().st_ino, dump.stat().st_mtime_ns, dump.read_bytes()) == dump_state, (
        "missing .zwc rebuilt compinit"
    )
    assert zwc.is_file(), "cached compinit did not compile missing .zcompdump.zwc"

    stale_ns = time.time_ns() - 25 * 3600 * 1_000_000_000
    os.utime(dump, ns=(stale_ns, stale_ns))
    os.utime(zwc, ns=(stale_ns, stale_ns))
    refresh_floor_ns = time.time_ns() - 60 * 1_000_000_000
    expired = run_zshrc(inspect_completions)
    assert not expired.stderr, expired.stderr
    assert expired.stdout.splitlines() == ["_git:_oldcmd:_newcmd"], expired.stdout
    assert dump.stat().st_mtime_ns >= refresh_floor_ns, "expired .zcompdump mtime was not refreshed"
    assert zwc.is_file() and zwc.stat().st_mtime_ns >= dump.stat().st_mtime_ns, (
        "expired .zcompdump.zwc was not rebuilt"
    )

    refreshed_state = (dump.stat().st_ino, dump.stat().st_mtime_ns, dump.read_bytes())
    post_refresh = run_zshrc(inspect_completions)
    assert not post_refresh.stderr, post_refresh.stderr
    assert post_refresh.stdout.splitlines() == ["_git:_oldcmd:_newcmd"], post_refresh.stdout
    assert (dump.stat().st_ino, dump.stat().st_mtime_ns, dump.read_bytes()) == refreshed_state, (
        "post-refresh warm shell rebuilt compinit"
    )

    # 2. Missing-plugin stderr diagnostic (all missing and partial missing) without aborting .zshrc.
    empty_data = work / "empty-data"
    empty_data.mkdir()
    missing_all = run_zshrc(
        'print -rl -- "$EDITOR" "${+functions[y]}" "${_comps[git]:-missing}"\n',
        custom_env=dict(env, XDG_DATA_HOME=str(empty_data)),
    )
    assert missing_all.stderr.splitlines() == [MISSING_PLUGINS_MSG], missing_all.stderr
    assert missing_all.stdout.splitlines() == ["zed --wait", "1", "_git"], missing_all.stdout

    partial_data = work / "partial-data"
    (partial_data / "zsh/plugins/zsh-completions/src").mkdir(parents=True)
    (partial_data / "zsh/plugins/fzf-tab").mkdir(parents=True)
    (partial_data / "zsh/plugins/fzf-tab/fzf-tab.zsh").write_text(":\n", encoding="utf-8")
    (partial_data / "zsh/plugins/zsh-autosuggestions").mkdir(parents=True)
    (partial_data / "zsh/plugins/zsh-autosuggestions/zsh-autosuggestions.zsh").write_text(
        ":\n", encoding="utf-8"
    )
    missing_one = run_zshrc(
        'print -r -- "$EDITOR"\n',
        custom_env=dict(env, XDG_DATA_HOME=str(partial_data)),
    )
    assert missing_one.stderr.splitlines() == [MISSING_PLUGINS_MSG], missing_one.stderr
    assert missing_one.stdout.splitlines() == ["zed --wait"], missing_one.stdout

    # 3. Direct plugin load order, keybindings, suffix aliases, fzf, Starship, and TERM=dumb guard.
    mock_bin = work / "mock-bin"
    mock_bin.mkdir()
    fzf_calls = work / "fzf-calls.log"
    mock_fzf = mock_bin / "fzf"
    mock_fzf.write_text(
        "#!/bin/sh\n"
        f'printf "%s\\n" "$*" >> "{fzf_calls}"\n'
        'printf "LOAD_EVENTS+=(\\"fzf:\\${fzf_default_completion:-unset}\\")\\n"\n',
        encoding="utf-8",
    )
    mock_fzf.chmod(0o755)

    starship_calls = work / "starship-calls.log"
    mock_starship = mock_bin / "starship"
    mock_starship.write_text(
        "#!/bin/sh\n"
        f'printf "%s\\n" "$*" >> "{starship_calls}"\n'
        'if [ "$1" = "init" ] && [ "$2" = "zsh" ]; then\n'
        "  shift 2\n"
        '  printf "STARSHIP_INIT_EXTRA=\\"%s\\"\\n" "$*"\n'
        "  cat <<'EOF'\n"
        "setopt promptsubst\n"
        f"PROMPT='$({mock_starship} prompt)'\n"
        f"RPROMPT='$({mock_starship} prompt --right)'\n"
        f'PROMPT2="$({mock_starship} prompt --continuation)"\n'
        "EOF\n"
        'elif [ "$1" = "prompt" ] && [ "$2" = "--continuation" ]; then\n'
        '  printf "CONT>"\n'
        'elif [ "$1" = "prompt" ] && [ "$2" = "--right" ]; then\n'
        '  printf "RIGHT>"\n'
        'elif [ "$1" = "prompt" ]; then\n'
        '  printf "MAIN>"\n'
        "fi\n",
        encoding="utf-8",
    )
    mock_starship.chmod(0o755)

    direnv_calls = work / "direnv-calls.log"
    mock_direnv = mock_bin / "direnv"
    mock_direnv.write_text(
        "#!/bin/sh\n"
        f'printf "%s\\n" "$*" >> "{direnv_calls}"\n'
        'if [ "$1" = "hook" ] && [ "$2" = "zsh" ]; then\n'
        f'  printf "_direnv_hook() {{ \\"{mock_direnv}\\" export zsh; }}\\n"\n'
        "fi\n",
        encoding="utf-8",
    )
    mock_direnv.chmod(0o755)

    cache_env = dict(
        env,
        XDG_CACHE_HOME=str(work / "cache"),
        PATH=f"{mock_bin}:/usr/bin:/bin",
        TERM="xterm-256color",
    )

    dumb_res = run_zshrc(
        'print -r -- "${RPROMPT-unset}"\n',
        custom_env=dict(cache_env, TERM="dumb"),
    )
    assert not dumb_res.stderr, dumb_res.stderr
    assert dumb_res.stdout.splitlines() == ["unset"], dumb_res.stdout
    assert not starship_calls.exists(), "TERM=dumb should skip starship completely"
    assert not (work / "cache/zsh/starship-init.zsh").exists()

    fzf_calls.write_text("", encoding="utf-8")
    cold = run_zshrc(
        'print -rl -- "${LOAD_EVENTS[@]}"\n'
        'print -rl -- "$(bindkey \'^[[H\')" "$(bindkey \'^[[F\')" "$(bindkey \'^[[1~\')" "$(bindkey \'^[[4~\')"\n'
        'print -rl -- "${saliases[md]}" "${saliases[py]}" "$EDITOR"\n'
        'print -rl -- "${options[promptsubst]}" "${options[extendedglob]}" "$PROMPT2" "$RPROMPT"\n'
        'print -P -- "$PROMPT"\nprint -P -- "$PROMPT2"\n',
        custom_env=cache_env,
    )
    assert not cold.stderr, cold.stderr
    assert cold.stdout.splitlines() == [
        "fzf-tab:compdef=1:preview=eza --color=always --icons=always -- $realpath",
        "fzf:fzf-tab-complete",
        "zsh-autosuggestions:rebind=1:y=1",
        "zsh-syntax-highlighting",
        '"^[[H" beginning-of-line',
        '"^[[F" end-of-line',
        '"^[[1~" beginning-of-line',
        '"^[[4~" end-of-line',
        "zed",
        "zed",
        "zed --wait",
        "on",
        "off",
        f"$({mock_starship} prompt --continuation)",
        "",
        "MAIN>",
        "CONT>",
    ], f"unexpected cold .zshrc state: {cold.stdout!r}"
    assert fzf_calls.read_text(encoding="utf-8").splitlines() == [], (
        "TERM=dumb run should have populated fzf cache already"
    )
    assert starship_calls.read_text(encoding="utf-8").splitlines() == [
        "init zsh",
        "prompt",
        "prompt --continuation",
    ], f"cold starship cache forked unexpected commands: {starship_calls.read_text(encoding='utf-8')!r}"

    starship_cache = work / "cache/zsh/starship-init.zsh"
    assert starship_cache.is_file() and (work / "cache/zsh/starship-init.zsh.zwc").is_file()
    cached_text = starship_cache.read_text(encoding="utf-8")
    assert cached_text.startswith(f"# v2 {mock_starship.resolve()} init zsh\n"), cached_text
    assert f"PROMPT2='$({mock_starship} prompt --continuation)'\n" in cached_text, cached_text

    # 4. _starship_sync_rprompt empty-env, PIXI_ENVIRONMENT_NAME, hook registration, and cache invalidation.
    starship_calls.write_text("", encoding="utf-8")
    warm = run_zshrc(
        "_cached_init starship init zsh --flag\n"
        'print -rl -- "${options[promptsubst]}" "$STARSHIP_INIT_EXTRA"\n'
        'print -rl -- "${precmd_functions[(I)_starship_sync_rprompt]:-0}" "${chpwd_functions[(I)_starship_sync_rprompt]:-0}"\n'
        'check_rp() { _starship_sync_rprompt; [[ -n "$RPROMPT" ]] && print active || print empty; }\n'
        "check_rp\n"
        "STARSHIP_CMD_STATUS=1; check_rp; STARSHIP_CMD_STATUS=0; check_rp\n"
        "STARSHIP_DURATION=2999; check_rp; STARSHIP_DURATION=3000; check_rp; unset STARSHIP_DURATION; check_rp\n"
        "STARSHIP_JOBS_COUNT=1; check_rp; STARSHIP_JOBS_COUNT=0; check_rp\n"
        'export DIRENV_DIR="" YAZI_LEVEL="" VIRTUAL_ENV=""; check_rp\n'
        "DIRENV_DIR=/tmp/proj; check_rp; DIRENV_DIR=''; check_rp; unset DIRENV_DIR\n"
        "YAZI_LEVEL=1; check_rp; YAZI_LEVEL=''; check_rp; unset YAZI_LEVEL\n"
        "VIRTUAL_ENV=/tmp/venv; check_rp; VIRTUAL_ENV=''; check_rp; unset VIRTUAL_ENV\n"
        "CONDA_DEFAULT_ENV=base; check_rp; CONDA_DEFAULT_ENV=ml; check_rp\n"
        "PIXI_ENVIRONMENT_NAME=default; check_rp; PIXI_ENVIRONMENT_NAME=''; check_rp\n"
        "unset PIXI_ENVIRONMENT_NAME CONDA_DEFAULT_ENV; check_rp\n",
        custom_env=cache_env,
    )
    assert not warm.stderr, warm.stderr
    warm_lines = warm.stdout.splitlines()
    assert warm_lines[:2] == ["on", "--flag"], warm_lines
    assert int(warm_lines[2]) >= 1 and warm_lines[3] == "0", warm_lines
    assert warm_lines[4:] == [
        "empty",
        "active",
        "empty",
        "empty",
        "active",
        "empty",
        "active",
        "empty",
        "empty",
        "active",
        "empty",
        "active",
        "empty",
        "active",
        "empty",
        "empty",
        "active",
        "empty",
        "active",
        "empty",
    ], warm_lines
    assert starship_calls.read_text(encoding="utf-8").splitlines() == ["init zsh --flag"], (
        f"flag change did not invalidate cache cleanly: {starship_calls.read_text(encoding='utf-8')!r}"
    )
    assert starship_cache.read_text(encoding="utf-8").startswith(
        f"# v2 {mock_starship.resolve()} init zsh --flag\n"
    )

    # 5. _direnv_hook ancestor .envrc hit vs 0-fork miss (plus active DIRENV_DIR unload).
    no_envrc_leaf = work / "no-envrc/sub/leaf"
    no_envrc_leaf.mkdir(parents=True)
    assert not any((ancestor / ".envrc").exists() for ancestor in (no_envrc_leaf, *no_envrc_leaf.parents))
    with_envrc_root = work / "with-envrc"
    with_envrc_leaf = with_envrc_root / "nested/deep"
    with_envrc_leaf.mkdir(parents=True)
    (with_envrc_root / ".envrc").write_text("export FOO=1\n", encoding="utf-8")

    direnv_calls.write_text("", encoding="utf-8")
    direnv_miss = run_zshrc(
        f'cd "{no_envrc_leaf}"\n_direnv_hook\n',
        custom_env=cache_env,
    )
    assert not direnv_miss.stderr, direnv_miss.stderr
    assert direnv_calls.read_text(encoding="utf-8").splitlines() == [], (
        f"_direnv_hook forked direnv without any ancestor .envrc: {direnv_calls.read_text(encoding='utf-8')!r}"
    )

    direnv_hit = run_zshrc(
        f'cd "{with_envrc_leaf}"\n_direnv_hook\n'
        f'cd "{no_envrc_leaf}"\nDIRENV_DIR="-{with_envrc_root}" _direnv_hook\n',
        custom_env=cache_env,
    )
    assert not direnv_hit.stderr, direnv_hit.stderr
    assert direnv_calls.read_text(encoding="utf-8").splitlines() == [
        "export zsh",
        "export zsh",
    ], direnv_calls.read_text(encoding="utf-8")

    # 6. y() option ordering (--cwd-file before "$@", e.g. `y -- -dir`), exit codes, and always cleanup.
    y_tmp = work / "y-tmp"
    y_tmp.mkdir()
    y_dest = work / "y-dest"
    y_dest.mkdir()
    y_dash_dir = work / "-dir"
    y_dash_dir.mkdir()
    yazi_args_log = work / "yazi-args.log"
    mock_yazi = mock_bin / "yazi"
    mock_yazi.write_text(
        "#!/bin/sh\n"
        f'printf "%s\\n" "$*" >> "{yazi_args_log}"\n'
        'case "$1" in\n'
        '  --cwd-file=*) cwd_file="${1#--cwd-file=}" ;;\n'
        "  *) exit 92 ;;\n"
        "esac\n"
        "shift\n"
        'if [ "$1" = "--" ] && [ "$2" = "-dir" ]; then\n'
        f'  printf "%s" "{y_dash_dir}" >"$cwd_file"\n'
        "  exit 0\n"
        "fi\n"
        'case "$1" in\n'
        "  fail) exit 2 ;;\n"
        f'  move) printf "%s" "{y_dest}" >"$cwd_file"; exit 0 ;;\n'
        f'  missing) printf "%s" "{work / "no-such-dir"}" >"$cwd_file"; exit 0 ;;\n'
        "  stay) exit 0 ;;\n"
        "esac\n",
        encoding="utf-8",
    )
    mock_yazi.chmod(0o755)
    y_res = run_zshrc(
        f'cd "{work}"\n'
        "rc_dash=0; y -- -dir || rc_dash=$?; dash_pwd=${PWD:A}\n"
        "rc_fail=0; y fail || rc_fail=$?\n"
        "rc_stay=0; y stay || rc_stay=$?\n"
        "rc_move=0; y move || rc_move=$?; moved_pwd=${PWD:A}\n"
        "rc_cd=0; y missing 2>/dev/null || rc_cd=$?\n"
        "rc_mktemp=0; (mktemp() { return 7; }; y fail) || rc_mktemp=$?\n"
        'print -rl -- "$rc_dash" "$dash_pwd" "$rc_fail" "$rc_stay" "$rc_move" "$moved_pwd" "$rc_cd" "$rc_mktemp"\n',
        custom_env=dict(cache_env, TMPDIR=str(y_tmp)),
    )
    assert not y_res.stderr, y_res.stderr
    y_lines = y_res.stdout.splitlines()
    assert y_lines[:6] == [
        "0",
        str(y_dash_dir.resolve()),
        "2",
        "0",
        "0",
        str(y_dest.resolve()),
    ], y_lines
    assert int(y_lines[6]) != 0 and y_lines[7] == "7", y_lines
    first_yazi_call = yazi_args_log.read_text(encoding="utf-8").splitlines()[0].split(" ")
    assert first_yazi_call[0].startswith("--cwd-file=") and first_yazi_call[1:] == ["--", "-dir"], (
        first_yazi_call
    )
    assert list(y_tmp.iterdir()) == [], f"y() leaked cwd temp files: {list(y_tmp.iterdir())}"

    # 6b. awake trailing-space alias expands ordinary aliases without triggering suffix aliases.
    awake_dir = work / "awake-probe"
    awake_dir.mkdir()
    for probe_file in ("script.py", "notes.md", "app.log", "index.html"):
        p = awake_dir / probe_file
        p.write_text("#!/bin/sh\n", encoding="utf-8")
        p.chmod(0o755)
    awake_res = run_zshrc(
        f'cd "{awake_dir}"\n'
        'print -rl -- "${aliases[awake]}" "${options[completealiases]}" "${_comps[caffeinate]:-missing}"\n'
        'caffeinate() { print -r -- "caffeinate:$*"; }\n'
        'zed() { print -r -- "zed:$*"; }\n'
        "eval './script.py'\n"
        "eval 'awake'\n"
        "eval 'awake -t 60'\n"
        "eval 'awake -d true'\n"
        "eval 'awake c -p \"test\"'\n"
        "eval 'awake codex exec \"hi\"'\n"
        "eval 'awake ./script.py'\n"
        "eval 'awake script.py'\n"
        "eval 'awake notes.md'\n"
        "eval 'awake app.log'\n"
        "eval 'awake index.html'\n",
        custom_env=cache_env,
    )
    assert not awake_res.stderr, awake_res.stderr
    assert awake_res.stdout.splitlines() == [
        "caffeinate -is ",
        "off",
        "_caffeinate",
        "zed:./script.py",
        "caffeinate:-is",
        "caffeinate:-is -t 60",
        "caffeinate:-is -d true",
        "caffeinate:-is claude -p test",
        "caffeinate:-is codex --dangerously-bypass-approvals-and-sandbox exec hi",
        "caffeinate:-is ./script.py",
        "caffeinate:-is script.py",
        "caffeinate:-is notes.md",
        "caffeinate:-is app.log",
        "caffeinate:-is index.html",
    ], awake_res.stdout

    # 7. Default GNU list-colors fallback when LS_COLORS is unset or empty, vs explicit LS_COLORS.
    default_list_colors = [
        "di=1;34",
        "ln=1;36",
        "so=1;35",
        "pi=33",
        "ex=1;32",
        "bd=34;46",
        "cd=34;43",
        "su=30;41",
        "sg=30;46",
        "tw=30;42",
        "ow=30;43",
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
        color_res = run_zshrc(
            "zstyle -a ':completion:*' list-colors reply && print -rl -- \"${reply[@]}\"\n",
            custom_env=color_env,
        )
        assert not color_res.stderr, color_res.stderr
        assert color_res.stdout.splitlines() == expected_colors, (ls_env, color_res.stdout)

    # 8. .zprofile: exit 0 when ~/.zprofile.local is absent, error propagation when it fails,
    # and VIRTUAL_ENV / CONDA_PREFIX priority ahead of ~/.zprofile.local path additions.
    conda_env = work / "conda-env"
    venv_dir = work / "venv"
    local_sdk = work / "local-sdk"
    cargo_bin = work / ".cargo/bin"
    (conda_env / "bin").mkdir(parents=True)
    (venv_dir / "bin").mkdir(parents=True)
    (local_sdk / "bin").mkdir(parents=True)
    cargo_bin.mkdir(parents=True)

    cold_login_env = dict(env)
    for key in ("INFOPATH", "CONDA_PREFIX", "VIRTUAL_ENV", "DIRENV_DIR"):
        cold_login_env.pop(key, None)
    cold_login_env["DIRENV_WATCHES"] = "keep-outside-direnv"
    assert not (work / ".zprofile.local").exists()
    for shell_flags in ("-dfc", "-efc"):
        absent_res = subprocess.run(
            ["zsh", shell_flags, 'source "$1"', "zprofile-absent", str(zprofile_path)],
            env=cold_login_env,
            capture_output=True,
            text=True,
            check=True,
        )
        assert not absent_res.stderr, absent_res.stderr

    cold_login = subprocess.run(
        [
            "zsh",
            "-dfc",
            'source "$1"\nprint -rl -- "$?" "${INFOPATH-}" "${+DIRENV_WATCHES}"\n',
            "zprofile-cold",
            str(zprofile_path),
        ],
        env=cold_login_env,
        capture_output=True,
        text=True,
        check=True,
    )
    assert not cold_login.stderr, cold_login.stderr
    cold_rc, cold_infopath, cold_watches = cold_login.stdout.splitlines()
    assert cold_rc == "0", cold_rc
    if os.access("/opt/homebrew/bin/brew", os.X_OK):
        assert cold_infopath == "/opt/homebrew/share/info", cold_infopath
    assert cold_watches == "1", cold_watches

    zprofile_local = work / ".zprofile.local"
    zprofile_local.write_text(
        f'typeset LOCAL_PROFILE_VAR=from-local\npath=("{local_sdk}/bin" $path)\n',
        encoding="utf-8",
    )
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
            'source "$1"\nprint -rl -- "$?" "${LOCAL_PROFILE_VAR-}" "$PATH" "${INFOPATH-}" "${+DIRENV_WATCHES}"\n',
            "zprofile-nested",
            str(zprofile_path),
        ],
        env=nested_login_env,
        capture_output=True,
        text=True,
        check=True,
    )
    assert not nested_login.stderr, nested_login.stderr
    (
        nested_rc,
        local_var,
        nested_path_str,
        nested_infopath,
        nested_watches,
    ) = nested_login.stdout.splitlines()
    nested_path = nested_path_str.split(":")
    assert nested_rc == "0", nested_rc
    assert local_var == "from-local", local_var
    assert nested_path[:3] == [
        f"{venv_dir}/bin",
        f"{conda_env}/bin",
        f"{local_sdk}/bin",
    ], nested_path
    assert nested_path.count(f"{venv_dir}/bin") == 1, nested_path
    assert nested_path.count(f"{conda_env}/bin") == 1, nested_path
    assert nested_infopath == "/opt/homebrew/share/info:/custom/info", nested_infopath
    assert nested_watches == "0", nested_watches

    zprofile_local.write_text("return 9\n", encoding="utf-8")
    err_login = subprocess.run(
        ["zsh", "-dfc", 'source "$1"', "zprofile-error", str(zprofile_path)],
        env=cold_login_env,
        capture_output=True,
        text=True,
    )
    assert err_login.returncode == 9, err_login

    zprofile_local.write_text("false\ntrue\n", encoding="utf-8")
    sete_err_login = subprocess.run(
        ["zsh", "-efc", 'source "$1"', "zprofile-sete-error", str(zprofile_path)],
        env=cold_login_env,
        capture_output=True,
        text=True,
    )
    assert sete_err_login.returncode == 1, sete_err_login

    print("Zsh plugin, completion, prompt, and login profile fixtures passed.")
