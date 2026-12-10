_zinit_plain_log() {
  setopt localoptions extendedglob
  # zinit colors plugin names when $TERM has a color terminfo entry; match CSI
  # byte ranges in the C locale rather than UTF-8 collation order.
  local LC_ALL=C esc=$'\e' cr=$'\r' lf=$'\n' text=""
  local -a lines
  [[ -r "$1" ]] || return 1
  IFS= read -r -d '' text <"$1" || true
  text="${text//${esc}\[[0-\?]#[ -\/]#[@-\~]/}"
  text="${text//\{[a-z0-9_-]##\}/}"
  text="${text//$cr/$lf}"
  # zinit lists each new upstream commit as "<date> <hash> <subject>"; commit
  # subjects such as "Fix error: ..." or "Updating org/plugin" are not status.
  lines=("${(@f)text}")
  lines=("${(@)lines:#[0-9](#c4)-[0-9](#c2)-[0-9](#c2) [0-9a-f](#c7,)(|[^[:alnum:]_]*)}")
  REPLY="${(F)lines}"
}

zinit_update_succeeded() {
  local update_log="$1"
  local exit_code="$2"
  local LC_ALL=C REPLY="" pattern
  # Bulk updates can exit 1 from their final completion refresh, before printing
  # a summary. Check diagnostics here and each Git checkout below instead.
  (( exit_code == 0 || exit_code == 1 )) || return 1
  _zinit_plain_log "$update_log" || return 1
  pattern='(^|[[:space:]])(fatal:|error([[:space:]]*#?[0-9]+)?:|curl:[[:space:]]*\([0-9]+\)|'
  pattern+='command not found:|permission denied|clone failed|download failed)|'
  pattern+=$'warning:[^\n]*(update|hook)[^\n]*returned|could not resolve|unable to access|'
  pattern+='not possible to fast-forward|failed to (connect|download|fetch|update)'
  if [[ "${(L)REPLY}" =~ $pattern ]]; then
    return 1
  fi
}

verify_zinit_checkouts() {
  local plugins_dir="$1"
  local update_log="$2"
  local plugin revision_output plugin_id framed REPLY=""
  local -a revisions
  local verified=0
  _zinit_plain_log "$update_log" || return 1
  framed=$'\n'"$REPLY"$'\n'
  for plugin in "$plugins_dir"/*(N/); do
    [[ -d "$plugin/.git" ]] || continue
    plugin_id="${plugin:t}"
    plugin_id="${plugin_id//---//}"
    if [[ "$framed" != *$'\n'"Updating $plugin_id"$'\n'* ]]; then
      printf "Zinit did not reach plugin: %s\n" "$plugin_id" >&2
      return 1
    fi
    revision_output="$(git -C "$plugin" rev-parse 'HEAD^{commit}' '@{upstream}^{commit}' 2>/dev/null)" || {
      printf "Cannot verify zinit plugin upstream: %s\n" "$plugin" >&2
      return 1
    }
    revisions=("${(@f)revision_output}")
    if (( ${#revisions[@]} != 2 )) || [[ "${revisions[1]}" != "${revisions[2]}" ]]; then
      printf "Zinit plugin did not reach its fetched upstream: %s\n" "$plugin" >&2
      return 1
    fi
    verified=$((verified + 1))
  done
  (( verified > 0 ))
}
