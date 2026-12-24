#!/usr/bin/env bash
# brew-cooldown: keep Homebrew seven days behind, so a hijacked release has usually been caught before it gets here.
#
# Homebrew reads its signed package list from a local folder (HOMEBREW_API_DOMAIN in brew.env) instead of
# formulae.brew.sh. launchd runs `sync`, which saves a new list once a day and puts the newest one we have had for seven
# days in that folder. Third-party taps are git repos, so each gets a local mirror that is seven days behind.
# Age counts from when this Mac first saw a version, so a backdated commit does not get through early.
# A version that Homebrew has taken back since is still in the older list, so `sync` pins the packages it applies to.
# Not covered: Homebrew's own program, and apps that update themselves.
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: brew-cooldown <command>

  status             which package list Homebrew sees, and how old it is
  now <package>...   upgrade to today's version at once, for an urgent security fix
  sync               fetch a new list and move along (launchd does this)
  on | off           start or stop the delay
  -h, --help         show this help
USAGE
}
case "${1:-status}" in
  sync|on|off|status) ;;
  now) (($# > 1)) || { usage >&2; exit 2; } ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac
die() { echo "brew-cooldown: $*" >&2; exit 1; }

# launchd starts this without Homebrew on PATH.
for brew in "$(command -v brew || true)" /opt/homebrew/bin/brew /usr/local/bin/brew; do
  [[ ! -x "$brew" ]] || break
done
[[ -x "$brew" ]] || die "Homebrew is not installed"

days=7
base="$HOME/.local/share/brew-cooldown"
env_file="${XDG_CONFIG_HOME:+$XDG_CONFIG_HOME/homebrew}"
env_file="${env_file:-$HOME/.homebrew}/brew.env"
env_line="HOMEBREW_API_DOMAIN=file://$base/api"
label=local.brew-cooldown
agent="$HOME/Library/LaunchAgents/$label.plist"
taps="$("$brew" --repository)/Library/Taps"
now=$(date +%s)
cutoff=$((now - days * 86400))
fresh=$((now - 20 * 3600)) # do not download again if we have something newer than this
export GIT_TERMINAL_PROMPT=0

say() { date "+%F %R $*"; }
warn() {
  say "$*" >&2
  osascript -e "display notification \"$*\" with title \"brew-cooldown\"" >/dev/null 2>&1 || true
}
day() { date -r "$1" '+%F %R'; }
saved() { find "$base/lists" -name "$name.*.gz" | sed 's/.*\.\([0-9]*\)\.gz$/\1/' | sort; }
seen() { git -C "$1" for-each-ref --format='%(refname:lstrip=2)' refs/seen; }
# From times on stdin, oldest first: the newest that is at least seven days old, otherwise the oldest we have.
pick() { awk -v c="$cutoff" 'NR == 1 || $1 <= c { p = $1 } END { print p }'; }
newest() { tail -n 1; }

download() {
  local t="$base/lists/tmp.$$"
  curl -fsS --compressed --retry 3 -m 120 -o "$t" "https://formulae.brew.sh/api/internal/$name" || { rm -f "$t"; return 1; }
  gzip -c "$t" >"$t.gz"
  mv "$t.gz" "$base/lists/$name.$now.gz"
  rm -f "$t"
}

# Put the list from time $1 in the folder Homebrew reads. Homebrew must accept its signature and format first.
publish() {
  local t rc=0
  t=$(mktemp -d "$base/tmp.XXXXXX")
  mkdir -p "$t/api/internal"
  gunzip -c "$base/lists/$name.$1.gz" >"$t/api/internal/$name" 2>/dev/null || true
  # Homebrew silently replaces a list it cannot read with today's, so also check that ours is still there afterwards.
  if HOMEBREW_CACHE="$t" HOMEBREW_NO_AUTO_UPDATE=1 "$brew" info --json=v2 jq >/dev/null 2>&1 &&
    gunzip -c "$base/lists/$name.$1.gz" 2>/dev/null | cmp -s - "$t/api/internal/$name"; then
    mv "$t/api/internal/$name" "$base/api/internal/$name"
    echo "$1" >"$base/live"
  else
    rc=1
  fi
  rm -rf "$t"
  return $rc
}

sync_list() {
  local t want last first=0
  # A new macOS version has a list with a new name; the old name's lists are of no use then.
  find "$base/lists" "$base/api/internal" -name 'packages.*' ! -name "$name*" -delete
  if [[ -z "$(saved)" ]]; then # start from what is installed now
    gzip -c "$cached" >"$base/lists/$name.$((now - 1)).gz"
    first=1
  fi
  last=$(saved | newest)
  if ((first || last < fresh)); then
    download || { ((last > now - 3 * 86400)) || warn "No new Homebrew list since $(day "$last")"; }
  fi
  want=$(saved | pick)
  # Check again when Homebrew itself has been updated: a new version must still be able to read the older list.
  if [[ "$(cat "$base/live" "$base/checked" 2>/dev/null)" != "$want"$'\n'"$("$brew" --version)" || ! -f "$base/api/internal/$name" ]]; then
    publish "$want" || { publish "$(saved | newest)" && warn "Homebrew could not read the older list, so it uses today's"; }
    "$brew" --version >"$base/checked"
    say "Homebrew now sees the list from $(day "$(cat "$base/live")")"
  fi
  for t in $(saved); do ((t >= want)) || rm -f "$base/lists/$name.$t.gz"; done
}

# Prints "kind name version" for each installed package whose version in the older list ($1) is no longer good in the
# newest ($2): the package is gone or disabled there, or is back on a lower version.
taken_back() {
  { "$brew" list --formula | sed 's/^/formula /'; "$brew" list --cask | sed 's/^/cask /'; } |
    /usr/bin/python3 -I -c '
import datetime, gzip, json, re, sys
old, new = (json.loads(json.loads(gzip.open(p).read())["payload"]) for p in sys.argv[1:])
today = datetime.date.today().isoformat()
def number(version):
    return [int(n) for n in re.findall("[0-9]+", version)]
for line in sys.stdin:
    kind, name = line.split()
    group, field = ("formulae", "stable_version") if kind == "formula" else ("casks", "version")
    was, now = old[group].get(name), new[group].get(name)
    if not was:
        continue
    if not now:
        bad = not any(name in new[kind + moved] for moved in ("_renames", "_tap_migrations"))
    elif "disable_args" not in was and now.get("disable_args", {}).get(":date", "9") <= today:
        bad = True
    else:
        bad = number(now[field]) < number(was[field])
    if bad:
        print(kind, name, was[field])
' "$base/lists/$name.$1.gz" "$base/lists/$name.$2.gz"
}

hold_taken_back() {
  local live t kind app version
  live=$(cat "$base/live")
  t=$(saved | newest)
  [[ "$t" != "$live" ]] || return 0
  taken_back "$live" "$t" | while read -r kind app version; do
    # Leave a pin of the user's own alone: ours are taken off again.
    ! "$brew" list --pinned "--$kind" </dev/null | grep -x "$app" >/dev/null || continue
    "$brew" pin "--$kind" "$app" </dev/null >/dev/null || continue
    echo "$t $kind $app" >>"$base/pinned"
    warn "Homebrew has taken back $app $version. It is pinned until the older list has caught up."
  done
}

# Take off our own pins that are no newer than $1, and those of the packages named after it. An app fetched with `now` has
# one too, or Homebrew would "upgrade" it back to the older version in the list.
unpin_until() {
  [[ -s "$base/pinned" ]] || return 0
  local until=$1 t kind app
  shift
  while read -r t kind app; do
    if ((t <= until)) || [[ " $* " == *" $app "* ]]; then
      "$brew" unpin "--$kind" "$app" </dev/null >&2 || true
    else
      echo "$t $kind $app"
    fi
  done <"$base/pinned" >"$base/pinned.new"
  mv "$base/pinned.new" "$base/pinned"
}

each_tap() { # calls $1 with: tap folder, mirror, upstream address
  local tap
  for tap in "$taps"/*/*; do
    [[ -d "$tap/.git" && "$tap" != "$taps"/homebrew/* ]] || continue
    "$1" "$tap" "$base/taps/$(basename "${tap%/*}")-${tap##*/}.git" "$(git -C "$tap" config remote.origin.url)"
  done
}

sync_tap() {
  local tap=$1 mirror=$2 url=$3 t want first=0
  if [[ ! -d "$mirror" ]]; then # start from what is installed now
    git clone -q --bare "$tap" "$mirror"
    git -C "$mirror" update-ref "refs/seen/$((now - 1))" HEAD
    first=1
  fi
  t=$(seen "$mirror" | newest)
  if ((first || t < fresh)); then
    git -C "$mirror" fetch -q --no-tags "$url" "+HEAD:refs/seen/$now" || { ((t > now - 3 * 86400)) || warn "Cannot fetch $url"; }
  fi
  want=$(seen "$mirror" | pick)
  git -C "$mirror" update-ref "refs/heads/$(git -C "$tap" symbolic-ref --short HEAD)" "refs/seen/$want"
  for t in $(seen "$mirror"); do ((t >= want)) || git -C "$mirror" update-ref -d "refs/seen/$t"; done
  git -C "$tap" config "url.file://$mirror.insteadOf" "$url"
}

open_tap() { git -C "$1" config --unset-all "url.file://$2.insteadOf" || true; }
show_tap() { echo "Tap ${2##*/}: from $(day "$(seen "$2" | pick)")"; }

# The tap a package comes from.
tap_of() {
  local info
  info=$("$brew" info --json=v2 "$1")
  plutil -extract formulae.0.tap raw -o - - <<<"$info" 2>/dev/null || plutil -extract casks.0.tap raw -o - - <<<"$info"
}

sync() {
  sync_list
  each_tap sync_tap
  unpin_until "$(cat "$base/live")"
  hold_taken_back
}

is_on() { grep -qxF "$env_line" "$env_file" 2>/dev/null; }

# packages.<cpu>_<macos>.jws.json: the name follows the macOS version, so take the newest from Homebrew's own cache.
find_list() {
  cached=$(find "$("$brew" --cache)/api/internal" -name 'packages.*.jws.json' -exec ls -t {} + 2>/dev/null | head -n 1 || true)
  [[ -n "$cached" ]] || die "Homebrew has no package list in its cache. Run 'brew update' once, then try again."
  name=${cached##*/}
}

cmd=${1:-status}
shift || true
case "$cmd" in
  sync|now|on)
    find_list
    mkdir -p "$base/lists" "$base/taps" "$base/api/internal"
    ;;
esac
case "$cmd" in
  sync) sync ;;

  now)
    is_on || die "the delay is off; use brew upgrade"
    trap 'sync; "$brew" update --quiet' EXIT # back to the older list, whatever happens below
    download
    publish "$now"
    for p in "$@"; do
      tap=$(tap_of "$p")
      dir="$taps/${tap%/*}/homebrew-${tap#*/}"
      [[ "$tap" == homebrew/* || ! -d "$dir" ]] || open_tap "$dir" "$base/taps/${tap%/*}-homebrew-${tap#*/}.git"
    done
    "$brew" update --quiet
    unpin_until 0 "$@"
    "$brew" upgrade "$@"
    for p in "$@"; do
      if "$brew" list --cask "$p" >/dev/null 2>&1; then "$brew" pin --cask "$p" && echo "$now cask $p" >>"$base/pinned"; fi
    done
    ;;

  on)
    sync
    mkdir -p "${env_file%/*}" "${agent%/*}"
    is_on || echo "$env_line" >>"$env_file"
    cat >"$agent" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key><array><string>$HOME/.local/bin/brew-cooldown</string><string>sync</string></array>
  <key>RunAtLoad</key><true/>
  <key>StartInterval</key><integer>14400</integer>
  <key>ProcessType</key><string>Background</string>
  <key>StandardOutPath</key><string>$base/log</string>
  <key>StandardErrorPath</key><string>$base/log</string>
</dict></plist>
PLIST
    launchctl bootout "gui/$UID/$label" 2>/dev/null || true
    launchctl bootstrap "gui/$UID" "$agent"
    echo "On. Homebrew stays $days days behind."
    first=$(cat "$base/live")
    ((first <= cutoff)) || echo "Nothing new comes before $(date -r $((first + days * 86400)) +%F)."
    ;;

  off)
    launchctl bootout "gui/$UID/$label" 2>/dev/null || true
    rm -f "$agent"
    if is_on; then
      grep -vxF "$env_line" "$env_file" >"$env_file.new" || true
      mv "$env_file.new" "$env_file"
      [[ -s "$env_file" ]] || rm -f "$env_file"
    fi
    each_tap open_tap
    unpin_until "$now"
    rm -rf "$base"
    echo "Off. Homebrew uses today's versions after the next brew update."
    ;;

  status)
    if ! is_on; then
      echo "Off"
      exit 0
    fi
    echo "On, $days days"
    [[ -f "$base/live" ]] || exit 0
    live=$(cat "$base/live")
    echo "Homebrew sees the list from $(day "$live") ($(((now - live) / 86400)) days old)"
    find_list
    echo "Newest saved list: $(day "$(saved | newest)"), $(saved | wc -l | tr -d ' ') saved"
    each_tap show_tap
    [[ ! -s "$base/pinned" ]] || sed 's/^[0-9]* [a-z]* /Pinned until the list has caught up: /' "$base/pinned"
    ;;
esac
