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

if [[ -r "$HOME/.zprofile.local" ]]; then
  source "$HOME/.zprofile.local"
fi
() {
  if [[ -n "${CONDA_PREFIX:-}" && -d "$CONDA_PREFIX/bin" ]]; then
    path=("$CONDA_PREFIX/bin" $path)
  fi
  if [[ -n "${VIRTUAL_ENV:-}" && -d "$VIRTUAL_ENV/bin" ]]; then
    path=("$VIRTUAL_ENV/bin" $path)
  fi
  if [[ -n "${DIRENV_DIR:-}" ]]; then
    unset DIRENV_WATCHES
  fi
  return "$1"
} "$?"
