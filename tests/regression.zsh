#!/usr/bin/env zsh
set -u

repo_root="${0:a:h:h}"
failures=0

pass() { print -r -- "PASS: $1"; }
fail() { print -ru2 -- "FAIL: $1"; ((failures++)); }

extract_function() {
  local file="$1" name="$2"
  awk -v start="^${name}[(][)] [{]$" '
    $0 ~ start { copy=1 }
    copy { print }
    copy && /^}$/ { exit }
  ' "$file"
}

test_env_parser() {
  local file="$1" parser=""
  parser="$(extract_function "$file" _env_true)"
  if [[ -z "$parser" ]]; then
    fail "$file exposes _env_true"
    return
  fi
  (
    eval "$parser"
    local value
    for value in 1 true TRUE yes on enable enabled; do
      _env_true "$value" || exit 1
    done
    for value in 0 false FALSE no off disable disabled random ""; do
      _env_true "$value" && exit 1
    done
    exit 0
  )
  if [[ $? -eq 0 ]]; then
    pass "$file accepts only explicit true values"
  else
    fail "$file boolean environment parsing"
  fi
}

test_env_parser "$repo_root/bootstrap.sh"
test_env_parser "$repo_root/install.sh"
test_env_parser "$repo_root/dev-tools.sh"

bootstrap_bool="$(
  extract_function "$repo_root/bootstrap.sh" _env_true
  extract_function "$repo_root/bootstrap.sh" _is_autoyes
)"
(
  eval "$bootstrap_bool"
  MACSMITH_YES=0 NONINTERACTIVE=false CI=off _is_autoyes && exit 1
  MACSMITH_YES=1 NONINTERACTIVE=0 CI=0 _is_autoyes || exit 1
)
if [[ $? -eq 0 ]]; then
  pass "bootstrap auto-approval rejects 0/false/off"
else
  fail "bootstrap auto-approval truthiness"
fi

tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/macsmith-regression.XXXXXX")" || exit 1
trap 'rm -rf "$tmp_root"' EXIT

mkdir -p "$tmp_root/doctor-home"
HOME="$tmp_root/doctor-home" PATH="/usr/bin:/bin" NO_COLOR=1 \
  zsh "$repo_root/macsmith.sh" doctor >"$tmp_root/doctor.out" 2>&1 || true
if [[ -z "$(find "$tmp_root/doctor-home" -mindepth 1 -print -quit)" ]]; then
  pass "doctor is read-only in an empty HOME"
else
  fail "doctor wrote files in an empty HOME"
  find "$tmp_root/doctor-home" -mindepth 1 -print >&2
fi

mkdir -p "$tmp_root/help-home"
if HOME="$tmp_root/help-home" PATH="/usr/bin:/bin" NO_COLOR=1 \
  zsh "$repo_root/macsmith.sh" --help >"$tmp_root/help.out" 2>&1 \
  && [[ -z "$(find "$tmp_root/help-home" -mindepth 1 -print -quit)" ]]; then
  pass "macsmith --help exits zero without writing state"
else
  fail "macsmith --help status or read-only contract"
fi

fake_bin="$tmp_root/fake-bin"
mkdir -p "$fake_bin" "$tmp_root/nix-home"
for command_name in nix nix-env nix-collect-garbage sudo; do
  printf '#!/bin/sh\nexit 1\n' >"$fake_bin/$command_name"
  chmod 700 "$fake_bin/$command_name"
done
if HOME="$tmp_root/nix-home" PATH="$fake_bin:/usr/bin:/bin" NO_COLOR=1 \
  zsh "$repo_root/macsmith.sh" update nix >"$tmp_root/nix.out" 2>&1; then
  fail "targeted Nix update returned success when every command failed"
else
  pass "targeted Nix update propagates command failures"
fi

atomic_source="$(extract_function "$repo_root/macsmith.sh" _atomic_write_preserving_mode)"
mode_target="$tmp_root/mode-target"
print -r -- old >"$mode_target"
chmod 600 "$mode_target"
(
  typeset -ga _UPGRADE_TMP_FILES=()
  eval "$atomic_source"
  eval "$(extract_function "$repo_root/macsmith.sh" _resolve_dotfile)"
  print -r -- new | _atomic_write_preserving_mode "$mode_target"
)
mode="$(stat -f '%Lp' "$mode_target" 2>/dev/null || print unknown)"
if [[ "$mode" == 600 ]] && [[ "$(<"$mode_target")" == new ]]; then
  pass "atomic config replacement preserves mode 0600"
else
  fail "atomic replacement mode/content (mode=$mode)"
fi

uninstall_home="$tmp_root/uninstall-home"
mkdir -p "$uninstall_home"
cat >"$uninstall_home/.zprofile" <<'ZPROFILE'
export KEEP_ME=1
# ==================== FINAL PATH CLEANUP (FOR .ZPROFILE) ====================
export PATH="$HOME/.local/bin:$PATH"
# End macsmith managed block
ZPROFILE
chmod 600 "$uninstall_home/.zprofile"
HOME="$uninstall_home" NO_COLOR=1 \
  bash "$repo_root/scripts/uninstall-macsmith.sh" --yes >"$tmp_root/uninstall.out" 2>&1
uninstall_rc=$?
uninstall_backups=("$uninstall_home"/.zprofile.backup-before-macsmith-uninstall-*(N))
if [[ $uninstall_rc -eq 0 ]] \
  && [[ "$(stat -f '%Lp' "$uninstall_home/.zprofile" 2>/dev/null)" == 600 ]] \
  && grep -q '^export KEEP_ME=1$' "$uninstall_home/.zprofile" \
  && ! grep -q 'FINAL PATH CLEANUP' "$uninstall_home/.zprofile" \
  && (( ${#uninstall_backups[@]} > 0 )); then
  pass "uninstall backs up first and preserves zprofile mode"
else
  fail "uninstall backup/mode contract"
fi

if [[ $EUID -ne 0 ]]; then
  blocked_home="$tmp_root/blocked-home"
  mkdir -p "$blocked_home"
  cp "$uninstall_home/.zprofile" "$blocked_home/.zprofile"
  print -r -- '# ==================== FINAL PATH CLEANUP (FOR .ZPROFILE) ====================' >>"$blocked_home/.zprofile"
  print -r -- '# End macsmith managed block' >>"$blocked_home/.zprofile"
  blocked_before="$(shasum -a 256 "$blocked_home/.zprofile" | awk '{print $1}')"
  chmod 500 "$blocked_home"
  HOME="$blocked_home" NO_COLOR=1 \
    bash "$repo_root/scripts/uninstall-macsmith.sh" --yes >"$tmp_root/blocked.out" 2>&1
  blocked_rc=$?
  chmod 700 "$blocked_home"
  blocked_after="$(shasum -a 256 "$blocked_home/.zprofile" | awk '{print $1}')"
  if [[ $blocked_rc -ne 0 && "$blocked_before" == "$blocked_after" ]]; then
    pass "uninstall refuses replacement when backup creation fails"
  else
    fail "uninstall modified config or returned success after backup failure"
  fi
fi

if grep -Eq 'ln -s[f]?.*(Cellar|PYENV_ROOT/versions)' "$repo_root/macsmith.sh" "$repo_root/zsh.sh"; then
  fail "Python management still links into Homebrew/pyenv version paths"
else
  pass "Python management does not fabricate pyenv versions or write Cellar"
fi

if grep -Eq 'PIPX_DEFAULT_PYTHON=' "$repo_root/macsmith.sh" "$repo_root/zsh.sh"; then
  fail "pipx venvs are pinned to the pyenv interpreter that update rotates"
else
  pass "pipx keeps its own interpreter (no PIPX_DEFAULT_PYTHON override)"
fi

if grep -Fq 'brew autoremove' "$repo_root/macsmith.sh" \
  && grep -Fq '_pipx_repair_broken_venvs' "$repo_root/macsmith.sh"; then
  pass "update removes orphaned Homebrew dependencies and repairs pipx venvs"
else
  fail "update is missing brew autoremove or pipx venv repair"
fi

# Exercise the Python hygiene helpers against fakes so they never touch the real pyenv/pipx.
hygiene_root="$tmp_root/hygiene"
mkdir -p "$hygiene_root/bin" "$hygiene_root/brew/opt/python@3.14/bin" \
  "$hygiene_root/pyenv/versions/3.15.0/bin" "$hygiene_root/venvs/good/bin" "$hygiene_root/venvs/broken/bin" \
  "$hygiene_root/venvs/good/lib/python3.14/site-packages" "$hygiene_root/venvs/stale/bin" \
  "$hygiene_root/venvs/stale/lib/python3.14/site-packages" "$hygiene_root/venvs/uvonly/bin" \
  "$hygiene_root/shared/lib/python3.14/site-packages"
ln -s "$hygiene_root/brew/opt/python@3.14" "$hygiene_root/pyenv/versions/3.14.6"
ln -s "$hygiene_root/gone" "$hygiene_root/pyenv/versions/dangling"
ln -s "$hygiene_root/pyenv/versions/3.15.0" "$hygiene_root/pyenv/versions/my-venv"
ln -s "$hygiene_root/brew/opt/python@3.14" "$hygiene_root/pyenv/versions/active-link"
ln -s /usr/bin/python3 "$hygiene_root/venvs/good/bin/python"
ln -s "$hygiene_root/gone/python3" "$hygiene_root/venvs/broken/bin/python"
printf 'home = %s\n' "$hygiene_root/gone" >"$hygiene_root/venvs/broken/pyvenv.cfg"
# pip-backend venvs borrow pip through pipx_shared.pth: `good` points at the live
# shared venv, `stale` at the python3.13 one pipx rebuilt away, `uvonly` has none.
ln -s /usr/bin/python3 "$hygiene_root/venvs/stale/bin/python"
ln -s /usr/bin/python3 "$hygiene_root/venvs/uvonly/bin/python"
print -r -- "$hygiene_root/shared/lib/python3.14/site-packages" >"$hygiene_root/venvs/good/lib/python3.14/site-packages/pipx_shared.pth"
print -r -- "$hygiene_root/shared/lib/python3.13/site-packages" >"$hygiene_root/venvs/stale/lib/python3.14/site-packages/pipx_shared.pth"
cat >"$hygiene_root/bin/pyenv" <<'FAKE'
#!/bin/sh
case "$1" in version-name) echo active-link ;; esac
exit 0
FAKE
cat >"$hygiene_root/bin/pipx" <<'FAKE'
#!/bin/sh
case "$1" in
  environment) echo "$HYGIENE_VENVS" ;;
  reinstall) echo "$2" >>"$HYGIENE_LOG" ;;
esac
exit 0
FAKE
chmod 700 "$hygiene_root/bin/pyenv" "$hygiene_root/bin/pipx"
hygiene_fns="$(
  extract_function "$repo_root/macsmith.sh" _pyenv_remove_homebrew_links
  extract_function "$repo_root/macsmith.sh" _pipx_repair_broken_venvs
)"
(
  GREEN='' RED='' YELLOW='' BLUE='' NC=''
  # shellcheck disable=SC2329  # called by the extracted helpers after eval
  _detect_brew_prefix() { print -r -- "$hygiene_root/brew"; }
  eval "$hygiene_fns"
  export PATH="$hygiene_root/bin:/usr/bin:/bin" PYENV_ROOT="$hygiene_root/pyenv" HOME="$hygiene_root"
  export HYGIENE_VENVS="$hygiene_root/venvs" HYGIENE_LOG="$hygiene_root/reinstalled"
  _pyenv_remove_homebrew_links >/dev/null
  _pipx_repair_broken_venvs >/dev/null
)
if [[ ! -L "$hygiene_root/pyenv/versions/3.14.6" ]] \
  && [[ ! -L "$hygiene_root/pyenv/versions/dangling" ]] \
  && [[ -L "$hygiene_root/pyenv/versions/my-venv" ]] \
  && [[ -L "$hygiene_root/pyenv/versions/active-link" ]] \
  && [[ -d "$hygiene_root/pyenv/versions/3.15.0" ]] \
  && [[ -d "$hygiene_root/brew/opt/python@3.14" ]]; then
  pass "pyenv link cleanup drops Homebrew/dangling links, keeps builds, virtualenvs and the active version"
else
  fail "pyenv link cleanup touched the wrong entries"
fi
if [[ "$(cat "$hygiene_root/reinstalled" 2>/dev/null)" == $'broken\nstale' ]]; then
  pass "pipx repair reinstalls only venvs with a missing interpreter or a stale shared-pip link"
else
  fail "pipx repair reinstalled: $(tr '\n' ' ' <"$hygiene_root/reinstalled" 2>/dev/null || print none)"
fi

# `mas outdated` right-aligns app IDs, so all but the widest line start with spaces.
mas_count_fn="$(extract_function "$repo_root/macsmith.sh" _mas_count_outdated)"
mas_sample=$'1339170533  CleanMyMac   (5.7.1  -> 5.7.2)\n 545519333  Prime Video  (10.152 -> 10.153.2)'
if [[ -n "$mas_count_fn" ]] && (
  eval "$mas_count_fn"
  [[ "$(_mas_count_outdated "$mas_sample")" == 2 && "$(_mas_count_outdated "")" == 0 ]]
); then
  pass "mas outdated count includes right-aligned app IDs"
else
  fail "mas outdated count mis-counts right-aligned app IDs"
fi

# A tap cask warning on stderr must not turn an empty autoremove dry-run into a "would remove" list.
autoremove_root="$tmp_root/autoremove"
mkdir -p "$autoremove_root/quiet/bin" "$autoremove_root/listed/bin"
cat >"$autoremove_root/quiet/bin/brew" <<'FAKE'
#!/bin/sh
echo 'Warning: Calling `postflight` is deprecated! Use `postflight_steps` instead.' >&2
exit 0
FAKE
cat >"$autoremove_root/listed/bin/brew" <<'FAKE'
#!/bin/sh
echo 'Warning: Calling `postflight` is deprecated! Use `postflight_steps` instead.' >&2
printf '==> Would autoremove 1 unneeded formula:\nicu4c@77\n'
exit 0
FAKE
chmod 700 "$autoremove_root/quiet/bin/brew" "$autoremove_root/listed/bin/brew"
autoremove_fns="$(
  extract_function "$repo_root/macsmith.sh" _is_enabled
  extract_function "$repo_root/macsmith.sh" _brew_autoremove_guarded
)"
# Prefix assignments scope PATH to the call (zsh restores it afterwards).
autoremove_quiet="$(
  GREEN='' RED='' YELLOW='' BLUE='' NC=''
  eval "$autoremove_fns"
  PATH="$autoremove_root/quiet/bin:/usr/bin:/bin" MACSMITH_CLEAN_BREW="" _brew_autoremove_guarded 2>&1
)"
autoremove_listed="$(
  GREEN='' RED='' YELLOW='' BLUE='' NC=''
  eval "$autoremove_fns"
  PATH="$autoremove_root/listed/bin:/usr/bin:/bin" MACSMITH_CLEAN_BREW="" _brew_autoremove_guarded 2>&1
)"
if [[ -z "$autoremove_quiet" && "$autoremove_listed" == *"icu4c@77"* && "$autoremove_listed" != *postflight* ]]; then
  pass "autoremove dry-run reports stdout only (tap warnings on stderr are not a removal list)"
else
  fail "autoremove dry-run output — quiet: [$autoremove_quiet] listed: [$autoremove_listed]"
fi

# Default runtime pruning removes only superseded versions (fixtures mirror a real
# machine: nine nvm Nodes, one of them pinned by .nvmrc; four ~5 GB Swift toolchains).
superseded_fn="$(extract_function "$repo_root/macsmith.sh" _superseded_versions)"
superseded_ok=1
superseded_check() {  # depth installed protected expected
  local got=""
  got="$(eval "$superseded_fn"; _superseded_versions "$1" "$2" "$3" | tr '\n' ' ')"
  [[ "$got" == "$4" ]] && return 0
  print -ru2 -- "  _superseded_versions $1: got [$got], want [$4]"
  return 1
}
node_installed=$'24.18.0\n24.18.1\n24.19.0\n24.20.0\n24.21.0\n24.22.0\n24.22.1\n26.13.0\n26.13.1'
swift_installed=$'6.3.3\n6.4.0\n6.4.1\n6.4.2'
if [[ -z "$superseded_fn" ]]; then
  superseded_ok=0
else
  superseded_check 1 "$node_installed" $'26.13.1\n24.21.0' '24.18.0 24.18.1 24.19.0 24.20.0 24.22.0 26.13.0 ' || superseded_ok=0
  superseded_check 1 "$node_installed" $'26.13.1\n24.21\nN/A\nlts/*' '24.18.0 24.18.1 24.19.0 24.20.0 24.22.0 26.13.0 ' || superseded_ok=0
  superseded_check 2 $'3.14.2\n3.15.0\n3.15.1\n3.15.2\n3.15.0t\nmy-venv' '3.15.2' '3.15.0 3.15.1 ' || superseded_ok=0
  superseded_check 1 "$swift_installed" '6.4.2' '6.3.3 6.4.0 6.4.1 ' || superseded_ok=0
  superseded_check 1 "$swift_installed" $'6.4.2\n6.3' '6.4.0 6.4.1 ' || superseded_ok=0
  superseded_check 2 $'3.4.10\n3.4.6\n3.3.9' 'ruby-x' '3.4.6 ' || superseded_ok=0
  superseded_check 1 '' '26.13.1' '' || superseded_ok=0
fi
if [[ $superseded_ok -eq 1 ]]; then
  pass "runtime pruning selects only superseded versions (newest per line, protected and prefix-pinned ones stay)"
else
  fail "runtime pruning selection"
fi

# The pin/venv scan is bounded to $HOME (6 levels, Library/node_modules skipped) plus Poetry's cache.
refs_home="$tmp_root/refs-home"
mkdir -p "$refs_home/code/app" "$refs_home/code/web/node_modules/dep" "$refs_home/a/b/c/d/e/f" \
  "$refs_home/code/api/.venv" "$refs_home/Library/Caches/pypoetry/virtualenvs/tool-py3.12" \
  "$refs_home/Library/Other" "$refs_home/.pyenv/versions/3.14.1/envs/legacy"
print -r -- 'v24.21.0' >"$refs_home/code/app/.nvmrc"
print -r -- '99.0.0' >"$refs_home/code/web/node_modules/dep/.nvmrc"
print -r -- '98.0.0' >"$refs_home/a/b/c/d/e/f/.nvmrc"
print -r -- '97.0.0' >"$refs_home/Library/Other/.nvmrc"
printf '%s\n' '# project pin' '3.15.1 3.13.9' >"$refs_home/code/app/.python-version"
printf 'home = %s\n' "$refs_home/.pyenv/versions/3.15.0/bin" >"$refs_home/code/api/.venv/pyvenv.cfg"
printf 'home = %s\n' "$refs_home/.pyenv/versions/3.12.4/bin" \
  >"$refs_home/Library/Caches/pypoetry/virtualenvs/tool-py3.12/pyvenv.cfg"
refs_fns="$(
  extract_function "$repo_root/macsmith.sh" _runtime_ref_scan
  extract_function "$repo_root/macsmith.sh" _runtime_pins
  extract_function "$repo_root/macsmith.sh" _pyenv_referenced_versions
)"
refs_script="$(cat <<'SCRIPT'
_RUNTIME_REF_FILES='' _RUNTIME_REF_SCANNED=false
_runtime_ref_scan
print -r -- "nvm:$(_runtime_pins .nvmrc | tr '\n' ' ')"
print -r -- "py:$(_runtime_pins .python-version | tr '\n' ' ')"
print -r -- "venv:$(_pyenv_referenced_versions | sort | tr '\n' ' ')"
SCRIPT
)"
refs_out="$(env -i HOME="$refs_home" PYENV_ROOT="$refs_home/.pyenv" PATH=/usr/bin:/bin \
  /bin/zsh -f -c "$refs_fns"$'\n'"$refs_script")"
if [[ "$refs_out" == $'nvm:v24.21.0 \npy:3.15.1 3.13.9 \nvenv:3.12.4 3.14.1 3.15.0 ' ]]; then
  pass "pin/venv scan finds project pins and venv interpreters, skips node_modules, Library and >6 levels"
else
  fail "pin/venv scan returned: $refs_out"
fi

# Each tool's pruning keeps its active/default/pinned/venv-backed versions and removes only the rest.
prune_root="$tmp_root/prune"
mkdir -p "$prune_root/bin" "$prune_root/home/proj" "$prune_root/home/api/.venv" "$prune_root/home/.nvm/alias" \
  "$prune_root/home/.pyenv/versions/3.14.0/envs/legacy" "$prune_root/home/.rubies/ruby-3.3.9" \
  "$prune_root/home/.rubies/ruby-3.4.5" "$prune_root/home/.rubies/ruby-3.4.6" "$prune_root/home/.rubies/ruby-3.4.7"
print -r -- 'v24.21.0' >"$prune_root/home/proj/.nvmrc"
print -r -- '3.15.1' >"$prune_root/home/proj/.python-version"
print -r -- 'ruby-3.4.6' >"$prune_root/home/proj/.ruby-version"
print -r -- '6.3' >"$prune_root/home/proj/.swift-version"
print -r -- '24.20' >"$prune_root/home/.nvm/alias/default"
print -r -- '3.15.2' >"$prune_root/home/.pyenv/version"
printf 'home = %s\n' "$prune_root/home/.pyenv/versions/3.15.0/bin" >"$prune_root/home/api/.venv/pyvenv.cfg"
cat >"$prune_root/bin/pyenv" <<'FAKE'
#!/bin/sh
case "$1" in
  versions) printf '%s\n' 3.13.7 3.13.8 3.13.9 3.14.0 3.14.2 3.15.0 3.15.1 3.15.2 3.15.0t legacy ;;
  version-name) echo 3.15.2 ;;
  uninstall) echo "pyenv $3" >>"$PRUNE_LOG" ;;
esac
exit 0
FAKE
cat >"$prune_root/bin/swiftly" <<'FAKE'
#!/bin/sh
case "$1" in
  list)
    marks=' (in use) (default)'
    [ -n "${SWIFTLY_UNMARKED:-}" ] && marks=''
    printf '%s\n' 'Installed release toolchains' '----------------------------' "Swift 6.4.2$marks" \
      'Swift 6.4.1' 'Swift 6.4.0' 'Swift 6.3.3' 'Swift 6.2.1' '' 'Installed snapshot toolchains' \
      '-----------------------------' 'main-snapshot-2026-10-01' ;;
  uninstall) echo "swiftly $2 $3" >>"$PRUNE_LOG" ;;
esac
exit 0
FAKE
chmod 700 "$prune_root/bin/pyenv" "$prune_root/bin/swiftly"
prune_fns="$(
  for prune_fn in _runtime_ref_scan _runtime_pins _pyenv_referenced_versions _superseded_versions \
    _prune_superseded _pyenv_prune_superseded _nvm_prune_superseded _chruby_remove_ruby \
    _chruby_prune_superseded _swiftly_prune_superseded; do
    extract_function "$repo_root/macsmith.sh" "$prune_fn"
  done
)"
# The nvm stand-in replaces the shell function the extracted helpers call.
prune_script="$(cat <<'SCRIPT'
GREEN='' RED='' NC='' _RUNTIME_REF_FILES='' _RUNTIME_REF_SCANNED=false
nvm() {
  case "$1" in
    ls) printf '%s\n' '       v24.18.0' '       v24.20.0' '       v24.21.0' '       v24.22.1' '->     v26.13.0' '       v26.13.1' ;;
    version)
      case "$2" in
        default) print -r -- v24.20.0 ;;
        v24.21.0) print -r -- v24.21.0 ;;
        *) print -r -- N/A; return 3 ;;
      esac ;;
    uninstall) print -r -- "nvm $2" >>"$PRUNE_LOG" ;;
  esac
}
_pyenv_prune_superseded 3.15.2 3.13.8 >/dev/null
_nvm_prune_superseded v26.13.0 >/dev/null
_chruby_prune_superseded ruby-3.4.7 >/dev/null
_swiftly_prune_superseded >/dev/null
export SWIFTLY_UNMARKED=1
_swiftly_prune_superseded >/dev/null
SCRIPT
)"
env -i HOME="$prune_root/home" PYENV_ROOT="$prune_root/home/.pyenv" NVM_DIR="$prune_root/home/.nvm" \
  PATH="$prune_root/bin:/usr/bin:/bin" PRUNE_LOG="$prune_root/removed" MACSMITH_SWIFTLY_KEEP='6.1.0, 6.4.0' \
  /bin/zsh -f -c "$prune_fns"$'\n'"$prune_script"
prune_log="$(tr '\n' '|' <"$prune_root/removed" 2>/dev/null)"
prune_rubies="$(cd "$prune_root/home/.rubies" && print -r -- *)"
if [[ "$prune_log" == 'pyenv 3.13.7|nvm 24.18.0|swiftly --assume-yes 6.2.1|swiftly --assume-yes 6.4.1|' \
  && "$prune_rubies" == 'ruby-3.3.9 ruby-3.4.6 ruby-3.4.7' ]]; then
  pass "pyenv/nvm/chruby/swiftly pruning keeps active, default, KEEP, pinned and venv-backed versions"
else
  fail "runtime pruning removed: [$prune_log], rubies left: [$prune_rubies]"
fi

# Final PATH cleanups: pyenv's shims stay ahead of Homebrew (python@3.x links python3/pip3
# into Homebrew's bin), and nothing else moves ahead of Homebrew (CI's login-PATH contract).
path_home="$tmp_root/path-home"
path_brew="$tmp_root/path-brew"
path_shims="$path_home/.pyenv/shims"
mkdir -p "$path_shims" "$path_brew/bin" "$path_brew/sbin"
zshrc_cleanup="$(sed -n '/^# =* FINAL PATH CLEANUP =*$/,/^# TOOL HOOKS$/p' "$repo_root/zsh.sh")"
zprofile_block="$(sed -n '/^# =.* FINAL PATH CLEANUP (FOR \.ZPROFILE) =.*$/,/^# End macsmith managed block$/p' "$repo_root/install.sh")"
path_after() {  # script PATH [HOMEBREW_PREFIX]
  env -i HOME="$path_home" PYENV_ROOT="$path_home/.pyenv" PATH="$2" HOMEBREW_PREFIX="${3:-}" \
    /bin/zsh -f -c "$1"$'\n'"print -r -- \"\$PATH\""
}
path_ok=1
[[ -n "$zshrc_cleanup" && -n "$zprofile_block" ]] || path_ok=0
[[ "$(path_after "$zshrc_cleanup" "$path_shims:$path_home/.local/bin:$path_brew/bin:/usr/bin:/bin" "$path_brew")" \
  == "$path_shims:$path_brew/bin:$path_brew/sbin:$path_home/.local/bin:/usr/bin:/bin" ]] || path_ok=0
[[ "$(path_after "$zshrc_cleanup" "$path_home/.cargo/bin:$path_brew/bin:/usr/bin:/bin" "$path_brew")" \
  == "$path_brew/bin:$path_brew/sbin:$path_home/.cargo/bin:/usr/bin:/bin" ]] || path_ok=0
real_brew="$(eval "$(extract_function "$repo_root/zsh.sh" _detect_brew_prefix)"; _detect_brew_prefix)"
if [[ -n "$real_brew" ]]; then
  [[ "$(path_after "$zprofile_block" "$path_shims:/usr/bin:/bin")" == "$path_shims:$real_brew/bin:"* ]] || path_ok=0
  [[ "$(path_after "$zprofile_block" "/usr/bin:/bin")" == "$real_brew/bin:"* ]] || path_ok=0
fi
if [[ $path_ok -eq 1 ]]; then
  pass "final PATH cleanups keep pyenv shims ahead of Homebrew and Homebrew ahead of everything else"
else
  fail "final PATH cleanup ordering (pyenv shims vs Homebrew)"
fi

# nvm.sh declares `local VERSION` twice in nvm(); without TYPESET_SILENT zsh echoes VERSION='' mid-update.
if grep -Eq '^setopt typeset_silent' "$repo_root/macsmith.sh"; then
  pass "update silences zsh's duplicate-local echo (nvm's VERSION='' line)"
else
  fail "macsmith.sh lost 'setopt typeset_silent' — nvm reinstall-packages prints VERSION='' under zsh"
fi

if grep -Fq 'gh attestation verify' "$repo_root/macsmith.sh"; then
  pass "self-upgrade verifies GitHub provenance"
else
  fail "self-upgrade provenance verification is missing"
fi

manifest="$repo_root/config/profiles.conf"
manifest_errors="$(awk -F'|' '
  /^#/ || NF == 0 { next }
  NF != 3 { print "invalid field count at line " NR; next }
  $1 !~ /^(power-user|crypto|netsec|security|devops|databases)$/ { print "invalid profile at line " NR }
  $2 !~ /^(formula|cask)$/ { print "invalid kind at line " NR }
  $3 !~ /^[A-Za-z0-9@._+\/-]+$/ { print "invalid package at line " NR }
  seen[$1 FS $2 FS $3]++ { print "duplicate package at line " NR }
' "$manifest")"
if [[ -z "$manifest_errors" ]] \
  && grep -Fq 'config/profiles.conf' "$repo_root/install.sh" \
  && grep -Fq 'config/profiles.conf' "$repo_root/macsmith.sh"; then
  pass "install and uninstall share one validated profile manifest"
else
  fail "shared profile manifest validation"
  [[ -n "$manifest_errors" ]] && print -ru2 -- "$manifest_errors"
fi

# A gem whose CLI fails --version/-v/--help is reinstalled only when it does not load: minitest 6's
# test runner exits 1 outside a project, and update used to "fix" it with a reinstall every run.
gem_root="$(mktemp -d "${TMPDIR:-/tmp}/macsmith-gems.XXXXXX")"
mkdir -p "$gem_root/bin"
print -rl -- '#!/bin/sh' 'exit 1' > "$gem_root/bin/runner-cli"
print -rl -- '#!/bin/sh' 'exit 1' > "$gem_root/bin/broken-cli"
print -rl -- '#!/bin/sh' 'exit 0' > "$gem_root/bin/good-cli"
chmod +x "$gem_root/bin/"*
gem_fix_out="$(
  PATH="$gem_root/bin:/usr/bin:/bin"
  GREEN="" RED="" BLUE="" NC=""
  eval "$(extract_function "$repo_root/macsmith.sh" _probe_gem_executable)"
  eval "$(extract_function "$repo_root/macsmith.sh" _fix_all_ruby_gems)"
  # shellcheck disable=SC2329  # stand-ins called by the extracted function after eval
  _timeout() { shift; "$@"; }
  # shellcheck disable=SC2329
  _is_enabled() { return 1; }
  # shellcheck disable=SC2329
  _is_project_directory() { return 1; }
  # shellcheck disable=SC2329
  _gem_loads() { [[ "$1" == runner-gem ]]; }
  # shellcheck disable=SC2329
  ruby() {
    if [[ "$1" == -v ]]; then print -r -- "ruby 3.4.6 (test)"; return 0; fi
    local last=""
    for last; do :; done
    case "$last" in runner-gem) print runner-cli ;; broken-gem) print broken-cli ;; good-gem) print good-cli ;; esac
  }
  # shellcheck disable=SC2329
  gem() {
    case "$1 $2" in
      "list --no-versions") print -l runner-gem broken-gem good-gem ;;
      list\ *) print -r -- "$2 (1.0.0)" ;;
      install\ *) print -r -- "$2" >> "$gem_root/installed" ;;
    esac
  }
  _fix_all_ruby_gems 2>&1
)"
if [[ "$(cat "$gem_root/installed" 2>/dev/null)" == broken-gem ]] \
  && [[ "$gem_fix_out" == *"DETECTED: broken-gem executable is broken"* ]] \
  && [[ "$gem_fix_out" != *"DETECTED: runner-gem"* ]] \
  && [[ "$gem_fix_out" != *"DETECTED: good-gem"* ]] \
  && [[ "$gem_fix_out" == *"(2 working properly)"* ]]; then
  pass "gem auto-fix reinstalls only gems that do not load, not CLIs without a version flag"
else
  fail "gem auto-fix reinstalled: $(tr '\n' ' ' <"$gem_root/installed" 2>/dev/null || print none)"
  print -ru2 -- "$gem_fix_out"
fi

if command -v ruby >/dev/null 2>&1 && ruby -e 'exit(Gem::Specification.find_by_name("bundler") ? 0 : 1)' >/dev/null 2>&1; then
  print -r -- '#!/nonexistent/ruby' > "$gem_root/dead-shebang"
  gem_loads_result="$(
    eval "$(extract_function "$repo_root/macsmith.sh" _gem_loads)"
    # shellcheck disable=SC2329
    _timeout() { shift; "$@"; }
    if _gem_loads bundler ""; then print -n "ok "; else print -n "FAIL "; fi
    if _gem_loads bundler "$gem_root/dead-shebang"; then print -n "FAIL "; else print -n "ok "; fi
    if _gem_loads no-such-gem-macsmith ""; then print -n "FAIL"; else print -n "ok"; fi
  )"
  if [[ "$gem_loads_result" == "ok ok ok" ]]; then
    pass "_gem_loads accepts an installed gem and rejects a dead interpreter or a missing gem"
  else
    fail "_gem_loads verdicts wrong (bundler, dead shebang, missing gem): $gem_loads_result"
  fi
else
  pass "_gem_loads real-Ruby check skipped (no Ruby with bundler on PATH)"
fi
command rm -rf -- "$gem_root"

# zsh ties the array `path` (and fpath, cdpath, manpath, module_path, mailpath) to its scalar
# twin: a loop or local named `path` replaces PATH for the rest of the function, which made
# `update` report Go, Rust, .NET, chruby and mas as "Not found" once conda was absent.
special_var_hits="$(grep -nE '(for|local|typeset|declare)[[:space:]]+([^#]*[[:space:]])?(path|fpath|cdpath|manpath|module_path|mailpath)([=[:space:]]|$)' \
  "$repo_root"/*.sh "$repo_root"/scripts/*.sh "$repo_root"/tests/*.zsh 2>/dev/null \
  | grep -vE ':[0-9]+:[[:space:]]*#|special_var_hits' || true)"
if [[ -z "$special_var_hits" ]]; then
  pass "no zsh script names a variable after a PATH-tied array"
else
  fail "a variable is named after a PATH-tied zsh array"
  print -ru2 -- "$special_var_hits"
fi

mysql_tmp="$(mktemp -d "${TMPDIR:-/tmp}/macsmith-mysql.XXXXXX")"
mkdir -p "$mysql_tmp/mysql/bin" "$mysql_tmp/mysql/support-files"
print -r -- '#!/bin/sh' > "$mysql_tmp/mysql/bin/mysql"
chmod +x "$mysql_tmp/mysql/bin/mysql"
: > "$mysql_tmp/mysql/support-files/mysql.server"
mysql_found="$(
  HOMEBREW_PREFIX="$mysql_tmp/no-brew"
  PATH="$mysql_tmp/mysql/bin:/usr/bin:/bin"
  eval "$(extract_function "$repo_root/zsh.sh" _detect_mysql_path)"
  _detect_mysql_path
)"
if [[ "$mysql_found" == "$mysql_tmp/mysql" ]]; then
  pass "_detect_mysql_path keeps PATH for its command -v fallback"
else
  fail "_detect_mysql_path lost PATH after its loop (got '${mysql_found}')"
fi
command rm -rf -- "$mysql_tmp"

# Unattended `curl | zsh` runs have no controlling terminal: /dev/tty exists but cannot be opened.
tty_fn="$(extract_function "$repo_root/bootstrap.sh" _tty_usable)"
perl -MPOSIX -e 'my $pid = fork; exit 2 unless defined $pid; if ($pid) { waitpid($pid, 0); exit($? >> 8) } POSIX::setsid() or exit 2; exec @ARGV or exit 2' \
  zsh -fc "$tty_fn"$'\n''_tty_usable' </dev/null >/dev/null 2>&1
tty_rc=$?
if [[ -n "$tty_fn" && $tty_rc -eq 1 ]]; then
  pass "bootstrap treats an unopenable /dev/tty as no terminal"
else
  fail "bootstrap TTY probe without a controlling terminal (rc=$tty_rc)"
fi

if grep -Eq '\$\(compaudit[^)]*2>&1' "$repo_root/macsmith.sh"; then
  fail "update feeds compaudit's stderr header to chmod"
else
  pass "update passes only the paths compaudit lists to chmod"
fi

latin_home="$tmp_root/latin1-home"
mkdir -p "$latin_home"
latin_zprofile() {
  printf 'export KEEP_TOP=1\n# caf\xe9 \xe6\xf8\xe5\n'
  print -r -- '# ==================== FINAL PATH CLEANUP (FOR .ZPROFILE) ===================='
  # shellcheck disable=SC2016
  print -r -- 'export PATH="$HOME/.local/bin:$PATH"'
  print -r -- '# End macsmith managed block'
  print -r -- 'export KEEP_BOTTOM=1'
}
latin_zprofile >"$latin_home/.zprofile"
LC_ALL=en_US.UTF-8 HOME="$latin_home" NO_COLOR=1 \
  bash "$repo_root/scripts/uninstall-macsmith.sh" --yes >"$tmp_root/latin1-uninstall.out" 2>&1
if grep -q '^export KEEP_TOP=1$' "$latin_home/.zprofile" \
  && grep -q '^export KEEP_BOTTOM=1$' "$latin_home/.zprofile" \
  && ! grep -q 'FINAL PATH CLEANUP' "$latin_home/.zprofile" \
  && [[ -z "$(print -rl -- "$latin_home"/.zprofile.macsmith.*(N))" ]]; then
  pass "uninstall keeps a non-UTF-8 zprofile intact in a UTF-8 locale"
else
  fail "uninstall truncated or left temp files for a non-UTF-8 zprofile"
fi

refresh_home="$tmp_root/latin1-refresh"
mkdir -p "$refresh_home"
latin_zprofile >"$refresh_home/.zprofile"
(
  export HOME="$refresh_home" LC_ALL=en_US.UTF-8
  YELLOW="" NC="" RED="" GREEN="" BLUE=""
  typeset -ga _UPGRADE_TMP_FILES=()
  eval "$(extract_function "$repo_root/macsmith.sh" _atomic_write_preserving_mode)"
  eval "$(extract_function "$repo_root/macsmith.sh" _rotate_backups)"
  eval "$(extract_function "$repo_root/macsmith.sh" _resolve_dotfile)"
  eval "$(extract_function "$repo_root/macsmith.sh" _refresh_zprofile_block)"
  _refresh_zprofile_block "$repo_root/install.sh" >/dev/null 2>&1
)
if grep -q '^export KEEP_TOP=1$' "$refresh_home/.zprofile" \
  && grep -q '^export KEEP_BOTTOM=1$' "$refresh_home/.zprofile" \
  && grep -q '^# End macsmith managed block$' "$refresh_home/.zprofile"; then
  pass "upgrade zprofile refresh keeps a non-UTF-8 zprofile intact"
else
  fail "upgrade zprofile refresh lost content of a non-UTF-8 zprofile"
fi

if grep -nE "(^|[^_A-Z=])(awk|sed) .*(FINAL PATH CLEANUP|USER CUSTOMIZATIONS)" \
  "$repo_root/install.sh" "$repo_root/macsmith.sh" | grep -v 'LC_ALL=C' | grep -q .; then
  fail "a zprofile/zshrc awk or sed runs without LC_ALL=C"
else
  pass "zprofile/zshrc awk and sed pin LC_ALL=C"
fi

cargo_bin="$tmp_root/cargo-bin"
mkdir -p "$cargo_bin"
cat >"$cargo_bin/cargo" <<'CARGO'
#!/bin/sh
if [ "$1 $2" = "install --list" ]; then
  printf 'ripgrep v14.0.0:\n    rg\n'
  printf 'mytool v0.1.0 (/Users/someone/src/mytool):\n    mytool\n'
  printf 'gittool v0.2.0 (https://example.invalid/x/gittool#abc1234):\n    gittool\n'
  exit 0
fi
printf '%s\n' "$*" >>"$CARGO_CALLS"
echo "Ignored package \`$2\` as it is already installed"
CARGO
chmod +x "$cargo_bin/cargo"
(
  export CARGO_CALLS="$tmp_root/cargo-calls"
  # shellcheck disable=SC2329  # called by the extracted function after eval
  cargo() { "$cargo_bin/cargo" "$@"; }
  : >"$CARGO_CALLS"
  GREEN="" NC="" BLUE="" RED=""
  # shellcheck disable=SC2329  # called by the extracted function after eval
  _timeout() { shift; "$@"; }
  DATA_DIR="$tmp_root/no-wait"
  eval "$(extract_function "$repo_root/macsmith.sh" _wait_days)"
  eval "$(extract_function "$repo_root/macsmith.sh" _cargo_update_packages)"
  _cargo_update_packages >/dev/null 2>&1
)
if [[ "$(<"$tmp_root/cargo-calls")" == "install ripgrep" ]]; then
  pass "cargo update skips git and path installed crates"
else
  fail "cargo update touched non-registry crates: $(<"$tmp_root/cargo-calls")"
fi

for installer in install.sh dev-tools.sh; do
  arg_home="$tmp_root/arg-home-${installer%.sh}"
  mkdir -p "$arg_home"
  HOME="$arg_home" zsh "$repo_root/$installer" --help >"$tmp_root/arg-help.out" 2>&1
  help_rc=$?
  HOME="$arg_home" zsh "$repo_root/$installer" --bogus >"$tmp_root/arg-bogus.out" 2>&1
  bogus_rc=$?
  if [[ $help_rc -eq 0 && $bogus_rc -eq 2 && -z "$(ls -A "$arg_home")" ]]; then
    pass "$installer answers --help and rejects unknown arguments without installing"
  else
    fail "$installer argument handling (help=$help_rc bogus=$bogus_rc)"
  fi
done

# Symlinked dotfiles: the link survives and the content lands in the target.
link_check() {
  local label="$1" home="$2" rc="$3" want_rc="$4"
  if [[ -L "$home/.zshrc" && "$rc" == "$want_rc" ]]; then return 0; fi
  fail "$label (rc=$rc want=$want_rc)"
  return 1
}
for writer in install.sh:_atomic_write_dotfile macsmith.sh:_atomic_write_preserving_mode; do
  wfile="${writer%%:*}" wfn="${writer##*:}"
  sym_home="$tmp_root/sym-$wfile"
  mkdir -p "$sym_home/dotfiles"
  print -r -- old >"$sym_home/dotfiles/zshrc"
  chmod 640 "$sym_home/dotfiles/zshrc"
  ln -s "$sym_home/dotfiles/zshrc" "$sym_home/.zshrc"
  run_writer() {
    (
      typeset -ga TMP_FILES=() _UPGRADE_TMP_FILES=()
      RED="" NC=""
      eval "$(extract_function "$repo_root/$wfile" _resolve_dotfile)"
      [[ "$wfile" == install.sh ]] && eval "$(extract_function "$repo_root/install.sh" _atomic_write)"
      [[ "$wfile" == macsmith.sh ]] || true
      eval "$(extract_function "$repo_root/$wfile" "$wfn")"
      print -r -- "$1" | "$wfn" "$HOME/.zshrc"
    ) 2>/dev/null
  }
  HOME="$sym_home" run_writer new; rc=$?
  if link_check "$wfile keeps a symlinked zshrc a link" "$sym_home" "$rc" 0 \
    && [[ "$(<"$sym_home/dotfiles/zshrc")" == new ]] \
    && [[ "$(stat -f '%Lp' "$sym_home/dotfiles/zshrc")" == 640 ]]; then
    pass "$wfile writes through a symlinked dotfile and keeps the link"
  else
    fail "$wfile symlink write (content=$(<"$sym_home/dotfiles/zshrc"))"
  fi

  chmod 444 "$sym_home/dotfiles/zshrc"
  HOME="$sym_home" run_writer changed; rc=$?
  if link_check "$wfile read-only target" "$sym_home" "$rc" 1 \
    && [[ "$(<"$sym_home/dotfiles/zshrc")" == new ]]; then
    pass "$wfile refuses a read-only symlink target and changes nothing"
  else
    fail "$wfile read-only symlink target"
  fi
  chmod 644 "$sym_home/dotfiles/zshrc"

  rm -f "$sym_home/.zshrc"
  ln -s "$sym_home/dotfiles/missing" "$sym_home/.zshrc"
  HOME="$sym_home" run_writer changed; rc=$?
  if link_check "$wfile dangling symlink" "$sym_home" "$rc" 1 \
    && [[ ! -e "$sym_home/dotfiles/missing" ]] \
    && [[ -z "$(print -rl -- "$sym_home"/dotfiles/.macsmith*(N) "$sym_home"/dotfiles/*macsmith.*(N))" ]]; then
    pass "$wfile refuses a dangling dotfile symlink and creates nothing"
  else
    fail "$wfile dangling symlink"
  fi
done

uninst_link="$tmp_root/uninstall-link"
mkdir -p "$uninst_link/dotfiles"
cat >"$uninst_link/dotfiles/zprofile" <<'ZPROFILE'
export KEEP_ME=1
# ==================== FINAL PATH CLEANUP (FOR .ZPROFILE) ====================
export PATH="$HOME/.local/bin:$PATH"
# End macsmith managed block
ZPROFILE
chmod 600 "$uninst_link/dotfiles/zprofile"
ln -s "$uninst_link/dotfiles/zprofile" "$uninst_link/.zprofile"
HOME="$uninst_link" NO_COLOR=1 bash "$repo_root/scripts/uninstall-macsmith.sh" --yes >/dev/null 2>&1
if [[ -L "$uninst_link/.zprofile" ]] \
  && grep -q '^export KEEP_ME=1$' "$uninst_link/dotfiles/zprofile" \
  && [[ "$(stat -f '%Lp' "$uninst_link/dotfiles/zprofile")" == 600 ]] \
  && ! grep -q 'FINAL PATH CLEANUP' "$uninst_link/dotfiles/zprofile"; then
  pass "uninstall strips a symlinked zprofile in place and keeps the link"
else
  fail "uninstall replaced or skipped a symlinked zprofile"
fi

uninst_dangling="$tmp_root/uninstall-dangling"
mkdir -p "$uninst_dangling"
ln -s "$uninst_dangling/missing" "$uninst_dangling/.zprofile"
HOME="$uninst_dangling" NO_COLOR=1 bash "$repo_root/scripts/uninstall-macsmith.sh" --yes >/dev/null 2>&1
dangling_rc=$?
if [[ -L "$uninst_dangling/.zprofile" && ! -e "$uninst_dangling/missing" && $dangling_rc -ne 0 ]]; then
  pass "uninstall reports a dangling zprofile symlink and changes nothing"
else
  fail "uninstall with a dangling zprofile symlink (rc=$dangling_rc)"
fi

nix_home="$tmp_root/nix-link"
mkdir -p "$nix_home/dotfiles"
printf 'export A=1\n# BEGIN Nix macOS Maintenance Hook\nx\n# END Nix macOS Maintenance Hook\n' >"$nix_home/dotfiles/zshrc"
chmod 600 "$nix_home/dotfiles/zshrc"
ln -s "$nix_home/dotfiles/zshrc" "$nix_home/.zshrc"
ln -s "$nix_home/dotfiles/gone" "$nix_home/.zprofile"
nix_funcs="$tmp_root/nix-funcs.sh"
for fn in _log_info _log_success _log_warning _has_marker _resolve_real_file _remove_marker_block _add_nix_hook; do
  extract_function "$repo_root/scripts/nix-macos-maintenance.sh" "$fn"
done >"$nix_funcs"
HOME="$nix_home" bash -c '
  set -euo pipefail
  RED="" GREEN="" YELLOW="" BLUE="" NC=""
  NIX_MARKER_START="# BEGIN Nix macOS Maintenance Hook"
  NIX_MARKER_END="# END Nix macOS Maintenance Hook"
  ZPROFILE="$HOME/.zprofile"
  . "$1"
  _remove_marker_block "$HOME/.zshrc"
  if _add_nix_hook; then exit 9; fi
' _ "$nix_funcs" >/dev/null 2>&1
nix_rc=$?
if [[ $nix_rc -eq 0 && -L "$nix_home/.zshrc" && -L "$nix_home/.zprofile" \
  && ! -e "$nix_home/dotfiles/gone" ]] \
  && [[ "$(stat -f '%Lp' "$nix_home/dotfiles/zshrc")" == 600 ]] \
  && ! grep -q 'Nix macOS Maintenance Hook' "$nix_home/dotfiles/zshrc" \
  && grep -q '^export A=1$' "$nix_home/dotfiles/zshrc"; then
  pass "nix maintenance edits a symlinked zshrc in place and refuses a dangling zprofile"
else
  fail "nix maintenance symlink handling (rc=$nix_rc)"
fi

rot_home="$tmp_root/rotate-home"
mkdir -p "$rot_home"
print -r -- 'export ORIGINAL=1' >"$rot_home/.zprofile.backup.20240101_000000-1"
for n in {1..8}; do
  printf '# ==== FINAL PATH CLEANUP (FOR .ZPROFILE) ====\n' >"$rot_home/.zprofile.backup.2025010${n}_000000-1"
done
(
  export HOME="$rot_home"
  eval "$(extract_function "$repo_root/install.sh" _rotate_zprofile_backups)"
  _rotate_zprofile_backups
)
rot_left=("$rot_home"/.zprofile.backup.*(N))
if (( ${#rot_left[@]} == 6 )) && [[ -f "$rot_home/.zprofile.backup.20240101_000000-1" ]] \
  && [[ -f "$rot_home/.zprofile.backup.20250108_000000-1" ]] && [[ ! -f "$rot_home/.zprofile.backup.20250103_000000-1" ]]; then
  pass "zprofile backups are rotated and the pre-macsmith original is kept"
else
  fail "zprofile backup rotation (${#rot_left[@]} left)"
fi

go_home="$tmp_root/go-block-home"
mkdir -p "$go_home"
{
  print -r -- 'alias fmt="printf \"a\\tb\\n\""'
  print -r -- 'export TERMCAP_X="line1\nline2"'
  print -r -- '# Managed by macsmith - Go configuration'
  print -r -- 'export GOROOT="/opt/homebrew/opt/go/libexec"'
  # shellcheck disable=SC2016
  print -r -- 'export PATH="$GOROOT/bin:$PATH"'
  print -r -- 'export KEEP_AFTER=1'
} >"$go_home/.zprofile"
cp "$go_home/.zprofile" "$tmp_root/go-zprofile.orig"
(
  export HOME="$go_home"
  RED="" NC=""
  eval "$(extract_function "$repo_root/macsmith.sh" _resolve_dotfile)"
  eval "$(extract_function "$repo_root/macsmith.sh" _rotate_backups)"
  eval "$(extract_function "$repo_root/macsmith.sh" _remove_go_permanent)"
  _remove_go_permanent >/dev/null 2>&1
)
if grep -qxF 'alias fmt="printf \"a\\tb\\n\""' "$go_home/.zprofile" \
  && grep -qxF 'export TERMCAP_X="line1\nline2"' "$go_home/.zprofile" \
  && grep -qxF 'export KEEP_AFTER=1' "$go_home/.zprofile" \
  && ! grep -q 'GOROOT' "$go_home/.zprofile" \
  && [[ "$(wc -l <"$go_home/.zprofile" | tr -d ' ')" == 3 ]]; then
  pass "removing the legacy Go block keeps backslash sequences in other zprofile lines"
else
  fail "legacy Go block removal rewrote other zprofile lines"
fi

go_link="$tmp_root/go-link-home"
mkdir -p "$go_link/dotfiles"
# shellcheck disable=SC2016
printf 'export KEEP=1\n# Managed by macsmith - Go configuration\nexport GOROOT=/x\nexport PATH="$GOROOT/bin:$PATH"\n' >"$go_link/dotfiles/zprofile"
chmod 600 "$go_link/dotfiles/zprofile"
ln -s "$go_link/dotfiles/zprofile" "$go_link/.zprofile"
(
  export HOME="$go_link"
  GREEN="" BLUE="" YELLOW="" RED="" NC=""
  eval "$(extract_function "$repo_root/macsmith.sh" _resolve_dotfile)"
  eval "$(extract_function "$repo_root/macsmith.sh" _rotate_backups)"
  eval "$(extract_function "$repo_root/macsmith.sh" _remove_go_permanent)"
  _remove_go_permanent >/dev/null 2>&1
)
if [[ -L "$go_link/.zprofile" && "$(stat -f '%Lp' "$go_link/dotfiles/zprofile")" == 600 ]] \
  && ! grep -q GOROOT "$go_link/dotfiles/zprofile" && grep -qx 'export KEEP=1' "$go_link/dotfiles/zprofile"; then
  pass "removing the Go block through a symlinked zprofile keeps the link and the file mode"
else
  fail "Go block removal changed a symlinked zprofile's link or mode"
fi

if grep -nE 'sudo( -n)?( -H)? (port|nix|nix-collect-garbage|nix-store)\b' \
  "$repo_root/macsmith.sh" "$repo_root/scripts/nix-macos-maintenance.sh" \
  | grep -vE '^[^:]+:[0-9]+:[[:space:]]*(#|echo)|echo |_log_|macports +sudo' | grep -q .; then
  fail "a root command is resolved through the user's PATH (sudo port/nix without an absolute path)"
else
  pass "sudo runs MacPorts and Nix by absolute path"
fi

harvest_dir="$(mktemp -d)"
cat >"$harvest_dir/zshrc" <<'RC'
alias ll='ls -l'
alias gl="git log \
  --oneline \
  --graph"
export MULTI="line one
line two"
export API_TOKEN=abc
export SECRET_MULTI="a
b"
greet() {
  export INSIDE=1
  alias inner=ls
}
export LAST=1
RC
(
  eval "$(sed -n '/^_harvest_statements() {/,/^}/p' "$repo_root/install.sh")"
  _harvest_statements "$harvest_dir/zshrc" "$harvest_dir/out" "$harvest_dir/sens" "$harvest_dir/unparsed"
  print -r -- "$_HARVEST_SENSITIVE_COUNT" >"$harvest_dir/sens_count"
)
# shellcheck disable=SC1003
if grep -qxF 'alias gl="git log \' "$harvest_dir/out" \
  && grep -qxF '  --graph"' "$harvest_dir/out" \
  && grep -qxF 'export MULTI="line one' "$harvest_dir/out" \
  && grep -qxF 'line two"' "$harvest_dir/out" \
  && grep -qxF 'export LAST=1' "$harvest_dir/out" \
  && zsh -n "$harvest_dir/out"; then
  pass "harvest keeps continued aliases and multi-line quoted exports whole"
else
  fail "harvest split a continued alias or multi-line export"
fi
if grep -q 'INSIDE\|inner\|greet' "$harvest_dir/out"; then
  fail "harvest copied part of a function into zshrc.local"
else
  pass "harvest leaves functions and their bodies out"
fi
if grep -q 'API_TOKEN\|SECRET_MULTI\|^b"' "$harvest_dir/out" \
  || [[ "$(cat "$harvest_dir/sens_count")" != 2 ]]; then
  fail "harvest let a multi-line secret-shaped export through"
else
  pass "harvest keeps multi-line secret-shaped exports out"
fi
printf 'export FIRST=1\nalias bad="never closed\nexport AFTER=1\n' >"$harvest_dir/zshrc2"
(
  eval "$(sed -n '/^_harvest_statements() {/,/^}/p' "$repo_root/install.sh")"
  _harvest_statements "$harvest_dir/zshrc2" "$harvest_dir/out2" "$harvest_dir/sens2" "$harvest_dir/unparsed2"
)
if grep -qxF 'export FIRST=1' "$harvest_dir/out2" && ! grep -q 'AFTER\|never closed' "$harvest_dir/out2" \
  && grep -q 'never closed' "$harvest_dir/unparsed2"; then
  pass "harvest stops at an unparseable statement and leaves the rest in the backup"
else
  fail "harvest copied part of an unterminated statement"
fi

clean_home="$(mktemp -d)"
mkdir -p "$clean_home/pyenv/versions/3.11.9" "$clean_home/pyenv/versions/3.13.1" \
  "$clean_home/pyenv/versions/3.11.9/envs/proj" "$clean_home/pyenv/versions/myvenv" \
  "$clean_home/pyenv/versions/linkenv" "$clean_home/pyenv/versions/keepme"
: >"$clean_home/pyenv/versions/linkenv/pyvenv.cfg"
(
  export HOME="$clean_home" PYENV_ROOT="$clean_home/pyenv" GREEN="" RED="" NC=""
  # shellcheck disable=SC2329
  pyenv() {
    case "$1" in
      versions) printf '%s\n' 3.11.9 3.11.9/envs/proj 3.13.1 myvenv linkenv keepme ;;
      uninstall) rm -rf "$PYENV_ROOT/versions/$3" ;;
    esac
  }
  MACSMITH_PYENV_KEEP="keepme"
  eval "$(extract_function "$repo_root/macsmith.sh" _pyenv_remove_all_but)"
  _pyenv_remove_all_but 3.13.1 >/dev/null 2>&1
)
if [[ ! -d "$clean_home/pyenv/versions/3.11.9" && -d "$clean_home/pyenv/versions/3.13.1" \
  && -d "$clean_home/pyenv/versions/keepme" && -f "$clean_home/pyenv/versions/linkenv/pyvenv.cfg" ]]; then
  pass "MACSMITH_CLEAN_PYENV=1 removes old interpreters but keeps virtualenvs"
else
  fail "MACSMITH_CLEAN_PYENV=1 removed a virtualenv or kept an old interpreter"
fi
mkdir -p "$clean_home/.rubies"
rc_out="$(
  export HOME="$clean_home" GREEN="" RED="" NC=""
  eval "$(extract_function "$repo_root/macsmith.sh" _chruby_remove_all_but)"
  _chruby_remove_all_but ruby-3.4.7 2>&1
  print -r -- "rc=$?"
)"
if [[ "$rc_out" == *"rc=0"* && "$rc_out" != *"no matches found"* ]]; then
  pass "MACSMITH_CLEAN_CHRUBY=1 copes with an empty ~/.rubies"
else
  fail "MACSMITH_CLEAN_CHRUBY=1 failed with no ruby-* directory: $rc_out"
fi
mkdir -p "$clean_home/.rubies/ruby-3.3.0" "$clean_home/.rubies/ruby-3.4.7"
(
  export HOME="$clean_home" GREEN="" RED="" NC=""
  eval "$(extract_function "$repo_root/macsmith.sh" _chruby_remove_all_but)"
  _chruby_remove_all_but ruby-3.4.7 >/dev/null 2>&1
)
if [[ ! -d "$clean_home/.rubies/ruby-3.3.0" && -d "$clean_home/.rubies/ruby-3.4.7" ]]; then
  pass "MACSMITH_CLEAN_CHRUBY=1 removes only the other rubies"
else
  fail "MACSMITH_CLEAN_CHRUBY=1 removed the wrong rubies"
fi

# A program that answers instead of the real one; its lines come on stdin.
stand_in() { { print -r -- '#!/bin/sh'; cat; } >"$1" && chmod +x "$1"; }

# macsmith harden, in a HOME of its own with stand-ins for what it calls.
hard="$tmp_root/harden"
mkdir -p "$hard/bin" "$hard/net" "$hard/home/.cargo" "$hard/home/.config/pip" "$hard/home/.claude" "$hard/home/.ssh" "$hard/home/.local/bin"
print -r -- On >"$hard/net/Wi-Fi"
print -r -- On >"$hard/net/Thunderbolt Bridge"
print -r -- Off >"$hard/net/iPhone USB"
stand_in "$hard/bin/networksetup" <<'SH'
case $1 in
  -listallnetworkservices) printf '%s\n' "An asterisk (*) denotes that a network service is disabled." Wi-Fi "*Thunderbolt Bridge" "iPhone USB" ;;
  -getproxyautodiscovery) echo "Auto Proxy Discovery: $(cat "$HARD/net/$2")" ;;
  -setproxyautodiscovery) [ "$3" = on ] && echo On >"$HARD/net/$2" || echo Off >"$HARD/net/$2" ;;
esac
SH
stand_in "$hard/bin/defaults" <<'SH'
case $1 in write) touch "$HARD/quiet" ;; delete) rm "$HARD/quiet" ;; esac
SH
stand_in "$hard/bin/lsof" <<'SH'
[ -n "${HARD_DEAF:-}" ] || [ ! -e "$HARD/quiet" ]
SH
stand_in "$hard/home/.local/bin/brew-cooldown" <<'SH'
case $1 in on) touch "$HARD/cool" ;; off) rm "$HARD/cool" ;; status) [ -e "$HARD/cool" ] && echo "On, 7 days" || echo Off ;; esac
SH
stand_in "$hard/bin/sudo" <<<'exec "$@"'
stand_in "$hard/bin/gh" <<<'exit 1'
stand_in "$hard/bin/notifyutil" <<<'exit 0'
harden() {
  env -u XDG_CONFIG_HOME -u MACSMITH_YES -u NONINTERACTIVE -u CI HARD="$hard" HOME="$hard/home" PATH="$hard/bin:/usr/bin:/bin" \
    MACSMITH_AIRPLAY_WAIT=0 ${harden_env:+"$harden_env"} /bin/bash "$repo_root/scripts/macsmith-harden.sh" "$@" 2>&1
}
harden_files() { (cd "$hard/home" && find . -type f ! -path './.local/share/*' ! -path './.nuget/*' -exec shasum {} + | sort -k 2); }

print -rl -- '; mine' 'save-exact=true' >"$hard/home/.npmrc"
print -rl -- '[global]' 'uploaded-prior-to = P3D' >"$hard/home/.config/pip/pip.conf"
print -rl -- '[registry]' 'default = "crates-io"' '' '[net]' 'offline = false' >"$hard/home/.cargo/config.toml"
printf '{\n  "model": "opus",\n  "permissions": {\n    "deny": [\n      "Read(~/.netrc)"\n    ]\n  }\n}\n' >"$hard/home/.claude/settings.json"
printf -- '-----BEGIN OPENSSH %s KEY-----\n' PRIVATE >"$hard/home/.ssh/work_key"
print -r -- "Host *" >"$hard/home/.ssh/config"
chmod 600 "$hard/home/.npmrc"
harden_before="$(harden_files)"

harden_out="$(harden_env=NONINTERACTIVE=1; harden)"
if [[ "$(harden_files)" == "$harden_before" && "$harden_out" != *"[x] packages"* && ! -e "$hard/cool" && ! -e "$hard/quiet" ]]; then
  pass "harden turns nothing on in an unattended run"
else
  fail "harden without a terminal changed something: $harden_out"
fi

harden_out="$(harden on packages)"
harden_once="$(harden_files)"
harden on packages >/dev/null
if grep -qx 'min-release-age=7' "$hard/home/.npmrc" && [[ "$(stat -f %Lp "$hard/home/.npmrc")" == 600 ]] \
  && [[ "$(sed -n '1p;3p' "$hard/home/.cargo/config.toml" | tr '\n' ' ')" == '[registry] global-min-publish-age = "7 days" ' ]] \
  && [[ "$harden_out" == *"kept   ~/.config/pip/pip.conf: uploaded-prior-to = P3D"* && "$(harden_files)" == "$harden_once" ]] \
  && [[ "$(<"$hard/home/.local/share/macsmith/package-wait-days")" == 7 ]]; then
  pass "harden on packages adds the wait beside what is there, and only once"
else
  fail "harden on packages: $harden_out"
fi

harden_out="$(harden on claude)"
if python3 - "$hard/home/.claude/settings.json" <<'PY'
import json, sys
settings = json.load(open(sys.argv[1]))
deny = settings["permissions"]["deny"]
assert settings["model"] == "opus" and settings["sandbox"]["enabled"]
assert deny.count("Read(~/.netrc)") == 1 and "Read(~/.ssh/work_key)" in deny and "Read(~/.ssh/config)" not in deny
PY
then
  pass "harden on claude keeps the user's settings and finds a private key by its content"
else
  fail "harden on claude: $harden_out"
fi

harden on proxy airplay >/dev/null
harden_out="$(harden status)"
if [[ "$(cat "$hard/net/"* | sort -u)" == Off && -e "$hard/quiet" ]] \
  && [[ "$harden_out" == *"[x] packages"*"[ ] brew"*"[x] claude"*"[x] proxy"*"[x] airplay"* ]]; then
  pass "harden turns off proxy discovery and the AirPlay receiver, and status shows what is on"
else
  fail "harden proxy/airplay/status: $harden_out"
fi

harden off packages claude proxy airplay >/dev/null
if [[ "$(harden_files)" == "$harden_before" && ! -e "$hard/quiet" && ! -e "$hard/home/.local/share/macsmith/package-wait-days" ]] \
  && [[ "$(<"$hard/net/Wi-Fi") $(<"$hard/net/Thunderbolt Bridge") $(<"$hard/net/iPhone USB")" == "On On Off" ]]; then
  pass "harden off puts every file and setting back as it was"
else
  fail "harden off left something behind"
  diff <(print -r -- "$harden_before") <(harden_files) >&2
fi

harden_out="$(harden_env=HARD_DEAF=1; harden on airplay)"
if [[ $? -ne 0 && "$harden_out" == *"System Settings"* && ! -e "$hard/quiet" ]]; then
  pass "harden says so when macOS does not follow the AirPlay setting"
else
  fail "harden airplay on a macOS that ignores the setting: $harden_out"
fi

print -r -- '{"broken": ' >"$hard/home/.claude/settings.json"
if ! harden on claude >/dev/null && [[ "$(<"$hard/home/.claude/settings.json")" == '{"broken": ' ]]; then
  pass "harden leaves a Claude settings file it cannot read alone"
else
  fail "harden changed a broken Claude settings file"
fi

# brew-cooldown, with a stand-in for Homebrew that has one tap, and package lists written here.
cool="$tmp_root/cool"
cool_data="$cool/home/.local/share/brew-cooldown"
cool_name="packages.arm64_test.jws.json"
mkdir -p "$cool/bin" "$cool/home/.homebrew" "$cool/cache/api/internal" "$cool/brew/Library/Taps/acme"
print -r -- "HOMEBREW_NO_ANALYTICS=1" >"$cool/home/.homebrew/brew.env"
print -r -- "mine" >"$cool/pins"
stand_in "$cool/bin/brew" <<'SH'
echo "$*" >>"$COOL/calls"
case "$*" in
  --repository) echo "$COOL/brew" ;;
  --cache) echo "$COOL/cache" ;;
  --version) echo "Homebrew 5.0" ;;
  "info --json=v2 jq") [ ! -e "$COOL/unreadable" ] || find "$HOMEBREW_CACHE/api/internal" -type f -exec cp "$COOL/today" {} \; ;;
  "info --json=v2 "*) echo '{"formulae": [], "casks": [{"tap": "homebrew/cask"}]}' ;;
  "list --formula") printf '%s\n' good lower gone moved stopped later mine own ;;
  "list --cask") echo app ;;
  "list --cask "*) [ "$3" = app ] ;;
  "list --pinned --"*) cat "$COOL/pins" ;;
  "pin --"*) echo "$3" >>"$COOL/pins" ;;
  "unpin --"*) grep -vx "$3" "$COOL/pins" >"$COOL/pins.new"; mv "$COOL/pins.new" "$COOL/pins" ;;
esac
SH
stand_in "$cool/bin/curl" <<'SH'
while [ "$1" != -o ]; do shift; done
cp "$COOL/today" "$2"
SH
stand_in "$cool/bin/launchctl" <<<'exit 0'
stand_in "$cool/bin/osascript" <<<'exit 0'
cooldown() {
  env -u XDG_CONFIG_HOME COOL="$cool" HOME="$cool/home" PATH="$cool/bin:/usr/bin:/bin" GIT_CONFIG_GLOBAL=/dev/null \
    /bin/bash "$repo_root/scripts/brew-cooldown.sh" "$@" 2>&1
}
cool_list() { # formulae, casks and renamed formulae, in the form Homebrew publishes them
  python3 -c '
import json, sys
formulae, casks, renames = map(json.loads, sys.argv[1:])
formulae = {name: {"stable_version": v} if isinstance(v, str) else v for name, v in formulae.items()}
print(json.dumps({"payload": json.dumps({
    "formulae": formulae, "casks": {name: {"version": v} for name, v in casks.items()},
    "formula_renames": renames, "cask_renames": {}, "formula_tap_migrations": {}, "cask_tap_migrations": {}})}))' "$@"
}
cool_days() { print -r -- $(( ($(date +%s) - $(<"$cool_data/live")) / 86400 )); }
cool_tap() { git -C "$cool/brew/Library/Taps/acme/homebrew-tap" config --local --get-regexp insteadof; }

cool_out="$(cooldown on)"
if [[ $? -ne 0 && "$cool_out" == *"Run 'brew update' once"* && ! -e "$cool_data" ]]; then
  pass "brew-cooldown says what to do when Homebrew has no package list yet"
else
  fail "brew-cooldown without a package list: $cool_out"
fi

git -c init.defaultBranch=main init -q "$cool/up"
git -C "$cool/up" -c user.name=t -c user.email=t -c commit.gpgsign=false commit -q --allow-empty -m one
git clone -q "$cool/up" "$cool/brew/Library/Taps/acme/homebrew-tap"
cool_list '{"good": "1.0"}' '{"app": "1.0"}' '{}' >"$cool/today"
cp "$cool/today" "$cool/cache/api/internal/$cool_name"
cooldown on >/dev/null
cool_out="$(cooldown on)"
if [[ "$(<"$cool/home/.homebrew/brew.env")" == "HOMEBREW_NO_ANALYTICS=1"$'\n'"HOMEBREW_API_DOMAIN=file://$cool_data/api" ]] \
  && cmp -s "$cool/today" "$cool_data/api/internal/$cool_name" && plutil -lint -s "$cool/home/Library/LaunchAgents/local.brew-cooldown.plist" \
  && [[ "$(cool_tap)" == *"file://$cool_data/taps/acme-homebrew-tap.git"* && "$cool_out" == *"Nothing new comes before"* ]]; then
  pass "brew-cooldown on gives Homebrew its own list and each tap a mirror"
else
  fail "brew-cooldown on: $cool_out"
fi

cool_now=$(date +%s)
rm -f "$cool_data/lists/"*
cool_save() { gzip >"$cool_data/lists/$cool_name.$((cool_now - $1)).gz"; }
cool_list '{"good": "0.9"}' '{"app": "1.9"}' '{}' | cool_save $((10 * 86400))
cool_list '{"good": "1.0", "lower": "2.0", "gone": "1.0", "moved": "1.0", "stopped": "1.0", "later": "1.0", "mine": "1.0"}' \
  '{"app": "2.0"}' '{}' | cool_save $((8 * 86400))
cool_list '{"good": "1.1"}' '{"app": "2.0"}' '{}' | cool_save $((3 * 86400))
cool_list '{"good": "1.1", "lower": "1.9", "stopped": {"stable_version": "1.0", "disable_args": {":date": "2020-01-01"}},
  "later": {"stable_version": "1.0", "disable_args": {":date": "2999-01-01"}}}' '{"app": "1.9"}' '{"moved": "elsewhere"}' >"$cool/today"
cooldown sync >/dev/null
cool_out="$(cooldown sync)"
if [[ "$(cool_days)" == 8 && "$(find "$cool_data/lists" -type f | wc -l | tr -d ' ')" == 3 && -z "$cool_out" ]]; then
  pass "brew-cooldown shows Homebrew the newest list that is seven days old, and drops the ones before it"
else
  fail "brew-cooldown picked the list from $(cool_days) days ago: $cool_out"
fi
if [[ "$(tr '\n' ' ' <"$cool/pins")" == "mine lower gone stopped app " ]]; then
  pass "brew-cooldown pins what Homebrew has taken back since, and nothing that only moved or got newer"
else
  fail "brew-cooldown pinned: $(tr '\n' ' ' <"$cool/pins")"
fi

: >"$cool/calls"
cooldown now app >/dev/null
if [[ "$(grep -E '^(un)?pin|^upgrade' "$cool/calls" | tr '\n' ' ')" == "unpin --cask app upgrade app pin --cask app " && "$(cool_days)" == 8 ]]; then
  pass "brew-cooldown now upgrades one app, holds it there, and goes back to the older list"
else
  fail "brew-cooldown now: $(tr '\n' ' ' <"$cool/calls")"
fi

rm -f "$cool_data/lists/"*
cool_save $((7 * 86400 + 60)) <"$cool/today"
sed -i '' "s/^[0-9]*/$((cool_now - 7 * 86400 - 60))/" "$cool_data/pinned"
cooldown sync >/dev/null
if [[ "$(<"$cool/pins")" == mine ]]; then
  pass "brew-cooldown lets go of its pins when the older list has caught up, and keeps the user's own"
else
  fail "brew-cooldown still pins: $(tr '\n' ' ' <"$cool/pins")"
fi

cool_list '{"good": "1.2"}' '{}' '{}' >"$cool/today"
: >"$cool/unreadable"
rm -f "$cool_data/checked" "$cool_data/lists/"*
cool_list '{"good": "1.1"}' '{}' '{}' | cool_save $((7 * 86400 + 60))
cool_out="$(cooldown sync)"
if [[ "$(cool_days)" == 0 && "$cool_out" == *"could not read the older list"* ]]; then
  pass "brew-cooldown falls back to today's list, and says so, when Homebrew cannot read the older one"
else
  fail "brew-cooldown with an unreadable list: $cool_out"
fi

cooldown off >/dev/null
if [[ "$(find "$cool/home" -type f)" == "$cool/home/.homebrew/brew.env" && "$(<"$cool/home/.homebrew/brew.env")" == "HOMEBREW_NO_ANALYTICS=1" ]] \
  && [[ -z "$(cool_tap)" && "$(<"$cool/pins")" == mine && "$(cooldown status)" == Off ]]; then
  pass "brew-cooldown off leaves nothing behind"
else
  fail "brew-cooldown off left: $(find "$cool/home" -type f | tr '\n' ' ')"
fi

# With a wait on, `update` picks the version itself for cargo, .NET and Go tools.
wait_dir="$tmp_root/wait"
mkdir -p "$wait_dir/data"
print -r -- 7 >"$wait_dir/data/package-wait-days"
wait_run() { # evaluates $1 with the wait functions, and with registries, cargo, dotnet and go that answer from here
  (
    cd "$wait_dir" || exit 1
    GREEN="" NC="" BLUE="" RED="" DATA_DIR="$wait_dir/data"
    local name=""
    for name in _wait_days _is_newer _wait_pick _wait_crate_version _wait_dotnet_version _wait_go_version \
      _cargo_update_packages _dotnet_update_tools; do
      eval "$(extract_function "$repo_root/macsmith.sh" "$name")"
    done
    # shellcheck disable=SC2329  # stand-ins called by the extracted functions after eval
    _timeout() { shift; "$@"; }
    # shellcheck disable=SC2329
    _curl_safe() {
      local url="" day=86400
      for url; do [[ "$url" != https://* ]] || break; done
      ago() { date -u -r $(( $(date +%s) - $1 * day )) +%Y-%m-%dT%H:%M:%SZ; }
      case "$url" in
        */ri/pg/ripgrep) printf '{"vers": "%s", "yanked": %s, "pubtime": "%s"}\n' 9.0.0 false "$(ago 90)" 10.0.0 false "$(ago 20)" \
          10.1.0 true "$(ago 10)" 11.0.0-rc1 false "$(ago 9)" 11.0.0 false "$(ago 2)" ;;
        */ju/st/just) printf '{"vers": "1.0.0", "yanked": false, "pubtime": "%s"}\n' "$(ago 1)" ;;
        */tool/index.json) printf '{"items": [{"@id": "https://api.nuget.org/old"}, {"@id": "https://api.nuget.org/new"}]}' ;;
        */new) printf '{"items": [{"catalogEntry": {"version": "2.0.0", "published": "%s"}}, {"catalogEntry": {"version": "2.1.0", "published": "%s"}}]}' \
          "$(ago 30)" "$(ago 1)" ;;
        *) return 22 ;;
      esac
    }
    # shellcheck disable=SC2329
    cargo() {
      if [[ "$*" == "install --list" ]]; then
        printf '%s\n' "ripgrep v9.0.0:" "    rg" "just v0.9.0:" "    just" "lost v1.0.0:" "    lost"
      else
        print -r -- "cargo $*" >>"$wait_dir/calls"
      fi
    }
    # shellcheck disable=SC2329
    dotnet() {
      if [[ "$*" == "tool list --global" ]]; then
        print -l "Package Id   Version   Commands" "-------------------------------" "tool         1.0.0     tool"
      else
        print -r -- "dotnet $*" >>"$wait_dir/calls"
      fi
    }
    # shellcheck disable=SC2329
    go() {
      case "$*" in
        *example.org/none*) return 1 ;;
        *-versions*) print -r -- "example.org/m v1.0.0 v1.9.0 v1.10.0 v2.0.0-beta.1" ;;
        *@v1.10.0) print -r -- "v1.10.0 $(( $(date +%s) - 86400 ))" ;;
        *@v1.9.0) print -r -- "v1.9.0 $(( $(date +%s) - 20 * 86400 ))" ;;
        *) return 1 ;;
      esac
    }
    : >"$wait_dir/calls"
    eval "$1"
  )
}
wait_out="$(wait_run _cargo_update_packages)"
if [[ "$(<"$wait_dir/calls")" == "cargo install --version 10.0.0 --locked ripgrep" ]] \
  && [[ "$wait_out" == *"just stays at v0.9.0"* && "$wait_out" == *"Could not look up the versions of lost"* ]]; then
  pass "with a wait on, cargo gets the newest version that is old enough, not yanked and not a pre-release"
else
  fail "cargo update with a wait: $(<"$wait_dir/calls") / $wait_out"
fi
wait_run _dotnet_update_tools >/dev/null
if [[ "$(<"$wait_dir/calls")" == "dotnet tool update --global tool --version 2.0.0" ]]; then
  pass "with a wait on, a .NET tool gets the newest version that is old enough"
else
  fail "dotnet tool update with a wait: $(<"$wait_dir/calls")"
fi
if [[ "$(wait_run '_wait_go_version example.org/m 7')" == v1.9.0 && -z "$(wait_run '_wait_go_version example.org/m 60')" ]] \
  && ! wait_run '_wait_go_version example.org/none 7'; then
  pass "with a wait on, a Go tool gets the newest version whose commit is old enough"
else
  fail "Go version with a wait: $(wait_run '_wait_go_version example.org/m 7')"
fi
# uv's settings file cannot reach `uv tool` and uvx, so ~/.zshrc gives those two the wait, and nothing else.
mkdir -p "$wait_dir/bin" "$wait_dir/home/.local/share/macsmith"
cp "$wait_dir/data/package-wait-days" "$wait_dir/home/.local/share/macsmith/"
stand_in "$wait_dir/bin/uv" <<'SH'
echo "$1:${UV_EXCLUDE_NEWER:-}"
SH
cp "$wait_dir/bin/uv" "$wait_dir/bin/uvx"
awk '/^# PACKAGE WAIT/ { copy=1 } /^# Swiftly/ { copy=0 } copy' "$repo_root/zsh.sh" >"$wait_dir/uv.zsh"
uv_out="$(HOME="$wait_dir/home" PATH="$wait_dir/bin:/usr/bin:/bin" zsh -fc "source '$wait_dir/uv.zsh'; uvx a; uv tool; uv pip; UV_EXCLUDE_NEWER=false uvx b" | tr '\n' ' ')"
if [[ "$uv_out" == "a:7 days tool:7 days pip: b:false " ]]; then
  pass "zshrc passes the wait on to uvx and uv tool, and lets the user skip it"
else
  fail "uv with a wait: $uv_out"
fi

rm "$wait_dir/data/package-wait-days"
wait_run '_cargo_update_packages; _dotnet_update_tools' >/dev/null
if [[ "$(<"$wait_dir/calls")" == $'cargo install ripgrep\ncargo install just\ncargo install lost\ndotnet tool update --global --all' ]]; then
  pass "without a wait, cargo and .NET tools are updated as before"
else
  fail "updates without a wait: $(<"$wait_dir/calls")"
fi

# Homebrew would stay on brew-cooldown's last list for good if the program went away while the delay is on.
gone_home="$tmp_root/uninstall-cooldown"
mkdir -p "$gone_home/.local/bin"
stand_in "$gone_home/.local/bin/macsmith-harden" <<<'exit 0'
stand_in "$gone_home/.local/bin/brew-cooldown" <<'SH'
[ "$1" = status ] && echo "On, 7 days" || echo "$1" >>"$HOME/cooldown-calls"
exit "${COOLDOWN_RC:-0}"
SH
COOLDOWN_RC=1 HOME="$gone_home" NO_COLOR=1 bash "$repo_root/scripts/uninstall-macsmith.sh" --yes >/dev/null 2>&1
gone_rc=$?
gone_kept=no; [[ ! -x "$gone_home/.local/bin/brew-cooldown" ]] || gone_kept=yes
HOME="$gone_home" NO_COLOR=1 bash "$repo_root/scripts/uninstall-macsmith.sh" --yes >/dev/null 2>&1
if [[ $gone_rc -ne 0 && $gone_kept == yes && "$(<"$gone_home/cooldown-calls")" == $'off\noff' && -z "$(ls "$gone_home/.local/bin")" ]]; then
  pass "uninstall turns brew-cooldown off before removing it, and keeps it when that fails"
else
  fail "uninstall with brew-cooldown on (rc=$gone_rc kept=$gone_kept left=$(ls "$gone_home/.local/bin" | tr '\n' ' '))"
fi

# Kotlin 2.5 prints a deprecation warning for the `kotlin` launcher before the version, and verify showed that line.
kotlin_lines="$(
  eval "$(extract_function "$repo_root/macsmith.sh" _first_version_line)"
  print -rl -- "warning: the 'kotlin' executable is deprecated; use 'kotlinr' instead." "Kotlin version 2.5.0 (JRE 27.0.1.1)" | _first_version_line
  print -r -- "Kotlin version 2.1.0 (JRE 21.0.2)" | _first_version_line
)"
if [[ "$kotlin_lines" == $'Kotlin version 2.5.0 (JRE 27.0.1.1)\nKotlin version 2.1.0 (JRE 21.0.2)' &&
  "$(grep -c 'kotlin -version 2>&1 | _first_version_line' "$repo_root/macsmith.sh")" == 2 ]]; then
  pass "verify and versions read the Kotlin version from the first line that is not a warning"
else
  fail "Kotlin version line: $kotlin_lines"
fi

if [[ $failures -ne 0 ]]; then
  print -ru2 -- "$failures regression test(s) failed"
  exit 1
fi

print -r -- "All regression tests passed"
