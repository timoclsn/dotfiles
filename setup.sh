#!/bin/bash
# Links every config from this repo into place, installs the Homebrew packages and
# runs the first-time setup of tmux, Neovim and mise. Safe to run again.

set -u

DOTFILES="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_SUFFIX=".backup.$(date +%Y%m%d%H%M%S)"
FAILURES=()
LINKED=()

echo "Setting up from $DOTFILES"
# zsh, fish, tmux, Rex and claude-config-dir all hardcode this path
if [ "$DOTFILES" != "$HOME/Developer/personal/dotfiles" ]; then
  echo "WARNING: clone to ~/Developer/personal/dotfiles, other configs expect that path" >&2
fi

fail() {
  FAILURES+=("$1")
  echo "FAILED: $1" >&2
}

# link <source> <destination>
# Creates the parent directory and replaces an existing link. A real file or
# directory at the destination is moved aside instead of deleted.
link() {
  local src="$1" dest="$2"
  mkdir -p "${dest%/*}" || { fail "mkdir ${dest%/*}"; return; }
  if [ -e "$dest" ] && [ ! -L "$dest" ]; then
    mv "$dest" "$dest$BACKUP_SUFFIX" || { fail "back up $dest"; return; }
    echo "Moved existing $dest to $dest$BACKUP_SUFFIX"
  fi
  ln -sfn "$src" "$dest" && LINKED+=("$dest") || fail "link $dest"
}

# Homebrew is not on PATH yet on a fresh Mac
if ! command -v brew >/dev/null && [ -x /opt/homebrew/bin/brew ]; then
  eval "$(/opt/homebrew/bin/brew shellenv)"
fi

# Config directory symlinks
for name in alacritty btop ghostty fish lazygit fzf nvim rex bat; do
  link "$DOTFILES/$name" "$HOME/.config/$name"
done

# Only the config file; the directory may hold runtime state
link "$DOTFILES/mise/config.toml" "$HOME/.config/mise/config.toml"
link "$DOTFILES/hunk/config.toml" "$HOME/.config/hunk/config.toml"

# opencode
link "$DOTFILES/opencode/opencode.json" "$HOME/.config/opencode/opencode.json"
link "$DOTFILES/ai/AGENTS.md" "$HOME/.config/opencode/AGENTS.md"
for name in agent plugin command; do
  link "$DOTFILES/opencode/$name" "$HOME/.config/opencode/$name"
done
link "$DOTFILES/ai/skills" "$HOME/.config/opencode/skills"

# claude code (work login in ~/.claude, personal login in ~/.claude-personal; same config)
for claude_dir in "$HOME/.claude" "$HOME/.claude-personal"; do
  link "$DOTFILES/claude/settings.json" "$claude_dir/settings.json"
  link "$DOTFILES/claude/keybindings.json" "$claude_dir/keybindings.json"
  link "$DOTFILES/ai/AGENTS.md" "$claude_dir/CLAUDE.md"
  for name in commands hooks themes; do
    link "$DOTFILES/claude/$name" "$claude_dir/$name"
  done
  link "$DOTFILES/ai/skills" "$claude_dir/skills"
done

# git: identity per directory, see the includeIf rules in git/gitconfig
link "$DOTFILES/git/gitconfig" "$HOME/.gitconfig"
for name in personal steuerbot taxfix; do
  link "$DOTFILES/git/gitconfig-$name" "$HOME/.gitconfig-$name"
done

# Home directory symlinks
link "$DOTFILES/aider/.aider.conf.yml" "$HOME/.aider.conf.yml"
# Gitignored and per machine: only linked once it has been created here
[ -f "$DOTFILES/zsh/.env" ] && link "$DOTFILES/zsh/.env" "$HOME/.env"
link "$DOTFILES/ripgrep/.rgignore" "$HOME/.rgignore"
link "$DOTFILES/starship/starship.toml" "$HOME/.config/starship.toml"
link "$DOTFILES/tmux/tmux.conf" "$HOME/.tmux.conf"
link "$DOTFILES/wezterm/wezterm.lua" "$HOME/.wezterm.lua"
link "$DOTFILES/zsh/zshrc" "$HOME/.zshrc"
# Stops macOS `login` from printing "Last login: ..." in every new terminal
touch "$HOME/.hushlogin"

# codex
link "$DOTFILES/codex/config.toml" "$HOME/.codex/config.toml"
link "$DOTFILES/ai/AGENTS.md" "$HOME/.codex/AGENTS.md"
for name in prompts hooks; do
  link "$DOTFILES/codex/$name" "$HOME/.codex/$name"
done
link "$DOTFILES/ai/skills" "$HOME/.codex/skills"

# agents / pi
link "$DOTFILES/ai/skills" "$HOME/.agents/skills"
link "$DOTFILES/ai/AGENTS.md" "$HOME/.agents/AGENTS.md"
link "$HOME/.agents/AGENTS.md" "$HOME/.pi/agent/AGENTS.md"
link "$DOTFILES/pi/settings.json" "$HOME/.pi/agent/settings.json"
link "$DOTFILES/pi/extensions" "$HOME/.pi/agent/extensions"

# colima
link "$DOTFILES/colima/colima.yaml" "$HOME/.config/colima/default/colima.yaml"

# Scripts: every executable file in scripts/ (the rest are modules the others import)
for script in "$DOTFILES"/scripts/*; do
  [ -f "$script" ] && [ -x "$script" ] && link "$script" "$HOME/.local/bin/$(basename "${script%.ts}")"
done

echo "Symlinks created"

# Homebrew packages (only installs what's missing; update-tools handles upgrades)
if command -v brew >/dev/null; then
  # Fails when a package can't be installed, e.g. idb-companion needs the full Xcode.app
  brew bundle --no-upgrade --file="$DOTFILES/homebrew/Brewfile" || fail "brew bundle"
else
  echo "Homebrew is not installed, skipping packages and first-time setup of tmux, Neovim and mise"
fi

# tmux plugins: TPM installs them, and tmux-powerkit only loads plugins from its own
# folder, so our own powerkit plugins are linked in afterwards
if command -v tmux >/dev/null && command -v git >/dev/null; then
  if [ ! -d "$HOME/.tmux/plugins/tpm" ]; then
    git clone --depth 1 https://github.com/tmux-plugins/tpm "$HOME/.tmux/plugins/tpm" || fail "clone tpm"
  fi
  if [ -x "$HOME/.tmux/plugins/tpm/bin/install_plugins" ]; then
    "$HOME/.tmux/plugins/tpm/bin/install_plugins" || fail "install tmux plugins"
  fi
fi
POWERKIT_PLUGINS="$HOME/.tmux/plugins/tmux-powerkit/src/plugins"
if [ -d "$POWERKIT_PLUGINS" ]; then
  for plugin in "$DOTFILES"/tmux/powerkit/*.sh; do
    link "$plugin" "$POWERKIT_PLUGINS/$(basename "$plugin")"
  done
fi

# Neovim: the first start fetches the vim.pack plugins, then Mason installs its tools
# (a plain headless start does not install them). Headless nvim exits 0 even when a
# command errors, so turn errors into an exit code.
if command -v nvim >/dev/null; then
  nvim --headless +qa # fetches the plugins, so the Mason command exists on the next start
  nvim --headless "+lua local ok, err = pcall(vim.cmd.MasonToolsInstallSync) if not ok then print(err) vim.cmd.cquit() end" +qa \
    || fail "install Neovim plugins and tools"
fi

# Language runtimes from mise/config.toml
if command -v mise >/dev/null; then
  mise install || fail "mise install"
fi

# Links this script made that point nowhere
for dest in "${LINKED[@]}"; do
  [ -e "$dest" ] || fail "dangling link $dest"
done

echo
if [ "${#FAILURES[@]}" -gt 0 ]; then
  echo "Done with ${#FAILURES[@]} problem(s):" >&2
  printf '  - %s\n' "${FAILURES[@]}" >&2
  exit 1
fi
echo "Setup complete"
