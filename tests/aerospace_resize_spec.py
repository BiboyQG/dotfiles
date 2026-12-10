"""Exercise resize hotkeys without moving any real AeroSpace windows."""
import fcntl
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest

sys.dont_write_bytecode = True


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
        local fmt="%{window-id}" prev_is_fmt=false
        for arg in "$@"; do
          if [[ "$prev_is_fmt" == true ]]; then
            fmt="$arg"
            prev_is_fmt=false
          elif [[ "$arg" == "--format" ]]; then
            prev_is_fmt=true
          fi
        done
        local id_tok='%{window-id}' layout_tok='%{window-layout}' fs_tok='%{window-is-fullscreen}'
        local out="${fmt//$id_tok/$focused}"
        out="${out//$layout_tok/${RESIZE_LAYOUT:-h_tiles}}"
        out="${out//$fs_tok/${RESIZE_FULLSCREEN:-false}}"
        print -r -- "$out"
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

run_test_predicate() {
  if (( $# != 4 )) || [[ "$2" != "%{window-id}" || "$3" != "=" ]]; then
    printf "unexpected mock test syntax: %s\n" "$*" >&2
    return 99
  fi
  local rhs="${(Q)4}" focused=""
  zsystem flock -f lock_fd "$root/state.lock"
  IFS= read -r focused < "$root/focused" || focused=""
  exec {lock_fd}>&-
  [[ "$focused" == "$rhs" ]]
}

skip_primary() {
  (( eval_idx <= ${#eval_tokens[@]} )) || return 99
  if [[ "${eval_tokens[$eval_idx]}" == "(" ]]; then
    local depth=1 tok
    eval_idx=$(( eval_idx + 1 ))
    while (( eval_idx <= ${#eval_tokens[@]} && depth > 0 )); do
      tok="${eval_tokens[$eval_idx]}"
      eval_idx=$(( eval_idx + 1 ))
      if [[ "$tok" == "(" ]]; then
        depth=$(( depth + 1 ))
      elif [[ "$tok" == ")" ]]; then
        depth=$(( depth - 1 ))
      fi
    done
    (( depth == 0 )) || return 99
    return 0
  fi
  local count=0 tok
  while (( eval_idx <= ${#eval_tokens[@]} )); do
    tok="${eval_tokens[$eval_idx]}"
    if [[ "$tok" == "&&" || "$tok" == "||" || "$tok" == "(" || "$tok" == ")" ]]; then
      break
    fi
    eval_idx=$(( eval_idx + 1 ))
    count=$(( count + 1 ))
  done
  (( count > 0 )) || return 99
}

eval_primary() {
  (( eval_idx <= ${#eval_tokens[@]} )) || return 99
  if [[ "${eval_tokens[$eval_idx]}" == "(" ]]; then
    eval_idx=$(( eval_idx + 1 ))
    local rc=0
    eval_list || rc=$?
    if [[ "${eval_tokens[$eval_idx]:-}" != ")" ]]; then
      printf "unmatched '(' in mock eval\n" >&2
      return 99
    fi
    eval_idx=$(( eval_idx + 1 ))
    return "$rc"
  fi
  local -a raw_words=()
  local tok
  while (( eval_idx <= ${#eval_tokens[@]} )); do
    tok="${eval_tokens[$eval_idx]}"
    if [[ "$tok" == "&&" || "$tok" == "||" || "$tok" == "(" || "$tok" == ")" ]]; then
      break
    fi
    raw_words+=("$tok")
    eval_idx=$(( eval_idx + 1 ))
  done
  if (( ${#raw_words[@]} == 0 )); then
    printf "empty command in mock eval\n" >&2
    return 99
  fi
  if [[ "${raw_words[1]}" == "test" ]]; then
    run_test_predicate "${raw_words[@]}"
    return $?
  fi
  local -a words=("${(@Q)raw_words}")
  run_subcommand "${words[@]}"
}

eval_list() {
  local rc=0 op
  eval_primary || rc=$?
  while (( eval_idx <= ${#eval_tokens[@]} )); do
    op="${eval_tokens[$eval_idx]}"
    if [[ "$op" != "&&" && "$op" != "||" ]]; then
      break
    fi
    eval_idx=$(( eval_idx + 1 ))
    if [[ ( "$op" == "&&" && "$rc" -eq 0 ) || ( "$op" == "||" && "$rc" -ne 0 ) ]]; then
      rc=0
      eval_primary || rc=$?
    else
      skip_primary || return $?
    fi
  done
  return "$rc"
}

if [[ "${1:-}" == "eval" ]]; then
  shift
  if [[ "${1:-}" == "--" ]]; then
    shift
  fi
  (( $# == 1 )) || exit 99
  eval_tokens=("${(z)1}")
  eval_idx=1
  eval_rc=0
  eval_list || eval_rc=$?
  if (( eval_idx <= ${#eval_tokens[@]} )); then
    printf "unexpected trailing token in mock eval: %s\n" "${eval_tokens[$eval_idx]}" >&2
    exit 99
  fi
  exit "$eval_rc"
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

    def set_state(self, focused, root=None):
        target = self.root if root is None else root
        with (target / "state.lock").open("a+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            text = f"{focused}\n" if focused is not None else ""
            (target / "focused").write_text(text)
            (target / "calls").write_text("")
            (target / "spawns").write_text("")

    def state(self, root=None):
        target = self.root if root is None else root
        with (target / "state.lock").open("a+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            raw_focused = (target / "focused").read_text().rstrip("\n")
            calls = []
            for line in (target / "calls").read_text().splitlines():
                label, focused, *args = line.split(SEP)
                calls.append({
                    "label": label,
                    "focused": focused or None,
                    "args": args,
                })
            spawns = []
            for line in (target / "spawns").read_text().splitlines():
                label, *args = line.split(SEP)
                spawns.append({"label": label, "args": args})
            return {
                "focused": raw_focused or None,
                "calls": calls,
                "spawns": spawns,
            }

    def start(self, direction="left", trace=False, root=None, **options):
        target = self.root if root is None else root
        env = dict(
            os.environ,
            AEROSPACE=str(self.mock),
            PYTHONDONTWRITEBYTECODE="1",
            TMPDIR=str(target),
            RESIZE_FIXTURE=str(target),
            **options,
        )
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

    def test_dimensions_and_boundary(self):
        cases = []
        for direction, dimension in (("left", "width"), ("right", "width"),
                                     ("up", "height"), ("down", "height")):
            for boundary in (False, True):
                case_root = self.root / f"case-{direction}-{int(boundary)}"
                case_root.mkdir()
                self.set_state("1", root=case_root)
                options = {"RESIZE_BOUNDARY": "1"} if boundary else {}
                process = self.start(direction, root=case_root, **options)
                cases.append((direction, dimension, boundary, case_root, process))

        for direction, dimension, boundary, case_root, process in cases:
            with self.subTest(direction=direction, boundary=boundary):
                self.finish(process)
                state = self.state(root=case_root)
                self.assertEqual(state["focused"], "1")
                expected_spawns = ["list-windows", "eval"]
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
                    [
                        "list-windows",
                        "--focused",
                        "--format",
                        "%{window-id} %{window-layout} %{window-is-fullscreen}",
                    ],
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

    def test_non_resizable_and_non_numeric_windows(self):
        for focused, options in (
            ("1", {"RESIZE_LAYOUT": "floating"}),
            ("1", {"RESIZE_FULLSCREEN": "true"}),
            ("1", {"RESIZE_LAYOUT": "floating", "RESIZE_FULLSCREEN": "true"}),
            ("abc", {}),
            ("-1", {}),
        ):
            with self.subTest(focused=focused, options=options):
                self.set_state(focused)
                self.finish(self.start(**options))
                state = self.state()
                self.assertEqual([spawn["args"][0] for spawn in state["spawns"]], ["list-windows"])
                self.assertEqual(len(state["calls"]), 1)

    def test_repeated_hotkey_drops_contender_without_queuing(self):
        first = self.start(RESIZE_LABEL="first", RESIZE_PAUSE="1")
        self.wait_for_command()
        self.assertEqual(self.state()["focused"], "2")
        second = self.start(trace=True, RESIZE_LABEL="second")
        second_stdout, second_stderr = second.communicate(timeout=5)
        self.assertEqual(second.returncode, 0, (second_stdout, second_stderr))
        self.assertIn("zsystem flock", second_stderr)
        self.assertNotIn("list-windows", second_stderr, "contender read the temporary probe focus")
        quiet = self.start(RESIZE_LABEL="quiet")
        quiet_stdout, quiet_stderr = quiet.communicate(timeout=5)
        self.assertEqual((quiet.returncode, quiet_stdout, quiet_stderr), (0, "", ""))
        self.assertFalse(any(call["label"] in {"second", "quiet"} for call in self.state()["calls"]))
        self.assertFalse(any(spawn["label"] in {"second", "quiet"} for spawn in self.state()["spawns"]))
        (self.root / "release-probe").touch()
        self.finish(first)
        state = self.state()
        resizes = [call["args"] for call in state["calls"] if call["args"][0] == "resize"]
        self.assertEqual(resizes, [["resize", "--window-id", "1", "width", "+50"]])
        self.assertEqual(state["focused"], "1")
        self.finish(self.start(RESIZE_LABEL="after"))
        resizes = [call["args"] for call in self.state()["calls"] if call["args"][0] == "resize"]
        self.assertEqual(resizes, [["resize", "--window-id", "1", "width", "+50"]] * 2)

    def test_lock_is_held_until_resize_finishes(self):
        first = self.start(RESIZE_LABEL="first", RESIZE_PAUSE_RESIZE="1")
        self.wait_for_command("resize")
        second = self.start(trace=True, RESIZE_LABEL="second")
        second_stdout, second_stderr = second.communicate(timeout=5)
        self.assertEqual(second.returncode, 0, (second_stdout, second_stderr))
        self.assertIn("zsystem flock", second_stderr)
        self.assertNotIn("list-windows", second_stderr)
        self.assertFalse(any(call["label"] == "second" for call in self.state()["calls"]))
        (self.root / "release-resize").touch()
        self.finish(first)
        resizes = [call["args"] for call in self.state()["calls"] if call["args"][0] == "resize"]
        self.assertEqual(resizes, [["resize", "--window-id", "1", "width", "+50"]])
        self.finish(self.start(RESIZE_LABEL="after"))

    def test_restore_failure_aborts_resize_and_releases_lock(self):
        self.finish(self.start(RESIZE_RESTORE_FAILURE="1"), expected=7)
        state = self.state()
        self.assertEqual([spawn["args"][0] for spawn in state["spawns"]], ["list-windows", "eval"])
        self.assertFalse(any(call["args"][0] == "resize" for call in state["calls"]))
        self.set_state("1")
        self.finish(self.start())

    def test_resize_failure_preserves_status_and_releases_lock(self):
        self.finish(self.start(RESIZE_FAILURE="1"), expected=9)
        interior_state = self.state()
        self.assertEqual(interior_state["focused"], "1")
        self.assertEqual(
            [spawn["args"][0] for spawn in interior_state["spawns"]],
            ["list-windows", "eval"],
        )
        self.assertEqual(
            interior_state["calls"][-1]["args"],
            ["resize", "--window-id", "1", "width", "+50"],
        )

        self.set_state("1")
        self.finish(self.start(RESIZE_BOUNDARY="1", RESIZE_FAILURE="1"), expected=9)
        boundary_state = self.state()
        self.assertEqual(boundary_state["focused"], "1")
        self.assertEqual(
            [spawn["args"][0] for spawn in boundary_state["spawns"]],
            ["list-windows", "eval"],
        )
        self.assertEqual(
            [call["args"] for call in boundary_state["calls"]],
            [
                [
                    "list-windows",
                    "--focused",
                    "--format",
                    "%{window-id} %{window-layout} %{window-is-fullscreen}",
                ],
                [
                    "focus",
                    "--boundaries",
                    "workspace",
                    "--boundaries-action",
                    "fail",
                    "--ignore-floating",
                    "left",
                ],
                ["resize", "--window-id", "1", "width", "-50"],
            ],
        )

        self.set_state("1")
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
