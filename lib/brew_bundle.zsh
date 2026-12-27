brew_bundle_taps() {
  local brewfile="$1"
  ruby - "$brewfile" <<'RUBY'
taps = []
undeclared_taps = []
untrusted = []
dsl = Object.new
dsl.define_singleton_method(:tap) do |name, *_args, **_opts|
  parts = name.to_s.split("/", -1)
  if parts.length != 2 || parts.any?(&:empty?)
    abort "Invalid Brewfile tap name: #{name}"
  end
  taps << name unless taps.include?(name)
end
check_entry = lambda do |kind, name, **opts|
  parts = name.to_s.split("/")
  next unless parts.length == 3
  normalized = "#{parts[0].downcase}/#{parts[1].downcase.delete_prefix('homebrew-')}"
  declared = taps.any? do |entry|
    owner, repo = entry.split("/", 2)
    "#{owner.downcase}/#{repo.downcase.delete_prefix('homebrew-')}" == normalized
  end
  undeclared_taps << "#{kind} #{name}" unless declared
  untrusted << "#{kind} #{name}" unless opts[:trusted] == true
end
dsl.define_singleton_method(:brew) { |name, **opts| check_entry.call(:brew, name, **opts) }
dsl.define_singleton_method(:cask) { |name, **opts| check_entry.call(:cask, name, **opts) }
dsl.instance_eval(File.read(ARGV[0]), ARGV[0])
abort "Brewfile entries with undeclared taps: #{undeclared_taps.join(', ')}" unless undeclared_taps.empty?
abort "Tap-qualified Brewfile entries missing trusted: true: #{untrusted.join(', ')}" unless untrusted.empty?
taps.each { |name| puts name }
RUBY
}

brew_bundle_cask_skip() {
  local apps_dir="${1:-/Applications}"
  local -aU skip=(${=HOMEBREW_BUNDLE_CASK_SKIP:-})
  local pair cask installed_output installed_cask model
  local -a present_casks=()
  local -A installed_casks=()
  local -a unmanaged_apps=(
    "zed:$apps_dir/Zed.app"
    "mos:$apps_dir/Mos.app"
    "orbstack:$apps_dir/OrbStack.app"
  )

  for pair in "${unmanaged_apps[@]}"; do
    [[ -d "${pair#*:}" ]] && present_casks+=("${pair%%:*}")
  done
  if (( ${#present_casks[@]} )); then
    installed_output="$(brew list --cask)" || return 1
    for installed_cask in "${(@f)installed_output}"; do
      [[ -n "$installed_cask" ]] && installed_casks[$installed_cask]=1
    done
    for cask in "${present_casks[@]}"; do
      (( ${+installed_casks[$cask]} )) || skip+=("$cask")
    done
  fi

  # Mos smooths the mouse wheel on the Mac Studio; the MacBook Pro has no
  # mouse and scrolls with Homerow. The marketing name ("Mac Studio",
  # "MacBook Pro") is used because hw.model would need the model identifier
  # of every generation.
  if ! model="$(system_profiler SPHardwareDataType -json \
    | plutil -extract 'SPHardwareDataType.0.machine_name' raw -o - -)" \
    || [[ -z "$model" ]]; then
    printf 'Could not read the Mac model name for the Mos cask skip.\n' >&2
    return 1
  fi
  [[ "$model" == "Mac Studio" ]] || skip+=(mos)
  print -r -- "${skip[*]}"
}

brew_bundle_report_extras() {
  local brewfile="$1"
  local output line exit_code=0
  local in_cache_cleanup=0 has_heading=0 has_notice=0 has_error=0
  local -a kept_lines=()

  # Cleanup lists what is installed but not declared; it ignores
  # HOMEBREW_BUNDLE_CASK_SKIP, so the skip list is not computed here.
  output="$(brew bundle cleanup --file="$brewfile" --formula --cask --tap </dev/null 2>&1)" || exit_code=$?
  if [[ -n "$output" ]]; then
    for line in "${(@f)output}"; do
      [[ -z "$line" ]] && continue
      if [[ "$line" == (Error:|fatal:)* ]]; then
        has_error=1
        in_cache_cleanup=0
        kept_lines+=("$line")
      elif [[ "$line" == "Would untap:" || "$line" == "Would uninstall "?*":" ]]; then
        has_heading=1
        in_cache_cleanup=0
        kept_lines+=("$line")
      elif [[ "$line" == 'Would `brew cleanup`:' ]]; then
        in_cache_cleanup=1
      elif [[ "$line" == 'Run `brew bundle cleanup --force` to make these changes.' ]]; then
        has_notice=1
        in_cache_cleanup=0
        (( has_heading )) && kept_lines+=("$line")
      elif (( ! in_cache_cleanup )); then
        kept_lines+=("$line")
      fi
    done
  fi

  if (( exit_code == 0 )); then
    (( ${#kept_lines[@]} )) && print -rl -- "${kept_lines[@]}"
    return 0
  fi

  # Exit 1 also covers failures before the dry-run report is complete. Only
  # accept the completed report, including Homebrew's final action notice.
  if (( exit_code == 1 && has_heading && has_notice && ! has_error )); then
    print -rl -- "${kept_lines[@]}"
    return 0
  fi
  [[ -z "$output" ]] || print -r -- "$output"
  printf 'WARN: Optional Homebrew cleanup audit did not complete (exit %s).\n' "$exit_code" >&2
  return "$exit_code"
}

brew_check_linkage() {
  local output line header="" printed=0 exit_code=0

  # linkage lives in dev-cmd/, which otherwise turns on homebrew.devcmdrun in
  # Homebrew's Git config; --test prints a header per keg even with --quiet.
  output="$(HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_DEV_CMD_RUN=1 \
    brew linkage --test </dev/null 2>&1)" || exit_code=$?
  (( exit_code == 0 )) && return 0

  if [[ -n "$output" ]]; then
    for line in "${(@f)output}"; do
      if [[ "$line" == "==> Checking "* && "$line" == *" linkage" ]]; then
        header="$line"
        continue
      fi
      [[ -z "$line" && -n "$header" ]] && continue
      if [[ -n "$header" ]]; then
        print -r -- "$header"
        header=""
      fi
      print -r -- "$line"
      printed=1
    done >&2
    if (( ! printed )); then
      print -r -- "$output" >&2
    fi
  fi
  return "$exit_code"
}
