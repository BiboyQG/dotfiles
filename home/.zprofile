typeset -U path PATH
typeset -TU INFOPATH infopath

# Static equivalent of `eval "$(brew shellenv)"` for the Apple Silicon prefix;
# .zshrc adds the zsh site-functions directory to fpath.
# The eval forks bash and ps to print constant text (~17 ms per login shell).
if [[ -x /opt/homebrew/bin/brew ]]; then
  export HOMEBREW_PREFIX=/opt/homebrew
  export HOMEBREW_CELLAR=/opt/homebrew/Cellar
  export HOMEBREW_REPOSITORY=/opt/homebrew
  path=(/opt/homebrew/bin /opt/homebrew/sbin $path)
  infopath=(/opt/homebrew/share/info $infopath)
  export INFOPATH
fi

path=("$HOME/bin" "$HOME/.local/bin" $path)
[[ -d "$HOME/.cargo/bin" ]] && path=("$HOME/.cargo/bin" $path)
[[ -n "${CONDA_PREFIX:-}" && -d "$CONDA_PREFIX/bin" ]] && path=("$CONDA_PREFIX/bin" $path)
[[ -n "${VIRTUAL_ENV:-}" && -d "$VIRTUAL_ENV/bin" ]] && path=("$VIRTUAL_ENV/bin" $path)
[[ -n "${DIRENV_DIR:-}" ]] && unset DIRENV_WATCHES

[[ -r "$HOME/.zprofile.local" ]] && source "$HOME/.zprofile.local"
