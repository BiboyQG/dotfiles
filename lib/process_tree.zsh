kill_process_trees() {
  local -aU roots=()
  local pid descendants
  for pid in "$@"; do
    [[ -n "$pid" ]] && roots+=("$pid")
  done
  (( ${#roots[@]} )) || return 0

  descendants="$(
    command ps -ax -o pid=,ppid= 2>/dev/null | command awk -v roots="${roots[*]}" '
      BEGIN {
        n = split(roots, r, " ")
        for (i = 1; i <= n; i++) {
          if (r[i] != "") {
            depth[r[i] + 0] = 0
          }
        }
      }
      {
        pid = $1 + 0
        ppid = $2 + 0
        parent[pid] = ppid
        pids[++count] = pid
      }
      END {
        changed = 1
        max_depth = 0
        while (changed) {
          changed = 0
          for (i = 1; i <= count; i++) {
            p = pids[i]
            pp = parent[p]
            if (!(p in depth) && (pp in depth)) {
              d = depth[pp] + 1
              depth[p] = d
              if (d > max_depth) max_depth = d
              changed = 1
            }
          }
        }
        for (d = max_depth; d >= 1; d--) {
          for (i = 1; i <= count; i++) {
            p = pids[i]
            if ((p in depth) && depth[p] == d) print p
          }
        }
      }
    '
  )" || descendants=""

  for pid in ${=descendants} "${roots[@]}"; do
    kill "$pid" >/dev/null 2>&1 || true
  done
  for pid in "${roots[@]}"; do
    wait "$pid" 2>/dev/null || true
  done
}
