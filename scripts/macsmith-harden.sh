#!/usr/bin/env bash
# macsmith harden: security choices for this Mac, each one off until you turn it on.
# Run as your normal user (NO sudo); only the proxy step asks for your password.
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: macsmith harden [command]

  (no command)     ask about each step that is not on yet
  status           show what is on; changes nothing
  on <step>...     turn steps on without asking
  off <step>...    take back what "on" wrote, and nothing else
  -h, --help       show this help

Steps:
  packages   npm, pnpm, bun, Deno, pip, uv, gem, Bundler, Cargo and NuGet wait seven days before they take a new
             version, and "update" does the same for tools installed with cargo, go and dotnet
  brew       Homebrew stays seven days behind (brew-cooldown --help)
  claude     Claude Code may not read private keys, cloud logins, .env files or password databases, and the commands
             it runs stay in its sandbox
  proxy      this Mac stops asking every network it joins for a proxy to send its traffic through
  airplay    other devices can no longer play to this Mac

Why wait: a hijacked release is usually found within days. Security fixes wait too: each settings file says how to skip
the wait once (in NuGet's, change the number), and Homebrew has "brew-cooldown now". The wait does not cover language
runtimes, MacPorts, Nix, Yarn, Conda, VS Code extensions, or versions a project has already locked.
USAGE
}

if [[ $EUID -eq 0 ]]; then
  echo "ERROR: run without sudo, as your normal user." >&2
  exit 1
fi

readonly STEPS="packages brew claude proxy airplay"
readonly DAYS=7
readonly DATA="$HOME/.local/share/macsmith"
readonly STATE="$DATA/harden"                 # what "on" wrote, so "off" takes back only that
readonly WAIT_FILE="$DATA/package-wait-days"  # read by `macsmith update` and ~/.zshrc
readonly COOLDOWN="$HOME/.local/bin/brew-cooldown"

env_true() {
  case "${1:-}" in
    1|[Tt][Rr][Uu][Ee]|[Yy][Ee][Ss]|[Oo][Nn]|[Ee][Nn][Aa][Bb][Ll][Ee]|[Ee][Nn][Aa][Bb][Ll][Ee][Dd]) return 0 ;;
    *) return 1 ;;
  esac
}

ask() {
  if env_true "${MACSMITH_YES:-}"; then echo "$1 [Auto: yes]"; return 0; fi
  if env_true "${NONINTERACTIVE:-}" || env_true "${CI:-}"; then echo "$1 [Auto: no (default)]"; return 1; fi
  local reply=""
  read -r -p "$1 [y/N]: " reply </dev/tty || return 1
  [[ "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]
}

# PACKAGES
# on | off | check: one setting in each package manager's own file. A setting that is already there is left as it is.
package_settings() {
  /usr/bin/python3 -I - "$1" "$STATE" <<'PY'
import os
import re
import shutil
import sys

mode, state = sys.argv[1:]
home = os.path.expanduser("~")
xdg = os.environ.get("XDG_CONFIG_HOME")
config = xdg or home + "/.config"
pnpm = xdg + "/pnpm" if xdg else home + "/Library/Preferences/pnpm"
pip = home + "/Library/Application Support/pip"
if not os.path.isdir(pip):
    pip = home + "/.config/pip"
cargo = home + "/.cargo/config"
if not os.path.exists(cargo):
    cargo += ".toml"

# file, comment sign, section, setting, how to take a newer version once
SETTINGS = [
    (home + "/.npmrc", ";", "", "min-release-age=7",
     "npm install <package> --min-release-age=0 (Deno reads this file too: --minimum-dependency-age=0)"),
    # pnpm 10 reads rc, pnpm 11 and newer config.yaml
    (pnpm + "/rc", ";", "", "minimum-release-age=10080", "pnpm add <package> --config.minimum-release-age=0"),
    (pnpm + "/config.yaml", "#", "", "minimumReleaseAge: 10080", "pnpm add <package> --config.minimum-release-age=0"),
    (home + "/.bunfig.toml", "#", "install", "minimumReleaseAge = 604800", "bun add <package> --minimum-release-age 0"),
    # under [pip] on purpose: at the top level uv writes it into every project's uv.lock
    (config + "/uv/uv.toml", "#", "pip", 'exclude-newer = "7 days"', "uv pip install <package> --exclude-newer false"),
    (pip + "/pip.conf", "#", "global", "uploaded-prior-to = P7D",
     "pip install <package> --uploaded-prior-to P0D (pip 26.0 stops with an error on this line; "
     "PIP_CONFIG_FILE=/dev/null pip install -U pip gets a newer one)"),
    (cargo, "#", "registry", 'global-min-publish-age = "7 days"',
     'CARGO_REGISTRY_GLOBAL_MIN_PUBLISH_AGE="0 days" cargo update'),
    (home + "/.bundle/config", "#", "", 'BUNDLE_COOLDOWN: "7"', "bundle install --cooldown 0 (gem reads this file too)"),
    (home + "/.nuget/NuGet/NuGet.Config", "xml", "", 'minPublishAgeHours="168"', ""),
]
NUGET = """<?xml version="1.0" encoding="utf-8"?>
<configuration>
  <packageSources>
    <add key="nuget.org" value="https://api.nuget.org/v3/index.json" protocolVersion="3" />
  </packageSources>
</configuration>
"""
MARK = "macsmith harden: "


def header(line):
    found = re.match(r"\s*\[\[?\s*([^\[\]]+?)\s*\]\]?\s*([#;].*)?$", line)
    return found and found.group(1).strip("\"'")


def sections(lines):
    here = ""
    for line in lines:
        here = header(line) or here
        yield here


def find(lines, section, setting):
    key = re.match(r"[\w-]+", setting).group()
    for number, (line, here) in enumerate(zip(lines, sections(lines))):
        if here == section and re.match(r"\s*%s\s*[=:]" % re.escape(key), line):
            return number


def nuget_source(text):
    return re.search(r'<add\s+key="nuget\.org"[^>]*?(?=\s*/?>)', text)


def current(text, sign, section, setting):
    "The setting as the file has it now, or None."
    if sign == "xml":
        found = re.search(r'minPublishAgeHours="[^"]*"', (nuget_source(text) or [""])[0])
        return found and found.group()
    lines = text.splitlines()
    number = find(lines, section, setting)
    return None if number is None else lines[number].strip()


def add(text, sign, section, setting, skip):
    if sign == "xml":
        text = text or NUGET
        source = nuget_source(text)
        return source and text[:source.end()] + " " + setting + text[source.end():]
    if section and re.search(r"(?m)^\s*%s\s*[.=]" % section, text):
        return None  # written as `section.key` or `section = {…}`: a [section] beside it would break the file
    lines = text.splitlines()
    new = ["%s %sa new version waits seven days. To skip that once: %s" % (sign, MARK, skip), setting]
    if not section:
        at = 1 if lines[:1] == ["---"] else 0
    elif section in sections(lines):
        at = list(sections(lines)).index(section) + 1
    else:
        new[:0] = [""] * bool(lines) + ["[%s]" % section]
        at = len(lines)
    lines[at:at] = new
    return "\n".join(lines) + "\n"


def remove(text, sign, section, setting):
    if sign == "xml":
        return text.replace(" " + setting, "", 1)
    lines = text.splitlines()
    last = find(lines, section, setting)
    first = last - (last > 0 and MARK in lines[last - 1])
    del lines[first:last + 1]
    # Take the section's header too when nothing else is in it.
    rest = [line for line in lines[first:] if line.strip()][:1]
    if section and header(lines[first - 1]) == section and (not rest or header(rest[0])):
        del lines[first - 1]
        if first > 1 and not lines[first - 2].strip():
            del lines[first - 2]
    text = "\n".join(lines)
    return "" if text.strip() in ("", "---") else text + "\n"


def write(path, text):
    path = os.path.realpath(path)  # a dotfiles repo may link here
    new = path + ".macsmith"
    os.makedirs(os.path.dirname(path), exist_ok=True)
    if os.path.exists(path):
        before = os.path.join(state, "before")
        os.makedirs(before, mode=0o700, exist_ok=True)
        shutil.copy2(path, os.path.join(before, path.strip("/").replace("/", "_")))
        if not text:
            os.remove(path)
            return
    with open(os.open(new, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w", encoding="utf-8", errors="surrogateescape") as file:
        file.write(text)
    if os.path.exists(path):
        shutil.copymode(path, new)
    else:
        os.chmod(new, 0o644)
    os.replace(new, path)


record = os.path.join(state, "packages")
ours = open(record).read().splitlines() if os.path.exists(record) else []
missing = []
for path, sign, section, setting, skip in SETTINGS:
    text = open(path, encoding="utf-8", errors="surrogateescape").read() if os.path.exists(path) else ""
    now = current(text, sign, section, setting)
    short = path.replace(home, "~", 1)
    if mode == "check":
        missing += [short] * (now is None)
    elif mode == "on":
        if now is not None:
            print("  kept   %s: %s" % (short, now))
            continue
        new = add(text, sign, section, setting, skip)
        if new is None:
            print("  SKIPPED %s: could not add it safely. By hand: %s%s" % (short, section and "[%s] " % section, setting))
            continue
        write(path, new)
        ours.append(path)
        print("  wrote  %s: %s" % (short, setting))
    elif path in ours:
        if now == setting:
            write(path, remove(text, sign, section, setting))
            print("  took it out of %s" % short)
        elif now is not None:
            print("  kept   %s: %s (changed since)" % (short, now))
if mode == "check":
    print(" ".join(missing))
elif mode == "on":
    os.makedirs(state, mode=0o700, exist_ok=True)
    with open(record, "w") as file:
        file.write("".join(name + "\n" for name in ours))
elif os.path.exists(record):
    os.remove(record)
PY
}

on_packages() {
  mkdir -p "$DATA"
  package_settings on
  echo "$DAYS" >"$WAIT_FILE"
  echo "  uv tool and uvx follow in new terminals, \"update\" from now on."
}
off_packages() {
  rm -f "$WAIT_FILE"
  package_settings off
}
is_on_packages() { [[ -f "$WAIT_FILE" ]]; }

# BREW
on_brew() { "$COOLDOWN" on; }
off_brew() { "$COOLDOWN" off; }
is_on_brew() { [[ -x "$COOLDOWN" && "$("$COOLDOWN" status 2>/dev/null)" == On* ]]; }

# CLAUDE
# on | off | check: read rules and the sandbox in Claude Code's user settings.
claude_settings() {
  local key rules=()
  # Private keys under other names than id_*.
  for key in "$HOME"/.ssh/*; do
    [[ -f "$key" && "${key##*/}" != id_* && "${key##*/}" =~ ^[A-Za-z0-9._-]+$ ]] || continue
    [[ "$(head -c 60 "$key" 2>/dev/null | tr -d '\0')" != *"PRIVATE KEY-----"* ]] || rules+=("Read(~/.ssh/${key##*/})")
  done
  /usr/bin/python3 -I - "$1" "$STATE" ${rules[@]+"${rules[@]}"} <<'PY'
import json
import os
import shutil
import sys

mode, state, *rules = sys.argv[1:]
RULES = ["Read(~/%s)" % secret for secret in (
    ".ssh/id_*", ".aws/**", ".azure/**", ".config/gcloud/**", ".gnupg/**", ".kube/**", ".docker/config.json", ".netrc",
    ".git-credentials", "**/.env", "**/.env.local", "**/.env.production", "**/*.kdbx")] + rules
SANDBOX = {
    "enabled": True,
    # These need the whole machine; they still go through the usual approval.
    "excludedCommands": ["ssh *", "scp *", "rsync *", "brew *", "docker *"],
    "network": {"allowedDomains": [
        "github.com", "*.github.com", "*.githubusercontent.com", "ghcr.io", "registry.npmjs.org", "jsr.io", "pypi.org",
        "files.pythonhosted.org", "crates.io", "*.crates.io", "*.golang.org", "rubygems.org", "*.rubygems.org",
        "api.nuget.org", "formulae.brew.sh"]},
    # Without it gh and other programs written in Go cannot check certificates in the sandbox.
    "enableWeakerNetworkIsolation": True,
    "filesystem": {"allowWrite": [
        "~/.npm", "~/.cache", "~/.bun/install", "~/.cargo/registry", "~/.nuget", "~/.local/share/NuGet", "~/go/pkg",
        "~/Library/pnpm", "~/Library/Caches/go-build", "~/Library/Caches/pip", "~/Library/Caches/pnpm"]},
}
path = os.path.realpath(os.path.expanduser("~/.claude/settings.json"))
record = os.path.join(state, "claude.json")
try:
    settings = json.load(open(path, encoding="utf-8")) if os.path.exists(path) else {}
    deny = settings.setdefault("permissions", {}).setdefault("deny", [])
except (ValueError, AttributeError) as error:
    sys.exit("  ~/.claude/settings.json could not be read, so nothing was changed: %s" % error)
ours = json.load(open(record)) if os.path.exists(record) else {"deny": [], "sandbox": False}

if mode == "check":
    sys.exit(not (set(RULES) <= set(deny) and settings.get("sandbox", {}).get("enabled")))
if mode == "on":
    new = [rule for rule in RULES if rule not in deny]
    deny += new
    ours["deny"] += new
    print("  added %d read rules (%d were there)" % (len(new), len(RULES) - len(new)))
    if "sandbox" in settings:
        print("  kept the sandbox settings that were there")
    else:
        settings["sandbox"] = SANDBOX
        ours["sandbox"] = True
        print("  turned the sandbox on; /sandbox in Claude Code changes it")
else:
    deny[:] = [rule for rule in deny if rule not in ours["deny"]]
    if ours["sandbox"] and settings.get("sandbox") == SANDBOX:
        del settings["sandbox"]
    elif ours["sandbox"] and "sandbox" in settings:
        print("  kept the sandbox settings: they have changed since. /sandbox in Claude Code turns it off")
    print("  took %d read rules out" % len(ours["deny"]))
if not deny:
    del settings["permissions"]["deny"]
if not settings["permissions"]:
    del settings["permissions"]

os.makedirs(os.path.join(state, "before"), mode=0o700, exist_ok=True)
if os.path.exists(path):
    shutil.copy2(path, os.path.join(state, "before", "claude-settings.json"))
with open(os.open(path + ".macsmith", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w", encoding="utf-8") as file:
    json.dump(settings, file, indent=2, ensure_ascii=False)
    file.write("\n")
if os.path.exists(path):
    shutil.copymode(path, path + ".macsmith")
os.replace(path + ".macsmith", path)
if mode == "on":
    with open(record, "w") as file:
        json.dump(ours, file)
elif os.path.exists(record):
    os.remove(record)
PY
}

has_claude() { [[ -d "$HOME/.claude" ]]; }
on_claude() {
  if has_claude; then claude_settings on; else echo "  Claude Code is not set up here; nothing to do."; fi
}
off_claude() {
  if has_claude; then claude_settings off; fi
}
is_on_claude() { has_claude && claude_settings check 2>/dev/null; }

# PROXY
proxy_services() { # network services that look for a proxy by themselves
  local service
  networksetup -listallnetworkservices | sed '1d; s/^\*//' | while IFS= read -r service; do
    if [[ "$(networksetup -getproxyautodiscovery "$service" 2>/dev/null)" == *": On"* ]]; then echo "$service"; fi
  done
}
on_proxy() {
  local service
  mkdir -p "$STATE"
  while IFS= read -r service; do
    [[ -n "$service" ]] || continue
    sudo networksetup -setproxyautodiscovery "$service" off </dev/null
    echo "$service" >>"$STATE/proxy"
    echo "  off for $service"
  done <<<"$(proxy_services)"
}
off_proxy() {
  local service
  [[ -f "$STATE/proxy" ]] || return 0
  while IFS= read -r service; do
    sudo networksetup -setproxyautodiscovery "$service" on </dev/null
    echo "  on again for $service"
  done <"$STATE/proxy"
  rm -f "$STATE/proxy"
}
is_on_proxy() { [[ -z "$(proxy_services)" ]]; }

# AIRPLAY
# The receiver listens on port 7000: Control Center up to macOS 26, a program of its own after that.
airplay_listens() { lsof -a -nP -iTCP:7000 -sTCP:LISTEN -c ControlCe -c AirPlay >/dev/null 2>&1; }
airplay_reload() {
  notifyutil -p com.apple.airplay.receiver.prefs >/dev/null
  sleep "${MACSMITH_AIRPLAY_WAIT:-3}"
}
on_airplay() {
  # Not documented by Apple (found on macOS 27.3), so look whether it worked.
  defaults write com.apple.airplay.security ReceiverDisabled -bool true
  airplay_reload
  if airplay_listens; then
    defaults delete com.apple.airplay.security ReceiverDisabled
    echo "  This macOS does not follow the setting. Turn off AirPlay Receiver in System Settings instead."
    return 1
  fi
  echo "  The receiver is off."
}
off_airplay() {
  defaults delete com.apple.airplay.security ReceiverDisabled 2>/dev/null || return 0
  airplay_reload
  echo "  The receiver follows System Settings again."
}
is_on_airplay() { ! airplay_listens; }

# STATUS
about() { # what is true when the step is on
  case "$1" in
    packages) echo "package managers wait $DAYS days before they take a new version" ;;
    brew)     echo "Homebrew stays $DAYS days behind" ;;
    claude)   echo "Claude Code may not read keys and logins, and its commands run in a sandbox" ;;
    proxy)    echo "networks are not asked for a proxy" ;;
    airplay)  echo "other devices cannot play to this Mac" ;;
  esac
}
show_status() {
  local step mark missing
  for step in $STEPS; do
    mark=" "
    ! "is_on_$step" || mark="x"
    printf '  [%s] %-9s %s\n' "$mark" "$step" "$(about "$step")"
  done
  if is_on_packages; then
    missing=$(package_settings check)
    [[ -z "$missing" ]] || echo "  Not in $missing any more: macsmith harden on packages"
  fi
  [[ -d /Applications/LuLu.app && -d /Library/Objective-See/BlockBlock ]] ||
    echo "  LuLu (asks before a program goes online) and BlockBlock (tells when something installs itself): sys-install, profile \"security\""
  if command -v gh >/dev/null 2>&1 && gh auth status 2>/dev/null | grep delete_repo >/dev/null; then
    echo "  gh may delete your repositories: gh auth refresh -h github.com --remove-scopes delete_repo"
  fi
}

cmd="${1:-ask}"
shift || true
case "$cmd" in
  ask)
    failed=0
    for step in $STEPS; do
      if "is_on_$step" || { [[ "$step" == claude ]] && ! has_claude; }; then continue; fi
      if ask "$step: $(about "$step"). Turn it on?"; then "on_$step" || failed=1; fi
    done
    echo ""
    show_status
    exit "$failed"
    ;;
  status) show_status ;;
  on|off)
    (($# > 0)) || { usage >&2; exit 2; }
    for step in "$@"; do
      [[ " $STEPS " == *" $step "* ]] || { echo "Unknown step: $step (one of: $STEPS)" >&2; exit 2; }
    done
    failed=0
    for step in "$@"; do
      echo "$step"
      "${cmd}_$step" || failed=1
    done
    exit "$failed"
    ;;
  -h|--help|help) usage ;;
  *) usage >&2; exit 2 ;;
esac
