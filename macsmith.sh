#!/usr/bin/env zsh

# macsmith - Standalone system and dev environment maintenance script
# Usage: macsmith [update|verify|versions|upgrade]

# Read the complete script before execution so self-upgrade can replace the file safely.
{

# nvm.sh declares `local VERSION` twice in one function (at the top of nvm()
# and again in its reinstall-packages case); zsh prints "VERSION=''" on the
# second declaration unless TYPESET_SILENT is set, and that line surfaced in
# `update` output. Nothing here relies on a bare `typeset name` echoing a value.
setopt typeset_silent

# Colors for output (honor the NO_COLOR convention — https://no-color.org)
if [[ -n "${NO_COLOR:-}" ]]; then
  readonly GREEN='' BLUE='' RED='' YELLOW='' NC=''
else
  readonly GREEN='\033[0;32m'
  readonly BLUE='\033[0;34m'
  readonly RED='\033[0;31m'
  readonly YELLOW='\033[1;33m'
  readonly NC='\033[0m' # No Color
fi

# SYSTEM COMPATIBILITY

_check_macos_compatibility() {
  # Verify we're running on macOS
  if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "ERROR: This script is designed for macOS only"
    return 1
  fi
  
  # Detect architecture
  local arch=""
  case "$(uname -m)" in
    x86_64) arch="Intel" ;;
    arm64) arch="Apple Silicon" ;;
    *) arch="Unknown" ;;
  esac
  
  echo "${GREEN}[macOS]${NC} Detected: macOS ($arch)"
  
  # Check for Homebrew
  local HOMEBREW_PREFIX="$(_detect_brew_prefix)"
  if [[ -z "$HOMEBREW_PREFIX" ]]; then
    echo "  ${RED}WARNING:${NC} Homebrew not detected - some features may not work"
  else
    echo "  Homebrew found at: $HOMEBREW_PREFIX"
  fi
  
  # Check available disk space
  if command -v df >/dev/null 2>&1; then
    local available_space=$(df -Pg . 2>/dev/null | awk 'NR==2 {print $4}' || echo "")
    if [[ -n "$available_space" ]] && [[ "$available_space" =~ ^[0-9]+$ ]] && [[ "$available_space" -lt 1 ]]; then
      echo "  ${RED}WARNING:${NC} Low disk space detected ($available_space GB available)"
    fi
  fi
}

# Detect Homebrew installation prefix
_detect_brew_prefix() {
  if [[ -d /opt/homebrew ]]; then
    echo /opt/homebrew
  elif [[ -d /usr/local/Homebrew ]] || [[ -x /usr/local/bin/brew ]]; then
    echo /usr/local
  else
    echo ""
  fi
}

# Enforce HTTPS, TLS 1.2, and HTTP failure handling for remote fetches.
_curl_safe() {
  curl --proto '=https' --proto-redir '=https' --tlsv1.2 --fail "$@"
}

_ensure_system_path() {
  local required_paths=(/usr/bin /bin /usr/sbin /sbin)
  local path_entry=""
  for path_entry in "${required_paths[@]}"; do
    case ":$PATH:" in
      *":$path_entry:"*) ;;
      *) PATH="$path_entry:$PATH" ;;
    esac
  done
  export PATH
}

_is_disabled() {
  local value="${1:-}"
  case "${value:l}" in
    0|false|no|off|disable|disabled)
      return 0
      ;;
  esac
  return 1
}

# Require explicit true values before destructive runtime-version cleanup.
_is_enabled() {
  local value="${1:-}"
  case "${value:l}" in
    1|true|yes|on|enable|enabled)
      return 0
      ;;
  esac
  return 1
}

_project_file_marker_in_dir() {
  local dir="${1:-${PWD:-$(pwd)}}"
  local marker=""
  local project_markers=(
    .git
    package.json package-lock.json npm-shrinkwrap.json yarn.lock pnpm-lock.yaml bun.lock bun.lockb
    Gemfile Gemfile.lock
    go.mod go.sum
    requirements.txt requirements.lock pyproject.toml poetry.lock Pipfile Pipfile.lock
    Cargo.toml Cargo.lock
    composer.json composer.lock
    mix.exs mix.lock
    pom.xml build.gradle settings.gradle gradle.lockfile
    .swift-version Package.swift Package.resolved
    .python-version .nvmrc .node-version .ruby-version .tool-versions
  )

  for marker in "${project_markers[@]}"; do
    if [[ -e "$dir/$marker" ]]; then
      echo "$marker"
      return 0
    fi
  done

  return 1
}

# Check if we're in a project directory (not home directory)
# Returns 0 if in project directory, 1 if in home directory or other location
_is_project_directory() {
  local current_dir="${PWD:-$(pwd)}"
  local home_dir="${HOME:-}"

  # If we're in home directory, it's not a project (global packages are OK to update)
  if [[ "$current_dir" == "$home_dir" ]]; then
    return 1  # Not a project directory
  fi

  # Walk ancestors for project markers without treating HOME as a project root.
  local dir="$current_dir"
  while [[ -n "$dir" && "$dir" != "/" && "$dir" != "$home_dir" ]]; do
    if _project_file_marker_in_dir "$dir" >/dev/null 2>&1; then
      return 0  # Project directory (marker found here or in an ancestor)
    fi
    dir="${dir:h}"  # zsh: parent directory
  done

  return 1  # Not a project directory
}

# Return the highest marked project ancestor below HOME.
_find_project_root() {
  local dir="${1:-${PWD:-$(pwd)}}"
  local home_dir="${HOME:-}"
  local root=""
  while [[ -n "$dir" && "$dir" != "/" && "$dir" != "$home_dir" ]]; do
    if _project_file_marker_in_dir "$dir" >/dev/null 2>&1; then
      root="$dir"  # keep walking — the outermost marker-bearing dir wins
    fi
    dir="${dir:h}"  # zsh: parent directory
  done
  echo "$root"
}

# Check if Python is system Python (should not be modified)
_is_system_python() {
  local python_path="$1"
  [[ -z "$python_path" ]] && return 1
  
  # Check if it's in system directories
  case "$python_path" in
    /usr/bin/python*|/System/Library/Frameworks/Python.framework/*)
      return 0
      ;;
  esac
  
  # Check if it's a symlink pointing to system Python
  if [[ -L "$python_path" ]]; then
    local resolved=$(readlink -f "$python_path" 2>/dev/null || readlink "$python_path" 2>/dev/null || echo "")
    case "$resolved" in
      /usr/bin/python*|/System/Library/Frameworks/Python.framework/*)
        return 0
        ;;
    esac
  fi
  
  return 1
}

_is_homebrew_python() {
  local python_path="$1"
  [[ -z "$python_path" ]] && return 1

  local brew_prefix="$(_detect_brew_prefix)"
  [[ -z "$brew_prefix" ]] && return 1

  case "$python_path" in
    "$brew_prefix"/*)
      return 0
      ;;
  esac

  if [[ -L "$python_path" ]]; then
    local resolved=$(readlink -f "$python_path" 2>/dev/null || readlink "$python_path" 2>/dev/null || echo "")
    case "$resolved" in
      "$brew_prefix"/*)
        return 0
        ;;
    esac
  fi

  return 1
}

# Check if Ruby is system Ruby (should not be modified)
_is_system_ruby() {
  local ruby_path="$1"
  [[ -z "$ruby_path" ]] && return 1
  
  # Check if it's in system directories
  case "$ruby_path" in
    /usr/bin/ruby|/System/Library/Frameworks/Ruby.framework/*)
      return 0
      ;;
  esac
  
  # Check if it's a symlink pointing to system Ruby
  if [[ -L "$ruby_path" ]]; then
    local resolved=$(readlink -f "$ruby_path" 2>/dev/null || readlink "$ruby_path" 2>/dev/null || echo "")
    case "$resolved" in
      /usr/bin/ruby|/System/Library/Frameworks/Ruby.framework/*)
        return 0
        ;;
    esac
  fi
  
  return 1
}

# RUBY GEM COMPATIBILITY

# Bounded probe with closed stdin: some gem binaries (typeprof) never return on an
# unknown flag, and an unbounded probe hangs the whole update run.
_probe_gem_executable() {
  local exe="$1" flag
  for flag in --version -v --help; do
    if _timeout 10 "$exe" "$flag" </dev/null >/dev/null 2>&1; then
      return 0
    fi
  done
  return 1
}

# A CLI can exit non-zero on --version/-v/--help without being broken: minitest 6's `minitest`
# is a test runner that ignores those flags and fails outside a project with no ./test. So a
# gem whose probe fails counts as broken only when it cannot load: its native extensions are
# not built for this Ruby, it cannot be activated, or its executable's interpreter is gone.
_gem_loads() {
  local gem_name="$1" exe_path="${2:-}"
  _timeout 30 ruby -rrubygems -e '
    name, exe = ARGV
    spec = (Gem::Specification.find_by_name(name) rescue exit(1))
    exit(1) if spec.missing_extensions?
    begin
      gem name
    rescue Gem::LoadError
      exit(1)
    end
    if exe && !exe.empty? && File.file?(exe)
      first = File.open(exe, &:gets).to_s
      if first.start_with?("#!")
        interpreter = first[2..].strip.split(/\s+/).first
        exit(1) unless interpreter && File.executable?(interpreter)
      end
    end
  ' -- "$gem_name" "$exe_path" </dev/null >/dev/null 2>&1
}

_fix_all_ruby_gems() {
  echo "${GREEN}[Ruby]${NC} Auto-fixing Ruby gems for compatibility..."
  
  if ! command -v ruby >/dev/null 2>&1; then
    echo "  ERROR: Ruby not found, skipping gem fix"
    return 1
  fi
  
  local current_ruby="$(ruby -v | cut -d' ' -f2)"
  echo "  Current Ruby version: $current_ruby"
  
  # Get all installed gems
  local installed_gems=($(gem list --no-versions 2>/dev/null || true))
  
  if [[ ${#installed_gems[@]} -eq 0 ]]; then
    echo "  No gems found to check"
    return 0
  fi
  
  echo "  Checking ${#installed_gems[@]} installed gems..."
  
  local fixed_count=0
  local failed_count=0
  local problematic_gems=()
  local working_gems=0
  
  
  # Check each gem for issues
  for gem in "${installed_gems[@]}"; do
    # Match Ruby's exact default-gem annotation before skipping uninstall checks.
    if gem list "$gem" 2>/dev/null | grep -qE '\(default:'; then
      ((working_gems++))
      continue
    fi
    
    # Check if gem executable exists and works.
    # Read executable names from the gemspec rather than development scaffolding paths.
    local gem_executable=""
    gem_executable="$(ruby -rrubygems -e \
      'spec = (Gem::Specification.find_by_name(ARGV[0]) rescue exit); puts(spec.executables.first || "")' \
      -- "$gem" 2>/dev/null)"
    
    # Check if gem is problematic
    local is_problematic=false
    
    # Check if gem has executables and test them
    if [[ -n "$gem_executable" ]]; then
      # Check if executable is in PATH
      if command -v "$gem_executable" >/dev/null 2>&1; then
        # Test if the executable actually works
        if _probe_gem_executable "$gem_executable"; then
          ((working_gems++))
        elif _gem_loads "$gem" "$(command -v "$gem_executable")"; then
          # It loads; the CLI just has no flag that exits 0 here (a test runner, for one).
          ((working_gems++))
        else
          is_problematic=true
          echo "  DETECTED: $gem executable is broken"
        fi
      else
        # Executable not in PATH - might be problematic
        is_problematic=true
        echo "  DETECTED: $gem executable not found in PATH"
      fi
    else
      # Gems without executables are considered working
      ((working_gems++))
    fi
    
    if [[ "$is_problematic" == true ]]; then
      # Check if gem is already in problematic_gems array
      local already_listed=false
      for existing_gem in "${problematic_gems[@]}"; do
        if [[ "$existing_gem" == "$gem" ]]; then
          already_listed=true
          break
        fi
      done
      
      if [[ "$already_listed" == false ]]; then
        problematic_gems+=("$gem")
      fi
      
      echo "  FIXING: $gem..."
      
      # Reinstall in place so a failed repair does not first remove the gem.
      if _timeout 180 gem install "$gem" --force --no-user-install --no-document 2>/dev/null; then
        ((fixed_count++))
        echo "    SUCCESS: Fixed $gem"
        # Pruning old versions of the repaired gem is opt-in (never uninstall by default).
        if _is_enabled "${MACSMITH_CLEAN_GEM:-}"; then
          gem cleanup "$gem" 2>/dev/null || true
        fi
      else
        echo "    ${RED}WARNING:${NC} Failed to fix $gem (left untouched)"
        ((failed_count++))
      fi
    fi
  done
  
  # Reinstall gems from Gemfile if it exists
  # BUT: Only if we're NOT in a project directory (to avoid modifying project files)
  # If Gemfile is in home directory, it's for global gems (OK to update)
  if [[ -f "Gemfile" ]]; then
    if _is_project_directory; then
      echo "  ${BLUE}INFO:${NC} Gemfile found in project directory - skipping bundle install"
      echo "  ${BLUE}INFO:${NC} This script maintains system tools, not project dependencies"
      echo "  ${BLUE}INFO:${NC} Run 'bundle install' manually in your project directory if needed"
    else
      # Gemfile in home directory or other non-project location - OK to update (global gems)
      echo "  BUNDLE: Reinstalling gems from Gemfile (global installation)..."
      if ! _timeout 180 bundle install 2>/dev/null; then
        echo "    ${RED}WARNING:${NC} Bundle install failed"
        ((failed_count++))
      fi
    fi
  fi
  
  # Pruning old gem versions is opt-in (never uninstall by default).
  if _is_enabled "${MACSMITH_CLEAN_GEM:-}"; then
    echo "  CLEANUP: Clearing gem cache..."
    gem cleanup 2>/dev/null || true
  fi
  
  if [[ $fixed_count -gt 0 ]]; then
    echo "  SUCCESS: Fixed $fixed_count problematic gems ($working_gems working properly)"
  else
    echo "  SUCCESS: All $working_gems gems are working properly"
  fi
  
  # Refresh command hash table after gem changes
  hash -r 2>/dev/null || true
  (( failed_count == 0 ))
}

# PYTHON COMPATIBILITY

_conda_update_base() {
  # Update the base environment and report failures through zsh dynamic scope.
  local conda_errors=()

  local conda_update_output=""
  local conda_update_exit_code=0
  if conda info | grep -qi "channel.*defaults"; then
    conda_update_output="$(conda update -n base -c defaults conda -y 2>&1)" || conda_update_exit_code=$?
  else
    conda_update_output="$(conda update -n base conda -y 2>&1)" || conda_update_exit_code=$?
  fi
  if [[ $conda_update_exit_code -eq 0 ]]; then
    if echo "$conda_update_output" | grep -qiE "(downloading|installing|updating|changed|upgraded)"; then
      echo "  conda updated successfully"
    elif echo "$conda_update_output" | grep -qiE "(already|up to date|All requested packages already installed)"; then
      echo "  ${BLUE}INFO:${NC} conda is already up to date"
    else
      echo "  ${BLUE}INFO:${NC} conda checked (may already be up to date)"
    fi
  else
    conda_errors+=("conda_update")
    echo "  ${RED}WARNING:${NC} conda update failed (exit code: $conda_update_exit_code)"
  fi

  local conda_packages_output=""
  local conda_packages_exit_code=0
  conda_packages_output="$(conda update --all -y 2>&1)" || conda_packages_exit_code=$?
  if [[ $conda_packages_exit_code -eq 0 ]]; then
    if echo "$conda_packages_output" | grep -qiE "(downloading|installing|updating|changed|upgraded|will be)"; then
      echo "  conda packages updated successfully"
    elif echo "$conda_packages_output" | grep -qiE "(already|up to date|All requested packages already installed)"; then
      echo "  ${BLUE}INFO:${NC} conda packages are already up to date"
    else
      echo "  ${BLUE}INFO:${NC} conda packages checked (may already be up to date)"
    fi
  else
    conda_errors+=("conda_packages")
    echo "  ${RED}WARNING:${NC} Some conda packages failed to update (exit code: $conda_packages_exit_code)"
  fi

  conda clean --all -y 2>/dev/null || conda_errors+=("conda_clean")

  if [[ ${#conda_errors[@]} -gt 0 ]]; then
    echo "  conda issues: ${conda_errors[*]}"
    _update_failed=1
  fi
}

_nix_profile_count() {
  # Count Nix package headers with a fallback for one-line profile output.
  local out
  out="$(nix profile list 2>/dev/null)" || { echo 0; return 0; }
  [[ -z "$out" ]] && { echo 0; return 0; }
  local n
  n="$(printf '%s\n' "$out" | grep -cE '^[[:space:]]*Name:')"
  if [[ "$n" -gt 0 ]]; then
    echo "$n"
  else
    printf '%s\n' "$out" | grep -c .
  fi
}

# Inspect the pyenv interpreter being replaced, not whatever python3 is first on PATH.
_check_python_upgrade_compatibility() {
  local current_version="${1:-}" target_version="${2:-}"

  echo "${GREEN}[Python]${NC} Checking package compatibility before upgrade..."
  local incompatible_packages=()

  local current_bin=""
  if [[ -n "$current_version" && "$current_version" != "system" ]]; then
    current_bin="${PYENV_ROOT:-$HOME/.pyenv}/versions/$current_version/bin/python3"
    [[ -x "$current_bin" ]] || current_bin=""
  fi

  if [[ -n "$current_bin" && -n "$target_version" ]]; then
    echo "  Checking pip packages in Python $current_version..."
    local _py_incompat=""
    # Evaluate Requires-Python as a specifier set: ">=3.9, !=3.9.0" is not an upper bound.
    _py_incompat="$("$current_bin" - "$target_version" <<'PY' 2>/dev/null || true
import sys
try:
    from importlib.metadata import distributions
    try:
        from packaging.specifiers import SpecifierSet
        from packaging.version import Version
    except ImportError:
        from pip._vendor.packaging.specifiers import SpecifierSet
        from pip._vendor.packaging.version import Version
    target = Version(sys.argv[1])
except Exception:
    raise SystemExit(0)
for dist in distributions():
    name = dist.metadata.get("Name") or ""
    req = dist.metadata.get("Requires-Python") or ""
    if not name or not req:
        continue
    try:
        if not SpecifierSet(req).contains(target, prereleases=True):
            print(name + "\t" + req)
    except Exception:
        pass
PY
)"
    if [[ -n "$_py_incompat" ]]; then
      while IFS=$'\t' read -r _pkg _req; do
        [[ -z "$_pkg" ]] && continue
        echo "  ${RED}WARNING:${NC} $_pkg does not support Python $target_version (Requires-Python: $_req)"
        incompatible_packages+=("$_pkg")
      done <<< "$_py_incompat"
    fi
  else
    echo "  ${BLUE}INFO:${NC} No pyenv-managed pip packages to check"
  fi

  # pipx venvs keep their own interpreter, so a new pyenv version cannot break them.
  if command -v pipx >/dev/null 2>&1; then
    local pipx_packages="$(pipx list --short 2>/dev/null | grep -v '^$' || true)"
    if [[ -n "$pipx_packages" ]]; then
      local pipx_count=$(echo "$pipx_packages" | wc -l | tr -d ' ')
      echo "  Checking pipx packages... ($pipx_count packages found)"
      echo "  ${BLUE}INFO:${NC} pipx packages are isolated and should be safe to upgrade Python"
    fi
  fi

  if [[ ${#incompatible_packages[@]} -gt 0 ]]; then
    echo "  ERROR: Incompatible packages found:"
    for package in "${incompatible_packages[@]}"; do
      echo "    - pip: $package"
    done
    return 1
  fi
  echo "  SUCCESS: All packages are compatible with new Python version"
  return 0
}

# GO HELPERS

# Remove the legacy version-locked Homebrew Go block from .zprofile.
_remove_go_permanent() {
  local zprofile="$HOME/.zprofile"
  local marker="# Managed by macsmith - Go configuration"
  [[ -f "$zprofile" ]] || return 0
  grep -q "$marker" "$zprofile" 2>/dev/null || return 0
  local real_zprofile
  real_zprofile="$(_resolve_dotfile "$zprofile")" || return 1

  local backup="${zprofile}.backup-$(date +%Y%m%d%H%M%S)"
  if ! cp -p "$zprofile" "$backup"; then
    echo "  ${RED}ERROR:${NC} could not back up $zprofile; refusing to modify it" >&2
    return 1
  fi

  local temp_file old_umask mode
  old_umask="$(umask)"
  umask 077
  if ! temp_file="$(mktemp "${real_zprofile}.macsmith.XXXXXX")"; then
    umask "$old_umask"
    return 1
  fi
  umask "$old_umask"
  mode="$(stat -f '%Lp' "$real_zprofile" 2>/dev/null || true)"
  local in_go_block=false
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" == *"$marker"* ]]; then
      in_go_block=true
      continue
    fi
    if [[ "$in_go_block" == true ]]; then
      # Skip old Go config lines (export GOROOT or export PATH with GOROOT) and
      # blank lines within the block, so a blank line can't end it prematurely.
      if [[ -z "${line//[[:space:]]/}" ]] \
        || [[ "$line" =~ ^[[:space:]]*export[[:space:]]+GOROOT ]] \
        || [[ "$line" =~ ^[[:space:]]*export[[:space:]]+PATH.*GOROOT ]]; then
        continue
      fi
      # Hit end of Go block, stop skipping
      in_go_block=false
    fi
    print -r -- "$line"
  done < "$zprofile" > "$temp_file"
  if [[ -n "$mode" ]] && ! chmod "$mode" "$temp_file"; then
    rm -f "$temp_file"
    return 1
  fi
  if ! mv -f "$temp_file" "$real_zprofile"; then
    rm -f "$temp_file"
    return 1
  fi
  _rotate_backups "$zprofile"

  return 0
}

# PYENV HELPERS

_pyenv_latest_available() {
  # Cache the result to avoid slow network calls
  local cache_file="${PYENV_ROOT:=$HOME/.pyenv}/.latest_available_cache"
  local cache_age="${PYENV_CACHE_AGE:-86400}"  # Default 24 hours, configurable via PYENV_CACHE_AGE env var
  
  # Check if cache exists and is recent
  if [[ -f "$cache_file" ]]; then
    local cache_time=$(stat -f "%m" "$cache_file" 2>/dev/null || stat -c "%Y" "$cache_file" 2>/dev/null || echo "0")
    local current_time=$(date +%s)
    local age=$((current_time - cache_time))
    
    if [[ $age -lt $cache_age ]]; then
      cat "$cache_file" 2>/dev/null && return 0
    fi
  fi
  
  # Fetch latest available (slow operation)
  local latest=$(pyenv install --list 2>/dev/null | sed 's/^[[:space:]]*//' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n1)
  
  # Cache the result
  [[ -n "$latest" ]] && echo "$latest" > "$cache_file" 2>/dev/null || true
  
  echo "$latest"
}

_pyenv_latest_installed() {
  local PYENV_ROOT="${PYENV_ROOT:-$HOME/.pyenv}"
  pyenv versions --bare 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n1
}

_pyenv_activate_latest() {
  local PYENV_ROOT="${PYENV_ROOT:-$HOME/.pyenv}"

  command -v pyenv >/dev/null 2>&1 || return 1
  local target="${1:-$(_pyenv_latest_available)}"
  [[ -n "$target" ]] || return 1

  if ! pyenv versions --bare 2>/dev/null | sed 's/^[[:space:]]*//' | grep -qx "$target"; then
    echo "  Installing exact Python $target via pyenv..." >&2
    pyenv install "$target" || return 1
  fi

  pyenv global "$target" || return 1
  pyenv rehash >/dev/null 2>&1 || true

  printf "%s" "$target"
}

# Drop pyenv "versions" that are symlinks into Homebrew (fabricated by pre-2026 macsmith) or dangling.
_pyenv_remove_homebrew_links() {
  command -v pyenv >/dev/null 2>&1 || return 0
  local versions_dir="${PYENV_ROOT:-$HOME/.pyenv}/versions"
  [[ -d "$versions_dir" ]] || return 0
  local brew_prefix="$(_detect_brew_prefix)"
  local active=":$(pyenv version-name 2>/dev/null || true):"
  local entry="" name="" target="" removed=0
  setopt local_options null_glob
  for entry in "$versions_dir"/*; do
    [[ -L "$entry" ]] || continue
    name="${entry##*/}"
    target="$(readlink "$entry" 2>/dev/null || true)"
    if [[ -e "$entry" ]]; then
      [[ -n "$brew_prefix" && "$target" == "$brew_prefix"/* ]] || continue
    fi
    if [[ "$active" == *":$name:"* ]]; then
      echo "${GREEN}[pyenv]${NC} ${RED}WARNING:${NC} active version '$name' is only a symlink ($target); pick a real build with 'pyenv global <version>'"
      continue
    fi
    if rm -f "$entry" 2>/dev/null; then
      echo "${GREEN}[pyenv]${NC} Removed '$name' -> $target (symlink, not a pyenv build)"
      ((removed++)) || true
    fi
  done
  (( removed > 0 )) && pyenv rehash >/dev/null 2>&1
  return 0
}

# PIPX HELPERS

# Rebuild pipx venvs that a Python upgrade broke. Two signatures:
#   1. bin/python dangles — the python@3.x it pointed at was autoremoved or upgraded away.
#   2. pipx_shared.pth names a lib/python3.N/site-packages that no longer exists —
#      pip-backend venvs borrow pip from pipx's shared venv through that .pth, and
#      once pipx rebuilds the shared venv on a newer python@3.x the recorded path is
#      stale and every upgrade fails with "No module named pip".
# uv-backend venvs carry no .pth and are never touched by signature 2.
_pipx_repair_broken_venvs() {
  command -v pipx >/dev/null 2>&1 || return 0
  local venvs_dir
  venvs_dir="$(pipx environment --value PIPX_LOCAL_VENVS 2>/dev/null || true)"
  [[ -n "$venvs_dir" ]] || venvs_dir="$HOME/.local/pipx/venvs"
  [[ -d "$venvs_dir" ]] || return 0
  local venv_dir="" venv_python="" name="" old_home="" reason="" shared_pth="" shared_target="" out="" failed=0 repaired=0
  setopt local_options null_glob
  for venv_dir in "$venvs_dir"/*; do
    [[ -d "$venv_dir" ]] || continue
    venv_python="$venv_dir/bin/python"
    reason=""
    if [[ -L "$venv_python" && ! -e "$venv_python" ]]; then
      old_home="$(sed -n 's/^home *= *//p' "$venv_dir/pyvenv.cfg" 2>/dev/null | head -n1)"
      reason="lost its interpreter (${old_home:-unknown})"
    else
      for shared_pth in "$venv_dir"/lib/python3.*/site-packages/pipx_shared.pth; do
        shared_target="$(head -n1 "$shared_pth" 2>/dev/null)"
        [[ -n "$shared_target" && ! -d "$shared_target" ]] && reason="has a stale shared-pip link ($shared_target)"
        break
      done
    fi
    [[ -n "$reason" ]] || continue
    name="${venv_dir##*/}"
    echo "  ${YELLOW}REPAIR:${NC} pipx '$name' $reason; reinstalling..."
    if out="$(pipx reinstall "$name" 2>&1)"; then
      ((repaired++)) || true
    else
      ((failed++)) || true
      echo "  ${RED}WARNING:${NC} pipx reinstall $name failed:"
      printf '%s\n' "$out" | tail -n 3 | sed 's/^/      /'
    fi
  done
  (( repaired > 0 )) && echo "  Repaired $repaired pipx venv(s) on $(pipx environment --value PIPX_DEFAULT_PYTHON 2>/dev/null || echo "pipx's default Python")"
  (( failed == 0 ))
}

# CHRUBY HELPERS

_chruby_latest_available() {
  # Cache the result to avoid slow network calls
  local rubies_root="${RUBIES_ROOT:-$HOME/.rubies}"
  local cache_file="$rubies_root/.latest_available_cache"
  local cache_age="${RUBY_CACHE_AGE:-86400}"  # Default 24 hours, configurable via RUBY_CACHE_AGE env var
  
  # Check if cache exists and is recent
  if [[ -f "$cache_file" ]]; then
    local cache_time=$(stat -f "%m" "$cache_file" 2>/dev/null || stat -c "%Y" "$cache_file" 2>/dev/null || echo "0")
    local current_time=$(date +%s)
    local age=$((current_time - cache_time))
    
    if [[ $age -lt $cache_age ]]; then
      cat "$cache_file" 2>/dev/null && return 0
    fi
  fi
  
  # Fetch latest available (slow operation)
  local latest=""
  if command -v ruby-install >/dev/null 2>&1; then
    # Parse indented versions from ruby-install's Ruby section.
    latest="$(ruby-install --list ruby 2>/dev/null | awk '/^[[:space:]]+[0-9]+\.[0-9]+\.[0-9]+$/ {print $1}' | sort -V | tail -n1)"
  fi
  
  # Cache the result
  [[ -n "$latest" ]] && echo "$latest" > "$cache_file" 2>/dev/null || true
  
  echo "$latest"
}

_chruby_latest_installed() {
  # chruby is a shell function, check with type
  type chruby >/dev/null 2>&1 || return 1
  chruby 2>/dev/null | sed -E 's/^[* ]+//' | grep -E '^ruby-[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n1
}

_chruby_install_latest() {
  # chruby is a shell function, check with type
  type chruby >/dev/null 2>&1 || return 1
  command -v ruby-install >/dev/null 2>&1 || return 1
  local latest
  latest="$(_chruby_latest_available)"
  [[ -n "$latest" ]] || return 1
  if ! chruby 2>/dev/null | sed -E 's/^[* ]+//' | grep -qx "ruby-$latest"; then
    ruby-install ruby "$latest" || return 1
  fi
  # Verify activation because chruby may not discover a newly installed Ruby in-process.
  chruby "ruby-$latest" 2>/dev/null || true
  if [[ "${RUBY_ROOT##*/}" != "ruby-$latest" ]]; then
    return 1
  fi
  echo "ruby-$latest"
}

# RUNTIME VERSION PRUNING

# `update` installs every new pyenv/nvm/chruby/swiftly release and switches to it, so
# the releases it replaced piled up (a Swift toolchain is ~5 GB). By default only
# superseded versions go: older releases of a line that still has a newer install.
# A line is X.Y for Python and Ruby and the major version for Node and Swift, the
# range in which a newer release is a drop-in replacement. Active and default
# versions, MACSMITH_*_KEEP entries and versions that a project pin or virtualenv
# still uses always stay; MACSMITH_CLEAN_<TOOL>=0 turns pruning off.

# Pin files and virtualenvs under $HOME (6 levels, heavy trees skipped) and in Poetry's
# env cache, scanned once per run. Pins elsewhere need MACSMITH_*_KEEP.
_RUNTIME_REF_FILES=""
_RUNTIME_REF_SCANNED=false
_runtime_ref_scan() {
  [[ "$_RUNTIME_REF_SCANNED" == true ]] && return 0
  _RUNTIME_REF_SCANNED=true
  local roots=("$HOME")
  [[ -d "$HOME/Library/Caches/pypoetry/virtualenvs" ]] && roots+=("$HOME/Library/Caches/pypoetry/virtualenvs")
  _RUNTIME_REF_FILES="$(find -H "${roots[@]}" -maxdepth 6 \
    \( -name node_modules -o -name .git -o -path "$HOME/Library" -o -path "$HOME/.Trash" \
      -o -path "$HOME/.cache" -o -path "$HOME/.npm" -o -path "$HOME/.nvm" -o -path "$HOME/.pyenv" \
      -o -path "$HOME/.rubies" -o -path "$HOME/.gem" -o -path "$HOME/.rustup" -o -path "$HOME/.cargo" \
      -o -path "$HOME/.swiftly" \) -prune \
    -o -type f \( -name .python-version -o -name .nvmrc -o -name .node-version \
      -o -name .ruby-version -o -name .swift-version -o -name pyvenv.cfg \) -print 2>/dev/null)"
  return 0
}

# Print the versions named by the scanned pin files ($@ = basenames such as .nvmrc).
_runtime_pins() {
  local name="" file=""
  for name in "$@"; do
    while IFS= read -r file; do
      [[ -n "$file" && "${file##*/}" == "$name" ]] || continue
      head -c 1024 "$file" 2>/dev/null | sed 's/#.*//' | tr -s '[:space:]' '\n' | grep -v '^$'
    done <<< "$_RUNTIME_REF_FILES"
  done
  return 0
}

# Print the pyenv versions a virtualenv still runs on: a pyvenv.cfg home inside
# $PYENV_ROOT/versions, or a pyenv-virtualenv env, which lives inside its base version.
_pyenv_referenced_versions() {
  local versions_dir="${PYENV_ROOT:-$HOME/.pyenv}/versions" file="" home="" env_dir=""
  while IFS= read -r file; do
    [[ "${file##*/}" == pyvenv.cfg ]] || continue
    home="$(sed -n 's/^home *= *//p' "$file" 2>/dev/null | head -n1)"
    [[ "$home" == "$versions_dir"/* ]] || continue
    home="${home#"$versions_dir"/}"
    printf '%s\n' "${home%%/*}"
  done <<< "$_RUNTIME_REF_FILES"
  setopt local_options null_glob
  for env_dir in "$versions_dir"/*/envs/*; do
    [[ -d "$env_dir" ]] || continue
    env_dir="${env_dir#"$versions_dir"/}"
    printf '%s\n' "${env_dir%%/*}"
  done
  return 0
}

# Print the installed versions ($2, X.Y.Z per line) that a newer install of the same
# release line supersedes and that no entry of $3 protects. $1 is the number of version
# components that form a line. A protected entry may be a prefix: "24.21" keeps the
# newest installed 24.21.x, the version such a pin resolves to.
_superseded_versions() {
  {
    printf '%s\n' "${2:-}" | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V -u
    printf '%s\n' "--"
    printf '%s\n' "${3:-}"
  } | awk -v depth="${1:-1}" '
    $0 == "--" { pins = 1; next }
    !pins {
      n++; ver[n] = $0
      split($0, part, ".")
      line = part[1]
      for (i = 2; i <= depth; i++) line = line "." part[i]
      newest[line] = $0
      next
    }
    /^[0-9]+(\.[0-9]+)*$/ {
      hit = ""
      for (i = 1; i <= n; i++) if (ver[i] == $0 || index(ver[i], $0 ".") == 1) hit = ver[i]
      if (hit != "") keep[hit] = 1
    }
    END {
      for (line in newest) keep[newest[line]] = 1
      for (i = 1; i <= n; i++) if (!(ver[i] in keep)) print ver[i]
    }'
}

# Run "$@" <version> for each version _superseded_versions selects. $1 labels the
# output, $2 names the opt-out variable, $3-$5 are _superseded_versions' arguments.
_prune_superseded() {
  local tag="$1" optout="$2" depth="$3" installed="$4" protected="$5" old="" ver=""
  shift 5
  old="$(_superseded_versions "$depth" "$installed" "$protected")"
  [[ -n "$old" ]] || return 0
  echo "${GREEN}[$tag]${NC} Removing superseded versions (active, newest per line and pinned ones stay; $optout=0 keeps them):"
  while IFS= read -r ver; do
    [[ -n "$ver" ]] || continue
    echo "  removing $ver"
    "$@" "$ver" </dev/null || echo "  ${RED}WARNING:${NC} Failed to remove $ver"
  done <<< "$old"
  return 0
}

# $2 is the version this run rotated away from: it stays until the next update, because
# its site-packages hold pip installs that nothing migrates to the new version.
_pyenv_prune_superseded() {
  local target="$1" previous="${2:-}" protected=""
  [[ -n "$target" && "$target" != system ]] || return 0
  _runtime_ref_scan
  protected="$(
    printf '%s\n' "$target" "$previous" | tr ':' '\n'
    pyenv version-name 2>/dev/null | tr ':' '\n'
    cat "${PYENV_ROOT:-$HOME/.pyenv}/version" 2>/dev/null
    printf '%s\n' "${MACSMITH_PYENV_KEEP:-}" | tr ', ' '\n'
    _runtime_pins .python-version
    _pyenv_referenced_versions
  )"
  _prune_superseded pyenv MACSMITH_CLEAN_PYENV 2 "$(pyenv versions --bare 2>/dev/null)" "$protected" pyenv uninstall -f
  pyenv rehash >/dev/null 2>&1 || true
}

# Every nvm alias (default included) counts as in use; nvm resolves alias pins such as lts/*.
_nvm_prune_superseded() {
  local active="$1" installed="" protected="" alias_file="" pin=""
  [[ -n "$active" && "$active" != system && "$active" != none ]] || return 0
  _runtime_ref_scan
  installed="$(nvm ls --no-colors --no-alias 2>/dev/null | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | sed 's/^v//' | sort -u)"
  protected="$(
    setopt null_glob
    printf '%s\n' "$active"
    for alias_file in "${NVM_DIR:-$HOME/.nvm}"/alias/*; do
      [[ -f "$alias_file" ]] && nvm version "${alias_file##*/}" 2>/dev/null
    done
    printf '%s\n' "${MACSMITH_NVM_KEEP:-}" | tr ', ' '\n'
    _runtime_pins .nvmrc .node-version | while IFS= read -r pin; do
      nvm version "$pin" 2>/dev/null || printf '%s\n' "$pin"
    done
  )"
  _prune_superseded nvm MACSMITH_CLEAN_NVM 1 "$installed" "$(printf '%s\n' "$protected" | sed 's/^v//')" nvm uninstall
}

# chruby has no uninstall command; a ruby-install build is just its directory.
# shellcheck disable=SC2329  # invoked through _prune_superseded's "$@"
_chruby_remove_ruby() {
  [[ "${1:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  rm -rf "$HOME/.rubies/ruby-$1"
}

# MACSMITH_CLEAN_PYENV=1: remove every plain interpreter except the target and
# MACSMITH_PYENV_KEEP. Virtualenvs are user data and stay.
_pyenv_remove_all_but() {
  local target="$1" keep_list_raw="${MACSMITH_PYENV_KEEP:-}" ver="" keep_ver="" keep_entry="" ver_dir=""
  local -a versions_to_keep=("$target" "system")
  keep_list_raw="${keep_list_raw//,/ }"
  for keep_entry in ${=keep_list_raw}; do
    versions_to_keep+=("$keep_entry")
  done
  echo "${GREEN}[pyenv]${NC} Removing old versions (keeping $target and any in MACSMITH_PYENV_KEEP)..."
  while IFS= read -r ver; do
    [[ -z "$ver" ]] && continue
    (( ${versions_to_keep[(Ie)$ver]} )) && continue
    ver_dir="${PYENV_ROOT:-$HOME/.pyenv}/versions/$ver"
    if [[ "$ver" == */* || -L "$ver_dir" || -f "$ver_dir/pyvenv.cfg" ]]; then
      echo "  keeping virtualenv $ver"
      continue
    fi
    echo "  removing $ver"
    pyenv uninstall -f "$ver" </dev/null || echo "  ${RED}WARNING:${NC} Failed to remove $ver"
  done <<< "$(pyenv versions --bare 2>/dev/null)"
  pyenv rehash 2>/dev/null || true
}

# MACSMITH_CLEAN_CHRUBY=1: remove every ruby-* directory except the target and
# MACSMITH_CHRUBY_KEEP.
_chruby_remove_all_but() {
  setopt local_options null_glob
  local target="$1" keep_list_raw="${MACSMITH_CHRUBY_KEEP:-}" dir="" keep_entry=""
  local -a keep_versions=("$target")
  keep_list_raw="${keep_list_raw//,/ }"
  for keep_entry in ${=keep_list_raw}; do
    [[ "$keep_entry" == ruby-* ]] || keep_entry="ruby-$keep_entry"
    keep_versions+=("$keep_entry")
  done
  echo "${GREEN}[chruby]${NC} Removing old rubies (keeping $target and any in MACSMITH_CHRUBY_KEEP)..."
  for dir in "$HOME/.rubies"/ruby-*; do
    [[ -d "$dir" ]] || continue
    (( ${keep_versions[(Ie)${dir##*/}]} )) && continue
    echo "  removing ${dir##*/}"
    rm -rf "$dir" || echo "  ${RED}WARNING:${NC} Failed to remove ${dir##*/}"
  done
}

_chruby_prune_superseded() {
  local target="$1" active_root="${RUBY_ROOT:-}" installed="" protected="" dir=""
  [[ -n "$target" ]] || return 0
  _runtime_ref_scan
  installed="$(
    setopt null_glob
    for dir in "$HOME/.rubies"/ruby-*; do
      [[ -d "$dir" ]] && printf '%s\n' "${dir##*/ruby-}"
    done
  )"
  protected="$(
    printf '%s\n' "$target" "${active_root##*/}"
    printf '%s\n' "${MACSMITH_CHRUBY_KEEP:-}" | tr ', ' '\n'
    _runtime_pins .ruby-version
  )"
  _prune_superseded chruby MACSMITH_CLEAN_CHRUBY 2 "$installed" "$(printf '%s\n' "$protected" | sed 's/^ruby-//')" _chruby_remove_ruby
}

# Release toolchains only (snapshots stay), and nothing at all unless swiftly reports
# which toolchain is in use or the default.
_swiftly_prune_superseded() {
  local listing="" installed="" protected=""
  listing="$(swiftly list 2>/dev/null)" || return 0
  installed="$(printf '%s\n' "$listing" | sed -n -E 's/^Swift ([0-9]+\.[0-9]+\.[0-9]+).*/\1/p')"
  protected="$(printf '%s\n' "$listing" | sed -n -E 's/^Swift ([0-9]+\.[0-9]+\.[0-9]+).*\((in use|default)\).*/\1/p')"
  [[ -n "$installed" && -n "$protected" ]] || return 0
  _runtime_ref_scan
  protected+=$'\n'"$(printf '%s\n' "${MACSMITH_SWIFTLY_KEEP:-}" | tr ', ' '\n'; _runtime_pins .swift-version)"
  _prune_superseded swiftly MACSMITH_CLEAN_SWIFTLY 1 "$installed" "$protected" swiftly uninstall --assume-yes
}

# GO HELPERS

# PACKAGE WAIT
# `macsmith harden on packages` saves how many days a version must have been out before we take it. npm, pipx and gem
# get that from their own settings. `cargo install`, `go install` and `dotnet tool` have no such setting, so the version
# is picked here: _wait_crate_version, _wait_dotnet_version and _wait_go_version take a name and the number of days, print
# nothing when no version is old enough, and fail when the lookup did.
_wait_days() {
  local days=""
  [[ -r "$DATA_DIR/package-wait-days" ]] && days="$(<"$DATA_DIR/package-wait-days")"
  if [[ "$days" =~ ^[1-9][0-9]*$ ]]; then echo "$days"; fi
}

# Is version $1 newer than version $2?
_is_newer() {
  [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" == "$1" ]]
}

# Reads a registry's answer (kind $1: cargo or dotnet) and prints the highest stable version at least $2 days old.
_wait_pick() {
  /usr/bin/python3 -I -c '
import datetime, json, sys
kind, days = sys.argv[1], int(sys.argv[2])
limit = (datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(days=days)).strftime("%Y-%m-%dT%H:%M:%S")
if kind == "cargo":
    rows = [(r["vers"], r.get("pubtime"), not r["yanked"]) for r in map(json.loads, sys.stdin)]
else:
    page = json.load(sys.stdin)
    if "catalogEntry" not in page["items"][0]:
        page = page["items"][-1]
    if "items" not in page:  # a long history is split up; the caller gets this page next
        sys.exit(print(page["@id"]))
    rows = [(e["version"], e["published"], e.get("listed", True)) for e in (i["catalogEntry"] for i in page["items"])]
old = [version for version, date, live in rows if live and date and date[:19] <= limit and "-" not in version]
print(max(old, key=lambda version: [int(n) for n in version.split("+")[0].split(".")]) if old else "")
' "$1" "$2"
}

_wait_crate_version() {
  setopt local_options pipe_fail
  local name="${1:l}" dir=""
  case ${#name} in
    1|2) dir="${#name}" ;;
    3)   dir="3/${name:0:1}" ;;
    *)   dir="${name:0:2}/${name:2:2}" ;;
  esac
  _curl_safe -s --max-time 30 "https://index.crates.io/$dir/$name" 2>/dev/null | _wait_pick cargo "$2" 2>/dev/null
}

_wait_dotnet_version() {
  setopt local_options pipe_fail
  local id="${1:l}" found=""
  found="$(_curl_safe -s --compressed --max-time 30 "https://api.nuget.org/v3/registration5-gz-semver2/$id/index.json" 2>/dev/null \
    | _wait_pick dotnet "$2" 2>/dev/null)" || return 1
  if [[ "$found" == https://api.nuget.org/* ]]; then
    found="$(_curl_safe -s --compressed --max-time 30 "$found" 2>/dev/null | _wait_pick dotnet "$2" 2>/dev/null)" || return 1
  fi
  echo "$found"
}

# Go has no date for when a version came out, only the commit's, and that one is set by whoever made the commit.
_wait_go_version() {
  local limit=$(( $(date +%s) - $2 * 86400 )) versions="" version="" info="" rc=1
  versions="$(_timeout 60 go list -m -versions "$1" 2>/dev/null | tr ' ' '\n' | sed 1d | grep -v -- - | sort -rV | head -n 20)"
  while IFS= read -r version; do
    [[ -n "$version" ]] || continue
    info="$(_timeout 60 go list -m -f '{{.Version}} {{.Time.Unix}}' "$1@$version" 2>/dev/null </dev/null)" || continue
    rc=0
    if (( ${info#* } <= limit )); then
      echo "${info% *}"
      return 0
    fi
  done <<< "$versions"$'\n'"latest"
  return $rc
}

_go_update_toolchain() {
  command -v go >/dev/null 2>&1 || return 1
  
  echo "${GREEN}[Go]${NC} Updating Go toolchain and packages..."
  
  # Get current version
  local current_version=$(go version | awk '{print $3}' | sed 's/go//')
  echo "  Current: Go $current_version"
  
  local go_errors=()

  # Preserve the Go module cache during routine updates.
  
  # Update Go itself - Homebrew only (no auto-install via go tool)
  local brew_go=false
  local go_updated=false
  local go_update_available=false
  if command -v brew >/dev/null 2>&1 && brew list go >/dev/null 2>&1; then
    brew_go=true
    echo "  Updating Go via Homebrew..."
    local old_version="$current_version"
    if brew upgrade go 2>/dev/null; then
      local new_version=$(go version | awk '{print $3}' | sed 's/go//')
      # Check if version actually changed
      if [[ "$new_version" != "$old_version" ]]; then
        go_updated=true
        current_version="$new_version"
        echo "  SUCCESS: Updated to Go $new_version"
      else
        echo "  ${BLUE}INFO:${NC} Go is already up to date ($current_version)"
      fi
    else
      go_errors+=("homebrew_upgrade")
      echo "  ${RED}WARNING:${NC} Homebrew upgrade failed"
    fi
  else
    echo "  ${BLUE}INFO:${NC} Go is not installed via Homebrew"
  fi

  # Check latest Go release (info only)
  echo "  Checking latest Go release..."
  local latest_version=""
  if command -v curl >/dev/null 2>&1; then
    local json_response=""
    json_response="$(_curl_safe -s --connect-timeout 15 --max-time 30 --retry 3 'https://go.dev/dl/?mode=json' 2>/dev/null || echo "")"
    if [[ -n "$json_response" && "$json_response" != "FAILED" ]]; then
      # Parse JSON to find latest stable version
      # The JSON format is: [{"version":"go1.24.5","stable":true,...},...]
      # Use jq if available (most reliable), otherwise use python3, then grep as last resort
      if command -v jq >/dev/null 2>&1; then
        latest_version="$(echo "$json_response" | jq -r '.[] | select(.stable == true) | .version' 2>/dev/null | head -1 | sed 's/go//' || echo "")"
      elif command -v python3 >/dev/null 2>&1; then
        latest_version="$(echo "$json_response" | python3 -c "import sys, json; data = json.load(sys.stdin); stable = [x for x in data if x.get('stable')]; print(stable[0]['version'].replace('go', '') if stable else '')" 2>/dev/null || echo "")"
      else
        # Fallback: grep for first stable version (less reliable but works without dependencies)
        latest_version="$(echo "$json_response" | grep -oE '"version":"go[0-9]+\.[0-9]+(\.[0-9]+)?".*"stable":true' | head -1 | grep -oE 'go[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1 | sed 's/go//' || echo "")"
      fi
      
      if [[ -n "$latest_version" && "$latest_version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
        if [[ "$latest_version" != "$current_version" ]]; then
          go_update_available=true
          echo "  ${BLUE}INFO:${NC} Latest Go release: $latest_version (current: $current_version)"
        else
          echo "  ${BLUE}INFO:${NC} Go is up to date ($current_version)"
        fi
      else
        echo "  ${BLUE}INFO:${NC} Could not determine latest Go version from go.dev (parsing failed)"
      fi
    else
      echo "  ${BLUE}INFO:${NC} Could not check for updates (network issue or invalid response)"
    fi
  else
    echo "  ${BLUE}INFO:${NC} curl not available; skipping go.dev version check"
  fi

  if [[ "$brew_go" == "true" ]]; then
    # Remove any legacy version-locked GOROOT block on every update.
    _remove_go_permanent
    if [[ "$go_updated" == "true" ]]; then
      if [[ "$go_update_available" == "true" && -n "$latest_version" && "$latest_version" != "$current_version" ]]; then
        echo "  ${BLUE}INFO:${NC} Homebrew updated Go to $current_version; upstream $latest_version is available (manual install or wait for Homebrew)"
      else
        echo "  ${BLUE}INFO:${NC} Homebrew manages Go and will handle updates automatically"
      fi
    else
      if [[ "$go_update_available" == "true" && -n "$latest_version" ]]; then
        echo "  ${BLUE}INFO:${NC} New Go release available upstream: $latest_version (Homebrew currently provides $current_version)"
        echo "  ${BLUE}INFO:${NC} Options: wait for Homebrew to update, or install manually: https://go.dev/dl/"
      else
        echo "  ${BLUE}INFO:${NC} Go is up to date via Homebrew ($current_version)"
      fi
    fi
  else
    if [[ -n "$latest_version" && "$latest_version" != "$current_version" ]]; then
      go_update_available=true
      echo "  ${BLUE}INFO:${NC} Update available: $latest_version (current: $current_version)"
    fi
    echo "  ${BLUE}INFO:${NC} Recommended: Install Go via Homebrew for automatic updates: brew install go"
    echo "  ${BLUE}INFO:${NC} Manual download: https://go.dev/dl/"
  fi
  
  # Go modules are project-specific and should be updated in project directories
  echo "  Updating Go modules and dependencies..."
  echo "    ${BLUE}INFO:${NC} Go modules are project-specific - run 'update' in your Go project directories"
  
  # Update all globally installed Go tools
  echo "  Checking for globally installed Go tools..."
  
  # Use a unique array so identical Go binary directories are scanned once.
  local -aU go_bin_dirs
  local gobin=$(go env GOBIN 2>/dev/null || echo "")
  local gopath=$(go env GOPATH 2>/dev/null || echo "")
  local home_go_bin="$HOME/go/bin"
  
  # Collect all possible Go binary directories
  [[ -n "$gobin" && -d "$gobin" ]] && go_bin_dirs+=("$gobin")
  [[ -n "$gopath" && -d "$gopath/bin" ]] && go_bin_dirs+=("$gopath/bin")
  [[ -d "$home_go_bin" ]] && go_bin_dirs+=("$home_go_bin")
  
  if [[ ${#go_bin_dirs[@]} -eq 0 ]]; then
    echo "    ${BLUE}INFO:${NC} No Go binary directories found"
  else
    local tools_found=0
    local tools_updated=0
    local tools_failed=0
    local tools_skipped=0
    local tools_current=0
    local days="$(_wait_days)" want="latest"
    
    # Find all binaries in Go bin directories
    for bin_dir in "${go_bin_dirs[@]}"; do
      if [[ -d "$bin_dir" ]]; then
        while IFS= read -r binary; do
          [[ -z "$binary" ]] && continue
          [[ ! -f "$binary" ]] && continue
          [[ ! -x "$binary" ]] && continue
          
          local tool_name=$(basename "$binary")
          
          # Skip if it's the go binary itself
          [[ "$tool_name" == "go" ]] && continue
          
          # Don't name this `module_path`: zsh ties it to $MODULE_PATH (array), so
          # reusing it as a scalar next iteration errors "inconsistent type".
          local mod_path="" mod_version="" pkg_path="" version_info=""
          version_info="$(go version -m "$binary" 2>/dev/null || true)"
          mod_path="$(printf '%s\n' "$version_info" | awk '$1 == "mod" {print $2; exit}')"
          mod_version="$(printf '%s\n' "$version_info" | awk '$1 == "mod" {print $3; exit}')"
          pkg_path="$(printf '%s\n' "$version_info" | awk '$1 == "path" {print $2; exit}')"

          # If we couldn't get module path, skip this tool
          if [[ -z "$mod_path" ]]; then
            ((tools_skipped++))
            continue
          fi

          # Skip standard library modules
          if [[ "$mod_path" == std* ]] || [[ "$mod_path" == cmd/* ]] || [[ "$mod_path" == "main" ]]; then
            ((tools_skipped++))
            continue
          fi

          ((tools_found++))
          echo "    Checking $tool_name ($mod_path)..."

          if [[ -n "$days" ]]; then
            if ! want="$(_wait_go_version "$mod_path" "$days")"; then
              ((tools_failed++))
              echo "      ${RED}WARNING:${NC} Could not look up the versions of $tool_name"
              continue
            fi
            if [[ -z "$want" ]] || ! _is_newer "$want" "$mod_version"; then
              ((tools_current++))
              echo "      ${BLUE}INFO:${NC} $tool_name stays at ${mod_version:-?}; nothing newer is $days days old"
              continue
            fi
          fi

          # The recorded main-package path is exact; the module-based guesses are fallbacks.
          local updated=false candidate=""
          local -aU install_candidates
          install_candidates=()
          [[ -n "$pkg_path" ]] && install_candidates+=("$pkg_path")
          install_candidates+=("$mod_path" "${mod_path}/cmd/${tool_name}" "${mod_path}/${tool_name}")
          for candidate in "${install_candidates[@]}"; do
            if _timeout 300 go install "${candidate}@${want}" 2>/dev/null; then
              updated=true
              break
            fi
          done

          if [[ "$updated" == true ]]; then
            # go install exits 0 for an unchanged binary, so compare the recorded module version.
            local new_version=""
            new_version="$(go version -m "$binary" 2>/dev/null | awk '$1 == "mod" {print $3; exit}')"
            if [[ -n "$mod_version" && "$new_version" == "$mod_version" ]]; then
              ((tools_current++))
              echo "      ${BLUE}INFO:${NC} $tool_name is already current ($mod_version)"
            else
              ((tools_updated++))
              echo "      SUCCESS: Updated $tool_name (${mod_version:-?} -> ${new_version:-?})"
            fi
          else
            ((tools_failed++))
            echo "      ${RED}WARNING:${NC} Could not determine install path for $tool_name"
          fi
        done < <(find "$bin_dir" -maxdepth 1 -type f -perm +111 2>/dev/null)
      fi
    done
    
    if [[ $tools_found -eq 0 ]]; then
      echo "    ${BLUE}INFO:${NC} No Go tools found in Go binary directories"
    else
      echo "    Found $tools_found Go tools, updated $tools_updated, already current $tools_current, failed $tools_failed, skipped $tools_skipped"
    fi
  fi
  
  # Report summary
  local go_summary_parts=()
  if [[ "$go_updated" == "true" ]]; then
    go_summary_parts+=("Go toolchain updated")
  fi
  if [[ -n "${tools_updated:-}" ]] && [[ $tools_updated -gt 0 ]]; then
    go_summary_parts+=("$tools_updated Go tool(s) updated")
  fi
  if [[ ${#go_summary_parts[@]} -gt 0 ]]; then
    echo "  SUCCESS: ${go_summary_parts[*]}"
  elif [[ "$go_update_available" == "true" ]]; then
    echo "  ${BLUE}INFO:${NC} Go update available (manual install required)"
  elif [[ -n "${tools_found:-}" ]] && [[ $tools_found -gt 0 ]] && [[ -n "${tools_updated:-}" ]] && [[ $tools_updated -eq 0 ]]; then
    echo "  ${BLUE}INFO:${NC} Go toolchain and tools are up to date"
  else
    echo "  ${BLUE}INFO:${NC} Go toolchain checked (no updates needed)"
  fi
  
  if [[ ${#go_errors[@]} -gt 0 ]]; then
    echo "  Go issues: ${go_errors[*]}"
    return 1
  else
    return 0
  fi
}

_cargo_update_packages() {
  command -v cargo >/dev/null 2>&1 || return 1
  
  echo "${GREEN}[Cargo]${NC} Upgrading globally installed packages..."
  
  # Only crates.io installs: git/path/alternate-registry entries carry "(source)" in the header
  # and `cargo install <name>` would replace them with the crates.io crate of that name.
  local installed_packages=$(cargo install --list 2>/dev/null | grep -E '^[a-z][^(]*:$' | tr -d ':')
  
  if [[ -z "$installed_packages" ]]; then
    echo "  ${BLUE}INFO:${NC} No globally installed cargo packages found"
    return 0
  fi
  
  local total=$(echo "$installed_packages" | wc -l | tr -d ' ')
  local updated=0
  local skipped=0
  local failed=0

  echo "  Found $total globally installed packages"

  # Classify Cargo output because unchanged packages also exit successfully.
  local _cargo_out package="" installed="" want="" days="$(_wait_days)"
  local -a install_args
  while read -r package installed; do
    [[ -z "$package" ]] && continue
    install_args=("$package")
    if [[ -n "$days" ]]; then
      if ! want="$(_wait_crate_version "$package" "$days")"; then
        ((failed++))
        echo "  ${RED}WARNING:${NC} Could not look up the versions of $package"
        continue
      fi
      if [[ -z "$want" ]] || ! _is_newer "$want" "${installed#v}"; then
        ((skipped++))
        echo "  $package stays at $installed; nothing newer is $days days old"
        continue
      fi
      # --locked: without it the crate's own dependencies would be today's.
      install_args=(--version "$want" --locked "$package")
    fi
    echo "  Upgrading $package..."
    if _cargo_out="$(_timeout 300 cargo install "${install_args[@]}" 2>&1)"; then
      if echo "$_cargo_out" | grep -qiE 'already installed|^[[:space:]]*Ignored '; then
        ((skipped++))
      else
        ((updated++))
      fi
    else
      ((failed++))
      echo "    ${RED}WARNING:${NC} Failed to upgrade $package"
    fi
  done <<< "$installed_packages"

  if [[ $failed -eq 0 ]]; then
    echo "  SUCCESS: $updated updated, $skipped already current"
    return 0
  else
    echo "  PARTIAL: $updated updated, $skipped already current, $failed failed"
    return 1
  fi
}

_dotnet_update_tools() {
  local days="$(_wait_days)" id="" installed="" rest="" want="" rc=0
  if [[ -z "$days" ]]; then
    dotnet tool update --global --all
    return $?
  fi
  while read -r id installed rest; do
    [[ "$installed" == [0-9]* ]] || continue # the table's header
    if ! want="$(_wait_dotnet_version "$id" "$days")"; then
      echo "Could not look up the versions of $id"
      rc=1
    elif [[ -n "$want" ]] && _is_newer "$want" "$installed"; then
      dotnet tool update --global "$id" --version "$want" </dev/null || rc=1
    fi
  done < <(dotnet tool list --global)
  return $rc
}

# UPDATE

# `ollama --version` prefixes warnings when no server is running; keep only the version.
_ollama_version() {
  _probe ollama --version 2>/dev/null | sed -n 's/.*version is \([^ ]*\).*/\1/p' | tail -n1
}

# Homebrew's cask and the official installer fight over /Applications/Ollama.app,
# and the installer re-downloads unconditionally; echo why we can skip it.
_ollama_skip_reason() {
  if command -v brew >/dev/null 2>&1 && { brew list --formula ollama >/dev/null 2>&1 || brew list --cask ollama-app >/dev/null 2>&1; }; then
    echo "managed by Homebrew (updated by the brew step)"
    return 0
  fi
  local current="" latest=""
  current="$(_ollama_version)"
  [[ -n "$current" ]] || return 1
  latest="$(_curl_safe -s --connect-timeout 15 --max-time 30 "https://api.github.com/repos/ollama/ollama/releases/latest" 2>/dev/null \
    | sed -n 's/.*"tag_name": *"v\{0,1\}\([^"]*\)".*/\1/p' | head -n1)"
  [[ -n "$latest" ]] || return 1
  [[ "$current" == "$latest" ]] || return 1
  echo "already up to date ($current)"
}

# Keep swiftly's stdout live but surface its stderr only when the install fails.
_swiftly_install() {
  local err="" rc=0
  err="$(mktemp "${TMPDIR:-/tmp}/macsmith-swiftly.XXXXXX" 2>/dev/null)" || err=""
  swiftly install "$@" 2>"${err:-/dev/null}" || rc=$?
  if [[ $rc -ne 0 && -n "$err" && -s "$err" ]]; then
    grep -iE 'error|fail|does not exist' "$err" | tail -n 3 | sed 's/^/    /'
  fi
  [[ -n "$err" ]] && rm -f "$err"
  return $rc
}

# brew autoremove can uninstall dependency-only formulae (e.g. the python@3.x
# a pipx venv was built on), so pruning is opt-in via MACSMITH_CLEAN_BREW;
# otherwise show a dry-run. Returns non-zero only when an opted-in autoremove
# actually fails.
_brew_autoremove_guarded() {
  # Capture stdout only: third-party taps print deprecation warnings on
  # stderr (e.g. a cask still using `postflight`), and merging the streams
  # made an empty dry-run look like a list of removable formulae.
  local out="" err=""
  if _is_enabled "${MACSMITH_CLEAN_BREW:-}"; then
    err="$(mktemp "${TMPDIR:-/tmp}/macsmith-autoremove.XXXXXX" 2>/dev/null)" || err=""
    if out="$(brew autoremove 2>"${err:-/dev/null}")"; then
      [[ -n "$err" ]] && rm -f "$err"
      if [[ -n "$out" ]]; then
        echo "  Autoremoved orphaned dependencies:"
        printf '%s\n' "$out" | grep -vE '^(==>|Uninstalling)' | grep -v '^[[:space:]]*$' | sed 's/^/    /'
      fi
      return 0
    fi
    echo "  ${RED}WARNING:${NC} brew autoremove failed"
    if [[ -n "$err" ]]; then
      grep -iE 'error|fail' "$err" | tail -n 3 | sed 's/^/    /'
      rm -f "$err"
    fi
    return 1
  fi
  out="$(brew autoremove --dry-run 2>/dev/null)" || true
  if [[ -n "$out" ]]; then
    echo "  ${BLUE}INFO:${NC} brew autoremove would remove these (skipped — set MACSMITH_CLEAN_BREW=1 to apply):"
    printf '%s\n' "$out" | grep -v '^[[:space:]]*$' | sed 's/^/    /'
  fi
  return 0
}

# Count the apps in `mas outdated` output. mas right-aligns the numeric app
# IDs, so every line but the widest ID starts with spaces — anchoring on
# "^[0-9]" under-counted ("Found 1 outdated app(s)" above a two-app list).
_mas_count_outdated() {
  printf '%s\n' "${1:-}" | grep -cE '^[[:space:]]*[0-9]+[[:space:]]' || true
}

_update_impl() {
  # Route named targets to minimal updates and `all` to the full update path.
  local _target="${1:-all}"
  case "$_target" in
    all) ;;
    brew|homebrew)
      if ! command -v brew >/dev/null 2>&1; then
        echo "${RED}[Homebrew]${NC} not installed"; return 1
      fi
      echo "${GREEN}[Homebrew]${NC} update/upgrade/autoremove/cleanup..."
      if ! { brew update && brew upgrade; }; then
        return 1
      fi
      _brew_autoremove_guarded
      brew cleanup
      # autoremove (opt-in) can drop the python@3.x an older pipx venv was built on.
      _pipx_repair_broken_venvs
      return $?
      ;;
    macports)
      if [[ ! -x /opt/local/bin/port ]]; then
        echo "${RED}[MacPorts]${NC} not installed (expected /opt/local/bin/port)"; return 1
      fi
      # Mirror the full-update path: MacPorts needs sudo, so skip in CI/non-
      # interactive mode instead of prompting (or failing on a missing tty).
      if _is_enabled "${CI:-}" || _is_enabled "${NONINTERACTIVE:-}"; then
        echo "${GREEN}[MacPorts]${NC} Skipped in CI/non-interactive mode (requires sudo)"
        return 0
      fi
      echo "${GREEN}[MacPorts]${NC} selfupdate + upgrade outdated (sudo required)"
      sudo /opt/local/bin/port selfupdate && sudo /opt/local/bin/port upgrade outdated
      return $?
      ;;
    node|nvm|npm)
      # Detect nvm via NVM_DIR and `type` (nvm is a function) so a custom $NVM_DIR is honored.
      local _nvm_sh="${NVM_DIR:-$HOME/.nvm}/nvm.sh"
      if ! type nvm >/dev/null 2>&1 && [[ ! -s "$_nvm_sh" ]]; then
        echo "${RED}[Node]${NC} nvm not installed"; return 1
      fi
      [[ -s "$_nvm_sh" ]] && source "$_nvm_sh" 2>/dev/null || true
      echo "${GREEN}[Node]${NC} install + use latest LTS, bump npm"
      # `nvm install --lts` already activates the version; calling `nvm use
      # --lts` afterwards would re-print "Now using node vX.Y.Z".
      nvm install --lts && npm install -g npm@latest
      local _node_rc=$?
      _is_disabled "${MACSMITH_CLEAN_NVM:-}" || _nvm_prune_superseded "$(nvm current 2>/dev/null)"
      return $_node_rc
      ;;
    python|pyenv|pipx|conda)
      local _py_rc=0
      if command -v pyenv >/dev/null 2>&1; then
        echo "${GREEN}[pyenv]${NC} rehash"
        pyenv rehash || _py_rc=$?
        _pyenv_remove_homebrew_links
      fi
      if command -v pipx >/dev/null 2>&1; then
        echo "${GREEN}[pipx]${NC} repair + upgrade-all"
        _pipx_repair_broken_venvs || _py_rc=$?
        pipx upgrade-all || _py_rc=$?
      fi
      if command -v conda >/dev/null 2>&1; then
        echo "${GREEN}[conda]${NC} update"
      # Use the defaults channel only when the active Conda installation provides it.
        if conda info | grep -qi "channel.*defaults"; then
          conda update -n base -c defaults conda -y || _py_rc=$?
        else
          conda update -n base conda -y || _py_rc=$?
        fi
      fi
      return $_py_rc
      ;;
    ruby|chruby|rubygems|gem)
      if command -v gem >/dev/null 2>&1; then
        if _is_enabled "${MACSMITH_CLEAN_GEM:-}"; then
          echo "${GREEN}[RubyGems]${NC} update + cleanup (180s timeout)"
          perl -e 'alarm shift; exec @ARGV' 180 gem update --silent --no-document && gem cleanup
        else
          echo "${GREEN}[RubyGems]${NC} update (180s timeout; cleanup opt-in via MACSMITH_CLEAN_GEM=1)"
          perl -e 'alarm shift; exec @ARGV' 180 gem update --silent --no-document
        fi
        return $?
      fi
      echo "${RED}[Ruby]${NC} gem not found"; return 1
      ;;
    rust|rustup|cargo)
      if ! command -v rustup >/dev/null 2>&1; then
        echo "${RED}[Rust]${NC} rustup not installed"; return 1
      fi
      echo "${GREEN}[Rust]${NC} rustup update"
      rustup update
      return $?
      ;;
    swift|swiftly)
      if ! command -v swiftly >/dev/null 2>&1; then
        echo "${RED}[Swift]${NC} swiftly not installed"; return 1
      fi
      echo "${GREEN}[Swift]${NC} swiftly self-update + install latest"
      # Run from $HOME so `install --use` doesn't rewrite a project-local/ancestor .swift-version.
      swiftly self-update && (cd "$HOME" && swiftly install latest --use)
      local _swift_rc=$?
      _is_disabled "${MACSMITH_CLEAN_SWIFTLY:-}" || _swiftly_prune_superseded
      return $_swift_rc
      ;;
    go|golang)
      if ! command -v brew >/dev/null 2>&1; then
        echo "${RED}[Go]${NC} brew needed (Go is a brew formula)"; return 1
      fi
      if ! brew list go >/dev/null 2>&1; then
        # Go installed from go.dev (not Homebrew) — `brew upgrade go` would error.
        echo "${BLUE}[Go]${NC} Go is present but not a Homebrew formula."
        echo "${BLUE}[Go]${NC} Update it where it was installed (https://go.dev/dl/), or 'brew install go'."
        return 0
      fi
      echo "${GREEN}[Go]${NC} brew upgrade go"
      brew upgrade go
      return $?
      ;;
    dotnet|net)
      if ! command -v dotnet >/dev/null 2>&1; then
        echo "${RED}[.NET]${NC} dotnet not found"; return 1
      fi
      echo "${GREEN}[.NET]${NC} workload update + global tools update"
      local dotnet_rc=0
      dotnet workload update || dotnet_rc=$?
      _dotnet_update_tools 2>/dev/null || dotnet_rc=$((dotnet_rc | $?))
      return $dotnet_rc
      ;;
    nix)
      if ! command -v nix >/dev/null 2>&1; then
        echo "${RED}[Nix]${NC} not installed"; return 1
      fi
      echo "${GREEN}[Nix]${NC} profile upgrade + gc"
      local nix_rc=0
      if ! nix profile upgrade '.*' 2>/dev/null && ! nix-env -u '*' 2>/dev/null; then
        echo "${RED}[Nix]${NC} package upgrade failed" >&2
        nix_rc=1
      fi
      if ! nix-collect-garbage 2>/dev/null && ! sudo -n /nix/var/nix/profiles/default/bin/nix-collect-garbage 2>/dev/null; then
        echo "${RED}[Nix]${NC} garbage collection failed" >&2
        nix_rc=1
      fi
      return $nix_rc
      ;;
    mas)
      if ! command -v mas >/dev/null 2>&1; then
        echo "${RED}[mas]${NC} not installed"; return 1
      fi
      echo "${GREEN}[mas]${NC} upgrade"
      mas upgrade
      return $?
      ;;
    claude|claude-code)
      if ! command -v claude >/dev/null 2>&1; then
        echo "${RED}[Claude Code]${NC} not installed"; return 1
      fi
      echo "${GREEN}[Claude Code]${NC} update"
      claude update
      return $?
      ;;
    ollama)
      if ! command -v ollama >/dev/null 2>&1; then
        echo "${RED}[Ollama]${NC} not installed"; return 1
      fi
      local _ollama_skip=""
      if _ollama_skip="$(_ollama_skip_reason)"; then
        echo "${GREEN}[Ollama]${NC} $_ollama_skip"; return 0
      fi
      echo "${GREEN}[Ollama]${NC} update via official installer"
      # curl carries --fail; capture its status directly so a failed download
      # isn't masked by sh reading empty stdin and exiting 0.
      local _ollama_installer=""
      if ! _ollama_installer="$(_curl_safe -fsSL https://ollama.com/install.sh)" || [[ -z "$_ollama_installer" ]]; then
        echo "${RED}[Ollama]${NC} installer download failed"; return 1
      fi
      printf '%s\n' "$_ollama_installer" | sh
      return $?
      ;;
    opencode)
      if ! command -v opencode >/dev/null 2>&1; then
        echo "${RED}[OpenCode]${NC} not installed"; return 1
      fi
      echo "${GREEN}[OpenCode]${NC} upgrade"
      opencode upgrade
      return $?
      ;;
    llm)
      if ! command -v llm >/dev/null 2>&1; then
        echo "${RED}[llm]${NC} not installed"; return 1
      fi
      if command -v brew >/dev/null 2>&1 && brew list llm >/dev/null 2>&1; then
        echo "${GREEN}[llm]${NC} brew upgrade llm"
        brew upgrade llm
        return $?
      fi
      echo "${BLUE}[llm]${NC} not managed by Homebrew — update via its own manager (pipx/uv/pip)"
      return 0
      ;;
    help|-h|--help)
      cat <<EOF
Usage: update [target]

Targets:
  all                 Run the full update (default; Homebrew, all language
                      runtimes, package managers). Superseded runtime
                      versions are pruned — see MACSMITH_CLEAN_* below.
  brew | homebrew     brew update + upgrade + cleanup (autoremove if MACSMITH_CLEAN_BREW=1)
  macports            sudo port selfupdate + upgrade outdated
  node | nvm | npm    Install/use latest LTS, bump npm, prune superseded Node versions
  python | pyenv |    pyenv rehash, drop fabricated pyenv links, repair +
    pipx | conda      upgrade pipx venvs, conda update
  ruby | chruby |     gem update (180s timeout; cleanup if MACSMITH_CLEAN_GEM=1)
    rubygems | gem
  rust | rustup       rustup update
  swift | swiftly     swiftly self-update + install latest, prune superseded toolchains
  go | golang         brew upgrade go
  dotnet | net        dotnet workload + global tools update
  nix                 nix profile upgrade + gc
  mas                 mas upgrade
  claude | claude-code claude update
  ollama              official installer update
  opencode            opencode upgrade
  llm                 brew upgrade llm
  help                This message

Environment:
  MACSMITH_ALLOW_PROJECT_MODIFY=1  Opt in to running update from a project directory
  MACSMITH_UPDATE_WORKDIR=DIR       Safe working directory for update package-manager calls
  MACSMITH_CLEAN_{PYENV,NVM,CHRUBY,SWIFTLY}=0
                                    Keep superseded runtime versions. By default update
                                    removes older releases of a line (Python/Ruby X.Y,
                                    Node/Swift major) that has a newer install, unless
                                    active, default, kept or used by a pin/venv in \$HOME
  MACSMITH_CLEAN_{PYENV,NVM,CHRUBY}=1
                                    Prune every version but the active one (ignores pins)
  MACSMITH_CLEAN_BREW=1             Opt in to brew autoremove during update (off by default)
  MACSMITH_CLEAN_GEM=1              Opt in to gem cleanup during update (off by default)
  MACSMITH_{PYENV,NVM,CHRUBY,SWIFTLY}_KEEP
                                    Versions never pruned (comma or space separated)
EOF
      return 0
      ;;
    *)
      echo "${RED}unknown update target:${NC} $_target"
      echo "Try: update help"
      return 2
      ;;
  esac

  # Full "all" path below.
  local _update_failed=0
  _ensure_system_path
  echo "${GREEN}==> Update started $(date)${NC}"
  if [[ -f "$DATA_DIR/version" ]]; then
    echo "  Version: ${BLUE}$(<"$DATA_DIR/version")${NC}"
  fi

  # Check if we're in a project directory and warn user
  if _is_project_directory; then
    if [[ "${MACSMITH_ALLOW_PROJECT_MODIFY:-0}" == "1" ]]; then
      echo "  ${BLUE}INFO:${NC} Project directory detected; MACSMITH_ALLOW_PROJECT_MODIFY=1 is set"
      echo "  ${BLUE}INFO:${NC} Running update from the current directory by explicit opt-in"
    else
      echo "  ${BLUE}INFO:${NC} Project directory detected - project files will NOT be modified"
      echo "  ${BLUE}INFO:${NC} Only global/system packages will be updated"
      echo "  ${BLUE}INFO:${NC} To update project dependencies, run package manager commands manually in this directory"
    fi
  fi
  
  # Check macOS compatibility
  if ! _check_macos_compatibility; then
    echo "ERROR: This script requires macOS"
    return 1
  fi

  # Check for Homebrew - skip if missing (install via install.sh)
  if ! command -v brew >/dev/null 2>&1; then
    echo "${GREEN}[Homebrew]${NC} Not found - skipping"
    echo "  ${BLUE}INFO:${NC} To install Homebrew, run: 'sys-install'"
  fi
  
  if command -v brew >/dev/null 2>&1; then
    echo "${GREEN}[Homebrew]${NC} update/upgrade/cleanup..."
    local brew_errors=()
    
    local brew_update_output=""
    local brew_update_exit_code=0
    brew_update_output="$(brew update 2>&1)" || brew_update_exit_code=$?

    if [[ $brew_update_exit_code -eq 0 ]]; then
      # Check if output indicates an actual update occurred
      # brew update shows "Updated X tap(s)" or "==> Updated Formulae" when something changed
      # "Already up-to-date." means no update occurred
      if echo "$brew_update_output" | grep -qiE "(Already up-to-date|Already updated|No changes)"; then
        echo "  ${BLUE}INFO:${NC} Homebrew is already up to date"
      elif echo "$brew_update_output" | grep -qiE "(Updated [0-9]+ tap|==> Updated Formulae|==> Updating)"; then
        echo "  Homebrew updated successfully"
      else
        # Default to "already up to date" if output is minimal (indicates no changes)
        echo "  ${BLUE}INFO:${NC} Homebrew is already up to date"
      fi
      # Always show what Homebrew reported so users can see tap changes
      echo "$brew_update_output" | sed 's/^/    /'
      
      # Show what is queued for upgrade; --formula keeps casks out of the formula list.
      local brew_outdated_formula brew_outdated_cask
      brew_outdated_formula="$(brew outdated --formula --verbose 2>/dev/null || true)"
      brew_outdated_cask="$(brew outdated --cask --greedy --verbose 2>/dev/null || true)"
      local brew_outdated_formula_count=0
      local brew_outdated_cask_count=0
      [[ -n "$brew_outdated_formula" ]] && brew_outdated_formula_count=$(echo "$brew_outdated_formula" | grep -E '^[[:alnum:]]' | wc -l | tr -d ' ' || echo 0)
      [[ -n "$brew_outdated_cask" ]] && brew_outdated_cask_count=$(echo "$brew_outdated_cask" | grep -E '^[[:alnum:]]' | wc -l | tr -d ' ' || echo 0)
      local brew_outdated_total=$((brew_outdated_formula_count + brew_outdated_cask_count))
      if [[ -n "$brew_outdated_formula" || -n "$brew_outdated_cask" ]]; then
        echo "  Pending Homebrew updates:"
        if [[ -n "$brew_outdated_formula" ]]; then
          echo "    Formulae:"
          echo "$brew_outdated_formula" | sed 's/^/      /'
        fi
        if [[ -n "$brew_outdated_cask" ]]; then
          echo "    Casks:"
          echo "$brew_outdated_cask" | sed 's/^/      /'
        fi
      else
        echo "  ${BLUE}INFO:${NC} No pending Homebrew updates before upgrade"
      fi
    else
      brew_errors+=("update")
      echo "  ${RED}WARNING:${NC} Homebrew update failed"
      # Initialize variables that would have been set in the success path
      local brew_outdated_formula="" brew_outdated_cask=""
      local brew_outdated_formula_count=0 brew_outdated_cask_count=0
      local brew_outdated_total=0
    fi

    local brew_formula_upgraded=false
    local brew_cask_upgraded=false
    local brew_upgrade_formula_output=""
    local brew_upgrade_formula_exit_code=0

    if [[ "$brew_outdated_total" -gt 0 ]]; then
      echo "  Installing $brew_outdated_total package update(s), this may take a while..."
    fi

    brew_upgrade_formula_output="$(brew upgrade --formula 2>&1)" || brew_upgrade_formula_exit_code=$?

    if [[ $brew_upgrade_formula_exit_code -eq 0 ]]; then
      # Check if output indicates packages were actually upgraded
      if echo "$brew_upgrade_formula_output" | grep -qiE "(Already up-to-date|Nothing to upgrade|All formulae are up to date|No outdated packages|0 outdated packages)"; then
        echo "  ${BLUE}INFO:${NC} Homebrew formulae are already up to date"
      else
        # Count per-package Homebrew upgrade lines without the summary header.
        local upgraded_list=""
        upgraded_list="$(echo "$brew_upgrade_formula_output" | grep -E '^==> Upgrading ' | grep -vE '^==> Upgrading [0-9]+ outdated packages?:[[:space:]]*$' | sed -E 's/^==> Upgrading //' || true)"
        if [[ -n "$upgraded_list" ]]; then
          brew_formula_upgraded=true
          local upgraded_count
          upgraded_count="$(echo "$upgraded_list" | wc -l | tr -d ' ')"
          echo "  Upgraded $upgraded_count formula(e): $(echo "$upgraded_list" | paste -sd, - | sed 's/,/, /g')"
        else
          echo "  ${BLUE}INFO:${NC} Homebrew formulae checked (no changes detected)"
        fi
      fi
    else
      brew_errors+=("upgrade_formula")
      echo "  ${RED}WARNING:${NC} Homebrew formula upgrade failed (exit code: $brew_upgrade_formula_exit_code)"
    fi

    # Upgrade casks greedily so GUI apps are updated automatically
    local brew_upgrade_cask_output=""
    local brew_upgrade_cask_exit_code=0

    brew_upgrade_cask_output="$(brew upgrade --cask --greedy 2>&1)" || brew_upgrade_cask_exit_code=$?

    if [[ $brew_upgrade_cask_exit_code -eq 0 ]]; then
      if echo "$brew_upgrade_cask_output" | grep -qiE "(Already up-to-date|Nothing to upgrade|All casks are up to date|No outdated casks|0 outdated casks)"; then
        echo "  ${BLUE}INFO:${NC} Homebrew casks are already up to date"
      else
        # Same header-line filter as the formula path above.
        local upgraded_cask_list=""
        upgraded_cask_list="$(echo "$brew_upgrade_cask_output" | grep -E '^==> Upgrading ' | grep -vE '^==> Upgrading [0-9]+ outdated packages?:[[:space:]]*$' | sed -E 's/^==> Upgrading //' || true)"
        if [[ -n "$upgraded_cask_list" ]]; then
          brew_cask_upgraded=true
          local upgraded_cask_count
          upgraded_cask_count="$(echo "$upgraded_cask_list" | wc -l | tr -d ' ')"
          echo "  Upgraded $upgraded_cask_count cask(s): $(echo "$upgraded_cask_list" | paste -sd, - | sed 's/,/, /g')"
        else
          echo "  ${BLUE}INFO:${NC} Homebrew casks checked (no changes detected)"
        fi
      fi
    else
      brew_errors+=("upgrade_cask")
      echo "  ${RED}WARNING:${NC} Homebrew cask upgrade failed (exit code: $brew_upgrade_cask_exit_code)"
    fi

    # If we started with pending items, re-check to confirm everything is updated
    if [[ "${brew_outdated_total:-0}" -gt 0 ]]; then
      local brew_outdated_formula_after brew_outdated_cask_after
      brew_outdated_formula_after="$(brew outdated --verbose 2>/dev/null || true)"
      brew_outdated_cask_after="$(brew outdated --cask --greedy --verbose 2>/dev/null || true)"
      local brew_outdated_after_count=0
      [[ -n "$brew_outdated_formula_after" ]] && brew_outdated_after_count=$((brew_outdated_after_count + $(echo "$brew_outdated_formula_after" | grep -E '^[[:alnum:]]' | wc -l | tr -d ' ' || echo 0)))
      [[ -n "$brew_outdated_cask_after" ]] && brew_outdated_after_count=$((brew_outdated_after_count + $(echo "$brew_outdated_cask_after" | grep -E '^[[:alnum:]]' | wc -l | tr -d ' ' || echo 0)))
      if [[ $brew_outdated_after_count -gt 0 ]]; then
        echo "  ${BLUE}INFO:${NC} Some Homebrew items remain pending after upgrade (check pinned/held packages):"
        if [[ -n "$brew_outdated_formula_after" ]]; then
          echo "    Formulae:"
          echo "$brew_outdated_formula_after" | sed 's/^/      /'
        fi
        if [[ -n "$brew_outdated_cask_after" ]]; then
          echo "    Casks:"
          echo "$brew_outdated_cask_after" | sed 's/^/      /'
        fi
      elif [[ "$brew_formula_upgraded" == true || "$brew_cask_upgraded" == true ]]; then
        echo "  Homebrew packages upgraded successfully"
      fi
    elif [[ "$brew_formula_upgraded" == true || "$brew_cask_upgraded" == true ]]; then
      echo "  Homebrew packages upgraded successfully"
    fi
    
    # Upgrades orphan dependency-only formulae (old python@3.x, ...); autoremove
    # would drop them, but it can also remove ones projects rely on, so it is
    # opt-in (MACSMITH_CLEAN_BREW) and shows a dry-run otherwise.
    _brew_autoremove_guarded || brew_errors+=("autoremove")
    brew cleanup 2>/dev/null || brew_errors+=("cleanup")
    brew cleanup -s 2>/dev/null || true
    
    # Show brew doctor findings without treating informational output as an update failure.
    local _doctor_out
    if _doctor_out="$(brew doctor 2>&1)"; then
      echo "  Homebrew doctor check passed"
    else
      echo "  ${BLUE}INFO:${NC} brew doctor reported issues (usually cosmetic):"
      printf '%s\n' "$_doctor_out" | sed 's/^/    /'
    fi
    
    # Report summary of Homebrew issues
    if [[ ${#brew_errors[@]} -gt 0 ]]; then
      echo "  Homebrew issues: ${brew_errors[*]}"
      echo "  Consider running: brew doctor for detailed diagnostics"
      _update_failed=1
    fi
  fi

  # Check for MacPorts - skip if missing (install via install.sh)
  if ! command -v port >/dev/null 2>&1; then
    echo "${GREEN}[MacPorts]${NC} Not found - skipping"
    echo "  ${BLUE}INFO:${NC} To install MacPorts, run: 'sys-install'"
  fi
  
  if [[ -x /opt/local/bin/port ]]; then
    # Skip MacPorts in CI/CD environments (requires sudo)
    if _is_enabled "${CI:-}" || _is_enabled "${NONINTERACTIVE:-}"; then
      echo "${GREEN}[MacPorts]${NC} Skipped in CI/non-interactive mode (requires sudo)"
      # Continue with rest of update function, just skip MacPorts block
    else
      echo "${GREEN}[MacPorts]${NC} sudo required; you may be prompted..."
      local port_errors=()
    
    local port_output=""
    local port_exit_code=0
    port_output="$(sudo /opt/local/bin/port -v selfupdate 2>&1)" || port_exit_code=$?

    if [[ $port_exit_code -eq 0 ]]; then
      # "Adding port" or "parsed: 2+" = real update; "parsed: 0/1" = re-parse only.
      if echo "$port_output" | grep -qiE "Adding port"; then
        echo "  MacPorts updated successfully"
      elif echo "$port_output" | grep -qiE "(Ports successfully parsed:[[:space:]]+[2-9]|Ports successfully parsed:[[:space:]]+[0-9]{2,})"; then
        # Only consider it an update if 2+ ports were parsed (1 is often just re-parsing)
        # Grouped alternation to avoid false matches
        echo "  MacPorts updated successfully"
      elif echo "$port_output" | grep -qiE "(already|up to date|latest version|Up-to-date ports skipped|Ports successfully parsed:[[:space:]]+0|Ports successfully parsed:[[:space:]]+1)"; then
        echo "  ${BLUE}INFO:${NC} MacPorts is already up to date"
      else
        # Default to "already up to date" if we can't determine
        echo "  ${BLUE}INFO:${NC} MacPorts is already up to date"
      fi
    else
      port_errors+=("selfupdate")
      echo "  ${RED}WARNING:${NC} MacPorts selfupdate failed (exit code: $port_exit_code)"
    fi

    local port_upgrade_output=""
    local port_upgrade_exit_code=0
    port_upgrade_output="$(sudo /opt/local/bin/port -N upgrade outdated 2>&1)" || port_upgrade_exit_code=$?

    if [[ $port_upgrade_exit_code -eq 0 ]]; then
      # Check if output indicates packages were actually upgraded
      # "Nothing to upgrade" means no packages were upgraded
      if echo "$port_upgrade_output" | grep -qiE "(Nothing to upgrade|All ports are up to date|No packages to upgrade)"; then
        echo "  ${BLUE}INFO:${NC} MacPorts packages are already up to date"
      elif echo "$port_upgrade_output" | grep -qiE "(Upgrading|Installing|Building|Activating)"; then
        echo "  MacPorts packages upgraded successfully"
      else
        echo "  ${BLUE}INFO:${NC} MacPorts packages are already up to date"
      fi
    else
      port_errors+=("upgrade")
      echo "  ${RED}WARNING:${NC} Some MacPorts packages failed to upgrade (exit code: $port_upgrade_exit_code)"
    fi
    
    sudo /opt/local/bin/port reclaim -f --disable-reminders 2>/dev/null || port_errors+=("reclaim")
    (cd /tmp && sudo /opt/local/bin/port clean --all installed) 2>/dev/null || port_errors+=("clean")
    
    # Report summary of MacPorts issues
    if [[ ${#port_errors[@]} -gt 0 ]]; then
      echo "  MacPorts issues: ${port_errors[*]}"
      _update_failed=1
    fi
    fi  # End of else block for non-CI MacPorts update
  fi

  local pybin=""
  local pyenv_target=""
  local current_python=""
  local pyenv_previous=""
  local PYENV_ROOT="${PYENV_ROOT:-$HOME/.pyenv}"

  # Get current Python version before upgrade
  if command -v pyenv >/dev/null 2>&1; then
    current_python="$(pyenv version-name 2>/dev/null || true)"
    pyenv_previous="$current_python"
  else
    current_python="$(python3 -V 2>/dev/null | cut -d' ' -f2 || python -V 2>/dev/null | cut -d' ' -f2 || true)"
  fi
  
  if command -v pyenv >/dev/null 2>&1; then
    # First check installed versions (fast) before checking available (slow)
    local latest_installed="$(_pyenv_latest_installed)"
    local latest_available=""
    
    # Normalize current_python (handle empty or "system")
    [[ -z "$current_python" || "$current_python" == "system" ]] && current_python=""
    
    # If we have a latest installed version, use it as baseline
    if [[ -n "$latest_installed" ]]; then
      # Check if we need to activate the latest installed version
      if [[ -z "$current_python" || "$current_python" != "$latest_installed" ]]; then
        echo "${GREEN}[pyenv]${NC} Current: ${current_python:-system}, Latest installed: $latest_installed"
        # Activate latest installed immediately (fast)
        if pyenv_target="$(_pyenv_activate_latest "$latest_installed" 2>/dev/null)"; then
          echo "${GREEN}[pyenv]${NC} Activated: $pyenv_target"
          pybin="$(pyenv which python 2>/dev/null || true)"
          current_python="$pyenv_target"
        fi
      fi
      
      # Query the cached latest Python helper so stale data refreshes on schedule.
      latest_available="$(_pyenv_latest_available)"
    else
      # No installed versions - check what's available (may be slow, but cached)
      latest_available="$(_pyenv_latest_available)"
    fi
    
    if [[ -n "$latest_available" && "$current_python" != "$latest_available" ]]; then
      echo "${GREEN}[pyenv]${NC} Current: ${current_python:-system}, Latest available: $latest_available"
      
      # Check compatibility before upgrade
      if ! _check_python_upgrade_compatibility "$current_python" "$latest_available"; then
        echo ""
        echo "WARNING: Some global pip packages do not support Python $latest_available!"
        echo "   They stay behind in pyenv $current_python; pip will refuse those releases on the new interpreter."
        echo ""
        # Skip prompt in non-interactive mode
        local should_upgrade=false
        if _is_enabled "${NONINTERACTIVE:-}" || _is_enabled "${CI:-}"; then
          echo "  ${BLUE}INFO:${NC} Non-interactive mode: skipping Python upgrade (incompatible packages detected)"
          should_upgrade=false
        else
          echo -n "Do you want to continue with Python upgrade? (y/N): "
          local upgrade_reply=""
          IFS= read -r upgrade_reply || true
          if [[ "$upgrade_reply" =~ ^[Yy]$ ]]; then
            should_upgrade=true
          fi
        fi
        
        if [[ "$should_upgrade" == "true" ]]; then
          echo "${GREEN}[pyenv]${NC} Continuing with Python upgrade..."
          if pyenv_target="$(_pyenv_activate_latest "$latest_available")"; then
            echo "${GREEN}[pyenv]${NC} Using $pyenv_target"
            pybin="$(pyenv which python 2>/dev/null || true)"
          else
            echo "${GREEN}[pyenv]${NC} Could not activate latest Python (continuing)."
            pybin="$(pyenv which python 2>/dev/null || true)"
          fi
        else
          echo "${GREEN}[pyenv]${NC} Python upgrade cancelled by user"
          pyenv_target="$current_python"
          pybin="$(pyenv which python 2>/dev/null || true)"
        fi
      else
        echo "${GREEN}[pyenv]${NC} Activating latest Python..."
        if pyenv_target="$(_pyenv_activate_latest "$latest_available")"; then
          echo "${GREEN}[pyenv]${NC} Using $pyenv_target"
          pybin="$(pyenv which python 2>/dev/null || true)"
        else
          echo "${GREEN}[pyenv]${NC} Could not activate latest Python (continuing)."
          pybin="$(pyenv which python 2>/dev/null || true)"
        fi
      fi
    else
      echo "${GREEN}[pyenv]${NC} Already using latest Python: $current_python"
      pyenv_target="$current_python"
      pybin="$(pyenv which python 2>/dev/null || true)"
    fi
  fi
  [[ -z "$pybin" ]] && pybin="$(command -v python3 || command -v python || true)"
  # pyenv's shims precede Homebrew on PATH; classify the interpreter a shim would run.
  if [[ "$pybin" == "${PYENV_ROOT:-$HOME/.pyenv}/shims/"* ]]; then
    pybin="$(pyenv which "${pybin##*/}" 2>/dev/null || true)"
  fi
  if [[ -n "$pybin" ]]; then
    local python_errors=()
    local pyenv_version_dir=""
    local is_system_python=false
    local is_homebrew_python=false

    if _is_system_python "$pybin"; then
      is_system_python=true
    fi
    if _is_homebrew_python "$pybin"; then
      is_homebrew_python=true
    fi

    if [[ "$is_system_python" == true ]]; then
      echo "${GREEN}[Python]${NC} Detected system Python ($pybin) - skipping pip/setuptools/wheel upgrade"
      echo "  ${BLUE}INFO:${NC} System Python should not be modified - use pyenv or Homebrew Python for development"
      echo "  ${BLUE}INFO:${NC} To upgrade system Python packages, use: sudo pip3 install --upgrade <package> (not recommended)"
    else
      echo "${GREEN}[Python]${NC} Upgrading pip/setuptools/wheel and global packages..."
      if [[ "$is_homebrew_python" == true ]]; then
        echo "  ${BLUE}INFO:${NC} Homebrew Python detected - skipping pip/setuptools/wheel upgrades"
        echo "  ${BLUE}INFO:${NC} Homebrew manages pip/setuptools/wheel - use 'brew upgrade python@X' to update"
        echo "  ${BLUE}INFO:${NC} User-installed pip packages will still be upgraded below"
      else
        # Check if Python is a symlink to Homebrew (read-only, skip pip upgrades)
        if command -v pyenv >/dev/null 2>&1; then
          local current_pyenv_version=$(pyenv version-name 2>/dev/null || echo "")
          if [[ -n "$current_pyenv_version" && "$current_pyenv_version" != "system" ]]; then
            pyenv_version_dir="${PYENV_ROOT:-$HOME/.pyenv}/versions/$current_pyenv_version"
            if [[ -L "$pyenv_version_dir" ]]; then
              echo "  ${BLUE}INFO:${NC} Python is symlinked to Homebrew (read-only), skipping pip/setuptools/wheel upgrade"
              echo "  ${BLUE}INFO:${NC} Homebrew manages these packages - use 'brew upgrade python@X' to update"
            else
              # Regular pyenv installation - can upgrade pip
              if "$pybin" -m ensurepip --upgrade 2>/dev/null; then
                echo "  ensurepip upgraded successfully"
              else
                python_errors+=("ensurepip")
                echo "  ${RED}WARNING:${NC} ensurepip upgrade failed"
              fi
              
              if "$pybin" -m pip install --upgrade pip setuptools wheel 2>/dev/null; then
                echo "  pip/setuptools/wheel upgraded successfully"
              else
                python_errors+=("pip_upgrade")
                echo "  ${RED}WARNING:${NC} pip/setuptools/wheel upgrade failed"
              fi
            fi
          else
            # pyenv set to "system" - not system Python (already checked above), might be Homebrew or other
            if "$pybin" -m ensurepip --upgrade 2>/dev/null; then
              echo "  ensurepip upgraded successfully"
            else
              python_errors+=("ensurepip")
              echo "  ${RED}WARNING:${NC} ensurepip upgrade failed"
            fi
            
            if "$pybin" -m pip install --upgrade pip setuptools wheel 2>/dev/null; then
              echo "  pip/setuptools/wheel upgraded successfully"
            else
              python_errors+=("pip_upgrade")
              echo "  ${RED}WARNING:${NC} pip/setuptools/wheel upgrade failed"
            fi
          fi
        else
          # No pyenv - not system Python (already checked above), might be Homebrew or other
          if "$pybin" -m ensurepip --upgrade 2>/dev/null; then
            echo "  ensurepip upgraded successfully"
          else
            python_errors+=("ensurepip")
            echo "  ${RED}WARNING:${NC} ensurepip upgrade failed"
          fi
          
          if "$pybin" -m pip install --upgrade pip setuptools wheel 2>/dev/null; then
            echo "  pip/setuptools/wheel upgraded successfully"
          else
            python_errors+=("pip_upgrade")
            echo "  ${RED}WARNING:${NC} pip/setuptools/wheel upgrade failed"
          fi
        fi
      fi
    fi
    
    if command -v pipx >/dev/null 2>&1; then
      echo "${GREEN}[pipx]${NC} Upgrading all packages..."
      
      # Never export PIPX_DEFAULT_PYTHON here: tool venvs belong on pipx's own Homebrew Python, not on the pyenv version this update rotates.
      _pipx_repair_broken_venvs || python_errors+=("pipx_repair")

      # Try to upgrade all pipx packages
      local pipx_output
      pipx_output="$(pipx upgrade-all --verbose 2>&1)"
      local pipx_exit_code=$?
      
      if [[ $pipx_exit_code -eq 0 ]]; then
        # Check if output indicates packages were actually upgraded
        # pipx upgrade-all shows "No packages upgraded" when nothing changed
        # or shows package names when upgrading
        if echo "$pipx_output" | grep -qiE "(No packages upgraded|No packages to upgrade|already|up to date|nothing to do|all packages are)"; then
          echo "  ${BLUE}INFO:${NC} pipx packages are already up to date"
        elif echo "$pipx_output" | grep -qiE "(upgraded [a-z]|installed [a-z]|upgrading [a-z]|package.*upgraded|package.*installed|upgraded successfully)"; then
          echo "  pipx packages upgraded successfully"
        elif [[ -z "$pipx_output" ]] || [[ ${#pipx_output} -lt 20 ]]; then
          # Empty or very short output usually means nothing to upgrade
          echo "  ${BLUE}INFO:${NC} pipx packages are already up to date"
        else
          echo "  ${BLUE}INFO:${NC} pipx packages checked (may already be up to date)"
        fi
      else
        python_errors+=("pipx")
        echo "  ${RED}WARNING:${NC} pipx upgrade failed (exit code: $pipx_exit_code)"
        
        # Surface pipx's own diagnosis (the backend error and the failed-package
        # summary) instead of guessing, then point at the per-package fix. A blind
        # `pipx upgrade-all --force` retry only re-links apps in ~/.local/bin; it
        # cannot fix a backend failure and just repeated the slow failure.
        local pipx_failed=""
        pipx_failed="$(printf '%s\n' "$pipx_output" | sed -n 's/^The following package(s) failed to upgrade: *//p' | tail -n1)"
        printf '%s\n' "$pipx_output" | grep -E '^(stderr: |ERROR: |error: |Package backend exited|The following package)' | tail -n 6 | sed 's/^/    /'
        if [[ -n "$pipx_failed" ]]; then
          echo "  ${BLUE}INFO:${NC} Rebuild the failing venv(s) with: pipx reinstall ${pipx_failed//,/}"
        else
          echo "  ${BLUE}INFO:${NC} Re-run for details: pipx upgrade-all --verbose"
        fi
      fi
    else
      echo "${GREEN}[pipx]${NC} Not found - skipping"
      echo "  ${BLUE}INFO:${NC} To install pipx, run: 'dev-tools'"
    fi

    # Update miniforge/conda packages
    if command -v conda >/dev/null 2>&1; then
      echo "${GREEN}[conda/miniforge]${NC} Updating conda and packages..."
      _conda_update_base
    else
      # Miniforge installed but not initialized in PATH - detect dynamically
      local miniforge_path=""
      local HOMEBREW_PREFIX="$(_detect_brew_prefix)"
      local conda_paths=(
        "$HOME/miniforge3/bin/conda"
        "$HOME/miniforge/bin/conda"
        "$HOME/anaconda3/bin/conda"
        "$HOME/anaconda/bin/conda"
        "$HOMEBREW_PREFIX/Caskroom/miniforge/base/bin/conda"
        "$HOMEBREW_PREFIX/Caskroom/anaconda/base/bin/conda"
        "/usr/local/miniforge3/bin/conda"
        "/usr/local/anaconda3/bin/conda"
      )
      
      local candidate=""
      for candidate in "${conda_paths[@]}"; do
        if [[ -f "$candidate" ]]; then
          # Use zsh parameter expansion instead of dirname command
          miniforge_path="${candidate%/*}"
          break
        fi
      done
      
      if [[ -n "$miniforge_path" ]]; then
        echo "${GREEN}[miniforge]${NC} Initializing and updating miniforge..."
        # Initialize conda for this shell
        eval "$("$miniforge_path/conda" shell.zsh hook 2>/dev/null)" || true
        
        if command -v conda >/dev/null 2>&1; then
          _conda_update_base
        fi
      else
        echo "${GREEN}[conda]${NC} Not found - skipping"
        echo "  ${BLUE}INFO:${NC} To install conda, run: 'dev-tools'"
      fi
    fi
    
    # Upgrade global packages with better error handling (skip if system Python only)
    # Homebrew Python: Skip pip/setuptools/wheel (Homebrew manages), but upgrade user-installed packages
    if [[ "$is_system_python" == true ]]; then
      echo "  ${BLUE}INFO:${NC} Skipping global packages upgrade (system Python)"
    else
      # Upgrade only user-site packages for Homebrew Python and use normal scope for pyenv.
      _ensure_system_path
      local pip_list_scope=() pip_user_flag=()
      if [[ "$is_homebrew_python" == true ]]; then
        local _user_site="$("$pybin" -m site --user-site 2>/dev/null)"
        pip_list_scope=(--path "$_user_site")
        pip_user_flag=(--user)
        echo "  ${BLUE}INFO:${NC} Homebrew Python: site-packages are brew-managed (run 'brew upgrade'); only pip --user packages are upgraded here"
      fi
      local outdated_packages
      outdated_packages="$("$pybin" -m pip list --outdated "${pip_list_scope[@]}" --format=json 2>/dev/null | "$pybin" -c 'import json,sys
try:
    for p in json.load(sys.stdin):
        print(p["name"])
except Exception:
    pass' || true)"
      if [[ -n "$outdated_packages" ]]; then
        echo "  Upgrading global packages..."
        local failed_packages=()
        local _pip_err=""
        while IFS= read -r package; do
          [[ -z "$package" ]] && continue
          # Skip pip, setuptools, wheel if Homebrew Python (Homebrew manages these)
          if [[ "$is_homebrew_python" == true ]] && [[ "$package" == "pip" || "$package" == "setuptools" || "$package" == "wheel" ]]; then
            continue
          fi
          # Capture pip output to show actionable failure details.
          if ! _pip_err="$("$pybin" -m pip install -U "${pip_user_flag[@]}" "$package" 2>&1)"; then
            failed_packages+=("$package")
            printf '%s\n' "$_pip_err" | tail -3 | sed 's/^/      /'
          fi
        done <<< "$outdated_packages"
        
        if [[ ${#failed_packages[@]} -gt 0 ]]; then
          python_errors+=("global_packages")
          echo "  ${RED}WARNING:${NC} Failed to upgrade: ${failed_packages[*]}"
        else
          echo "  Global packages upgraded successfully"
        fi
      else
        echo "  ${BLUE}INFO:${NC} No outdated global packages found"
      fi
    fi
    
    # Report summary of Python issues
    if [[ ${#python_errors[@]} -gt 0 ]]; then
      echo "  Python issues: ${python_errors[*]}"
      _update_failed=1
    fi
    
    # Refresh command hash table after Python package updates
    hash -r 2>/dev/null || true
  else
    echo "${GREEN}[Python]${NC} Not found - skipping"
    echo "  ${BLUE}INFO:${NC} To install Python, run: 'dev-tools'"
  fi

  if command -v pyenv >/dev/null 2>&1; then
    _pyenv_remove_homebrew_links
  fi

  if command -v pyenv >/dev/null 2>&1 && [[ -n "$pyenv_target" && "$pyenv_target" != "system" ]]; then
    if _is_disabled "${MACSMITH_CLEAN_PYENV:-}"; then
      local kept_versions="" kept_count=0 kept_ver="" kept_dir=""
      while IFS= read -r kept_ver; do
        [[ -z "$kept_ver" || "$kept_ver" == "$pyenv_target" ]] && continue
        kept_dir="${PYENV_ROOT:-$HOME/.pyenv}/versions/$kept_ver"
        [[ -d "$kept_dir" && ! -L "$kept_dir" ]] || continue
        kept_versions+="${kept_versions:+, }$kept_ver ($(du -sh "$kept_dir" 2>/dev/null | cut -f1))"
        ((kept_count++)) || true
      done <<< "$(pyenv versions --bare 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$')"
      if (( kept_count > 0 )); then
        echo "${GREEN}[pyenv]${NC} Keeping $kept_count older version(s): $kept_versions"
        echo "  ${BLUE}INFO:${NC} MACSMITH_CLEAN_PYENV=${MACSMITH_CLEAN_PYENV} keeps them; unset it to prune superseded patch releases"
      fi
    elif _is_enabled "${MACSMITH_CLEAN_PYENV:-}"; then
      _pyenv_remove_all_but "$pyenv_target"
    else
      _pyenv_prune_superseded "$pyenv_target" "$pyenv_previous"
    fi
  fi

  # nvm is a shell function, not a command - check if it's available
  local nvm_available=false
  if type nvm >/dev/null 2>&1 || [[ -s "${NVM_DIR:-$HOME/.nvm}/nvm.sh" ]]; then
    # Source nvm if not already loaded
    if ! type nvm >/dev/null 2>&1; then
      [[ -s "${NVM_DIR:-$HOME/.nvm}/nvm.sh" ]] && source "${NVM_DIR:-$HOME/.nvm}/nvm.sh" 2>/dev/null || true
    fi
    if type nvm >/dev/null 2>&1; then
      nvm_available=true
    fi
  fi

  if [[ "$nvm_available" == "true" ]]; then
    echo "${GREEN}[Node]${NC} Ensuring latest LTS..."
    local prev_nvm="$(nvm current 2>/dev/null || true)"
    if ! nvm install --lts --latest-npm; then
      echo "  ${RED}WARNING:${NC} Failed to install/update Node LTS"
      _update_failed=1
    fi
    nvm alias default 'lts/*' >/dev/null 2>&1 || _update_failed=1
    # `nvm install --lts` already activates the version; only run `nvm use
    # default` if `default` resolves to a different version, otherwise it
    # prints a redundant "Now using node vX.Y.Z" line.
    local default_target="$(nvm version default 2>/dev/null || true)"
    local active_now="$(nvm current 2>/dev/null || true)"
    if [[ -n "$default_target" && "$default_target" != "$active_now" ]]; then
      nvm use default || _update_failed=1
    fi
    local active_nvm="$(nvm current 2>/dev/null || true)"
    # Only reinstall packages if we switched to a different version
    if [[ -n "$prev_nvm" && "$prev_nvm" != "system" && -n "$active_nvm" && "$prev_nvm" != "$active_nvm" ]]; then
      nvm reinstall-packages "$prev_nvm" || _update_failed=1
    fi
    if [[ -n "$active_nvm" && "$active_nvm" != "system" ]]; then
      if _is_disabled "${MACSMITH_CLEAN_NVM:-}"; then
        echo "${GREEN}[nvm]${NC} Superseded-version cleanup is off (MACSMITH_CLEAN_NVM=${MACSMITH_CLEAN_NVM})"
      elif _is_enabled "${MACSMITH_CLEAN_NVM:-}"; then
        local keep_list_raw="${MACSMITH_NVM_KEEP:-}"
        keep_list_raw="${keep_list_raw//,/ }"
        local keep_versions=("$active_nvm")

        if [[ -n "$keep_list_raw" ]]; then
          local keep_entry=""
          for keep_entry in ${=keep_list_raw}; do
            [[ "$keep_entry" == v* ]] || keep_entry="v$keep_entry"
            keep_versions+=("$keep_entry")
          done
        fi

        echo "${GREEN}[nvm]${NC} Removing older Node versions (keeping $active_nvm and any in MACSMITH_NVM_KEEP)..."
        # Get only actually installed versions dynamically
        # nvm ls shows only installed versions (not remote/available versions)
        while IFS= read -r ver; do
          [[ -z "$ver" ]] && continue
          local should_keep=false
          local keep_ver=""
          for keep_ver in "${keep_versions[@]}"; do
            if [[ "$ver" == "$keep_ver" ]]; then
              should_keep=true
              break
            fi
          done
          [[ "$should_keep" == true ]] && continue
          echo "  removing $ver"
          nvm uninstall "$ver" || echo "  ${RED}WARNING:${NC} Failed to remove $ver"
        done < <(nvm ls --no-colors --no-alias 2>/dev/null | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | sort -u)
      else
        _nvm_prune_superseded "$active_nvm"
      fi
    fi
  elif [[ "$nvm_available" != "true" ]] && command -v brew >/dev/null 2>&1 && brew list node >/dev/null 2>&1; then
    echo "${GREEN}[Node]${NC} Updating Node via Homebrew..."
    brew upgrade node || _update_failed=1
  else
    echo "${GREEN}[Node]${NC} Not found - skipping"
    echo "  ${BLUE}INFO:${NC} To install Node.js, run: 'dev-tools'"
  fi
  
  if command -v npm >/dev/null 2>&1; then
    # Update npm itself
    local npm_install_output=""
    local npm_install_exit_code=0
    npm_install_output="$(npm install -g npm 2>&1)" || npm_install_exit_code=$?

    if [[ $npm_install_exit_code -eq 0 ]]; then
      # Check if npm was actually updated
      if echo "$npm_install_output" | grep -qiE "(added|updated|upgraded|changed [0-9]+ packages)"; then
        # Only show success if it's not just metadata changes
        if ! echo "$npm_install_output" | grep -qiE "(unchanged|up to date|already installed)"; then
          echo "  npm updated successfully"
        fi
      fi
    else
      echo "  ${RED}WARNING:${NC} npm install failed (exit code: $npm_install_exit_code)"
      _update_failed=1
    fi

    # Update global packages
    local npm_update_output=""
    local npm_update_exit_code=0
    npm_update_output="$(npm update -g 2>&1)" || npm_update_exit_code=$?

    if [[ $npm_update_exit_code -eq 0 ]]; then
      # Check if packages were actually updated
      # "changed X packages" can be just metadata, not actual upgrades
      # Look for actual upgrade indicators
      if echo "$npm_update_output" | grep -qiE "(upgraded|updated [a-z]|installed [a-z]|removed [a-z])"; then
        echo "  npm global packages updated successfully"
      elif echo "$npm_update_output" | grep -qiE "(unchanged|up to date|already installed|no updates)"; then
        echo "  ${BLUE}INFO:${NC} npm global packages are already up to date"
      elif echo "$npm_update_output" | grep -qiE "changed [0-9]+ packages"; then
        # "changed X packages" alone usually means metadata only, not actual upgrades
        echo "  ${BLUE}INFO:${NC} npm global packages checked (no updates needed)"
      else
        echo "  ${BLUE}INFO:${NC} npm global packages checked (may already be up to date)"
      fi
    else
      echo "  ${RED}WARNING:${NC} npm update failed (exit code: $npm_update_exit_code)"
      _update_failed=1
    fi

    # Refresh command hash table after Node.js package updates
    hash -r 2>/dev/null || true
  fi

  local chruby_target=""
  
  if command -v gem >/dev/null 2>&1; then
    # Check if this is system Ruby (should not be modified)
    local ruby_bin=$(command -v ruby 2>/dev/null || echo "")
    if [[ -n "$ruby_bin" ]] && _is_system_ruby "$ruby_bin"; then
      echo "${GREEN}[RubyGems]${NC} Detected system Ruby ($ruby_bin) - skipping gem updates"
      echo "  ${BLUE}INFO:${NC} System Ruby should not be modified - use chruby, rbenv, or Homebrew Ruby for development"
      echo "  ${BLUE}INFO:${NC} System Ruby gems are managed by macOS and may require sudo (not recommended)"
    else
      echo "${GREEN}[RubyGems]${NC} Updating and cleaning gems..."
      local gem_update_output=""
      local gem_update_exit_code=0
      # Time-limit gem update with Perl because macOS lacks timeout(1).
      gem_update_output="$(perl -e 'alarm shift; exec @ARGV' 180 gem update --silent --no-document 2>&1)" || gem_update_exit_code=$?

      if [[ $gem_update_exit_code -eq 0 ]]; then
        # Check if output indicates gems were actually updated
        if echo "$gem_update_output" | grep -qiE "(updating|installing|upgraded|updated|Successfully)"; then
          echo "  Gems updated successfully"
        elif [[ -z "$gem_update_output" ]] || echo "$gem_update_output" | grep -qiE "(nothing|already|up to date|No updates)"; then
          echo "  ${BLUE}INFO:${NC} Gems are already up to date"
        else
          echo "  ${BLUE}INFO:${NC} Gems checked (may already be up to date)"
        fi
      elif [[ $gem_update_exit_code -eq 142 ]] || [[ $gem_update_exit_code -eq 14 ]]; then
        # perl's alarm sends SIGALRM; bash reports 128+14=142 (or 14 as the raw signal)
        echo "  ${RED}WARNING:${NC} gem update timed out after 180s (network stall?)"
        _update_failed=1
      else
        echo "  ${RED}WARNING:${NC} gem update failed (exit code: $gem_update_exit_code)"
        _update_failed=1
      fi
      
      # gem cleanup removes old gem versions, which a project may still pin, so
      # it is opt-in (matches the README "never uninstalls by default" promise).
      if ! _is_enabled "${MACSMITH_CLEAN_GEM:-}"; then
        echo "  ${BLUE}INFO:${NC} gem cleanup is opt-in; set MACSMITH_CLEAN_GEM=1 to prune old gem versions"
      else
        local gem_cleanup_output=""
        gem_cleanup_output="$(gem cleanup 2>&1 || echo "FAILED")"
        if [[ "$gem_cleanup_output" != *"FAILED"* ]]; then
          # gem cleanup shows "Removing" or specific gem names when it removes something;
          # "Clean up complete" alone (without "Removing") means nothing was removed.
          if echo "$gem_cleanup_output" | grep -qiE "(Removing [a-z]|Cleaning up [a-z]|removed [0-9]+|removing [0-9]+)"; then
            echo "  Gems cleaned successfully"
          elif echo "$gem_cleanup_output" | grep -qiE "(nothing|already|No|Clean up complete)" && ! echo "$gem_cleanup_output" | grep -qiE "(Removing|removing)"; then
            echo "  ${BLUE}INFO:${NC} Gems cleanup complete (nothing to clean)"
          else
            echo "  ${BLUE}INFO:${NC} Gems cleanup complete"
          fi
        else
          echo "  ${RED}WARNING:${NC} gem cleanup failed"
          _update_failed=1
        fi
      fi
    fi
  fi
  
  # chruby is a shell function, not a command - check if it's available.
  # Check Homebrew for chruby independently of the other source paths.
  local chruby_available=false
  if type chruby >/dev/null 2>&1; then
    chruby_available=true
  else
    if [[ -f /usr/local/share/chruby/chruby.sh ]]; then
      if source /usr/local/share/chruby/chruby.sh 2>/dev/null; then
        chruby_available=true
      fi
    fi
    if [[ "$chruby_available" != "true" ]] && [[ -f "$HOME/.local/share/chruby/chruby.sh" ]]; then
      if source "$HOME/.local/share/chruby/chruby.sh" 2>/dev/null; then
        chruby_available=true
      fi
    fi
    if [[ "$chruby_available" != "true" ]] && command -v brew >/dev/null 2>&1; then
      local chruby_path="$(brew --prefix chruby 2>/dev/null || echo "")"
      if [[ -n "$chruby_path" && -f "$chruby_path/share/chruby/chruby.sh" ]]; then
        if source "$chruby_path/share/chruby/chruby.sh" 2>/dev/null; then
          chruby_available=true
        fi
      fi
    fi
  fi
  
  if [[ "$chruby_available" == "true" ]]; then
    echo "${GREEN}[chruby]${NC} Ensuring latest Ruby is active..."
    if chruby_target="$(_chruby_install_latest 2>/dev/null)"; then
      echo "${GREEN}[chruby]${NC} Installed and activated: $chruby_target"
    else
      chruby_target="$(_chruby_latest_installed 2>/dev/null || true)"
      if [[ -n "$chruby_target" ]]; then
        echo "${GREEN}[chruby]${NC} Activating existing: $chruby_target"
        if ! chruby "$chruby_target" >/dev/null 2>&1; then
          echo "${RED}[chruby]${NC} Failed to activate $chruby_target"
          _update_failed=1
        fi
      else
        echo "${GREEN}[chruby]${NC} No Ruby versions found, installing latest..."
        if command -v ruby-install >/dev/null 2>&1; then
          local latest_ruby="$(_chruby_latest_available)"
          if [[ -n "$latest_ruby" ]]; then
            echo "${GREEN}[chruby]${NC} Installing ruby-$latest_ruby..."
            if ruby-install ruby "$latest_ruby"; then
              chruby_target="ruby-$latest_ruby"
              chruby "$chruby_target" >/dev/null 2>&1 || _update_failed=1
            else
              _update_failed=1
            fi
          else
            echo "${RED}[chruby]${NC} Could not determine latest Ruby version"
            _update_failed=1
          fi
        else
          echo "${RED}[chruby]${NC} ruby-install not found, cannot install Ruby"
          _update_failed=1
        fi
      fi
    fi
    
    # Auto-fix Ruby gems by default allow opt-out
    if _is_disabled "${MACSMITH_FIX_RUBY_GEMS:-}"; then
      echo "${GREEN}[Ruby]${NC} Gem auto-fix disabled; set MACSMITH_FIX_RUBY_GEMS=1 or unset to enable"
    else
      _fix_all_ruby_gems || _update_failed=1
    fi
  else
    echo "${GREEN}[chruby]${NC} Not found - skipping"
    echo "  ${BLUE}INFO:${NC} To install chruby, run: 'dev-tools'"
  fi

  if [[ "$chruby_available" == "true" ]] && [[ -n "$chruby_target" ]]; then
    local rubies_root="$HOME/.rubies"
    if [[ -d "$rubies_root" ]]; then
      if _is_disabled "${MACSMITH_CLEAN_CHRUBY:-}"; then
        echo "${GREEN}[chruby]${NC} Superseded-version cleanup is off (MACSMITH_CLEAN_CHRUBY=${MACSMITH_CLEAN_CHRUBY})"
      elif _is_enabled "${MACSMITH_CLEAN_CHRUBY:-}"; then
        _chruby_remove_all_but "$chruby_target"
      else
        _chruby_prune_superseded "$chruby_target"
      fi
    fi
  fi

  # Go
  if command -v go >/dev/null 2>&1; then
    _go_update_toolchain || _update_failed=1
  else
    echo "${GREEN}[Go]${NC} Not found - skipping"
    echo "  ${BLUE}INFO:${NC} To install Go, run: 'dev-tools'"
  fi

  # Swift
  if command -v swiftly >/dev/null 2>&1; then
    echo "${GREEN}[Swift]${NC} Updating Swift toolchain via swiftly..."
    
    # Check if swiftly is initialized
    if [[ -z "${SWIFTLY_HOME_DIR:-}" ]] && [[ ! -f "$HOME/.swiftly/env.sh" ]]; then
      echo "  ${BLUE}INFO:${NC} swiftly not initialized, initializing..."
      if ~/.swiftly/bin/swiftly init --quiet-shell-followup 2>/dev/null; then
        if [[ -f "$HOME/.swiftly/env.sh" ]]; then
          source "$HOME/.swiftly/env.sh" 2>/dev/null || true
          hash -r 2>/dev/null || true
          echo "  SUCCESS: swiftly initialized"
        fi
      else
        echo "  ${RED}WARNING:${NC} swiftly initialization failed"
        _update_failed=1
      fi
    fi
    
    # Update swiftly itself
    echo "  Updating swiftly..."
    local swiftly_output=""
    local swiftly_exit_code=0
    swiftly_output="$({ printf "y\ny\ny\ny\ny\n"; cat /dev/null; } | swiftly self-update 2>&1)" || swiftly_exit_code=$?

    if [[ $swiftly_exit_code -eq 0 ]] && [[ "$swiftly_output" != *"error"* ]] && [[ "$swiftly_output" != *"Error"* ]]; then
      # Check if output indicates an actual update occurred
      # swiftly self-update shows "Downloading" or "Installing" when updating
      if echo "$swiftly_output" | grep -qiE "(downloading|installing|updated to|upgraded to|new version)"; then
        echo "  swiftly updated successfully"
      elif echo "$swiftly_output" | grep -qiE "(already|up to date|current|latest|unchanged|no update|already installed)"; then
        echo "  ${BLUE}INFO:${NC} swiftly is already up to date"
      else
        # If output is empty or unclear, check exit code or assume no update
        # swiftly self-update returns 0 even when already up to date
        # So if output is empty/minimal, likely no update occurred
        if [[ -z "$swiftly_output" ]] || [[ ${#swiftly_output} -lt 10 ]]; then
          echo "  ${BLUE}INFO:${NC} swiftly is already up to date"
        else
          echo "  ${BLUE}INFO:${NC} swiftly checked (may already be up to date)"
        fi
      fi
    else
      echo "  ${RED}WARNING:${NC} swiftly self-update failed (may require manual intervention)"
      printf '%s\n' "$swiftly_output" | grep -iE 'error|fail|does not exist' | tail -n 3 | sed 's/^/    /'
      _update_failed=1
    fi
    
    # swiftly list shows "(in use)" for release toolchains and "(default)" for snapshots
    local current_swift=""
    # Check for release toolchain (in use)
    current_swift="$(swiftly list 2>/dev/null | grep -E '\(in use\)' | sed 's/Swift //' | sed 's/ (in use).*//' | awk '{print $1}' || echo "")"
    # If no release toolchain active, check for snapshot (default)
    if [[ -z "$current_swift" ]]; then
      current_swift="$(swiftly list 2>/dev/null | grep -E '\(default\)' | sed 's/.* //' | sed 's/ (default).*//' | awk '{print $1}' || echo "")"
    fi
    if [[ -n "$current_swift" ]]; then
      echo "  Current: Swift $current_swift"
      
      # Check if current version is a snapshot
      local is_snapshot=false
      if [[ "$current_swift" == *"snapshot"* ]] || [[ "$current_swift" == *"main"* ]] || [[ "$current_swift" == *"release"* ]]; then
        is_snapshot=true
        echo "  ${BLUE}INFO:${NC} Current version is a snapshot/development build"
      fi
      
      # Get latest stable release 
      # swiftly list-available outputs "Swift X.Y.Z" format, we need the version number
      local latest_stable="$(swiftly list-available 2>/dev/null | grep -E '^Swift [0-9]+\.[0-9]+\.[0-9]+' | head -n1 | awk '{print $2}' || echo "")"
      
      # Get latest snapshot if user wants snapshots (optional, can be controlled via env var)
      local latest_snapshot=""
      if [[ "${MACSMITH_SWIFT_SNAPSHOTS:-0}" == "1" ]]; then
        # swiftly list-available outputs snapshot names, extract version (usually 2nd field)
        latest_snapshot="$(swiftly list-available 2>/dev/null | grep -E "(main-snapshot|release.*snapshot)" | head -n1 | awk '{print $2}' || echo "")"
      fi
      
      # Determine target version (prefer stable unless snapshot is explicitly requested)
      local swift_target_version=""
      if [[ -n "$latest_stable" && "$latest_stable" != "$current_swift" ]]; then
        swift_target_version="$latest_stable"
      elif [[ -n "$latest_snapshot" && "$latest_snapshot" != "$current_swift" && "$is_snapshot" == "true" ]]; then
        swift_target_version="$latest_snapshot"
      fi
      
      if [[ -n "$swift_target_version" ]]; then
        echo "  Latest available: Swift $swift_target_version"
        # Use --assume-yes to avoid prompts
        if _swiftly_install "$swift_target_version" --assume-yes; then
          # Explicitly switch active toolchain (--use on install may not switch when already installed).
          # Run from $HOME so swiftly doesn't rewrite a project-local/ancestor .swift-version.
          if ! (cd "$HOME" && swiftly use "$swift_target_version") 2>/dev/null; then
            _update_failed=1
          fi
          hash -r 2>/dev/null || true
          # Verify the switch actually happened
          local verify_active="$(swiftly list 2>/dev/null | grep '(in use)' || true)"
          if [[ "$verify_active" == *"$swift_target_version"* ]]; then
            echo "  SUCCESS: Updated to Swift $swift_target_version"
          else
            echo "  ${RED}WARNING:${NC} Installed Swift $swift_target_version but active toolchain may not have switched"
            echo "  ${BLUE}INFO:${NC} Run 'swiftly use $swift_target_version' manually to switch"
            _update_failed=1
          fi
        else
          echo "  ${RED}WARNING:${NC} Failed to install Swift $swift_target_version"
          _update_failed=1
        fi
      else
        echo "  Swift is up to date ($current_swift)"
      fi
      
      # Check for newer snapshots (informational only)
      if [[ "$is_snapshot" == "false" && -n "$latest_snapshot" ]]; then
        echo "  ${BLUE}INFO:${NC} Development snapshot available: $latest_snapshot (set MACSMITH_SWIFT_SNAPSHOTS=1 to enable)"
      fi
    else
      echo "  ${BLUE}INFO:${NC} No Swift version active via swiftly"
      # Check if any Swift version (release or snapshot) is installed but not active
      local installed_swift=""
      # Check for release toolchain first
      installed_swift="$(swiftly list 2>/dev/null | grep -E '^Swift [0-9]+\.[0-9]+\.[0-9]+' | head -n1 | sed 's/Swift //' | awk '{print $1}' || echo "")"
      # If no release, check for snapshot
      if [[ -z "$installed_swift" ]]; then
        installed_swift="$(swiftly list 2>/dev/null | grep -E 'snapshot' | grep -v 'Installed snapshot' | head -n1 | awk '{print $1}' || echo "")"
      fi
      if [[ -n "$installed_swift" ]]; then
        echo "  ${BLUE}INFO:${NC} Swift $installed_swift is installed but not active, activating..."
        if echo "y" | swiftly use "$installed_swift" --global-default 2>/dev/null; then
          echo "  SUCCESS: Activated Swift $installed_swift"
          hash -r 2>/dev/null || true
        else
          echo "  ${RED}WARNING:${NC} Failed to activate Swift $installed_swift"
          _update_failed=1
        fi
      else
        # Install latest stable if no version is installed
        # swiftly list-available outputs "Swift X.Y.Z" format, we need the version number
        local latest_stable="$(swiftly list-available 2>/dev/null | grep -E '^Swift [0-9]+\.[0-9]+\.[0-9]+' | head -n1 | awk '{print $2}' || echo "")"
        if [[ -n "$latest_stable" && "$latest_stable" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
          echo "  Installing latest stable: Swift $latest_stable"
          if _swiftly_install "$latest_stable" --assume-yes --use; then
            echo "  SUCCESS: Installed Swift $latest_stable"
            hash -r 2>/dev/null || true
          else
            echo "  ${RED}WARNING:${NC} Failed to install Swift $latest_stable"
            _update_failed=1
          fi
        else
          echo "  ${BLUE}INFO:${NC} Could not determine latest stable version"
          echo "  ${BLUE}INFO:${NC} Run 'swiftly list-available' to see available Swift versions"
        fi
      fi
    fi
    # Every release is a separate ~5 GB toolchain; drop the ones a newer install superseded.
    _is_disabled "${MACSMITH_CLEAN_SWIFTLY:-}" || _swiftly_prune_superseded
  elif command -v swift >/dev/null 2>&1; then
    echo "${GREEN}[Swift]${NC} Swift found (system or Homebrew installation)"
    local swift_version="$(swift --version 2>/dev/null | head -n1 | sed 's/.*version //' | cut -d' ' -f1 || echo "unknown")"
    echo "  Current: Swift $swift_version"
    # If installed via Homebrew, try to update
    if command -v brew >/dev/null 2>&1 && brew list swift >/dev/null 2>&1; then
      echo "  Updating Swift via Homebrew..."
      if brew upgrade swift 2>/dev/null; then
        local new_version="$(swift --version 2>/dev/null | head -n1 | sed 's/.*version //' | cut -d' ' -f1 || echo "unknown")"
        echo "  SUCCESS: Updated to Swift $new_version"
      else
        echo "  ${RED}WARNING:${NC} Homebrew Swift update failed"
        _update_failed=1
      fi
    else
      echo "  ${BLUE}INFO:${NC} Swift is system-installed (update via Xcode or install swiftly for version management)"
      echo "  ${BLUE}INFO:${NC} Install swiftly: curl -O https://download.swift.org/swiftly/darwin/swiftly.pkg && installer -pkg swiftly.pkg -target CurrentUserHomeDirectory"
    fi
  else
    echo "${GREEN}[Swift]${NC} Not found - skipping"
    echo "  ${BLUE}INFO:${NC} To install Swift, run: 'dev-tools'"
  fi

  # Rust - use rustup for comprehensive updates
  if command -v rustup >/dev/null 2>&1; then
    echo "${GREEN}[Rust]${NC} Updating Rust toolchain and components via rustup..."
    local rust_errors=()
    
    # Update rustup itself first
    local rustup_output=""
    local rustup_exit_code=0
    # `rustup self update` is disabled (and returns non-zero) when rustup is
    # externally managed, e.g. installed via Homebrew — skip it there.
    local _rustup_path _rustup_brew
    _rustup_path="$(command -v rustup 2>/dev/null)"
    _rustup_brew="$(_detect_brew_prefix)"
    if [[ -n "$_rustup_brew" && "$_rustup_path" == "$_rustup_brew"/* ]]; then
      echo "  ${BLUE}INFO:${NC} rustup is Homebrew-managed — skipping self-update (brew upgrades it)"
    else
      echo "  Updating rustup..."
      rustup_output="$(rustup self update 2>&1)" || rustup_exit_code=$?
    fi

    if [[ $rustup_exit_code -eq 0 ]]; then
      # Check if output indicates an actual update occurred
      if echo "$rustup_output" | grep -qiE "(updated|upgraded|installed|new version)"; then
        echo "    rustup updated successfully"
      elif echo "$rustup_output" | grep -qiE "(unchanged|already|up to date|current|latest)"; then
        echo "    ${BLUE}INFO:${NC} rustup is already up to date"
      else
        echo "    ${BLUE}INFO:${NC} rustup checked (may already be up to date)"
      fi
    else
      rust_errors+=("rustup_self")
      echo "    ${RED}WARNING:${NC} rustup self update failed (exit code: $rustup_exit_code)"
    fi

    # Update all installed toolchains
    echo "  Updating all Rust toolchains..."
    local toolchain_output=""
    local toolchain_exit_code=0
    toolchain_output="$(rustup update 2>&1)" || toolchain_exit_code=$?

    if [[ $toolchain_exit_code -eq 0 ]]; then
      # Check if output indicates an actual update occurred
      if echo "$toolchain_output" | grep -qiE "(updated|upgraded|installed|new version)"; then
        echo "    Toolchains updated successfully"
      elif echo "$toolchain_output" | grep -qiE "(unchanged|already|up to date|current|latest)"; then
        echo "    ${BLUE}INFO:${NC} Rust toolchains are already up to date"
      else
        echo "    ${BLUE}INFO:${NC} Rust toolchains checked (may already be up to date)"
      fi
    else
      rust_errors+=("toolchains")
      echo "    ${RED}WARNING:${NC} Toolchain update failed (exit code: $toolchain_exit_code)"
    fi

    # Set default toolchain to stable
    echo "  Setting default toolchain to stable..."
    rustup default stable 2>/dev/null || rust_errors+=("default_toolchain")
    
    # `rustup component add` says "up to date" when unchanged; only report success
    # on actual install output.
    echo "  Ensuring rustup components are installed..."
    local rustup_component_output=""
    local rustup_component_exit=0
    rustup_component_output="$(rustup component add rustfmt clippy 2>&1)" || rustup_component_exit=$?
    if [[ $rustup_component_exit -ne 0 ]]; then
      rust_errors+=("components")
      echo "  ${RED}WARNING:${NC} rustup component install failed"
    elif echo "$rustup_component_output" | grep -qE "^(installing|info: installing)"; then
      echo "    Components added/updated"
    else
      echo "  ${BLUE}INFO:${NC} rustup components already up to date"
    fi
    
    # Report Rust issues
    if [[ ${#rust_errors[@]} -gt 0 ]]; then
      echo "  Rust issues: ${rust_errors[*]}"
      _update_failed=1
    fi
  else
    echo "${GREEN}[Rust]${NC} Not found - skipping"
    echo "  ${BLUE}INFO:${NC} To install Rust, run: 'dev-tools'"
  fi

  # Cargo (Rust package manager) - update globally installed packages
  if command -v cargo >/dev/null 2>&1; then
    _cargo_update_packages || _update_failed=1
  fi

  # .NET SDK - update if installed
  if command -v dotnet >/dev/null 2>&1; then
    echo "${GREEN}[.NET]${NC} Updating .NET SDK and workloads..."
    local dotnet_errors=()
    
    # Check current version
    local current_dotnet_version=""
    current_dotnet_version="$(dotnet --version 2>/dev/null || echo "")"
    if [[ -n "$current_dotnet_version" ]]; then
      echo "  Current .NET SDK version: $current_dotnet_version"
    fi
    
    # Try to update via Homebrew if installed via Homebrew
    if command -v brew >/dev/null 2>&1; then
      local brew_dotnet_info=""
      brew_dotnet_info="$(brew list --formula 2>/dev/null | grep -E '^dotnet$' || echo "")"
      if [[ -n "$brew_dotnet_info" ]]; then
        echo "  Updating .NET via Homebrew..."
        local brew_upgrade_output=""
        local brew_upgrade_exit_code=0
        brew_upgrade_output="$(brew upgrade dotnet 2>&1)" || brew_upgrade_exit_code=$?

        if [[ $brew_upgrade_exit_code -eq 0 ]]; then
          if echo "$brew_upgrade_output" | grep -qiE "(Upgrading|==> Pouring|Upgraded|changed)"; then
            echo "    SUCCESS: .NET updated via Homebrew"
          elif echo "$brew_upgrade_output" | grep -qiE "(Already up-to-date|Nothing to upgrade)"; then
            echo "    ${BLUE}INFO:${NC} .NET is already up to date via Homebrew"
          else
            echo "    ${BLUE}INFO:${NC} .NET checked via Homebrew (may already be up to date)"
          fi
        else
          dotnet_errors+=("brew_upgrade")
          echo "    ${RED}WARNING:${NC} Failed to update .NET via Homebrew (exit code: $brew_upgrade_exit_code)"
        fi
      fi
    fi
    
    # Update .NET workloads
    echo "  Updating .NET workloads..."
    local workload_output=""
    local workload_exit_code=0
    workload_output="$(dotnet workload update 2>&1)" || workload_exit_code=$?

    if [[ $workload_exit_code -eq 0 ]]; then
      if echo "$workload_output" | grep -qiE "(Updated|Installed|Successfully)"; then
        echo "    SUCCESS: .NET workloads updated"
      elif echo "$workload_output" | grep -qiE "(already|up to date|No updates)"; then
        echo "    ${BLUE}INFO:${NC} .NET workloads are already up to date"
      else
        echo "    ${BLUE}INFO:${NC} .NET workloads checked (may already be up to date)"
      fi
    else
      # Workload update failure is not critical - workloads may not be installed
      echo "    ${BLUE}INFO:${NC} No workloads to update or workload update not needed"
    fi

    # Update global .NET tools
    echo "  Updating global .NET tools..."
    # First check if there are any global tools installed
    local tool_list_output=""
    local tool_list_exit_code=0
    tool_list_output="$(dotnet tool list --global 2>&1)" || tool_list_exit_code=$?
    local tool_count=0
    if [[ $tool_list_exit_code -eq 0 ]]; then
      # Count only tool rows whose second field begins with a version number.
      tool_count=$(echo "$tool_list_output" | grep -E "^[a-zA-Z0-9._-]+[[:space:]]+[0-9]" | wc -l | tr -d ' ' || echo "0")
    fi

    if [[ "$tool_count" -eq 0 ]]; then
      echo "    ${BLUE}INFO:${NC} No global .NET tools installed"
    else
      echo "    Found $tool_count global .NET tool(s), updating..."
      local tool_update_output=""
      local tool_update_exit_code=0
      tool_update_output="$(_dotnet_update_tools 2>&1)" || tool_update_exit_code=$?

      if [[ $tool_update_exit_code -eq 0 ]]; then
        if echo "$tool_update_output" | grep -qiE "(Updated|Upgraded|Installed|Successfully)"; then
          echo "    SUCCESS: Global .NET tools updated"
        elif echo "$tool_update_output" | grep -qiE "(already|up to date|No updates)"; then
          echo "    ${BLUE}INFO:${NC} Global .NET tools are already up to date"
        else
          echo "    ${BLUE}INFO:${NC} Global .NET tools checked (may already be up to date)"
        fi
      else
        dotnet_errors+=("tool_update")
        echo "    ${RED}WARNING:${NC} Global .NET tools update failed (exit code: $tool_update_exit_code)"
      fi
    fi
    
    # Report .NET issues
    if [[ ${#dotnet_errors[@]} -gt 0 ]]; then
      echo "  .NET issues: ${dotnet_errors[*]}"
      echo "  ${BLUE}INFO:${NC} If .NET was installed via official installer, update manually from: https://dotnet.microsoft.com/download"
      _update_failed=1
    fi
  else
    echo "${GREEN}[.NET]${NC} Not found - skipping"
    echo "  ${BLUE}INFO:${NC} To install .NET SDK, run: 'dev-tools'"
  fi

  # Check for mas - skip if missing (install via install.sh)
  if ! command -v mas >/dev/null 2>&1; then
    echo "${GREEN}[mas]${NC} Not found - skipping"
    echo "  ${BLUE}INFO:${NC} To install mas, run: 'sys-install'"
  fi
  
  # mas (Mac App Store CLI) - update App Store apps
  if command -v mas >/dev/null 2>&1; then
    echo "${GREEN}[mas]${NC} Updating Mac App Store apps..."
    local mas_errors=()
    
    # Check for outdated apps
    local outdated_output
    local outdated_exit_code=0
    outdated_output=$(mas outdated 2>&1) || outdated_exit_code=$?

    if [[ $outdated_exit_code -ne 0 ]] || [[ "$outdated_output" == *"Error"* ]]; then
      mas_errors+=("check")
      echo "  ${RED}WARNING:${NC} Failed to check for App Store updates (exit code: $outdated_exit_code)"
      echo "  ${BLUE}INFO:${NC} Make sure you're signed in to App Store: open -a 'App Store'"
    elif [[ -z "$outdated_output" ]] || echo "$outdated_output" | grep -qiE "(All.*up to date|Nothing to update)"; then
      echo "  ${BLUE}INFO:${NC} All App Store apps are up to date"
    else
      # Count outdated apps
      local outdated_count
      outdated_count="$(_mas_count_outdated "$outdated_output")"

      if [[ "$outdated_count" -gt 0 ]]; then
        echo "  Found $outdated_count outdated app(s):"
        echo "$outdated_output" | head -5
        [[ "$outdated_count" -gt 5 ]] && echo "  ... and $((outdated_count - 5)) more"

        echo "  Updating apps..."
        local mas_update_output
        local mas_update_exit_code=0
        # mas should run without sudo to use per-user App Store authentication
        # Try mas upgrade first
        mas_update_output=$(mas upgrade 2>&1) || mas_update_exit_code=$?

        if [[ $mas_update_exit_code -ne 0 ]] || [[ "$mas_update_output" == *"Error"* ]]; then
          mas_errors+=("update")
          echo "  ${RED}WARNING:${NC} Failed to update App Store apps (exit code: $mas_update_exit_code)"
          echo "  ${BLUE}INFO:${NC} You may need to sign in to App Store or enter your password"
        elif echo "$mas_update_output" | grep -qiE "(Upgrading|Downloading|Installed)"; then
          echo "  SUCCESS: App Store apps updated"
        else
          echo "  ${BLUE}INFO:${NC} App Store apps checked (may require manual update)"
        fi
      fi
    fi
    
    if [[ ${#mas_errors[@]} -gt 0 ]]; then
      echo "  mas issues: ${mas_errors[*]}"
      _update_failed=1
    fi
  fi

  # Check for Nix - skip if missing (install via install.sh)
  if ! command -v nix >/dev/null 2>&1 && ! [[ -d /nix ]] && ! [[ -f /nix/var/nix/profiles/default/bin/nix ]]; then
    echo "${GREEN}[Nix]${NC} Not found - skipping"
    echo "  ${BLUE}INFO:${NC} To install Nix, run: 'sys-install'"
  fi
  
  # Nix - integrated update with smart preview and cleanup
  if command -v nix >/dev/null 2>&1; then
    echo "${GREEN}[Nix]${NC} Updating packages..."
    local nix_errors=()
    
    # Update nix profile packages
    local profile_count
    profile_count=$(_nix_profile_count)
    if [[ "$profile_count" -gt 0 ]]; then
      local nix_profile_output=""
      local nix_profile_exit_code=0
      nix_profile_output="$(nix profile upgrade --all 2>&1)" || nix_profile_exit_code=$?

      if [[ $nix_profile_exit_code -eq 0 ]]; then
        # Check if output indicates packages were actually updated
        if echo "$nix_profile_output" | grep -qiE "(upgraded|installed|downloading|building|changed)"; then
          echo "  nix profile packages updated successfully"
        elif echo "$nix_profile_output" | grep -qiE "(unchanged|already|up to date|nothing to do)"; then
          echo "  ${BLUE}INFO:${NC} nix profile packages are already up to date"
        else
          echo "  ${BLUE}INFO:${NC} nix profile packages checked (may already be up to date)"
        fi
      else
        nix_errors+=("profile")
        echo "  ${RED}WARNING:${NC} nix profile update failed (exit code: $nix_profile_exit_code)"
      fi
    fi

    # Update nix-env packages
    local env_count
    env_count=$(nix-env -q 2>/dev/null | wc -l | tr -d ' ' || echo "0")
    if [[ "$env_count" -gt 0 ]]; then
      local nix_env_output=""
      local nix_env_exit_code=0
      nix_env_output="$(nix-env -u '*' 2>&1)" || nix_env_exit_code=$?

      if [[ $nix_env_exit_code -eq 0 ]]; then
        # Check if output indicates packages were actually updated
        if echo "$nix_env_output" | grep -qiE "(upgraded|installed|downloading|building|changed)"; then
          echo "  nix-env packages updated successfully"
        elif echo "$nix_env_output" | grep -qiE "(unchanged|already|up to date|nothing to do)"; then
          echo "  ${BLUE}INFO:${NC} nix-env packages are already up to date"
        else
          echo "  ${BLUE}INFO:${NC} nix-env packages checked (may already be up to date)"
        fi
      else
        nix_errors+=("nix-env")
        echo "  ${RED}WARNING:${NC} nix-env update failed (exit code: $nix_env_exit_code)"
      fi
    fi
    
    # Cleanup Nix store (gc + optimise)
    # Try new CLI first, fall back to sudo nix-collect-garbage (works without experimental features)
    echo "  Cleaning Nix store..."
    local gc_output
    local gc_exit_code=0
    gc_output=$(nix store gc 2>&1) || gc_exit_code=$?
    if [[ $gc_exit_code -ne 0 ]]; then
      # Retry classic Nix cleanup only with cached sudo credentials.
      gc_exit_code=0
      gc_output=$(sudo -n /nix/var/nix/profiles/default/bin/nix-collect-garbage 2>&1) || gc_exit_code=$?
    fi
    if [[ $gc_exit_code -eq 0 ]]; then
      local freed_space
      freed_space=$(echo "$gc_output" | grep -iE "(freed|removed|deleted).*[0-9]+.*(bytes|KB|MB|GB)" | head -1 || echo "")
      if [[ -n "$freed_space" ]]; then
        echo "  Nix store cleaned: $freed_space"
      else
        echo "  Nix store cleaned successfully"
      fi
    else
      # Treat missing cached sudo as a skipped cleanup rather than an update failure.
      echo "  ${BLUE}INFO:${NC} Nix store cleanup skipped (needs sudo; run 'sudo nix-collect-garbage')"
    fi

    # Optimise store (may require sudo for hardlinking in /nix/store)
    # Try new CLI first, fall back to classic nix-store --optimise via non-
    # interactive sudo (-n) so it never prompts mid-update.
    if nix store optimise 2>/dev/null; then
      echo "  Nix store optimised successfully"
    elif sudo -n /nix/var/nix/profiles/default/bin/nix-store --optimise 2>/dev/null; then
      echo "  Nix store optimised successfully (via sudo)"
    else
      echo "  ${BLUE}INFO:${NC} Nix store optimisation skipped (needs sudo)"
    fi
    
    # Smart Nix CLI upgrade check (preview and auto-skip downgrades)
    echo "  Checking for Nix CLI updates..."
    local current_nix_version
    current_nix_version=$(nix --version 2>/dev/null | head -n1 | sed 's/nix (Nix) //' || echo "")
    
    if [[ -n "$current_nix_version" && "$current_nix_version" != "not in PATH" && "$current_nix_version" != "unknown" ]]; then
      # Run preview (dry-run) to check target version
      local upgrade_preview
      # Skip the version check when sudo credentials are not cached.
      upgrade_preview=$(sudo -n -H /nix/var/nix/profiles/default/bin/nix upgrade-nix --dry-run --profile /nix/var/nix/profiles/default 2>&1 || echo "")
      
      if [[ -n "$upgrade_preview" ]]; then
        # Parse target version from preview output
        local nix_target_version=""
        nix_target_version=$(echo "$upgrade_preview" | grep -iE "would upgrade to version|upgrade to" | sed -E 's/.*[vV]?([0-9]+\.[0-9]+\.[0-9]+).*/\1/' | head -1 || echo "")
        
        # Only process if we have a valid target version (suppress debug output)
        if [[ -n "$nix_target_version" && "$nix_target_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$nix_target_version" != "$current_nix_version" ]]; then
          # Compare versions
          local current_major current_minor current_patch
          local target_major target_minor target_patch
          
          IFS='.' read -r current_major current_minor current_patch <<< "$current_nix_version"
          IFS='.' read -r target_major target_minor target_patch <<< "$nix_target_version"

          # Normalize: strip non-numeric suffixes (e.g., "10pre20241025" -> "10") and default to 0
          current_patch="${current_patch%%[!0-9]*}"; [[ -z "$current_patch" ]] && current_patch=0
          target_patch="${target_patch%%[!0-9]*}"; [[ -z "$target_patch" ]] && target_patch=0
          current_major="${current_major%%[!0-9]*}"; [[ -z "$current_major" ]] && current_major=0
          current_minor="${current_minor%%[!0-9]*}"; [[ -z "$current_minor" ]] && current_minor=0
          target_major="${target_major%%[!0-9]*}"; [[ -z "$target_major" ]] && target_major=0
          target_minor="${target_minor%%[!0-9]*}"; [[ -z "$target_minor" ]] && target_minor=0
          
          # Check if it's a downgrade
          local is_downgrade=false
          if [[ "$current_major" -gt "$target_major" ]] || \
             ([[ "$current_major" -eq "$target_major" ]] && [[ "$current_minor" -gt "$target_minor" ]]) || \
             ([[ "$current_major" -eq "$target_major" ]] && [[ "$current_minor" -eq "$target_minor" ]] && [[ "$current_patch" -gt "$target_patch" ]]); then
            is_downgrade=true
          fi
          
          if [[ "$is_downgrade" == "true" ]]; then
            echo "  ${RED}WARNING:${NC} Nix CLI upgrade skipped: would downgrade ($current_nix_version -> $nix_target_version)"
            echo "  nix upgrade-nix follows nixpkgs fallback and may be older than installed Nix"
          else
            echo "  ${BLUE}INFO:${NC} Nix CLI upgrade available: $current_nix_version -> $nix_target_version"
            echo "  To upgrade: sudo -H nix upgrade-nix --profile /nix/var/nix/profiles/default"
          fi
        else
          echo "  Nix CLI is up to date ($current_nix_version)"
        fi
      else
        echo "  Could not check Nix CLI upgrade (preview requires sudo or nix not properly configured)"
      fi
    else
      echo "  Could not determine current Nix version"
    fi
    
    # Fix insecure completion directories through zsh's compaudit.
    if autoload -Uz compaudit 2>/dev/null && command -v compaudit >/dev/null 2>&1; then
      local insecure_dirs
      # compaudit prints its "There are insecure ..." header on stderr; keep it away from chmod.
      insecure_dirs=$(compaudit 2>/dev/null || true)
      if [[ -n "$insecure_dirs" ]]; then
        echo "  Fixing zsh insecure completion directories..."
        if echo "$insecure_dirs" | xargs -I {} chmod g-w,o-w {} 2>/dev/null; then
          echo "  zsh completion permissions fixed"
        else
          echo "  ${RED}WARNING:${NC} Could not fix zsh completion permissions (may require sudo)"
        fi
      fi
    fi
    
    if [[ ${#nix_errors[@]} -gt 0 ]]; then
      echo "  Nix issues: ${nix_errors[*]}"
      _update_failed=1
    fi
  fi

  # AI tools
  if command -v claude >/dev/null 2>&1; then
    echo "${GREEN}[Claude Code]${NC} update"
    claude update || _update_failed=1
  fi
  if command -v ollama >/dev/null 2>&1; then
    local _ollama_skip=""
    if _ollama_skip="$(_ollama_skip_reason)"; then
      echo "${GREEN}[Ollama]${NC} $_ollama_skip"
    else
      echo "${GREEN}[Ollama]${NC} update via official installer"
      local _ollama_installer=""
      if _ollama_installer="$(_curl_safe -fsSL https://ollama.com/install.sh)" && [[ -n "$_ollama_installer" ]]; then
        printf '%s\n' "$_ollama_installer" | sh || _update_failed=1
      else
        echo "${RED}[Ollama]${NC} installer download failed"; _update_failed=1
      fi
    fi
  fi
  if command -v opencode >/dev/null 2>&1; then
    echo "${GREEN}[OpenCode]${NC} upgrade"
    opencode upgrade || _update_failed=1
  fi
  if command -v llm >/dev/null 2>&1; then
    # The brew step above already upgraded every outdated formula; a second
    # `brew upgrade llm` only re-downloaded the API JSON and warned "already installed".
    if command -v brew >/dev/null 2>&1 && brew list llm >/dev/null 2>&1; then
      echo "${GREEN}[llm]${NC} managed by Homebrew (updated by the brew step)"
    fi
  fi

  hash -r 2>/dev/null || true
  _ensure_system_path
  echo "${GREEN}==> Update finished $(date)${NC}"
  # Propagate subsystem failures to callers.
  return "$_update_failed"
}

_run_update_from_safe_cwd() {
  local _target="${1:-all}"
  case "$_target" in
    help|-h|--help)
      _update_impl "$@"
      return $?
      ;;
    all|brew|homebrew|macports|node|nvm|npm|python|pyenv|pipx|conda|ruby|chruby|rubygems|gem|rust|rustup|cargo|swift|swiftly|go|golang|dotnet|net|nix|mas|claude|claude-code|ollama|opencode|llm)
      ;;
    *)
      _update_impl "$@"
      return $?
      ;;
  esac

  if [[ "${MACSMITH_ALLOW_PROJECT_MODIFY:-0}" == "1" ]]; then
    _update_impl "$@"
    return $?
  fi

  local _original_cwd="${PWD:-$(pwd)}"
  local _project_marker=""

  if ! _is_project_directory; then
    _update_impl "$@"
    return $?
  fi

  _project_marker="$(_project_file_marker_in_dir "$_original_cwd")" || _project_marker="project marker"

  local _safe_cwd="${MACSMITH_UPDATE_WORKDIR:-$DATA_DIR/update-workdir}"

  if ! mkdir -p "$_safe_cwd" 2>/dev/null; then
    echo "  ${RED}ERROR:${NC} Project file '$_project_marker' detected in $_original_cwd"
    echo "  ${RED}ERROR:${NC} Could not create safe update directory: $_safe_cwd"
    echo "  ${BLUE}INFO:${NC} Set MACSMITH_UPDATE_WORKDIR to a writable directory, or set MACSMITH_ALLOW_PROJECT_MODIFY=1 to opt in."
    return 1
  fi

  local _original_abs=""
  local _safe_abs=""
  _original_abs="$(builtin cd "$_original_cwd" 2>/dev/null && pwd -P)" || _original_abs="$_original_cwd"
  _safe_abs="$(builtin cd "$_safe_cwd" 2>/dev/null && pwd -P)" || _safe_abs="$_safe_cwd"

  # Reject workdirs anywhere inside the detected project root.
  local _project_root="" _guard_abs="$_original_abs"
  _project_root="$(_find_project_root "$_original_cwd")"
  if [[ -n "$_project_root" ]]; then
    _guard_abs="$(builtin cd "$_project_root" 2>/dev/null && pwd -P)" || _guard_abs="$_project_root"
  fi

  case "$_safe_abs" in
    "$_guard_abs"| "$_guard_abs"/*)
      echo "  ${RED}ERROR:${NC} Project file '$_project_marker' detected in $_original_cwd"
      echo "  ${RED}ERROR:${NC} MACSMITH_UPDATE_WORKDIR must be outside the project directory (${_project_root:-$_original_cwd})"
      echo "  ${BLUE}INFO:${NC} Current safe directory: $_safe_cwd"
      echo "  ${BLUE}INFO:${NC} Set MACSMITH_ALLOW_PROJECT_MODIFY=1 to opt in to running from the project."
      return 1
      ;;
  esac

  echo "  ${BLUE}INFO:${NC} Project file '$_project_marker' detected in $_original_cwd"
  echo "  ${BLUE}INFO:${NC} Running update from $_safe_cwd to avoid modifying project files"
  echo "  ${BLUE}INFO:${NC} Set MACSMITH_ALLOW_PROJECT_MODIFY=1 to opt in to running from the current directory"

  if ! builtin cd "$_safe_cwd"; then
    echo "  ${RED}ERROR:${NC} Could not enter safe update directory: $_safe_cwd"
    return 1
  fi

  _update_impl "$@"
  local _update_rc=$?

  if ! builtin cd "$_original_cwd"; then
    echo "  ${RED}WARNING:${NC} Could not restore original directory: $_original_cwd"
  fi

  return $_update_rc
}

update() {
  _run_update_from_safe_cwd "$@"
}

# VERIFY

# Time-limit version probes and detach stdin to prevent interactive hangs.
_probe() { perl -e 'alarm shift; exec @ARGV' 10 "$@" </dev/null; }

# First line of a version probe that is not a warning. Kotlin 2.5 prints a
# deprecation notice for the `kotlin` launcher ahead of its version.
_first_version_line() {
  grep -v -i '^warning:' | head -n1
}

# Time-limit a network command with Perl's alarm.
_timeout() { perl -e 'alarm shift; exec @ARGV' "$@"; }

verify() {
  _ensure_system_path || true
  echo "${GREEN}==> Verify $(date)${NC}"
  # Count per-tool results for the final summary.
  local _verify_ok=0
  local _verify_warn=0
  local _verify_miss=0
  local _verify_missing=()
  # Update verification counters through zsh's dynamic scope.
  ok()   { printf "%-15s OK (%s)\n" "$1" "$2"; ((_verify_ok++)) || true; }
  warn() { printf "%-15s ${RED}WARN${NC} (%s)\n" "$1" "$2"; ((_verify_warn++)) || true; }
  miss() { printf "%-15s Not installed\n" "$1"; ((_verify_miss++)) || true; _verify_missing+=("$1"); }

  if command -v ruby >/dev/null 2>&1; then
    ok "Ruby" "$(ruby -v)"
    command -v gem >/dev/null 2>&1 && ok "Gem" "$(gem -v)"
    # Source chruby if not already a shell function (zsh.sh sources it in login
    # shells, but this script can be run without the shell init path)
    if ! type chruby >/dev/null 2>&1; then
      [[ -f /usr/local/share/chruby/chruby.sh ]] && source /usr/local/share/chruby/chruby.sh 2>/dev/null || true
      [[ -f "$HOME/.local/share/chruby/chruby.sh" ]] && source "$HOME/.local/share/chruby/chruby.sh" 2>/dev/null || true
      if ! type chruby >/dev/null 2>&1 && command -v brew >/dev/null 2>&1; then
        local chruby_path="$(brew --prefix chruby 2>/dev/null || echo "")"
        [[ -n "$chruby_path" && -f "$chruby_path/share/chruby/chruby.sh" ]] && source "$chruby_path/share/chruby/chruby.sh" 2>/dev/null || true
      fi
    fi
    if type chruby >/dev/null 2>&1; then
      local chruby_version="$(chruby --version 2>/dev/null | head -n1)"
      if [[ -n "$chruby_version" ]]; then
        ok "chruby" "$chruby_version"
      else
        ok "chruby" "installed"
      fi
    fi
  else
    if type chruby >/dev/null 2>&1 || [[ -f /usr/local/share/chruby/chruby.sh ]] || [[ -f "$HOME/.local/share/chruby/chruby.sh" ]]; then
      warn "Ruby" "not installed (run 'update' to install)"
    else
      miss "Ruby"
      echo "  ${BLUE}INFO:${NC} To install Ruby and chruby, run: 'dev-tools'"
    fi
  fi

  local pybin="$(command -v python3 || command -v python || true)"
  if [[ -n "$pybin" ]]; then
    # When pyenv is active with a non-system version, show pyenv-managed version as primary
    if command -v pyenv >/dev/null 2>&1; then
      local active_py="$(pyenv version-name 2>/dev/null || true)"
      local latest_py="$(_pyenv_latest_installed)"
      if [[ -n "$active_py" && "$active_py" != "system" ]]; then
        ok "Python" "Python $active_py (pyenv)"
        # Check for Homebrew python that differs from pyenv
        local brew_python=""
        local brew_pfx="$(_detect_brew_prefix)"
        if [[ -n "$brew_pfx" && -x "$brew_pfx/bin/python3" ]]; then
          brew_python="$("$brew_pfx/bin/python3" -V 2>/dev/null || true)"
        fi
        local brew_py_short="${brew_python#Python }"
        if [[ -n "$brew_python" && "$brew_py_short" != "$active_py" ]]; then
          echo "  ${BLUE}INFO:${NC} Homebrew python3 is $brew_python"
        fi
      else
        ok "Python" "$("$pybin" -V 2>/dev/null)"
      fi
      if [[ -n "$latest_py" && "$active_py" == "$latest_py" ]]; then
        ok "pyenv" "active $active_py"
      else
        warn "pyenv" "active ${active_py:-unknown}; latest ${latest_py:-unknown}"
      fi
    else
      ok "Python" "$("$pybin" -V 2>/dev/null)"
    fi
    # Check for pip (try pip, pip3, or python3 -m pip)
    local pip_cmd=""
    if command -v pip >/dev/null 2>&1; then
      pip_cmd="pip"
    elif command -v pip3 >/dev/null 2>&1; then
      pip_cmd="pip3"
    elif "$pybin" -m pip --version >/dev/null 2>&1; then
      pip_cmd="$pybin -m pip"
    fi
    if [[ -n "$pip_cmd" ]]; then
      ok "pip" "$($pip_cmd --version 2>/dev/null | head -n1 || echo "available")"
    else
      warn "pip" "not in PATH"
    fi
    command -v pipx >/dev/null 2>&1 && ok "pipx" "$(pipx --version 2>/dev/null || echo "installed")"
    if command -v conda >/dev/null 2>&1; then
      ok "conda" "$(conda --version 2>/dev/null || echo "installed")"
    else
      # Check for miniforge/anaconda in common locations
      local conda_paths=(
        "$HOME/miniforge3/bin/conda"
        "$HOME/miniforge/bin/conda"
        "$HOME/anaconda3/bin/conda"
        "$HOME/anaconda/bin/conda"
      )
      # Only add brew paths if brew is installed
      if command -v brew >/dev/null 2>&1; then
        local brew_prefix="$(brew --prefix 2>/dev/null || echo "")"
        if [[ -n "$brew_prefix" ]]; then
          conda_paths+=(
            "$brew_prefix/Caskroom/miniforge/base/bin/conda"
            "$brew_prefix/Caskroom/anaconda/base/bin/conda"
          )
        fi
      fi
      conda_paths+=(
        "/usr/local/miniforge3/bin/conda"
        "/usr/local/anaconda3/bin/conda"
      )
      local conda_found=false
      local candidate=""
      for candidate in "${conda_paths[@]}"; do
        if [[ -f "$candidate" ]]; then
          local conda_version="$("$candidate" --version 2>/dev/null || echo "installed")"
          warn "conda" "$conda_version (not in PATH)"
          conda_found=true
          break
        fi
      done
      if [[ "$conda_found" == false ]]; then
        miss "conda"
        echo "  ${BLUE}INFO:${NC} To install conda, run: 'dev-tools'"
      fi
    fi
  else
    if command -v pyenv >/dev/null 2>&1; then
      warn "Python" "not installed (run 'update' to install)"
    else
      miss "Python"
      echo "  ${BLUE}INFO:${NC} To install Python and pyenv, run: 'dev-tools'"
    fi
  fi

  # nvm is a shell function, check with type
  local nvm_loaded=false
  if type nvm >/dev/null 2>&1; then
    nvm_loaded=true
  elif [[ -s "${NVM_DIR:-$HOME/.nvm}/nvm.sh" ]]; then
    source "${NVM_DIR:-$HOME/.nvm}/nvm.sh" 2>/dev/null && nvm_loaded=true || true
  fi

  if command -v node >/dev/null 2>&1 || [[ "$nvm_loaded" == "true" ]]; then
    # When nvm is active with a non-system version, show nvm-managed version as primary
    if [[ "$nvm_loaded" == "true" ]]; then
      local nvm_current="$(nvm current 2>/dev/null || true)"
      local defv="$(nvm version default 2>/dev/null || true)"
      if [[ -n "$nvm_current" && "$nvm_current" != "system" && "$nvm_current" != "N/A" && "$nvm_current" != "none" ]]; then
        ok "Node" "$nvm_current (nvm)"
        # Check for Homebrew node that differs from nvm
        local brew_node=""
        local brew_pfx="$(_detect_brew_prefix)"
        if [[ -n "$brew_pfx" && -x "$brew_pfx/bin/node" ]]; then
          brew_node="$("$brew_pfx/bin/node" -v 2>/dev/null || true)"
        fi
        if [[ -n "$brew_node" && "$brew_node" != "$nvm_current" ]]; then
          echo "  ${BLUE}INFO:${NC} Homebrew node is $brew_node"
        fi
      else
        if command -v node >/dev/null 2>&1; then
          ok "Node" "$(node -v)"
        else
          warn "Node" "not installed (nvm active but no version selected)"
        fi
      fi
      if command -v npm >/dev/null 2>&1; then ok "npm" "$(npm -v)"; else warn "npm" "not in PATH"; fi
      if [[ -n "$defv" && "$nvm_current" == "$defv" ]]; then
        ok "nvm" "current $nvm_current"
      else
        warn "nvm" "current ${nvm_current:-N/A}; default ${defv:-N/A}"
      fi
    else
      ok "Node" "$(node -v)"
      if command -v npm >/dev/null 2>&1; then ok "npm" "$(npm -v)"; else warn "npm" "not in PATH"; fi
    fi
  else
    miss "Node"
    echo "  ${BLUE}INFO:${NC} To install Node.js and nvm, run: 'dev-tools'"
  fi

  if command -v rustc >/dev/null 2>&1; then
    ok "Rust" "$(rustc -V)"
  else
    if command -v rustup >/dev/null 2>&1; then
      warn "Rust" "not installed (run 'update' to install)"
    else
      miss "Rust"
      echo "  ${BLUE}INFO:${NC} To install Rust and rustup, run: 'dev-tools'"
    fi
  fi
  if command -v rustup >/dev/null 2>&1; then
    local active="$(rustup show active-toolchain 2>/dev/null | head -n1)"
    if [[ "$active" == stable* ]]; then ok "rustup" "$active"; else warn "rustup" "$active"; fi
  fi
  command -v cargo >/dev/null 2>&1 && ok "Cargo" "$(cargo --version 2>/dev/null || echo "installed")"

  # .NET
  if command -v dotnet >/dev/null 2>&1; then
    local dotnet_version="$(dotnet --version 2>/dev/null || echo "unknown")"
    local dotnet_sdks=""
    dotnet_sdks="$(dotnet --list-sdks 2>/dev/null | wc -l | tr -d ' ' || echo "0")"
    if [[ "$dotnet_sdks" -gt 0 ]]; then
      ok ".NET" "$dotnet_version ($dotnet_sdks SDK(s))"
    else
      ok ".NET" "$dotnet_version"
    fi
  else
    miss ".NET"
    echo "  ${BLUE}INFO:${NC} To install .NET SDK, run: 'dev-tools'"
  fi

  # Swift
  if command -v swift >/dev/null 2>&1; then
    local swift_version="$(swift --version 2>/dev/null | head -n1 | sed 's/.*version //' | cut -d' ' -f1 || echo "unknown")"
    local swift_source=""
    
    # Check if Swift is from swiftly
    if command -v swiftly >/dev/null 2>&1; then
      # swiftly list shows "(in use)" for active version, not "*"
      local swiftly_current="$(swiftly list 2>/dev/null | grep -E '\(in use\)' | sed 's/Swift //' | sed 's/ (in use).*//' | awk '{print $1}' || echo "")"
      if [[ -n "$swiftly_current" ]]; then
        swift_source=" (swiftly: $swiftly_current)"
        # Check if it's a snapshot
        if [[ "$swiftly_current" == *"snapshot"* ]] || [[ "$swiftly_current" == *"main"* ]]; then
          swift_source="${swift_source} [snapshot]"
        fi
        ok "Swift" "$swift_version$swift_source"
        ok "swiftly" "active $swiftly_current"
      else
        local swiftly_installed="$(swiftly list 2>/dev/null | head -n1 || echo "")"
        if [[ -n "$swiftly_installed" ]]; then
          ok "Swift" "$swift_version (system/Homebrew, swiftly installed but not active)"
          ok "swiftly" "installed (no active version)"
        else
          ok "Swift" "$swift_version (system/Homebrew)"
          warn "swiftly" "installed but no versions installed"
        fi
      fi
    else
      ok "Swift" "$swift_version (system/Homebrew)"
    fi
  else
    if command -v swiftly >/dev/null 2>&1; then
      warn "Swift" "not installed (run 'update' to install)"
      local swiftly_installed="$(swiftly list 2>/dev/null | head -n1 || echo "")"
      if [[ -n "$swiftly_installed" ]]; then
        warn "swiftly" "installed but Swift not in PATH"
      else
        warn "swiftly" "installed but not initialized"
      fi
    else
      miss "Swift"
      echo "  ${BLUE}INFO:${NC} To install Swift and swiftly, run: 'dev-tools'"
    fi
  fi

  if command -v go >/dev/null 2>&1; then
    ok "Go" "$(go version)"
  else
    miss "Go"
    echo "  ${BLUE}INFO:${NC} To install Go, run: 'dev-tools'"
  fi
  if command -v java >/dev/null 2>&1; then
    ok "Java" "$(java -version 2>&1 | head -n1)"
  else
    miss "Java"
    echo "  ${BLUE}INFO:${NC} To install Java, run: 'dev-tools'"
  fi
  if command -v clang >/dev/null 2>&1; then ok "Clang" "$(clang --version | head -n1)"; else miss "Clang"; fi
  if command -v gcc >/dev/null 2>&1; then ok "GCC" "$(gcc --version | head -n1)"; else warn "GCC" "not found"; fi
  
  # Detect MySQL dynamically
  local mysql_found=false
  if command -v mysql >/dev/null 2>&1; then
    ok "MySQL" "$(mysql --version)"
    mysql_found=true
  else
    # Check common MySQL installation locations
    local mysql_paths=(
      "/usr/local/mysql/bin/mysql"
      "/opt/homebrew/opt/mysql/bin/mysql"
      "/opt/homebrew/opt/mariadb/bin/mysql"
    )
    # Only add brew paths if brew is installed
    if command -v brew >/dev/null 2>&1; then
      local brew_mysql_prefix="$(brew --prefix mysql 2>/dev/null || echo "")"
      local brew_mariadb_prefix="$(brew --prefix mariadb 2>/dev/null || echo "")"
      [[ -n "$brew_mysql_prefix" ]] && mysql_paths+=("$brew_mysql_prefix/bin/mysql")
      [[ -n "$brew_mariadb_prefix" ]] && mysql_paths+=("$brew_mariadb_prefix/bin/mysql")
    fi
    
    for mysql_path in "${mysql_paths[@]}"; do
      if [[ -x "$mysql_path" ]]; then
        ok "MySQL" "$("$mysql_path" --version)"
        mysql_found=true
        break
      fi
    done
    
    if [[ "$mysql_found" == false ]]; then
      warn "MySQL" "not found"
    fi
  fi

  if command -v docker >/dev/null 2>&1; then
    ok "Docker" "$(docker -v)"
    if command -v docker-compose >/dev/null 2>&1; then
      ok "Compose" "$(docker-compose -v)"
    elif docker compose version >/dev/null 2>&1; then
      ok "Compose" "$(docker compose version | head -n1)"
    else
      warn "Compose" "not found"
    fi
  else
    miss "Docker"
  fi

  if command -v brew >/dev/null 2>&1; then
    local brew_version="$(brew --version 2>/dev/null | head -n1 || echo "installed")"
    ok "Homebrew" "$brew_version"
  else
    miss "Homebrew"
    echo "  ${BLUE}INFO:${NC} To install Homebrew, run: 'sys-install'"
  fi
  if command -v port >/dev/null 2>&1; then
    local port_version="$(port version 2>/dev/null || echo "installed")"
    ok "MacPorts" "$port_version"
  else
    warn "MacPorts" "not installed"
    echo "  ${BLUE}INFO:${NC} To install MacPorts, run: 'sys-install'"
  fi

  # mas (Mac App Store CLI)
  if command -v mas >/dev/null 2>&1; then
    local mas_version="$(mas version 2>/dev/null || echo "installed")"
    local mas_app_count
    mas_app_count=$(mas list 2>/dev/null | wc -l | tr -d ' ' || echo "0")
    if [[ "$mas_app_count" -gt 0 ]]; then
      ok "mas" "$mas_version ($mas_app_count App Store apps)"
    else
      ok "mas" "$mas_version (no App Store apps installed)"
    fi
  else
    miss "mas"
    echo "  ${BLUE}INFO:${NC} To install mas, run: 'sys-install'"
  fi

  # Nix - comprehensive status check
  if command -v nix >/dev/null 2>&1; then
    local nix_version="$(nix --version 2>/dev/null | head -n1 | sed 's/nix (Nix) //' || echo "unknown")"
    local nix_status=""
    
    # Check installation completeness
    if [[ -d /nix ]] && [[ -f /nix/var/nix/profiles/default/bin/nix ]]; then
      # Check daemon
      if pgrep -x nix-daemon >/dev/null 2>&1; then
        nix_status=" (daemon running)"
      else
        nix_status=" (daemon not running)"
      fi
      
      # Note: We don't show package count in verify - only in versions
      ok "Nix" "$nix_version$nix_status"
    else
      warn "Nix" "$nix_version (installation incomplete)"
    fi
  else
    # Check if Nix is installed but not in PATH
    if [[ -d /nix ]] && [[ -f /nix/var/nix/profiles/default/bin/nix ]]; then
      warn "Nix" "installed but not in PATH (run: ./scripts/nix-macos-maintenance.sh ensure-path or reinstall)"
    else
      miss "Nix"
      echo "  ${BLUE}INFO:${NC} To install Nix, run: 'sys-install'"
    fi
  fi

  if command -v mongod >/dev/null 2>&1; then
    local mongodb_version="$(mongod --version 2>/dev/null | head -n1 | sed 's/db version //' || echo "unknown")"
    local mongodb_status="stopped"
    if pgrep -x mongod >/dev/null 2>&1; then
      mongodb_status="running"
    fi
    ok "MongoDB" "$mongodb_version ($mongodb_status)"
  else
    miss "MongoDB"
  fi
  
  if command -v psql >/dev/null 2>&1; then
    local postgres_version="$(psql --version 2>/dev/null | sed 's/psql (PostgreSQL) //' | sed 's/ .*//' || echo "unknown")"
    local postgres_status="stopped"
    if pgrep -x postgres >/dev/null 2>&1; then
      postgres_status="running"
    fi
    ok "PostgreSQL" "$postgres_version ($postgres_status)"
  else
    miss "PostgreSQL"
  fi
  
  # Treat empty, time-limited language-tool probes as warnings.
  local _ver=""
  for _tool in uv bun pnpm deno; do
    if command -v "$_tool" >/dev/null 2>&1; then
      _ver="$(_probe "$_tool" --version 2>/dev/null | head -n1)"
      if [[ -n "$_ver" ]]; then ok "$_tool" "$_ver"; else warn "$_tool" "version probe failed/timed out"; fi
    fi
  done
  # Probe AI tools.
  for _tool in claude ollama opencode llm; do
    if command -v "$_tool" >/dev/null 2>&1; then
      if [[ "$_tool" == ollama ]]; then
        _ver="$(_ollama_version)"
      else
        _ver="$(_probe "$_tool" --version 2>/dev/null | head -n1)"
      fi
      if [[ -n "$_ver" ]]; then ok "$_tool" "$_ver"; else warn "$_tool" "version probe failed/timed out"; fi
    fi
  done
  # Probe each JVM tool according to its version-output format.
  for _tool in kotlin scala clojure gradle mvn groovy; do
    if command -v "$_tool" >/dev/null 2>&1; then
      case "$_tool" in
        kotlin) _ver="$(_probe kotlin -version 2>&1 | _first_version_line)" ;;
        gradle) _ver="$(_probe gradle --version 2>&1 | grep -E '^Gradle ' | head -n1)" ;;
        *)      _ver="$(_probe "$_tool" --version 2>/dev/null | head -n1)" ;;
      esac
      if [[ -n "$_ver" ]]; then ok "$_tool" "$_ver"; else warn "$_tool" "version probe failed/timed out"; fi
    fi
  done
  unset _tool _ver

  # One-line summary so users don't have to scroll the list to see overall status
  local _verify_total=$((_verify_ok + _verify_warn + _verify_miss))
  echo ""
  if (( _verify_miss == 0 && _verify_warn == 0 )); then
    echo "${GREEN}Summary: $_verify_ok/$_verify_total tools OK${NC}"
  else
    printf "Summary: %d/%d OK" "$_verify_ok" "$_verify_total"
    (( _verify_warn > 0 )) && printf ", %d warning(s)" "$_verify_warn"
    (( _verify_miss > 0 )) && printf ", %d missing" "$_verify_miss"
    printf "\n"
    if (( _verify_miss > 0 )); then
      echo "Missing: ${_verify_missing[*]}"
    fi
  fi
  echo "${GREEN}==> Verify done${NC}"
  return 0
}

# VERSIONS

versions() {
  _ensure_system_path
  echo "${GREEN}================== TOOL VERSIONS ==================${NC}"
  if command -v ruby >/dev/null 2>&1; then
    echo "Ruby ........... $(ruby -v)"
  else
    echo "Ruby ........... not installed"
    echo "  To install: 'dev-tools'"
  fi
  command -v gem  >/dev/null 2>&1 && echo "Gem ............ $(gem -v)" || true
  # Check for chruby (shell function)
  local chruby_check=false
  if type chruby >/dev/null 2>&1; then
    chruby_check=true
  elif [[ -f /usr/local/share/chruby/chruby.sh ]] || [[ -f "$HOME/.local/share/chruby/chruby.sh" ]]; then
    # Try to source chruby
    [[ -f /usr/local/share/chruby/chruby.sh ]] && source /usr/local/share/chruby/chruby.sh 2>/dev/null && chruby_check=true || true
    [[ "$chruby_check" != "true" && -f "$HOME/.local/share/chruby/chruby.sh" ]] && source "$HOME/.local/share/chruby/chruby.sh" 2>/dev/null && chruby_check=true || true
    if [[ "$chruby_check" != "true" ]] && command -v brew >/dev/null 2>&1; then
      local chruby_path="$(brew --prefix chruby 2>/dev/null || echo "")"
      [[ -n "$chruby_path" && -f "$chruby_path/share/chruby/chruby.sh" ]] && source "$chruby_path/share/chruby/chruby.sh" 2>/dev/null && chruby_check=true || true
    fi
  fi
  
  if [[ "$chruby_check" == "true" ]]; then
    local chruby_version="$(chruby --version 2>/dev/null | head -n1)"
    if [[ -n "$chruby_version" ]]; then
      echo "chruby ......... $chruby_version"
    else
      echo "chruby ......... installed"
    fi
  fi

  if command -v python3 >/dev/null 2>&1 || command -v python >/dev/null 2>&1; then
    # When pyenv is active with a non-system version, show pyenv-managed version as primary
    if command -v pyenv >/dev/null 2>&1; then
      local active_py="$(pyenv version-name 2>/dev/null || true)"
      if [[ -n "$active_py" && "$active_py" != "system" ]]; then
        echo "Python ......... Python $active_py (pyenv)"
        # Check for Homebrew python that differs from pyenv
        local brew_python=""
        local brew_pfx="$(_detect_brew_prefix)"
        if [[ -n "$brew_pfx" && -x "$brew_pfx/bin/python3" ]]; then
          brew_python="$("$brew_pfx/bin/python3" -V 2>/dev/null || true)"
        fi
        local brew_py_short="${brew_python#Python }"
        if [[ -n "$brew_python" && "$brew_py_short" != "$active_py" ]]; then
          echo "               (Homebrew: $brew_python)"
        fi
      else
        echo "Python ......... $(python3 -V 2>/dev/null || python -V 2>/dev/null)"
      fi
      echo "pyenv .......... $active_py"
    else
      echo "Python ......... $(python3 -V 2>/dev/null || python -V 2>/dev/null)"
    fi
    if command -v pip >/dev/null 2>&1; then
      local pip_version="$(pip -V | awk '{print $2}')"
      local pip_count="$(pip list 2>/dev/null | tail -n +3 | wc -l | tr -d ' ' || echo "0")"
      echo "pip ............ $pip_version ($pip_count packages)"
    elif command -v pip3 >/dev/null 2>&1; then
      local pip_version="$(pip3 -V | awk '{print $2}')"
      local pip_count="$(pip3 list 2>/dev/null | tail -n +3 | wc -l | tr -d ' ' || echo "0")"
      echo "pip ............ $pip_version ($pip_count packages)"
    elif python3 -m pip --version >/dev/null 2>&1; then
      local pip_version="$(python3 -m pip --version 2>/dev/null | awk '{print $2}')"
      local pip_count="$(python3 -m pip list 2>/dev/null | tail -n +3 | wc -l | tr -d ' ' || echo "0")"
      echo "pip ............ $pip_version ($pip_count packages)"
    fi
    if command -v pipx >/dev/null 2>&1; then
      local pipx_version="$(pipx --version 2>/dev/null || echo "installed")"
      local pipx_count="$(pipx list --short 2>/dev/null | grep -v '^$' | wc -l | tr -d ' ' || echo "0")"
      echo "pipx ........... $pipx_version ($pipx_count packages)"
    fi
    if command -v conda >/dev/null 2>&1; then
      local conda_version="$(conda --version 2>/dev/null || echo "installed")"
      local conda_count="$(conda list 2>/dev/null | tail -n +4 | wc -l | tr -d ' ' || echo "0")"
      echo "conda .......... $conda_version ($conda_count packages)"
    else
      # Check for miniforge/anaconda in common locations
      local conda_paths=(
        "$HOME/miniforge3/bin/conda"
        "$HOME/miniforge/bin/conda"
        "$HOME/anaconda3/bin/conda"
        "$HOME/anaconda/bin/conda"
      )
      # Only add brew paths if brew is installed
      if command -v brew >/dev/null 2>&1; then
        local brew_prefix="$(brew --prefix 2>/dev/null || echo "")"
        if [[ -n "$brew_prefix" ]]; then
          conda_paths+=(
            "$brew_prefix/Caskroom/miniforge/base/bin/conda"
            "$brew_prefix/Caskroom/anaconda/base/bin/conda"
          )
        fi
      fi
      conda_paths+=(
        "/usr/local/miniforge3/bin/conda"
        "/usr/local/anaconda3/bin/conda"
      )
      local candidate=""
      for candidate in "${conda_paths[@]}"; do
        if [[ -f "$candidate" ]]; then
          local conda_version="$("$candidate" --version 2>/dev/null || echo "installed")"
          local conda_count=""
          if "$candidate" list 2>/dev/null | tail -n +4 >/dev/null 2>&1; then
            conda_count="$("$candidate" list 2>/dev/null | tail -n +4 | wc -l | tr -d ' ' || echo "0")"
            if [[ "$conda_count" -gt 0 ]]; then
              echo "conda .......... $conda_version ($conda_count packages, not in PATH)"
            else
              echo "conda .......... $conda_version (no packages, not in PATH)"
            fi
          else
            echo "conda .......... $conda_version (not in PATH)"
          fi
          break
        fi
      done
    fi
  else
    echo "Python ......... not installed"
    echo "  To install: 'dev-tools'"
  fi

  # nvm is a shell function, check with type
  local nvm_loaded=false
  if type nvm >/dev/null 2>&1; then
    nvm_loaded=true
  elif [[ -s "${NVM_DIR:-$HOME/.nvm}/nvm.sh" ]]; then
    source "${NVM_DIR:-$HOME/.nvm}/nvm.sh" 2>/dev/null && nvm_loaded=true || true
  fi

  if command -v node >/dev/null 2>&1 || [[ "$nvm_loaded" == "true" ]]; then
    # When nvm is active with a non-system version, show nvm-managed version as primary
    if [[ "$nvm_loaded" == "true" ]]; then
      local nvm_current="$(nvm current 2>/dev/null || true)"
      if [[ -n "$nvm_current" && "$nvm_current" != "system" && "$nvm_current" != "N/A" && "$nvm_current" != "none" ]]; then
        echo "Node.js ........ $nvm_current (nvm)"
        # Check for Homebrew node that differs from nvm
        local brew_node=""
        local brew_pfx="$(_detect_brew_prefix)"
        if [[ -n "$brew_pfx" && -x "$brew_pfx/bin/node" ]]; then
          brew_node="$("$brew_pfx/bin/node" -v 2>/dev/null || true)"
        fi
        if [[ -n "$brew_node" && "$brew_node" != "$nvm_current" ]]; then
          echo "               (Homebrew: $brew_node)"
        fi
      else
        echo "Node.js ........ $(node -v 2>/dev/null || echo "not installed")"
      fi
      echo "nvm ............ ${nvm_current:-not active}"
    else
      echo "Node.js ........ $(node -v)"
    fi
    if command -v npm >/dev/null 2>&1; then
      local npm_version="$(npm -v)"
      local npm_count="$(npm list -g --depth=0 2>/dev/null | tail -n +2 | wc -l | tr -d ' ' || echo "0")"
      echo "npm ............ $npm_version ($npm_count global packages)"
    fi
  else
    echo "Node.js ........ not installed"
    echo "  To install: 'dev-tools'"
  fi

  if command -v rustc >/dev/null 2>&1; then
    echo "Rust ........... $(rustc -V)"
  else
    echo "Rust ........... not installed"
    echo "  To install: 'dev-tools'"
  fi
  command -v rustup >/dev/null 2>&1 && echo "rustup ......... $(rustup show active-toolchain 2>/dev/null | head -n1)" || true
  if command -v cargo >/dev/null 2>&1; then
    local cargo_version="$(cargo --version 2>/dev/null || echo "installed")"
    local cargo_count="$(cargo install --list 2>/dev/null | grep -E '^[a-z]' | wc -l | tr -d ' ' || echo "0")"
    echo "Cargo .......... $cargo_version ($cargo_count packages)"
  fi
  
  if command -v dotnet >/dev/null 2>&1; then
    local dotnet_version="$(dotnet --version 2>/dev/null || echo "unknown")"
    local dotnet_info="$dotnet_version"
    
    # Check for installed SDKs
    local dotnet_sdks=""
    dotnet_sdks="$(dotnet --list-sdks 2>/dev/null | wc -l | tr -d ' ' || echo "0")"
    if [[ "$dotnet_sdks" -gt 0 ]]; then
      dotnet_info="$dotnet_version ($dotnet_sdks SDK(s) installed)"
    fi
    echo ".NET ........... $dotnet_info"
  else
    echo ".NET ........... not installed"
    echo "  To install: 'dev-tools'"
  fi

  if command -v swift >/dev/null 2>&1; then
    local swift_version="$(swift --version 2>/dev/null | head -n1 | sed 's/.*version //' | cut -d' ' -f1 || echo "unknown")"
    local swift_info="$swift_version"
    
    if command -v swiftly >/dev/null 2>&1; then
      # swiftly list shows "(in use)" for active version, not "*"
      local swiftly_current="$(swiftly list 2>/dev/null | grep -E '\(in use\)' | sed 's/Swift //' | sed 's/ (in use).*//' | awk '{print $1}' || echo "")"
      if [[ -n "$swiftly_current" ]]; then
        swift_info="$swift_version (swiftly: $swiftly_current)"
        # Check if it's a snapshot
        if [[ "$swiftly_current" == *"snapshot"* ]] || [[ "$swiftly_current" == *"main"* ]]; then
          swift_info="${swift_info} [snapshot]"
        fi
        echo "Swift .......... $swift_info"
        echo "swiftly ........ active $swiftly_current"
      else
        local swiftly_installed="$(swiftly list 2>/dev/null | head -n1 || echo "")"
        if [[ -n "$swiftly_installed" ]]; then
          echo "Swift .......... $swift_version (system/Homebrew, swiftly installed)"
          echo "swiftly ........ installed (no active version)"
        else
          echo "Swift .......... $swift_version (system/Homebrew)"
          echo "swiftly ........ installed (not initialized)"
        fi
      fi
    else
      echo "Swift .......... $swift_version (system/Homebrew)"
    fi
  else
    echo "Swift .......... not installed"
    echo "  To install: 'dev-tools'"
    if command -v swiftly >/dev/null 2>&1; then
      local swiftly_installed
      swiftly_installed="$(swiftly list 2>/dev/null | head -n1 || echo "")"
      [[ -n "$swiftly_installed" ]] && echo "swiftly ........ installed (Swift not in PATH)" || echo "swiftly ........ installed (not initialized)"
    fi
  fi

  if command -v go >/dev/null 2>&1; then
    echo "Go ............. $(go version)"
  else
    echo "Go ............. not installed"
    echo "  To install: 'dev-tools'"
  fi
  if command -v java >/dev/null 2>&1; then
    echo "Java ........... $(java -version 2>&1 | head -n1)"
  else
    echo "Java ........... not installed"
    echo "  To install: 'dev-tools'"
  fi
  if command -v clang >/dev/null 2>&1; then
    echo "Clang .......... $(clang --version | head -n1)"
  else
    echo "Clang .......... not installed"
    echo "  To install: xcode-select --install"
  fi
  if command -v gcc >/dev/null 2>&1; then
    echo "GCC ............ $(gcc --version | head -n1)"
  else
    echo "GCC ............ not installed"
    echo "  To install: xcode-select --install"
  fi

  # Detect MySQL dynamically
  local mysql_found=false
  if command -v mysql >/dev/null 2>&1; then
    echo "MySQL .......... $(mysql --version)"
    mysql_found=true
  else
    # Check common MySQL installation locations
    local mysql_paths=(
      "/usr/local/mysql/bin/mysql"
      "/opt/homebrew/opt/mysql/bin/mysql"
      "/opt/homebrew/opt/mariadb/bin/mysql"
    )
    # Only add brew paths if brew is installed
    if command -v brew >/dev/null 2>&1; then
      local brew_mysql_prefix="$(brew --prefix mysql 2>/dev/null || echo "")"
      local brew_mariadb_prefix="$(brew --prefix mariadb 2>/dev/null || echo "")"
      [[ -n "$brew_mysql_prefix" ]] && mysql_paths+=("$brew_mysql_prefix/bin/mysql")
      [[ -n "$brew_mariadb_prefix" ]] && mysql_paths+=("$brew_mariadb_prefix/bin/mysql")
    fi
    
    for mysql_path in "${mysql_paths[@]}"; do
      if [[ -x "$mysql_path" ]]; then
        echo "MySQL .......... $("$mysql_path" --version)"
        mysql_found=true
        break
      fi
    done
    
    if [[ "$mysql_found" == false ]]; then
      echo "MySQL .......... not installed"
    fi
  fi

  if command -v docker >/dev/null 2>&1; then
    echo "Docker ......... $(docker -v)"
    if command -v docker-compose >/dev/null 2>&1; then
      echo "Compose ........ $(docker-compose -v)"
    elif docker compose version >/dev/null 2>&1; then
      echo "Compose ........ $(docker compose version | head -n1)"
    fi
  else
    echo "Docker ......... not installed"
  fi

  if command -v brew >/dev/null 2>&1; then
    local brew_version="$(brew --version | head -n1)"
    local brew_count="$(brew list --formula 2>/dev/null | wc -l | tr -d ' ' || echo "0")"
    echo "Homebrew ....... $brew_version ($brew_count formulae)"
  else
    echo "Homebrew ....... not installed"
    echo "  To install: 'sys-install'"
  fi
  if command -v port >/dev/null 2>&1; then
    local port_version="$(port version)"
    local port_count="$(port installed 2>/dev/null | grep -E '^[[:space:]]+[a-z]' | wc -l | tr -d ' ' || echo "0")"
    echo "MacPorts ....... $port_version ($port_count ports)"
  else
    echo "MacPorts ....... not installed"
    echo "  To install: 'sys-install'"
  fi

  # mas (Mac App Store CLI)
  if command -v mas >/dev/null 2>&1; then
    local mas_version="$(mas version 2>/dev/null || echo "installed")"
    local mas_app_count
    mas_app_count=$(mas list 2>/dev/null | wc -l | tr -d ' ' || echo "0")
    if [[ "$mas_app_count" -gt 0 ]]; then
      echo "mas ............ $mas_version ($mas_app_count App Store apps)"
    else
      echo "mas ............ $mas_version (no App Store apps)"
    fi
  else
    echo "mas ............ not installed"
    echo "  To install: 'sys-install'"
  fi

  # Nix
  if command -v nix >/dev/null 2>&1; then
    local nix_version
    nix_version="$(nix --version 2>/dev/null | head -n1 | sed 's/nix (Nix) //' || echo "unknown")"
    local profile_count
    profile_count=$(_nix_profile_count)
    local env_count
    env_count=$(nix-env -q 2>/dev/null | wc -l | tr -d ' ' || echo "0")
    local total_count=$((profile_count + env_count))
    if [[ "$total_count" -gt 0 ]]; then
      local pkg_info=""
      if [[ "$profile_count" -gt 0 ]] && [[ "$env_count" -gt 0 ]]; then
        pkg_info="profile:$profile_count env:$env_count"
      elif [[ "$profile_count" -gt 0 ]]; then
        pkg_info="profile:$profile_count"
      elif [[ "$env_count" -gt 0 ]]; then
        pkg_info="env:$env_count"
      fi
      echo "Nix ............ $nix_version ($total_count packages: $pkg_info)"
    else
      echo "Nix ............ $nix_version (0 packages)"
    fi
  else
    echo "Nix ............ not installed"
    echo "  To install: 'sys-install'"
  fi

  if command -v mongod >/dev/null 2>&1; then
    local mongodb_version
    mongodb_version="$(mongod --version 2>/dev/null | head -n1 | sed 's/db version //' || echo "unknown")"
    local mongodb_status="stopped"
    if pgrep -x mongod >/dev/null 2>&1; then
      mongodb_status="running"
    fi
    echo "MongoDB ........ $mongodb_version ($mongodb_status)"
  else
    echo "MongoDB ........ not installed"
  fi
  
  if command -v psql >/dev/null 2>&1; then
    local postgres_version
    postgres_version="$(psql --version 2>/dev/null | sed 's/psql (PostgreSQL) //' | sed 's/ .*//' || echo "unknown")"
    local postgres_status="stopped"
    if pgrep -x postgres >/dev/null 2>&1; then
      postgres_status="running"
    fi
    echo "PostgreSQL ..... $postgres_version ($postgres_status)"
  else
    echo "PostgreSQL ..... not installed"
  fi
  
  # Format modern language tools with the existing dotted version columns.
  local _ver="" _dots=""
  for _tool in uv bun pnpm deno; do
    if command -v "$_tool" >/dev/null 2>&1; then
      _ver="$(_probe "$_tool" --version 2>/dev/null | head -n1)"
    # Strip a repeated tool-name prefix from version output.
      _ver="${_ver#"$_tool" }"
      [[ -z "$_ver" ]] && _ver="(probe timed out)"
      _dots="$(printf '%*s' $((15 - ${#_tool})) '' | tr ' ' '.')"
      printf '%s %s %s\n' "$_tool" "$_dots" "$_ver"
    fi
  done
  # Probe AI tools.
  for _tool in claude ollama opencode llm; do
    if command -v "$_tool" >/dev/null 2>&1; then
      case "$_tool" in
        claude) _ver="$(_probe claude --version 2>/dev/null | head -n1)" ;;
        ollama) _ver="$(_ollama_version)" ;;
        opencode) _ver="$(_probe opencode --version 2>/dev/null | head -n1)" ;;
        llm) _ver="$(_probe llm --version 2>/dev/null | head -n1)" ;;
      esac
      [[ -z "$_ver" ]] && _ver="(probe timed out)"
      _dots="$(printf '%*s' $((15 - ${#_tool})) '' | tr ' ' '.')"
      printf '%s %s %s\n' "$_tool" "$_dots" "$_ver"
    fi
  done
  # Probe JVM tools with the same special cases as verify().
  for _tool in kotlin scala clojure gradle mvn groovy; do
    if command -v "$_tool" >/dev/null 2>&1; then
      case "$_tool" in
        kotlin) _ver="$(_probe kotlin -version 2>&1 | _first_version_line)" ;;
        gradle) _ver="$(_probe gradle --version 2>&1 | grep -E '^Gradle ' | head -n1)" ;;
        *)      _ver="$(_probe "$_tool" --version 2>/dev/null | head -n1)" ;;
      esac
      [[ -z "$_ver" ]] && _ver="(probe timed out)"
      _dots="$(printf '%*s' $((15 - ${#_tool})) '' | tr ' ' '.')"
      printf '%s %s %s\n' "$_tool" "$_dots" "$_ver"
    fi
  done
  unset _tool _ver _dots

  echo "${GREEN}===================================================${NC}"
  return 0
}

# SELF-UPGRADE

readonly GITHUB_REPO="26zl/macsmith"
readonly DATA_DIR="$HOME/.local/share/macsmith"

# Keep the five most recent upgrade backups.
_rotate_backups() {
  local base="$1"
  local old
  old="$(ls -1t "${base}".backup-* 2>/dev/null | tail -n +6)"
  [[ -z "$old" ]] && return 0
  printf '%s\n' "$old" | while IFS= read -r f; do
    [[ -n "$f" ]] && rm -f "$f" 2>/dev/null
  done
  return 0
}

# Print the file a dotfile really lives in, so a symlinked dotfile stays a
# symlink and the content is written to its target. Fails, changing nothing,
# when the link is dangling or the target cannot be replaced.
_resolve_dotfile() {
  local p="$1" r
  if [[ ! -L "$p" ]]; then
    print -r -- "$p"
    return 0
  fi
  r="${p:A}"
  if [[ ! -f "$r" ]]; then
    echo "ERROR: $p is a symlink to $r, which is not an existing file; leaving it unchanged" >&2
    return 1
  fi
  if [[ ! -w "$r" || ! -w "${r:h}" ]]; then
    echo "ERROR: $p points to $r, which cannot be written; leaving it unchanged" >&2
    return 1
  fi
  print -r -- "$r"
}

_atomic_write_preserving_mode() {
  local target
  target="$(_resolve_dotfile "$1")" || return 1
  local dir="${target:h}" tmp="" old_umask mode=""
  [[ -d "$dir" ]] || mkdir -p "$dir" || return 1
  [[ -e "$target" ]] && mode="$(stat -f '%Lp' "$target" 2>/dev/null || true)"

  old_umask="$(umask)"
  umask 077
  if ! tmp="$(mktemp "${target}.macsmith.XXXXXX")"; then
    umask "$old_umask"
    return 1
  fi
  umask "$old_umask"
  _UPGRADE_TMP_FILES+=("$tmp")

  if ! cat > "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  if [[ -n "$mode" ]] && ! chmod "$mode" "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  if ! mv -f "$tmp" "$target"; then
    rm -f "$tmp"
    return 1
  fi
  return 0
}

# Refresh the managed zprofile block from install.sh using anchored markers.
_refresh_zprofile_block() {
  local src="$1"
  local zprofile="$HOME/.zprofile"
  [[ -f "$src" ]] || return 0

  local block
  block="$(LC_ALL=C awk '
    /^# =+ FINAL PATH CLEANUP \(FOR \.ZPROFILE\) =+/ { grab = 1 }
    grab { print }
    grab && /^# End macsmith managed block$/ { exit }
  ' "$src")"

  # Refuse to touch the file unless we extracted a complete, bounded block.
  if ! printf '%s' "$block" | grep -q '^# End macsmith managed block$'; then
    echo "  ${YELLOW}WARN:${NC} could not extract .zprofile block from install.sh; left ~/.zprofile unchanged"
    return 0
  fi

  # Strip any existing managed block, matching the full marker lines with
  # anchored regexes so a stray occurrence of the marker text elsewhere in the
  # user's .zprofile can't start (or fail to close) the strip.
  local existing=""
  if [[ -f "$zprofile" ]]; then
    if ! existing="$(LC_ALL=C awk '
      /^# =+ FINAL PATH CLEANUP \(FOR \.ZPROFILE\) =+$/ { skip = 1; next }
      skip && /^# End macsmith managed block$/ { skip = 0; next }
      !skip { print }
    ' "$zprofile")"; then
      echo "  ${YELLOW}WARN:${NC} could not read ~/.zprofile; left it unchanged"
      return 1
    fi
  fi

  # Restore install.sh's single blank line before the managed marker.
  local new_content
  new_content="$(printf '%s\n\n%s\n' "$existing" "$block")"

  # Skip rewriting and backing up an unchanged block.
  if [[ -f "$zprofile" ]] && [[ "$new_content" == "$(cat "$zprofile")" ]]; then
    echo "  ~/.zprofile PATH block already current"
    return 0
  fi

  if [[ -f "$zprofile" ]]; then
    local zprofile_backup="$zprofile.backup-$(date +%Y%m%d%H%M%S)"
    if ! cp -p "$zprofile" "$zprofile_backup"; then
      echo "  ${YELLOW}WARN:${NC} backup failed; left ~/.zprofile unchanged"
      return 1
    fi
    _rotate_backups "$zprofile"
  fi

  if printf '%s\n' "$new_content" | _atomic_write_preserving_mode "$zprofile"; then
    echo "  refreshed ~/.zprofile (PATH block)"
  else
    echo "  ${YELLOW}WARN:${NC} failed to refresh ~/.zprofile"
    return 1
  fi
}

_self_upgrade() {
  echo "${GREEN}=== macsmith - Self-Upgrade ===${NC}"
  echo ""

  # Read local version
  local local_version=""
  if [[ -f "$DATA_DIR/version" ]]; then
    local_version="$(<"$DATA_DIR/version")"
  fi

  if [[ -z "$local_version" ]]; then
    echo "${RED}❌ No local version found${NC}"
    echo "  Run 'sys-install' first to set up version tracking."
    return 1
  fi

  echo "Current version: ${BLUE}$local_version${NC}"

  # Fetch latest release from GitHub API
  echo "Checking for updates..."
  local api_response=""
  api_response="$(_curl_safe -s --connect-timeout 15 --max-time 30 --retry 3 "https://api.github.com/repos/$GITHUB_REPO/releases/latest" 2>/dev/null)"
  if [[ -z "$api_response" ]]; then
    echo "${RED}❌ Failed to reach GitHub API${NC}"
    return 1
  fi

  local remote_version=""
  remote_version="$(echo "$api_response" | sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p')"
  if [[ -z "$remote_version" ]] || [[ ! "$remote_version" =~ ^v[0-9A-Za-z][0-9A-Za-z._-]*$ ]]; then
    echo "${RED}❌ Could not parse latest release version${NC}"
    echo "  Check https://github.com/$GITHUB_REPO/releases"
    return 1
  fi

  echo "Latest version:  ${BLUE}$remote_version${NC}"

  # Compare versions
  if [[ "$local_version" == "$remote_version" ]]; then
    echo ""
    echo "${GREEN}✅ Already up to date${NC}"
    # Clear cached remote version
    rm -f "$DATA_DIR/latest-remote-version"
    return 0
  fi

  # Compare monotonic tag prefixes while allowing distinct same-day release hashes.
  local _local_base="${local_version%%-*}" _remote_base="${remote_version%%-*}"
  if [[ "$_local_base" != "$_remote_base" ]]; then
    local _newest=""
    _newest="$(printf '%s\n%s\n' "$_local_base" "$_remote_base" | sort -V | tail -n1)"
    if [[ "$_newest" != "$_remote_base" ]]; then
      echo ""
      echo "${GREEN}✅ Local version ($local_version) is newer than latest release ($remote_version) — nothing to do${NC}"
      rm -f "$DATA_DIR/latest-remote-version"
      return 0
    fi
  fi

  echo ""
  echo "Upgrading ${BLUE}$local_version${NC} -> ${BLUE}$remote_version${NC}"

  # Prefer our published release asset (has a matching .sha256 we verify) over
  # GitHub's auto-generated zipball_url which has no checksum we publish.
  # NOTE: .sha256 is an integrity checksum, not a cryptographic signature.
  local asset_url="" sha_url="" zipball_url=""
  asset_url="$(echo "$api_response" | sed -n 's/.*"browser_download_url": *"\(https:\/\/[^"]*macsmith-[^"]*\.zip\)".*/\1/p' | grep -v '\.sha256' | head -n1)"
  sha_url="$(echo "$api_response" | sed -n 's/.*"browser_download_url": *"\(https:\/\/[^"]*macsmith-[^"]*\.zip\.sha256\)".*/\1/p' | head -n1)"
  zipball_url="$(echo "$api_response" | sed -n 's/.*"zipball_url": *"\([^"]*\)".*/\1/p')"
  local expected_asset="macsmith-${remote_version}.zip"
  local expected_asset_url="https://github.com/${GITHUB_REPO}/releases/download/${remote_version}/${expected_asset}"
  if [[ -n "$asset_url" && "$asset_url" != "$expected_asset_url" ]]; then
    echo "${RED}❌ Release asset URL does not match the advertised tag${NC}"
    return 1
  fi
  if [[ -n "$sha_url" && "$sha_url" != "${expected_asset_url}.sha256" ]]; then
    echo "${RED}❌ Release checksum URL does not match the advertised tag${NC}"
    return 1
  fi

  local tmp_dir=""
  if ! tmp_dir="$(mktemp -d)" || [[ -z "$tmp_dir" || ! -d "$tmp_dir" ]]; then
    echo "${RED}❌ Could not create a temporary directory (disk full?)${NC}"
    return 1
  fi
  # Register upgrade files with script-level cleanup to avoid zsh local traps.
  _UPGRADE_TMP_DIR="$tmp_dir"

  # Download + verify against published SHA-256 when possible
  if [[ -n "$asset_url" ]] && [[ -n "$sha_url" ]]; then
    echo "Downloading release asset ($asset_url)..."
    if ! _curl_safe -sL --connect-timeout 15 --max-time 120 --retry 3 "$asset_url" -o "$tmp_dir/release.zip" 2>/dev/null; then
      echo "${RED}❌ Asset download failed${NC}"
      rm -rf "$tmp_dir"
      return 1
    fi
    echo "Fetching checksum..."
    if ! _curl_safe -sL --connect-timeout 15 --max-time 60 --retry 3 "$sha_url" -o "$tmp_dir/release.zip.sha256" 2>/dev/null; then
      echo "${YELLOW}⚠️  Could not fetch checksum; aborting to be safe${NC}"
      rm -rf "$tmp_dir"
      return 1
    fi
    # The .sha256 file format is: "<hash>  <filename>"
    local expected_sha checksum_name actual_sha
    expected_sha="$(awk '{print $1}' "$tmp_dir/release.zip.sha256")"
    checksum_name="$(awk '{print $2}' "$tmp_dir/release.zip.sha256")"
    actual_sha="$(shasum -a 256 "$tmp_dir/release.zip" | awk '{print $1}')"
    if [[ ! "$expected_sha" =~ ^[0-9a-f]{64}$ ]] \
      || [[ "$checksum_name" != "$expected_asset" ]] \
      || [[ "$expected_sha" != "$actual_sha" ]]; then
      echo "${RED}❌ SHA-256 mismatch — refusing to install.${NC}"
      echo "  expected: $expected_sha"
      echo "  actual:   $actual_sha"
      rm -rf "$tmp_dir"
      return 1
    fi
    echo "${GREEN}✅ Checksum verified${NC}"

    if command -v gh >/dev/null 2>&1 \
      && gh attestation verify "$tmp_dir/release.zip" \
        --repo "$GITHUB_REPO" \
        --signer-workflow "$GITHUB_REPO/.github/workflows/release.yml" \
        >/dev/null 2>&1; then
      echo "${GREEN}✅ GitHub build provenance verified${NC}"
    elif _is_enabled "${MACSMITH_ALLOW_CHECKSUM_ONLY_UPGRADE:-}"; then
      echo "${YELLOW}⚠️  Provenance verification failed or gh is unavailable.${NC}"
      echo "  Continuing because MACSMITH_ALLOW_CHECKSUM_ONLY_UPGRADE is explicitly enabled."
    else
      echo "${RED}❌ Could not verify GitHub build provenance; refusing to install.${NC}"
      echo "  Install/authenticate GitHub CLI and retry, or explicitly accept checksum-only"
      echo "  verification with MACSMITH_ALLOW_CHECKSUM_ONLY_UPGRADE=1."
      rm -rf "$tmp_dir"
      return 1
    fi
  elif [[ -n "$zipball_url" ]]; then
    # Fallback: no packaged asset found (pre-release-pipeline tags etc.).
    # This path is UNVERIFIED — refuse by default and require explicit opt-in.
    if [[ "${MACSMITH_ALLOW_UNSIGNED_UPGRADE:-0}" != "1" ]]; then
      echo "${RED}❌ Refusing to upgrade: no checksummed release asset for this tag.${NC}"
      echo "  The only available source is GitHub's auto-generated zipball, which"
      echo "  has no matching checksum we publish, so we cannot verify its integrity."
      echo ""
      echo "  Options:"
      echo "    1. Wait for a tag cut through the release pipeline (it ships .sha256)."
      echo "    2. Pull manually: git pull && ./install.sh"
      echo "    3. Opt in explicitly: MACSMITH_ALLOW_UNSIGNED_UPGRADE=1 macsmith upgrade"
      rm -rf "$tmp_dir"
      return 1
    fi
    echo "${YELLOW}⚠️  MACSMITH_ALLOW_UNSIGNED_UPGRADE=1 — downloading UNVERIFIED zipball.${NC}"
    if ! _curl_safe -sL --connect-timeout 15 --max-time 120 --retry 3 "$zipball_url" -o "$tmp_dir/release.zip" 2>/dev/null; then
      echo "${RED}❌ Download failed${NC}"
      rm -rf "$tmp_dir"
      return 1
    fi
  else
    echo "${RED}❌ Could not find download URL${NC}"
    rm -rf "$tmp_dir"
    return 1
  fi

  if ! unzip -q "$tmp_dir/release.zip" -d "$tmp_dir" 2>/dev/null; then
    echo "${RED}❌ Failed to extract release${NC}"
    rm -rf "$tmp_dir"
    return 1
  fi

  # Locate the payload root for flat release assets and wrapped GitHub zipballs.
  local extract_dir="" _ms_path=""
  _ms_path="$(find "$tmp_dir" -maxdepth 2 -name 'macsmith.sh' -type f | head -1)"
  [[ -n "$_ms_path" ]] && extract_dir="$(dirname "$_ms_path")"
  if [[ -z "$extract_dir" ]] || [[ ! -f "$extract_dir/macsmith.sh" ]]; then
    echo "${RED}❌ Unexpected archive structure (macsmith.sh not found)${NC}"
    rm -rf "$tmp_dir"
    return 1
  fi

  # Track failures
  local upgrade_failed=false
  local failed_artifacts=()

  # Replace the running binary through a destination-side temporary file.
  local local_bin="$HOME/.local/bin"
  mkdir -p "$local_bin" 2>/dev/null || true
  if [[ -f "$extract_dir/macsmith.sh" ]]; then
    local _ms_tmp="${local_bin}/.macsmith.tmp.$$"
    _UPGRADE_TMP_FILES+=("$_ms_tmp")
    if cp "$extract_dir/macsmith.sh" "$_ms_tmp" \
       && chmod +x "$_ms_tmp" \
       && mv -f "$_ms_tmp" "$local_bin/macsmith"; then
      echo "  Updated: macsmith"
    else
      rm -f "$_ms_tmp" 2>/dev/null || true
      echo "  ${RED}Failed: macsmith (check permissions on $local_bin)${NC}"
      upgrade_failed=true
      failed_artifacts+=("$local_bin/macsmith")
    fi
  fi

  # Replace ~/.zshrc atomically while preserving user customizations.
  if [[ -f "$extract_dir/zsh.sh" ]]; then
    local zshrc="$HOME/.zshrc"
    local new_zshrc_content
    local user_section=""
    local zshrc_ready=true
    new_zshrc_content="$(cat "$extract_dir/zsh.sh")"

    if [[ -f "$zshrc" ]]; then
      local zshrc_backup="$zshrc.backup-$(date +%Y%m%d%H%M%S)"
      if ! cp -p "$zshrc" "$zshrc_backup"; then
        echo "  ${RED}Failed: backup for ~/.zshrc (original left unchanged)${NC}"
        upgrade_failed=true
        zshrc_ready=false
        failed_artifacts+=("$zshrc_backup")
      else
        _rotate_backups "$zshrc"
        if grep -q "# USER CUSTOMIZATIONS" "$zshrc" 2>/dev/null; then
          if ! user_section="$(LC_ALL=C sed -n '/^# USER CUSTOMIZATIONS/,$p' "$zshrc")"; then
            echo "  ${RED}Failed: could not read USER CUSTOMIZATIONS from ~/.zshrc (original left unchanged)${NC}"
            upgrade_failed=true
            zshrc_ready=false
            failed_artifacts+=("$zshrc_backup")
          fi
          user_section="$(printf '%s\n' "$user_section" | tail -n +2)"
        fi
        if [[ -n "$user_section" ]]; then
          if ! printf '%s' "$new_zshrc_content" | grep -q "# USER CUSTOMIZATIONS"; then
            new_zshrc_content+="
# USER CUSTOMIZATIONS
"
          else
            new_zshrc_content+="
"
          fi
          new_zshrc_content+="$user_section"
        fi
      fi
    fi

    if [[ "$zshrc_ready" == true ]]; then
      if printf '%s\n' "$new_zshrc_content" | _atomic_write_preserving_mode "$zshrc"; then
        echo "  Updated: ~/.zshrc${user_section:+ (backup created)}"
      else
        echo "  ${RED}Failed: ~/.zshrc (check permissions)${NC}"
        upgrade_failed=true
        failed_artifacts+=("$HOME/.zshrc")
      fi
    fi
  fi

  # Block the version bump if required data-directory script copies fail.
  mkdir -p "$DATA_DIR"
  for script_file in install.sh dev-tools.sh bootstrap.sh zsh.sh macsmith.sh; do
    if [[ -f "$extract_dir/$script_file" ]]; then
      if ! cp "$extract_dir/$script_file" "$DATA_DIR/$script_file"; then
        echo "  ${RED}Failed: $DATA_DIR/$script_file${NC}"
        upgrade_failed=true
        failed_artifacts+=("$DATA_DIR/$script_file")
      fi
    fi
  done

  # Refresh helper mirrors and their installed command shims; glob so new
  # bundled scripts ship via upgrade without a list edit here.
  if [[ -d "$extract_dir/scripts" ]]; then
    mkdir -p "$DATA_DIR/scripts"
    local _helper_path _helper _bin _tmp
    local _local_bin="$HOME/.local/bin"
    mkdir -p "$_local_bin"
    for _helper_path in "$extract_dir/scripts/"*.sh; do
      [[ -f "$_helper_path" ]] || continue
      _helper="${_helper_path##*/}"
      if ! cp "$_helper_path" "$DATA_DIR/scripts/$_helper"; then
        echo "  ${RED}Failed: $DATA_DIR/scripts/$_helper${NC}"
        upgrade_failed=true
        failed_artifacts+=("$DATA_DIR/scripts/$_helper")
      fi
      # Internal maintenance helper is mirrored but never a user command.
      if [[ "$_helper" == "nix-macos-maintenance.sh" ]]; then
        continue
      fi
      # Atomic-ish: write to tempfile next to target, chmod, mv over.
      _bin="${_helper%.sh}"
      _tmp="$_local_bin/.$_bin.$$.tmp"
      _UPGRADE_TMP_FILES+=("$_tmp")
      if cp "$_helper_path" "$_tmp" \
         && chmod 755 "$_tmp" \
         && mv -f "$_tmp" "$_local_bin/$_bin"; then
        echo "  refreshed $_local_bin/$_bin"
      else
        rm -f "$_tmp" 2>/dev/null || true
        echo "  ${RED}Failed: $_local_bin/$_bin${NC}"
        upgrade_failed=true
        failed_artifacts+=("$_local_bin/$_bin")
      fi
    done
    unset _helper_path _helper _bin _tmp _local_bin
  fi

  if [[ -d "$extract_dir/config" ]]; then
    mkdir -p "$DATA_DIR/config"
    local _config
    for _config in starship.toml profiles.conf; do
      if [[ -f "$extract_dir/config/$_config" ]] \
        && ! cp "$extract_dir/config/$_config" "$DATA_DIR/config/$_config"; then
        echo "  ${RED}Failed: $DATA_DIR/config/$_config${NC}"
        upgrade_failed=true
        failed_artifacts+=("$DATA_DIR/config/$_config")
      fi
    done
    unset _config
  fi

  # Block the version bump when refreshing the managed zprofile block fails.
  if ! _refresh_zprofile_block "$extract_dir/install.sh"; then
    upgrade_failed=true
    failed_artifacts+=("$HOME/.zprofile")
  fi

  # Cleanup temp dir
  rm -rf "$tmp_dir"

  # Only update version if all critical copies succeeded
  if [[ "$upgrade_failed" == true ]]; then
    echo ""
    echo "${RED}❌ Upgrade incomplete — some artifacts updated, others failed (see above).${NC}"
    if (( ${#failed_artifacts[@]} > 0 )); then
      echo "  Failed artifacts:"
      local _fa
      for _fa in "${failed_artifacts[@]}"; do
        echo "    - $_fa"
      done
    fi
    echo "  Recorded version stays ${BLUE}$local_version${NC} (target was ${BLUE}$remote_version${NC})."
    echo "  If the macsmith binary above reported 'Updated', it now runs $remote_version"
    echo "  code while still reporting $local_version until a clean upgrade completes."
    echo "  Fix the errors above and run upgrade again."
    return 1
  fi

  # Update version file
  echo "$remote_version" > "$DATA_DIR/version"

  # Clear cached remote version (removes notification)
  rm -f "$DATA_DIR/latest-remote-version"

  echo ""
  echo "${GREEN}✅ Upgraded to $remote_version${NC}"
  echo "  Restart your terminal to apply changes."
}

# DOCTOR
# Read-only diagnostics for common setup failures.
doctor() {
  local issues=0
  local warnings=0

  _doctor_issue() { echo "${RED}✗${NC} $*"; ((issues++)) || true; }
  _doctor_warn()  { echo "${YELLOW}!${NC} $*"; ((warnings++)) || true; }
  _doctor_ok()    { echo "${GREEN}✓${NC} $*"; }

  echo "${GREEN}==> Doctor: scanning your setup${NC}"
  echo ""

  # 1. Homebrew on PATH
  if command -v brew >/dev/null 2>&1; then
    _doctor_ok "Homebrew is on PATH ($(command -v brew))"
  else
    _doctor_issue "Homebrew not found on PATH — run 'sys-install' to install"
  fi

  # 2. Partial Nix install (/nix dir without nix binary)
  if [[ -d /nix ]] && ! command -v nix >/dev/null 2>&1 && [[ ! -f /nix/var/nix/profiles/default/bin/nix ]]; then
    _doctor_issue "/nix exists but no Nix binary — run 'uninstall-nix' to clean up"
  fi

  # 3. List duplicate Starship installs with zsh-native whence.
  if command -v starship >/dev/null 2>&1; then
    local starship_paths
    starship_paths="$(whence -pa starship 2>/dev/null | sort -u)"
    local starship_count
    starship_count="$(printf '%s\n' "$starship_paths" | grep -c . || true)"
    if (( starship_count > 1 )); then
      _doctor_warn "Multiple starship binaries found; 'update' only manages the brew one:"
      printf '%s\n' "$starship_paths" | sed 's/^/    /'
      echo "    Keep: $(command -v starship)"
      echo "    Remove others with: sudo rm <path>"
    fi
  fi

  # 4. Identify managed zshrc files by their signature line.
  if [[ -f "$HOME/.zshrc" ]]; then
    if grep -q '^macsmith_bin=' "$HOME/.zshrc" 2>/dev/null; then
      _doctor_ok "\$HOME/.zshrc is macsmith-managed"
    else
      _doctor_warn "\$HOME/.zshrc is not macsmith-managed — your shell may be missing aliases"
      echo "    Fix: sys-install  (backs up current .zshrc first)"
    fi
  fi

  # 5. ~/.local/bin on PATH (displayed paths use \$HOME to avoid tilde-quote warning)
  case ":$PATH:" in
    *":$HOME/.local/bin:"*)
      _doctor_ok "\$HOME/.local/bin is on PATH"
      ;;
    *)
      _doctor_issue "\$HOME/.local/bin is NOT on PATH — macsmith + uninstallers won't be found"
      echo "    Fix: sys-install  (rewrites .zprofile PATH block)"
      ;;
  esac

  # 6. Source chruby candidates before checking the active Ruby.
  if ! type chruby >/dev/null 2>&1; then
    [[ -f /usr/local/share/chruby/chruby.sh ]] && source /usr/local/share/chruby/chruby.sh 2>/dev/null || true
    [[ -f "$HOME/.local/share/chruby/chruby.sh" ]] && source "$HOME/.local/share/chruby/chruby.sh" 2>/dev/null || true
    if ! type chruby >/dev/null 2>&1; then
      local brew_prefix="$(_detect_brew_prefix)"
      [[ -n "$brew_prefix" && -f "$brew_prefix/opt/chruby/share/chruby/chruby.sh" ]] \
        && source "$brew_prefix/opt/chruby/share/chruby/chruby.sh" 2>/dev/null || true
    fi
  fi
  if type chruby >/dev/null 2>&1 && ! command -v ruby >/dev/null 2>&1; then
    _doctor_issue "chruby loaded but no Ruby available — run 'update ruby' or 'dev-tools'"
  fi

  # 7. Install-state marker sanity
  if [[ -f "$DATA_DIR/.install-state" ]]; then
    _doctor_ok "install-state marker present"
  else
    _doctor_warn "No install-state marker ($DATA_DIR/.install-state)"
    echo "    Not fatal; 'sys-install' recreates it."
  fi

  # 8. Kubernetes context pointing at dead cluster
  if command -v kubectl >/dev/null 2>&1; then
    local ctx
    ctx="$(kubectl config current-context 2>/dev/null || true)"
    if [[ -n "$ctx" ]] && ! kubectl --request-timeout=2s cluster-info >/dev/null 2>&1; then
      _doctor_warn "kube-context '$ctx' is set but the cluster is not reachable"
      echo "    (Causes the k8s indicator to linger in the prompt.)"
      echo "    Fix: kubectl config unset current-context"
    fi
  fi

  # 9. Ancient macsmith (version recorded as 'unknown')
  if [[ -f "$DATA_DIR/version" ]]; then
    local ver="$(<"$DATA_DIR/version")"
    if [[ "$ver" == "unknown" ]]; then
      _doctor_warn "macsmith version is 'unknown' — run 'upgrade' to pin a real release tag"
    else
      _doctor_ok "macsmith version: $ver"
    fi
  fi

  # 10. Python hygiene: fabricated pyenv links, pipx venvs without an interpreter, pip --user into system Python
  setopt local_options null_glob
  local pyenv_versions_dir="${PYENV_ROOT:-$HOME/.pyenv}/versions"
  if [[ -d "$pyenv_versions_dir" ]]; then
    local brew_prefix_py="$(_detect_brew_prefix)" py_entry="" py_target=""
    for py_entry in "$pyenv_versions_dir"/*; do
      [[ -L "$py_entry" ]] || continue
      py_target="$(readlink "$py_entry" 2>/dev/null || true)"
      if [[ ! -e "$py_entry" ]]; then
        _doctor_warn "pyenv version '${py_entry##*/}' is a dangling symlink ($py_target)"
        echo "    Fix: update python  (removes it)"
      elif [[ -n "$brew_prefix_py" && "$py_target" == "$brew_prefix_py"/* ]]; then
        _doctor_warn "pyenv version '${py_entry##*/}' is a symlink into Homebrew, not a pyenv build"
        echo "    Fix: update python  (removes the link; Homebrew's python@ stays)"
      fi
    done
  fi
  if command -v pipx >/dev/null 2>&1; then
    local pipx_venvs="$(pipx environment --value PIPX_LOCAL_VENVS 2>/dev/null || true)" pipx_py="" pipx_venv_dir=""
    [[ -n "$pipx_venvs" ]] || pipx_venvs="$HOME/.local/pipx/venvs"
    for pipx_py in "$pipx_venvs"/*/bin/python; do
      [[ -L "$pipx_py" && ! -e "$pipx_py" ]] || continue
      pipx_venv_dir="${pipx_py%/bin/python}"
      _doctor_warn "pipx tool '${pipx_venv_dir##*/}' has no interpreter ($(sed -n 's/^home *= *//p' "$pipx_venv_dir/pyvenv.cfg" 2>/dev/null | head -n1))"
      echo "    Fix: update python  (reinstalls it on pipx's own Python)"
    done
  fi
  local user_site="" user_site_count=0 user_site_ver=""
  for user_site in "$HOME"/Library/Python/*/lib/python/site-packages; do
    [[ -d "$user_site" ]] || continue
    user_site_count="$(find "$user_site" -maxdepth 1 -name '*.dist-info' ! -name 'pip-*' ! -name 'setuptools-*' ! -name 'wheel-*' 2>/dev/null | wc -l | tr -d ' ')"
    (( user_site_count > 0 )) || continue
    user_site_ver="${user_site#"$HOME"/Library/Python/}"
    user_site_ver="${user_site_ver%%/*}"
    _doctor_warn "$user_site_count pip --user package(s) in \$HOME/Library/Python/$user_site_ver (outside pyenv/pipx; usually Apple's system Python)"
    echo "    Fix: recreate them in a venv or pipx, then delete \$HOME/Library/Python/$user_site_ver"
  done

  # 11. brew-cooldown keeps Homebrew's package list behind; it must still move along
  local cooldown_live="$HOME/.local/share/brew-cooldown/live" list_age=0
  if [[ -r "$cooldown_live" ]]; then
    list_age=$(( ($(date +%s) - $(<"$cooldown_live")) / 86400 ))
    if (( list_age > 10 )); then
      _doctor_warn "Homebrew's package list is $list_age days old: brew-cooldown has stopped fetching new ones"
      echo "    Fix: brew-cooldown sync  (or brew-cooldown off)"
    fi
  fi

  echo ""
  if (( issues == 0 && warnings == 0 )); then
    echo "${GREEN}All checks passed.${NC}"
  else
    printf "Summary: %d issue(s), %d warning(s)\n" "$issues" "$warnings"
  fi
  # Exit non-zero only for real issues so scripts can gate on it
  return $(( issues > 0 ))
}

# UNINSTALL-PROFILE
# Brew-uninstall packages from the same manifest used by install.sh.
uninstall_profile() {
  local profile="${1:-}"
  if [[ -z "$profile" ]] || [[ "$profile" == "help" ]] || [[ "$profile" == "-h" ]] || [[ "$profile" == "--help" ]]; then
    cat <<EOF
Usage: macsmith uninstall-profile <name>

Valid profiles:
  power-user, crypto, netsec, security, devops, databases

Uninstalls via 'brew uninstall'. Skips formulae that aren't installed.
Does NOT touch your data (MySQL dumps, postgres clusters, Docker volumes, …).
EOF
    return 0
  fi

  if ! command -v brew >/dev/null 2>&1; then
    echo "${RED}[error]${NC} Homebrew not available"
    return 1
  fi

  local formulae=()
  local casks=()
  local profile_manifest="$DATA_DIR/config/profiles.conf"
  if [[ ! -f "$profile_manifest" ]]; then
    echo "${RED}[error]${NC} Profile manifest missing: $profile_manifest"
    echo "Run 'macsmith upgrade' or 'sys-install' to restore it."
    return 1
  fi
  if ! awk -F'|' -v profile="$profile" '$1 == profile { found=1 } END { exit !found }' "$profile_manifest"; then
    echo "${RED}unknown profile:${NC} $profile"
    echo "Try: macsmith uninstall-profile help"
    return 2
  fi
  # shellcheck disable=SC2296
  formulae=("${(@f)$(awk -F'|' -v profile="$profile" '$1 == profile && $2 == "formula" { print $3 }' "$profile_manifest")}")
  # shellcheck disable=SC2296
  casks=("${(@f)$(awk -F'|' -v profile="$profile" '$1 == profile && $2 == "cask" { print $3 }' "$profile_manifest")}")
  # Drop the empty-string element zsh yields when a profile has no rows of a kind.
  # shellcheck disable=SC2296
  formulae=("${(@)formulae:#}")
  # shellcheck disable=SC2296
  casks=("${(@)casks:#}")

  echo "${YELLOW}About to uninstall $profile profile:${NC}"
  (( ${#formulae[@]} > 0 )) && echo "  formulae: ${formulae[*]}"
  (( ${#casks[@]} > 0 )) && echo "  casks:    ${casks[*]}"
  echo ""
  printf 'Proceed? [y/N]: '
  local _reply=""
  if [[ -r /dev/tty ]]; then
    IFS= read -r _reply </dev/tty 2>/dev/null || return 1
  else
    IFS= read -r _reply || return 1
  fi
  [[ "$_reply" =~ ^[Yy]([Ee][Ss])?$ ]] || { echo "cancelled"; return 0; }

  local removed=0
  local skipped=0
  local failed=()
  local pkg
  for pkg in "${formulae[@]}"; do
    if brew list --formula "$pkg" >/dev/null 2>&1; then
      if brew uninstall "$pkg" </dev/null >/dev/null 2>&1; then
        echo "  removed: $pkg"
        ((removed++))
      else
        failed+=("$pkg")
      fi
    else
      ((skipped++))
    fi
  done
  for pkg in "${casks[@]}"; do
    if brew list --cask "$pkg" >/dev/null 2>&1; then
      if brew uninstall --cask "$pkg" </dev/null >/dev/null 2>&1; then
        echo "  removed: $pkg (cask)"
        ((removed++))
      else
        failed+=("$pkg")
      fi
    else
      ((skipped++))
    fi
  done

  echo ""
  printf "Summary: %d removed, %d were not installed" "$removed" "$skipped"
  if (( ${#failed[@]} > 0 )); then
    printf ", %d failed: %s" "${#failed[@]}" "${failed[*]}"
  fi
  echo ""
  (( ${#failed[@]} > 0 )) && return 1
  return 0
}

# MAIN
# Lock mutating commands inside the private data directory.
LOCK_FILE=""
case "${1:-}" in
  update|upgrade|self-update|install|dev-tools|uninstall-profile)
    mkdir -p "$DATA_DIR" 2>/dev/null || {
      echo "ERROR: Could not create $DATA_DIR" >&2
      exit 1
    }
    chmod 700 "$DATA_DIR" 2>/dev/null || true
    LOCK_FILE="$DATA_DIR/maintain.lock"
    ;;
esac
# Acquire the lock atomically and remove it only for dead owners.
while [[ -n "$LOCK_FILE" ]] && ! ( set -o noclobber; echo $$ > "$LOCK_FILE" ) 2>/dev/null; do
  lock_pid=""
  lock_pid="$(<"$LOCK_FILE" 2>/dev/null)"
  if [[ -n "$lock_pid" ]] && kill -0 "$lock_pid" 2>/dev/null; then
    echo "ERROR: Another instance of macsmith is already running (PID $lock_pid)"
    echo "  If this is a mistake, remove the lock file: rm $LOCK_FILE"
    exit 1
  fi
  [[ -n "$LOCK_FILE" ]] && rm -f "$LOCK_FILE"
done
# Track the self-upgrade directory for script-level cleanup.
_UPGRADE_TMP_DIR=""
# Track destination-side upgrade temporary files for cleanup.
_UPGRADE_TMP_FILES=()
# shellcheck disable=SC2329  # invoked via trap below (shellcheck can't track it in this large zsh file)
_cleanup_lock() {
  # Keep cleanup idempotent across signal and EXIT traps.
  [[ -n "${_CLEANUP_DONE:-}" ]] && return 0
  _CLEANUP_DONE=1
  [[ -n "$LOCK_FILE" ]] && rm -f "$LOCK_FILE"
  [[ -n "$_UPGRADE_TMP_DIR" ]] && rm -rf "$_UPGRADE_TMP_DIR"
  (( ${#_UPGRADE_TMP_FILES[@]} )) && rm -f "${_UPGRADE_TMP_FILES[@]}"
}
# Re-raise SIGINT after cleanup so Ctrl-C aborts the complete run.
# shellcheck disable=SC2329  # invoked via trap below (shellcheck can't track it in this large zsh file)
_on_interrupt() {
  trap - INT
  _cleanup_lock
  kill -INT $$
}
# Re-raise termination signals after cleanup to preserve their status.
# shellcheck disable=SC2329  # invoked via trap below (shellcheck can't track it in this large zsh file)
_on_term() {
  trap - TERM HUP EXIT
  _cleanup_lock
  kill -TERM $$
}
trap _cleanup_lock EXIT
trap _on_interrupt INT
trap '_on_term' TERM HUP

_print_main_help() {
  echo "Usage: macsmith <command> [args]"
  echo ""
  echo "Commands:"
  echo "  update [target]     - Update everything (default) or a specific target"
  echo "                        (try: macsmith update help)"
  echo "  verify              - Verify installed tools and their versions"
  echo "  versions            - Display detailed version info for all tools"
  echo "  doctor              - Diagnose common setup issues (read-only)"
  echo "  version             - Print the installed macsmith version (also --version)"
  echo "  upgrade             - Update macsmith itself (checksum + provenance verified)"
  echo "  install             - Re-run install.sh (tweak profiles, pick up core updates)"
  echo "  dev-tools           - Re-run dev-tools.sh (add/remove language toolchains)"
  echo "  uninstall-profile X - Brew-uninstall a sysadmin profile's packages"
  echo "                        (try: macsmith uninstall-profile help)"
  echo "  harden              - Security choices: a wait for new packages, limits for Claude Code, ..."
  echo "                        (try: macsmith harden --help)"
  echo ""
  echo "Optional environment variables:"
  echo "  MACSMITH_FIX_RUBY_GEMS=0|disabled    Disable Ruby gem auto-fix (on by default)"
  echo "  MACSMITH_CLEAN_PYENV=0               Keep superseded pyenv versions (pruned by default; MACSMITH_PYENV_KEEP=...)"
  echo "  MACSMITH_CLEAN_NVM=0                 Keep superseded Node versions (pruned by default; MACSMITH_NVM_KEEP=...)"
  echo "  MACSMITH_CLEAN_CHRUBY=0              Keep superseded chruby rubies (pruned by default; MACSMITH_CHRUBY_KEEP=...)"
  echo "  MACSMITH_CLEAN_SWIFTLY=0             Keep superseded Swift toolchains (pruned by default; MACSMITH_SWIFTLY_KEEP=...)"
  echo "  MACSMITH_CLEAN_BREW=1                Opt in to 'brew autoremove' during update (off by default)"
  echo "  MACSMITH_CLEAN_GEM=1                 Opt in to 'gem cleanup' during update (off by default)"
  echo "  MACSMITH_SWIFT_SNAPSHOTS=1           Enable Swift development snapshot updates"
  echo "  MACSMITH_UPDATE_CHECK=1              Opt in to shell-startup update check (off by default)"
  echo "  MACSMITH_ALLOW_CHECKSUM_ONLY_UPGRADE=1  Allow upgrade without provenance verification"
  echo "  MACSMITH_ALLOW_UNSIGNED_UPGRADE=1    Opt in to upgrade from unsigned GitHub zipball"
  echo "  MACSMITH_ALLOW_PROJECT_MODIFY=1      Opt in to running update from a project directory"
  echo "  MACSMITH_UPDATE_WORKDIR=DIR          Safe working directory for update package-manager calls"
}

# Dispatch the command and forward remaining positional arguments.
case "${1:-}" in
  update)
    update "${@:2}"
    ;;
  verify)
    verify || true
    ;;
  versions)
    versions
    ;;
  upgrade|self-update)
    _self_upgrade
    ;;
  install)
    if [[ -f "$DATA_DIR/install.sh" ]]; then
      zsh "$DATA_DIR/install.sh"
    else
      echo "${RED}❌ install.sh not found${NC}"
      echo "  Run 'upgrade' first to download scripts."
      exit 1
    fi
    ;;
  dev-tools)
    if [[ -f "$DATA_DIR/dev-tools.sh" ]]; then
      zsh "$DATA_DIR/dev-tools.sh" "${@:2}"
    else
      echo "${RED}❌ dev-tools.sh not found${NC}"
      echo "  Run 'upgrade' first to download scripts."
      exit 1
    fi
    ;;
  doctor)
    doctor
    ;;
  version|--version|-v)
    if [[ -f "$DATA_DIR/version" ]]; then
      echo "macsmith $(<"$DATA_DIR/version")"
    else
      echo "macsmith (version unknown)"
    fi
    ;;
  uninstall-profile)
    uninstall_profile "${@:2}"
    ;;
  harden)
    if [[ -x "$HOME/.local/bin/macsmith-harden" ]]; then
      "$HOME/.local/bin/macsmith-harden" "${@:2}"
    else
      echo "${RED}❌ macsmith-harden not found${NC}"
      echo "  Run 'upgrade' first to download scripts."
      exit 1
    fi
    ;;
  help|-h|--help|"")
    _print_main_help
    ;;
  *)
    echo "${RED}Unknown command:${NC} $1" >&2
    echo "Run 'macsmith --help' for usage." >&2
    exit 2
    ;;
esac

exit $?
}
