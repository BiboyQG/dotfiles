"""Verify ws-sync metadata mirroring, Git synchronization, and prune safety guards."""
from __future__ import annotations

import sys

sys.dont_write_bytecode = True

import importlib.machinery
import importlib.util
import os
import py_compile
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(sys.argv[1]).resolve()
WS_SYNC = ROOT / "home/bin/ws-sync"


def git(cwd: Path, *args: str) -> str:
    env = dict(
        os.environ,
        GIT_AUTHOR_NAME="Test",
        GIT_AUTHOR_EMAIL="test@example.com",
        GIT_COMMITTER_NAME="Test",
        GIT_COMMITTER_EMAIL="test@example.com",
        GIT_CONFIG_GLOBAL="/dev/null",
        GIT_CONFIG_NOSYSTEM="1",
    )
    res = subprocess.run(
        ["git", "-C", str(cwd), *args],
        env=env,
        text=True,
        capture_output=True,
        check=True,
    )
    return res.stdout.strip()


def init_bare_and_clone(bares: Path, name: str, dest: Path, branch: str = "main") -> Path:
    bare = bares / f"{name}.git"
    bare.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        ["git", "init", "--bare", "--quiet", f"--initial-branch={branch}", str(bare)],
        check=True,
    )
    dest.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        ["git", "clone", "--quiet", str(bare), str(dest)],
        text=True,
        capture_output=True,
        check=True,
    )
    git(dest, "checkout", "-b", branch)
    (dest / "README.md").write_text(f"# {name}\n", encoding="utf-8")
    git(dest, "add", "README.md")
    git(dest, "commit", "--quiet", "-m", "init")
    git(dest, "push", "--quiet", "-u", "origin", branch)
    return bare


def write_mock_ssh(bin_dir: Path) -> Path:
    ssh_path = bin_dir / "ssh"
    ssh_path.write_text(
        "#!/usr/bin/env python3\n"
        "import subprocess, sys\n"
        "args = sys.argv[1:]\n"
        "i = 0\n"
        "while i < len(args):\n"
        "    if args[i] == '-o':\n"
        "        i += 2\n"
        "    elif args[i].startswith('-'):\n"
        "        i += 1\n"
        "    else:\n"
        "        break\n"
        "host = args[i]\n"
        "remote_cmd = ' '.join(args[i + 1:])\n"
        "if host == 'unreachable@host':\n"
        "    sys.stderr.write('ssh: connect to host unreachable: Operation timed out\\n')\n"
        "    raise SystemExit(255)\n"
        "res = subprocess.run(['/bin/sh', '-c', remote_cmd])\n"
        "raise SystemExit(res.returncode)\n",
        encoding="utf-8",
    )
    ssh_path.chmod(0o755)
    return ssh_path


assert os.access(WS_SYNC, os.X_OK), "home/bin/ws-sync must be executable"

with tempfile.TemporaryDirectory(prefix="dotfiles-ws-sync-spec-") as tmp:
    work = Path(tmp).resolve()
    py_compile.compile(str(WS_SYNC), cfile=str(work / "ws-sync.pyc"), doraise=True)

    mock_bin = work / "bin"
    mock_bin.mkdir()
    write_mock_ssh(mock_bin)

    bares = work / "bares"
    local_ws = work / "studio-ws"
    remote_ws = work / "mbp-ws"
    local_ws.mkdir()
    remote_ws.mkdir()

    env = dict(
        os.environ,
        PATH=f"{mock_bin}:{os.environ['PATH']}",
        GIT_AUTHOR_NAME="Test",
        GIT_AUTHOR_EMAIL="test@example.com",
        GIT_COMMITTER_NAME="Test",
        GIT_COMMITTER_EMAIL="test@example.com",
        GIT_CONFIG_GLOBAL="/dev/null",
        GIT_CONFIG_NOSYSTEM="1",
    )

    def run_ws_sync(*extra_args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
        res = subprocess.run(
            [
                sys.executable,
                "-B",
                str(WS_SYNC),
                "--host",
                "mock@mbp",
                "--workspace",
                str(local_ws),
                "--remote-workspace",
                str(remote_ws),
                *extra_args,
            ],
            env=env,
            text=True,
            capture_output=True,
        )
        if check and res.returncode != 0:
            raise AssertionError(f"ws-sync failed ({res.returncode}):\n{res.stdout}\n{res.stderr}")
        return res

    # CLI help and self-sync guard.
    help_res = subprocess.run(
        [sys.executable, "-B", str(WS_SYNC), "--help"],
        env=env,
        text=True,
        capture_output=True,
        check=True,
    )
    assert "--dry-run" in help_res.stdout and "--force-prune" in help_res.stdout

    same_res = subprocess.run(
        [
            sys.executable,
            "-B",
            str(WS_SYNC),
            "--host",
            "mock@mbp",
            "--workspace",
            str(local_ws),
            "--remote-workspace",
            str(local_ws),
        ],
        env=env,
        text=True,
        capture_output=True,
    )
    assert same_res.returncode == 2 and "resolve to the same directory" in same_res.stderr

    # URL normalization and canonical origin comparison.
    loader = importlib.machinery.SourceFileLoader("ws_sync_mod", str(WS_SYNC))
    spec = importlib.util.spec_from_loader("ws_sync_mod", loader)
    assert spec and spec.loader
    ws_sync_mod = importlib.util.module_from_spec(spec)
    sys.modules["ws_sync_mod"] = ws_sync_mod
    spec.loader.exec_module(ws_sync_mod)
    assert not (ROOT / "home/bin/__pycache__").exists()
    assert (
        ws_sync_mod.normalize_clone_url("https://github.com/BiboyQG/SysPilot-arXiv")
        == "git@github.com:BiboyQG/SysPilot-arXiv.git"
    )
    assert (
        ws_sync_mod.canonical_origin("https://github.com/BiboyQG/SysPilot-arXiv")
        == ws_sync_mod.canonical_origin("git@github.com:BiboyQG/SysPilot-arXiv.git")
    )

    # Populate metadata, oversized doc (>16 MiB), local-only phone_case, Studio-only runs, and repos.
    (local_ws / "AGENTS.md").write_text("# Workspace v1\n", encoding="utf-8")
    (local_ws / "CLAUDE.md").write_text("@AGENTS.md\n", encoding="utf-8")
    (local_ws / ".ignore").write_text("!personal/\n", encoding="utf-8")
    (local_ws / "personal").mkdir()
    (local_ws / "personal/.stignore").write_text("**/node_modules\n", encoding="utf-8")

    (local_ws / "projects/phone_case").mkdir(parents=True)
    (local_ws / "projects/phone_case/.env.local").write_text("TOKEN=secret\n", encoding="utf-8")

    (local_ws / "research/syspilot/docs").mkdir(parents=True)
    (local_ws / "research/syspilot/AGENTS.md").write_text("syspilot guide\n", encoding="utf-8")
    (local_ws / "research/syspilot/docs/arch.md").write_text("arch v1\n", encoding="utf-8")
    (remote_ws / "research/syspilot/docs").mkdir(parents=True)
    (remote_ws / "research/syspilot/docs/stale.md").write_text("remove me\n", encoding="utf-8")
    # Oversized doc file present on both machines must NOT be deleted on remote when skipped locally.
    big_payload = b"x" * (16 * 1024 * 1024 + 64)
    (local_ws / "research/syspilot/docs/deck.pptx").write_bytes(big_payload)
    (remote_ws / "research/syspilot/docs/deck.pptx").write_bytes(big_payload)

    (local_ws / "research/syspilot/runs/exp1").mkdir(parents=True)
    (local_ws / "research/syspilot/runs/exp1/out.json").write_text("{}\n", encoding="utf-8")

    bare_app = init_bare_and_clone(bares, "app", local_ws / "projects/app", branch="main")
    subprocess.run(
        ["git", "clone", "--quiet", str(bare_app), str(remote_ws / "projects/app")],
        text=True,
        capture_output=True,
        check=True,
    )
    (local_ws / "projects/app/README.md").write_text("# app v2\n", encoding="utf-8")
    git(local_ws / "projects/app", "commit", "--quiet", "-am", "v2")

    init_bare_and_clone(bares, "paper", local_ws / "research/syspilot/paper", branch="feat/camera-ready")

    # Symlink collision & origin mismatch guards on remote.
    init_bare_and_clone(bares, "link-collide", local_ws / "projects/link-collide")
    (remote_ws / "projects").mkdir(exist_ok=True)
    (remote_ws / "projects/link-collide").symlink_to(work / "nowhere")

    init_bare_and_clone(bares, "origin-check", local_ws / "projects/origin-check")
    init_bare_and_clone(bares, "foreign-origin", remote_ws / "projects/origin-check")

    # Remote-only directories covering every prune safety guard:
    # 1. clean pushed repo -> pruned
    init_bare_and_clone(bares, "old-clean", remote_ws / "projects/old-clean")
    # 2. repo hiding untracked files via status.showUntrackedFiles=no -> blocked
    init_bare_and_clone(bares, "old-hidden-untracked", remote_ws / "projects/old-hidden-untracked")
    git(remote_ws / "projects/old-hidden-untracked", "config", "status.showUntrackedFiles", "no")
    (remote_ws / "projects/old-hidden-untracked/untracked.txt").write_text("wip\n", encoding="utf-8")
    # 3. unpushed side-branch repo -> blocked
    init_bare_and_clone(bares, "old-unpushed", remote_ws / "research/sidh/old-unpushed")
    git(remote_ws / "research/sidh/old-unpushed", "checkout", "-b", "side-wip")
    (remote_ws / "research/sidh/old-unpushed/wip.py").write_text("x = 1\n", encoding="utf-8")
    git(remote_ws / "research/sidh/old-unpushed", "add", "wip.py")
    git(remote_ws / "research/sidh/old-unpushed", "commit", "--quiet", "-m", "local side commit")
    git(remote_ws / "research/sidh/old-unpushed", "checkout", "--quiet", "main")
    # 4. outer clean repo containing a nested gitignored repo with unpushed work -> blocked
    init_bare_and_clone(bares, "old-nested", remote_ws / "projects/old-nested")
    (remote_ws / "projects/old-nested/.gitignore").write_text("vendor/\n", encoding="utf-8")
    git(remote_ws / "projects/old-nested", "add", ".gitignore")
    git(remote_ws / "projects/old-nested", "commit", "--quiet", "-m", "ignore vendor")
    git(remote_ws / "projects/old-nested", "push", "--quiet")
    init_bare_and_clone(bares, "inner-sub", remote_ws / "projects/old-nested/vendor/inner")
    (remote_ws / "projects/old-nested/vendor/inner/local.txt").write_text("sub wip\n", encoding="utf-8")
    # 5. repo with linked git worktree -> blocked
    init_bare_and_clone(bares, "old-wt", remote_ws / "projects/old-wt")
    git(remote_ws / "projects/old-wt", "worktree", "add", "--quiet", "-b", "wt-branch", str(work / "ext-wt"))
    git(remote_ws / "projects/old-wt", "push", "--quiet", "-u", "origin", "wt-branch")
    # 6. research/ & projects/ remote-only non-git directories -> BOTH blocked without --force-prune!
    (remote_ws / "projects/laptop-notes").mkdir(parents=True)
    (remote_ws / "projects/laptop-notes/todo.md").write_text("keep me\n", encoding="utf-8")
    (remote_ws / "research/new-idea").mkdir(parents=True)
    (remote_ws / "research/new-idea/outline.md").write_text("idea\n", encoding="utf-8")
    (remote_ws / "research/syspilot/laptop-scratch").mkdir(parents=True)
    (remote_ws / "research/syspilot/laptop-scratch/exp.py").write_text("pass\n", encoding="utf-8")

    # Dry-run must preview actions without mutating remote or pushing local commits.
    dry = run_ws_sync("--dry-run")
    assert "[dry-run] push projects/app" in dry.stdout
    assert "[dry-run] clone on remote: research/syspilot/paper [feat/camera-ready]" in dry.stdout
    assert "[dry-run] prune on remote: projects/old-clean" in dry.stdout
    assert "remote path exists and is not a Git repository: projects/link-collide" in dry.stderr
    assert "remote origin mismatch" in dry.stderr
    for protected in (
        "projects/old-hidden-untracked",
        "research/sidh",
        "projects/old-nested",
        "projects/old-wt",
        "projects/laptop-notes",
        "research/new-idea",
        "research/syspilot/laptop-scratch",
    ):
        assert f"blocked remote prune for {protected}" in dry.stderr, (protected, dry.stderr)
    assert not (remote_ws / "AGENTS.md").exists()
    assert (remote_ws / "projects/old-clean").exists()

    # Live sync executes push, pull, clone, metadata mirror, and safe prune while keeping all protected dirs.
    live = run_ws_sync()
    assert "[pushed] projects/app" in live.stdout
    assert "[updated] projects/app" in live.stdout
    assert "[cloned] research/syspilot/paper" in live.stdout
    assert "[pruned] projects/old-clean" in live.stdout
    assert "local skip (local non-git directory): projects/phone_case" in live.stdout

    assert (remote_ws / "AGENTS.md").read_text(encoding="utf-8") == "# Workspace v1\n"
    assert (remote_ws / "personal/.stignore").read_text(encoding="utf-8") == "**/node_modules\n"
    assert (remote_ws / "research/syspilot/AGENTS.md").read_text(encoding="utf-8") == "syspilot guide\n"
    assert (remote_ws / "research/syspilot/docs/arch.md").read_text(encoding="utf-8") == "arch v1\n"
    assert (remote_ws / "research/syspilot/docs/deck.pptx").stat().st_size == len(big_payload)
    assert not (remote_ws / "research/syspilot/docs/stale.md").exists()
    assert not (remote_ws / "research/syspilot/runs").exists()
    assert not (remote_ws / "projects/phone_case").exists()
    assert (local_ws / "projects/phone_case/.env.local").read_text(encoding="utf-8") == "TOKEN=secret\n"

    assert (remote_ws / "projects/app/README.md").read_text(encoding="utf-8") == "# app v2\n"
    assert git(remote_ws / "research/syspilot/paper", "symbolic-ref", "--short", "HEAD") == "feat/camera-ready"

    assert not (remote_ws / "projects/old-clean").exists()
    assert (remote_ws / "projects/old-hidden-untracked/untracked.txt").exists()
    assert (remote_ws / "research/sidh/old-unpushed").exists()
    assert (remote_ws / "projects/old-nested/vendor/inner/local.txt").exists()
    assert (remote_ws / "projects/old-wt").exists()
    assert (remote_ws / "projects/laptop-notes/todo.md").exists()
    assert (remote_ws / "research/new-idea/outline.md").exists()
    assert (remote_ws / "research/syspilot/laptop-scratch/exp.py").exists()

    # Dirty remote checkout must NOT be overwritten when local pushes v3.
    (remote_ws / "projects/app/README.md").write_text("# dirty laptop edit\n", encoding="utf-8")
    (local_ws / "projects/app/README.md").write_text("# app v3\n", encoding="utf-8")
    git(local_ws / "projects/app", "commit", "--quiet", "-am", "v3")
    dirty_sync = run_ws_sync()
    assert "skipped remote update (dirty working tree on remote): projects/app" in dirty_sync.stderr
    assert (remote_ws / "projects/app/README.md").read_text(encoding="utf-8") == "# dirty laptop edit\n"

    # --force-prune removes remote non-git directories while still protecting dirty/unpushed/worktree Git repos!
    forced = run_ws_sync("--force-prune")
    assert "[pruned] projects/laptop-notes" in forced.stdout
    assert "[pruned] research/new-idea" in forced.stdout
    assert "[pruned] research/syspilot/laptop-scratch" in forced.stdout
    assert not (remote_ws / "projects/laptop-notes").exists()
    assert not (remote_ws / "research/new-idea").exists()
    assert not (remote_ws / "research/syspilot/laptop-scratch").exists()
    assert (remote_ws / "projects/old-hidden-untracked").exists()
    assert (remote_ws / "research/sidh/old-unpushed").exists()
    assert (remote_ws / "projects/old-nested").exists()
    assert (remote_ws / "projects/old-wt").exists()

    # Remote ahead of local: unpushed warns (push on remote first), pushed notes (pull locally), neither counted as in-sync.
    (remote_ws / "research/syspilot/paper/README.md").write_text("# paper from laptop\n", encoding="utf-8")
    git(remote_ws / "research/syspilot/paper", "commit", "--quiet", "-am", "laptop commit")
    unpushed_ahead = run_ws_sync("--dry-run")
    assert "remote has unpushed commits ahead of local (push on remote first): research/syspilot/paper" in unpushed_ahead.stderr
    assert "0/4 repos already in sync" in unpushed_ahead.stdout

    # --fetch with unpushed remote commit ahead of origin must warn instead of falsely reporting [updated].
    fetch_unpushed = run_ws_sync("--fetch")
    assert "remote has unpushed commits ahead of origin: research/syspilot/paper" in fetch_unpushed.stderr
    assert "[updated] research/syspilot/paper" not in fetch_unpushed.stdout

    git(remote_ws / "research/syspilot/paper", "push", "--quiet")
    pushed_ahead = run_ws_sync("--dry-run")
    assert "update on remote: research/syspilot/paper" not in pushed_ahead.stdout
    assert "remote is ahead of local (run git pull locally): research/syspilot/paper" in pushed_ahead.stdout
    assert "0/4 repos already in sync" in pushed_ahead.stdout

    # Local Git repo colliding with remote non-Git directory must NOT descend and prune remote children.
    init_bare_and_clone(bares, "finance", local_ws / "research/Finance-RSI")
    init_bare_and_clone(bares, "finance-sub", remote_ws / "research/Finance-RSI/subrepo")
    collide_res = run_ws_sync()
    assert "remote path exists and is not a Git repository: research/Finance-RSI" in collide_res.stderr
    assert (remote_ws / "research/Finance-RSI/subrepo/README.md").exists()

    # Protected STUDIO_ONLY_REL_PATHS descendant must block pruning even under --force-prune.
    (remote_ws / "research/spreadsheet-rl/SheetArena/data").mkdir(parents=True)
    (remote_ws / "research/spreadsheet-rl/SheetArena/data/raw.parquet").write_text("rows\n", encoding="utf-8")
    studio_guard = run_ws_sync("--force-prune")
    assert "blocked remote prune for research/spreadsheet-rl: contains protected path(s)" in studio_guard.stderr
    assert (remote_ws / "research/spreadsheet-rl/SheetArena/data/raw.parquet").exists()

    # Parent symlink on DIRECT_REPOS (personal/banghao -> external) must be blocked cleanly without crash.
    init_bare_and_clone(bares, "cv", local_ws / "personal/banghao/cv")
    ext_dir = work / "external-banghao"
    init_bare_and_clone(bares, "ext-cv", ext_dir / "cv")
    (remote_ws / "personal").mkdir(exist_ok=True)
    (remote_ws / "personal/banghao").symlink_to(ext_dir)
    sym_parent = run_ws_sync()
    assert "remote path conflict" in sym_parent.stderr

print("Workspace sync fixtures passed.")
