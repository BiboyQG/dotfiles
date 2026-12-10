"""Exercise resize hotkeys without moving any real AeroSpace windows."""
import fcntl
import os
from pathlib import Path
import select
import signal
import subprocess
import sys
import tempfile
import time
import unittest


ROOT = Path(sys.argv[1]).resolve()
SCRIPT = ROOT / "home/.config/aerospace/scripts/resize-edge"
SEP = "\x1f"
MOCK = r'''#!/bin/zsh -df
set -euo pipefail
zmodload zsh/system zsh/zselect

root="$RESIZE_FIXTURE"
label="${RESIZE_LABEL:-single}"
sep=$'\x1f'

(( $# )) || exit 99
zsystem flock -f lock_fd "$root/state.lock"
print -r -- "${label}${sep}${(pj:\x1f:)@}" >> "$root/spawns"
exec {lock_fd}>&-

run_subcommand() {
  if [[ "${1:-}" == "echo" ]]; then
    shift
    if [[ "${1:-}" == "--" ]]; then
      shift
    fi
    print -r -- "$*"
    return 0
  fi

  local code=0 pause="" focused="" has_window_id=false arg
  for arg in "$@"; do
    if [[ "$arg" == "--window-id" ]]; then
      has_window_id=true
      break
    fi
  done

  zsystem flock -f lock_fd "$root/state.lock"
  IFS= read -r focused < "$root/focused" || focused=""
  print -r -- "${label}${sep}${focused}${sep}${(pj:\x1f:)@}" >> "$root/calls"

  case "${1:-}" in
    list-windows)
      if [[ -n "$focused" ]]; then
        print -r -- "$focused"
      fi
      ;;
    focus)
      if [[ "$has_window_id" == false ]]; then
        if [[ -n "${RESIZE_BOUNDARY:-}" ]]; then
          code=1
        else
          focused="$(( focused + 1 ))"
          print -r -- "$focused" > "$root/focused"
        fi
        if [[ -n "${RESIZE_PAUSE:-}" ]]; then
          pause="probe"
        fi
      else
        if [[ -n "${RESIZE_RESTORE_FAILURE:-}" ]]; then
          code=7
        else
          focused="${@: -1}"
          print -r -- "$focused" > "$root/focused"
        fi
      fi
      ;;
    resize)
      if [[ -n "${RESIZE_FAILURE:-}" ]]; then
        code=9
      fi
      if [[ -n "${RESIZE_PAUSE_RESIZE:-}" ]]; then
        pause="resize"
      fi
      ;;
    *)
      exec {lock_fd}>&-
      printf "unexpected mock command: %s\n" "$*" >&2
      return 99
      ;;
  esac
  exec {lock_fd}>&-

  if [[ -n "$pause" ]]; then
    : > "$root/${pause}-ready"
    typeset -F SECONDS=0
    while [[ ! -e "$root/release-${pause}" ]]; do
      if (( SECONDS > 10 )); then
        printf "fixture command was not released: %s\n" "$pause" >&2
        return 98
      fi
      zselect -t 1 || true
    done
  fi
  return "$code"
}

if [[ "${1:-}" == "eval" ]]; then
  shift
  if [[ "${1:-}" == "--" ]]; then
    shift
  fi
  parts=("${(@s: && :)1}")
  for part in "${parts[@]}"; do
    words=("${(@Q)${(z)part}}")
    run_subcommand "${words[@]}"
  done
  exit 0
fi

run_subcommand "$@"
'''


class ResizeTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="dotfiles-resize-spec-")
        self.root = Path(self.temp.name)
        self.mock = self.root / "aerospace"
        self.mock.write_text(MOCK)
        self.mock.chmod(0o755)
        self.set_state("1")
        self.processes = []

    def tearDown(self):
        for process in self.processes:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.communicate(timeout=5)
        self.temp.cleanup()

    def set_state(self, focused):
        with (self.root / "state.lock").open("a+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            text = f"{focused}\n" if focused is not None else ""
            (self.root / "focused").write_text(text)
            (self.root / "calls").write_text("")
            (self.root / "spawns").write_text("")

    def state(self):
        with (self.root / "state.lock").open("a+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            raw_focused = (self.root / "focused").read_text().rstrip("\n")
            calls = []
            for line in (self.root / "calls").read_text().splitlines():
                label, focused, *args = line.split(SEP)
                calls.append({
                    "label": label,
                    "focused": focused or None,
                    "args": args,
                })
            spawns = []
            for line in (self.root / "spawns").read_text().splitlines():
                label, *args = line.split(SEP)
                spawns.append({"label": label, "args": args})
            return {
                "focused": raw_focused or None,
                "calls": calls,
                "spawns": spawns,
            }

    def start(self, direction="left", trace=False, **options):
        env = dict(os.environ, AEROSPACE=str(self.mock), TMPDIR=str(self.root),
                   RESIZE_FIXTURE=str(self.root), **options)
        command = (["/bin/zsh", "-x"] if trace else []) + [str(SCRIPT), direction]
        process = subprocess.Popen(command, env=env, stdout=subprocess.PIPE,
                                   stderr=subprocess.PIPE, text=True, start_new_session=True)
        self.processes.append(process)
        return process

    def finish(self, process, expected=0):
        stdout, stderr = process.communicate(timeout=5)
        self.assertEqual(process.returncode, expected, (stdout, stderr))

    def wait_for_command(self, command="probe"):
        deadline = time.monotonic() + 5
        while not (self.root / (command + "-ready")).exists():
            self.assertLess(time.monotonic(), deadline, command + " did not start")
            time.sleep(0.005)

    def wait_for_contender(self, process):
        # Observe acquisition with xtrace so the test does not race the second
        # process's startup. Reading focus before acquisition is itself a bug.
        deadline = time.monotonic() + 5
        trace = ""
        while "zsystem flock" not in trace:
            remaining = deadline - time.monotonic()
            self.assertGreater(remaining, 0, trace)
            ready, _, _ = select.select([process.stderr], [], [], remaining)
            self.assertTrue(ready, trace)
            chunk = os.read(process.stderr.fileno(), 4096).decode()
            self.assertTrue(chunk, trace)
            trace += chunk
            self.assertNotIn("list-windows", trace, "contender read the temporary probe focus")

    def test_dimensions_and_boundary(self):
        for direction, dimension in (("left", "width"), ("right", "width"),
                                     ("up", "height"), ("down", "height")):
            for boundary in (False, True):
                with self.subTest(direction=direction, boundary=boundary):
                    self.set_state("1")
                    options = {"RESIZE_BOUNDARY": "1"} if boundary else {}
                    self.finish(self.start(direction, **options))
                    state = self.state()
                    self.assertEqual(state["focused"], "1")
                    expected_spawns = (
                        ["list-windows", "eval", "resize"]
                        if boundary
                        else ["list-windows", "eval"]
                    )
                    self.assertEqual(
                        [spawn["args"][0] for spawn in state["spawns"]],
                        expected_spawns,
                    )
                    probe_focus = [
                        "focus",
                        "--boundaries",
                        "workspace",
                        "--boundaries-action",
                        "fail",
                        "--ignore-floating",
                        direction,
                    ]
                    expected_calls = [
                        ["list-windows", "--focused", "--format", "%{window-id}"],
                        probe_focus,
                    ]
                    if not boundary:
                        expected_calls.append(["focus", "--window-id", "1"])
                    expected_calls.append([
                        "resize",
                        "--window-id",
                        "1",
                        dimension,
                        "-50" if boundary else "+50",
                    ])
                    self.assertEqual(
                        [call["args"] for call in state["calls"]],
                        expected_calls,
                    )

    def test_empty_workspace_and_invalid_direction(self):
        self.set_state(None)
        self.finish(self.start())
        self.assertEqual(len(self.state()["calls"]), 1)
        self.set_state("1")
        self.finish(self.start("invalid"), expected=2)
        self.assertEqual(self.state()["calls"], [])

    def test_repeated_hotkey_waits_for_original_focus(self):
        first = self.start(RESIZE_LABEL="first", RESIZE_PAUSE="1")
        self.wait_for_command()
        self.assertEqual(self.state()["focused"], "2")
        second = self.start(trace=True, RESIZE_LABEL="second")
        self.wait_for_contender(second)
        self.assertFalse(any(call["label"] == "second" for call in self.state()["calls"]))
        (self.root / "release-probe").touch()
        self.finish(first)
        self.finish(second)
        state = self.state()
        resizes = [call["args"] for call in state["calls"] if call["args"][0] == "resize"]
        self.assertEqual(resizes, [["resize", "--window-id", "1", "width", "+50"]] * 2)
        self.assertEqual(state["focused"], "1")

    def test_lock_is_held_until_resize_finishes(self):
        first = self.start(RESIZE_LABEL="first", RESIZE_PAUSE_RESIZE="1")
        self.wait_for_command("resize")
        second = self.start(trace=True, RESIZE_LABEL="second")
        self.wait_for_contender(second)
        self.assertFalse(any(call["label"] == "second" for call in self.state()["calls"]))
        (self.root / "release-resize").touch()
        self.finish(first)
        self.finish(second)

    def test_restore_failure_aborts_resize_and_releases_lock(self):
        self.finish(self.start(RESIZE_RESTORE_FAILURE="1"), expected=7)
        self.assertFalse(any(call["args"][0] == "resize" for call in self.state()["calls"]))
        self.set_state("1")
        self.finish(self.start())

    def test_resize_failure_preserves_status_and_releases_lock(self):
        self.finish(self.start(RESIZE_FAILURE="1"), expected=9)
        self.assertEqual(self.state()["focused"], "1")
        self.finish(self.start(RESIZE_BOUNDARY="1", RESIZE_FAILURE="1"), expected=9)
        self.assertEqual(self.state()["focused"], "1")
        self.finish(self.start())

    def test_termination_restores_focus_and_releases_lock(self):
        process = self.start(RESIZE_PAUSE="1")
        self.wait_for_command()
        os.killpg(process.pid, signal.SIGTERM)
        self.finish(process, expected=143)
        self.assertEqual(self.state()["focused"], "1")
        self.assertFalse(any(call["args"][0] == "resize" for call in self.state()["calls"]))
        self.finish(self.start())

    def test_sigkill_does_not_leave_a_stale_lock(self):
        process = self.start(RESIZE_PAUSE="1")
        self.wait_for_command()
        os.killpg(process.pid, signal.SIGKILL)
        self.finish(process, expected=-signal.SIGKILL)
        self.set_state("1")
        self.finish(self.start())


if __name__ == "__main__":
    unittest.main(argv=[sys.argv[0]])
