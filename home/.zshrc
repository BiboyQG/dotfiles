typeset -U path PATH fpath FPATH
unset NO_COLOR

setopt no_flow_control

ZINIT_HOME="${XDG_DATA_HOME:-${HOME}/.local/share}/zinit/zinit.git"
fpath=(/opt/homebrew/share/zsh/site-functions $fpath)
[[ -d "$HOME/.docker/completions" ]] && fpath=("$HOME/.docker/completions" $fpath)

if [[ -r "$ZINIT_HOME/zinit.zsh" ]]; then
	source "$ZINIT_HOME/zinit.zsh"
	ZINIT[ZCOMPDUMP_PATH]="${ZDOTDIR:-$HOME}/.zcompdump-${ZSH_VERSION}"

	ZSH_AUTOSUGGEST_MANUAL_REBIND=1
	zinit wait lucid blockf light-mode depth=1 \
		atclone'rm -f -- "${ZDOTDIR:-$HOME}"/.zcompdump*(N)' \
		atpull'zinit creinstall -q .; rm -f -- "${ZDOTDIR:-$HOME}"/.zcompdump*(N)' \
		for zsh-users/zsh-completions
	zinit wait lucid light-mode for \
		OMZL::git.zsh \
		atload"zicdreplay" OMZP::git
	zinit wait lucid light-mode depth=1 for \
		atload'if (( $+commands[fzf] )); then fzf_default_completion=fzf-tab-complete; _cached_init fzf --zsh; fi' \
			Aloxaf/fzf-tab \
		atload"_zsh_autosuggest_start" zsh-users/zsh-autosuggestions \
		compile'*.zsh;highlighters/*/*.zsh' zsh-users/zsh-syntax-highlighting
else
	print -u2 "zinit is not installed; rerun the dotfiles setup script"
fi

autoload -Uz compinit
() {
	setopt localoptions extendedglob
	local dump="${ZDOTDIR:-$HOME}/.zcompdump-${ZSH_VERSION}"
	if [[ -f "$dump" && -z "$dump"(#qN.mh+24) ]]; then
		compinit -C -d "$dump"
	else
		rm -f -- "$dump" "$dump.zwc"
		compinit -d "$dump"
	fi
	if [[ -f "$dump" && ( ! -f "$dump.zwc" || "$dump" -nt "$dump.zwc" ) ]]; then
		zcompile -U "$dump.$$.zwc" "$dump" && mv -f -- "$dump.$$.zwc" "$dump.zwc" \
			|| rm -f -- "$dump.$$.zwc"
	fi
}

if (( $+functions[zinit] )); then
	zinit cdreplay -q
fi

bindkey -e
bindkey '^p' history-search-backward
bindkey '^n' history-search-forward
autoload -Uz edit-command-line
zle -N edit-command-line
bindkey '^x^e' edit-command-line

HISTSIZE=10000
SAVEHIST=$HISTSIZE
setopt sharehistory
setopt hist_ignore_space
setopt hist_ignore_all_dups
setopt hist_save_no_dups
setopt hist_find_no_dups

zstyle ':completion:*' matcher-list 'm:{a-z}={A-Za-z}'
zstyle ':completion:*' list-colors "${(s.:.)LS_COLORS:-di=1;34:ln=1;36:so=1;35:pi=33:ex=1;32:bd=34;46:cd=34;43:su=30;41:sg=30;46:tw=30;42:ow=30;43}"
zstyle ':completion:*' menu no
zstyle ':fzf-tab:complete:cd:*' fzf-preview 'eza --color=always --icons=always $realpath'

# Cache tool init scripts keyed on the resolved binary path (which in Homebrew
# includes the Cellar version) and arguments to avoid forking on every shell start.
_cached_init() {
	local tool="$1"
	shift
	local cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/zsh"
	local cache="$cache_dir/$tool-init.zsh"
	local key="# v2 ${commands[$tool]:A}${*:+ $*}"
	local stamp=""
	local need_compile=0
	[[ -r "$cache" ]] && IFS= read -r stamp <"$cache"
	if [[ "$stamp" != "$key" ]]; then
		local init_script
		if init_script="$("$tool" "$@")" && mkdir -p -- "$cache_dir"; then
			init_script="$key"$'\n'"$init_script"
			if [[ "$tool" == starship ]]; then
				() {
					setopt localoptions extendedglob
					local -a match mbegin mend
					init_script="${init_script/(#b)($'\n'PROMPT2=)\"(\$\([^$'\n']##\))\"/${match[1]}${(qq)match[2]}}"
				}
			fi
			if print -r -- "$init_script" >| "$cache.tmp.$$" \
				&& mv -f -- "$cache.tmp.$$" "$cache"; then
				need_compile=1
			else
				rm -f -- "$cache.tmp.$$"
			fi
		fi
	fi
	if [[ -r "$cache" ]]; then
		if (( need_compile )) || [[ ! -f "$cache.zwc" || "$cache" -nt "$cache.zwc" ]]; then
			zcompile -U "$cache.$$.zwc" "$cache" && mv -f -- "$cache.$$.zwc" "$cache.zwc" \
				|| rm -f -- "$cache.$$.zwc"
		fi
		source "$cache"
	fi
}
(( $+commands[starship] )) && _cached_init starship init zsh
(( $+commands[zoxide] )) && _cached_init zoxide init --cmd cd zsh
if ! (( $+functions[zinit] )) && (( $+commands[fzf] )); then
	_cached_init fzf --zsh
fi
if (( $+commands[direnv] )); then
	_cached_init direnv hook zsh
	if (( $+functions[_direnv_hook] )); then
		functions -c _direnv_hook _direnv_hook_orig
		_direnv_hook() {
			if [[ -z "${DIRENV_DIR:-}" ]]; then
				local dir="${PWD:A}"
				while [[ ! -f "$dir/.envrc" ]]; do
					[[ "$dir" == / || -z "$dir" ]] && return 0
					dir="${dir:h}"
				done
			fi
			_direnv_hook_orig "$@"
		}
	fi
fi
if [[ -n "${RPROMPT:-}" ]]; then
	_starship_rprompt="$RPROMPT"
	_starship_sync_rprompt() {
		if (( ${STARSHIP_CMD_STATUS:-0} != 0 || ${STARSHIP_DURATION:-0} >= 3000 || ${STARSHIP_JOBS_COUNT:-0} >= 1 || $+DIRENV_DIR || $+YAZI_LEVEL || $+VIRTUAL_ENV )) \
			|| [[ -n "${CONDA_DEFAULT_ENV:-}" && "$CONDA_DEFAULT_ENV" != base ]]; then
			RPROMPT="$_starship_rprompt"
		else
			RPROMPT=""
		fi
	}
	autoload -Uz add-zsh-hook
	add-zsh-hook precmd _starship_sync_rprompt
	add-zsh-hook chpwd _starship_sync_rprompt
	_starship_sync_rprompt
fi

alias ll="eza -alh --icons=auto --color=auto"
alias s="fastfetch"
alias l="lazygit"
alias tn="tmux new -s"
alias ta="tmux attach"
alias tls="tmux ls"
alias c="claude"
alias codex="codex --dangerously-bypass-approvals-and-sandbox"
alias cat="bat"

alias -s md='$=EDITOR'
alias -s txt=bat
alias -s log=bat
alias -s py='$=EDITOR'
alias -s html=open

bindkey -s '^xgc' 'git commit -m ""\C-b'

function y() {
	local tmp cwd ret=0
	tmp="$(mktemp -t "yazi-cwd.XXXXXX")" || return
	yazi "$@" --cwd-file="$tmp" || ret=$?
	if [[ -r "$tmp" ]]; then
		IFS= read -r -d '' cwd < "$tmp" || true
		if [[ -n "$cwd" && "$cwd" != "$PWD" ]]; then
			builtin cd -- "$cwd" || ret=$?
		fi
	fi
	rm -f -- "$tmp"
	return "$ret"
}

export EDITOR="zed --wait"
