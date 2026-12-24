# macsmith

```text
                                                        \ \ \
                                                         \ \ \
                                    _ _   _              _\_\_\___
 _ __ ___   __ _  ___ ___ _ __ ___ (_) |_| |__          |         |
| '_ ` _ \ / _` |/ __/ __| '_ ` _ \| | __| '_ \         |         |
| | | | | | (_| | (__\__ \ | | | | | | |_| | | |      **|_________|
|_| |_| |_|\__,_|\___|___/_| |_| |_|_|\__|_| |_| * * **
                                                * **  *
                 ⚒  forge your Mac  ⚒          * *
```

**Forge a fresh Mac into a complete dev box — and keep it sharp.**

One command installs Homebrew, Starship, language toolchains, and optional sysadmin profiles, while `update` keeps everything current.

[![macOS Test](https://github.com/26zl/macsmith/actions/workflows/macos-test.yml/badge.svg)](https://github.com/26zl/macsmith/actions/workflows/macos-test.yml)
[![Checks](https://github.com/26zl/macsmith/actions/workflows/checks.yml/badge.svg)](https://github.com/26zl/macsmith/actions/workflows/checks.yml)
[![Security Scan](https://github.com/26zl/macsmith/actions/workflows/security.yml/badge.svg)](https://github.com/26zl/macsmith/actions/workflows/security.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)

![Terminal preview](background/image.png)

---

## Install

Recommended — pin to a release. Grab the newest tag from
[Releases](https://github.com/26zl/macsmith/releases/latest) and set it once:

```bash
MACSMITH_REF=<TAG>   # copy the latest immutable tag from Releases
curl -fsSL "https://raw.githubusercontent.com/26zl/macsmith/${MACSMITH_REF}/bootstrap.sh" \
  | MACSMITH_REF="$MACSMITH_REF" zsh
```

**Just want to try it?** One line, no tag to pick (tracks the latest `main`):

```bash
curl -fsSL https://raw.githubusercontent.com/26zl/macsmith/main/bootstrap.sh | zsh
```

Prefer to read before you run? Clone and review (every optional step is a y/n prompt):

```bash
git clone https://github.com/26zl/macsmith.git
cd macsmith
./install.sh
./dev-tools.sh    # optional language toolchains
```

Pick newer tags from [Releases](https://github.com/26zl/macsmith/releases).

## Safety model

- macOS-only: scripts abort on non-Darwin systems.
- Conservative automation: `NONINTERACTIVE=1` accepts each prompt's default; use `MACSMITH_YES=1` only when you explicitly want "yes" to every prompt.
- Existing shell files are backed up before replacement, and managed writes use temp-file + rename where corruption would hurt.
- The Homebrew, nvm, rustup and Nix installers and the MacPorts source are pinned to a fixed commit or version and checked against a SHA-256, and the swiftly package must carry Swift's Developer ID signature; self-upgrade also verifies GitHub build provenance.
- The Claude Code, Ollama and OpenCode installers are not pinned: they are the vendors' current scripts, fetched over HTTPS. `update` re-runs Ollama's script unless Homebrew manages Ollama or it is already current.
- Project files are not edited by `update`; it maintains global tools only and moves package-manager work to a private safe directory when launched inside a project.
- Nix/APFS removal is guarded: the APFS volume delete always requires typing `yes`, even with `--yes`.
- `doctor` and `verify` are read-only diagnostics.
- Python stays tidy: pipx tool venvs live on Homebrew's own Python (never the pyenv interpreter `update` rotates), `update` can clear orphaned `python@3.x` dependencies with `brew autoremove` (opt in via `MACSMITH_CLEAN_BREW=1`), repairs pipx venvs whose interpreter disappeared or whose shared-pip link went stale after a Python upgrade, and `doctor` flags `pip --user` packages that landed in Apple's system Python.

## Daily use

```text
update [target]    # upgrade everything (default) or a single target: brew/macports/node/python/ruby/rust/swift/go/dotnet/nix/mas (try: update help)
verify             # health-check every installed tool
versions           # print versions on one screen
doctor             # diagnose common setup issues (read-only)
upgrade            # pull the latest release (SHA-256 + GitHub provenance verified; rewrites ~/.zshrc after a backup, keeping # USER CUSTOMIZATIONS)
sys-install        # re-run install.sh (add/remove sysadmin profiles, apply shell-config/~/.zshrc updates)
dev-tools          # re-run dev-tools.sh (add/remove language toolchains)
uninstall-profile  # brew-uninstall a sysadmin profile's packages (power-user/crypto/netsec/security/devops/databases)
harden             # security choices, all off until you turn them on (see Security choices)
brew-cooldown      # Homebrew's part of them: status, now <package>, on, off
setup-github       # log in to GitHub (gh) and derive your global git identity from the account
uninstall-nix      # bundled macOS Nix uninstaller (--dry-run / --yes)
uninstall-macsmith # remove macsmith itself (keeps Homebrew, language tools, your customizations)
reload             # reload ~/.zprofile and ~/.zshrc after editing either
```

## What you get

Everything optional is behind a y/n prompt with a sensible default (press Enter to accept). Defaults shown in brackets.

**Installed automatically** (core shell foundation):

- Xcode Command Line Tools, Homebrew, Starship prompt, zsh-syntax-highlighting, zsh-autosuggestions (both via Homebrew, no Oh My Zsh), FZF
- The `macsmith` maintenance binary at `~/.local/bin/macsmith`
- A managed `~/.zshrc` (your existing one is backed up with a timestamp)

**Asked per tool during `./install.sh`**:

- macOS package sources: `mas` **[N]**, `MacPorts` **[N]**, `Nix` **[N]**
- Sysadmin profiles: power-user CLI **[Y]** (btop, ripgrep, bat, gh, lazygit, tmux, neovim, ghostty, …), crypto/secrets **[Y]** (age, sops, gnupg, pinentry-mac), netsec **[N]** (nmap, masscan, iperf3, Wireshark), security **[N]** (LuLu, BlockBlock), devops/SRE **[N]** (orbstack with its docker/kubectl, Terraform via HashiCorp tap, ansible, awscli, powershell, …), databases **[N]** (mysql, postgresql)

**Asked per tool during `./dev-tools.sh`**:

- Languages **[Y]**: Python (pyenv + pipx + uv), Node (nvm + pnpm + bun), Ruby (chruby + ruby-install), Rust (rustup), Go
- Languages **[N]**: Swift (swiftly), Java (openjdk), .NET SDK, Conda/Miniforge, deno
- AI tools **[Y]**: Claude Code, Ollama, OpenCode (via official installers), llm (via Homebrew)
- JVM extras batch **[N]**: Kotlin, Scala, Clojure, Gradle, Maven, Groovy

**Maintenance**: `update` keeps every formula, cask, and language runtime current and removes runtime releases that a newer install of the same line superseded (see `MACSMITH_CLEAN_*` under [Options](#options)); `verify` shows gaps. Project-local files (`package.json`, `go.mod`, `.swift-version`, …) are never touched.

## Security choices

`harden` asks about five things, and all of them are off until you say yes. `harden on <step>` turns one on without asking, `harden off <step>` takes back what `on` wrote and nothing else, and `harden status` shows what is on.

| Step | What it does |
| --- | --- |
| `packages` | npm, pnpm, bun, Deno, pip, uv, gem, Bundler, Cargo and NuGet wait seven days before they take a new version, each through its own settings file. `update` does the same for tools installed with `cargo install`, `go install` and `dotnet tool`. A setting you already have is left as it is |
| `brew` | Homebrew stays seven days behind. A background job saves Homebrew's signed package list once a day and shows `brew` the one from a week ago; third-party taps are kept behind the same way. `brew-cooldown now <package>` gets an urgent fix at once |
| `claude` | Claude Code may not read private keys, cloud logins, `.env` files or password databases, and the commands it runs stay in its sandbox |
| `proxy` | This Mac stops asking every network it joins for a proxy to send its traffic through. Needs your password |
| `airplay` | Other devices can no longer play to this Mac |

A hijacked release is usually found within days, and that is what the wait is for. Its limits:

- It does not cover language runtimes, MacPorts, Nix, Yarn, Conda, VS Code extensions, Homebrew's own program, apps that update themselves, or versions a project has already locked.
- Security fixes wait too. Each settings file says how to skip the wait once; in NuGet's, change the number.
- Homebrew's older list still has a version that was taken back since. `brew-cooldown` pins the packages this applies to and tells you, but only for Homebrew's own packages, not for third-party taps.
- Go modules have no release date, only the commit's, and whoever made the commit chose it.
- pip 26.0 stops with an error on the setting; 25.3 and 26.1 understand it. `PIP_CONFIG_FILE=/dev/null pip install -U pip` gets you past it.

## What changes on your machine

Concrete footprint before you commit to `curl | zsh`. Everything destructive to existing files creates a timestamped backup first.

<details>
<summary><strong>Expand the full footprint</strong> — every file and system change, what's automatic vs. prompted, and how to reverse it.</summary>

**Always written** (critical install, no prompt):

- `~/.zshrc` — **overwritten** with macsmith's shell config. Previous file saved to `~/.zshrc.backup.YYYYMMDD_HHMMSS`. User-defined `alias`/`export` lines are harvested into `~/.zshrc.local` (secret-shaped exports — `*_TOKEN`, `*_SECRET`, `*_KEY` — are deliberately skipped).
- `~/.zprofile` — managed block appended between `# FINAL PATH CLEANUP` and `# End macsmith managed block` markers. Previous file saved to `~/.zprofile.backup.YYYYMMDD_HHMMSS`.
- `~/.local/bin/` — adds 6 commands: `macsmith`, `uninstall-nix-macos`, `uninstall-macsmith`, `setup-github`, `macsmith-harden`, `brew-cooldown`.
- `~/.local/share/macsmith/` — created. Stores install-state marker, version file, and mirror of all repo scripts (used by `upgrade` and `uninstall-macsmith`).
- `~/.config/starship.toml` — written **only if missing**. Existing configs are never overwritten.
- **Homebrew** — installed at `/opt/homebrew` (Apple Silicon) or `/usr/local` (Intel) if not already present. The Homebrew installer itself requests `sudo`.

**Written only if you say yes** (per-tool `[Y]`/`[N]` prompt):

- **Homebrew packages**, by profile:
  - `power-user` **[Y]**: 29 formulae + 1 cask (btop, ripgrep, bat, gh, lazygit, tmux, neovim, chezmoi, wget, just, cmake, coreutils, ghostty, …)
  - `crypto/secrets` **[Y]**: 4 formulae (age, sops, gnupg, pinentry-mac)
  - `netsec` **[N]**: 3 formulae + 1 cask (nmap, masscan, iperf3, Wireshark app) — strictly network-layer tools; web-app / DB-exploit scanners are deliberately excluded
  - `security` **[N]**: 2 casks (LuLu asks before a program goes online, BlockBlock tells when one installs itself; BlockBlock's installer needs `sudo`)
  - `devops/SRE` **[N]**: 14 formulae + 4 casks (Terraform via `hashicorp/tap`, ansible, awscli, helm, k9s, powershell, orbstack — which provides docker, docker compose and kubectl — azure-cli, google-cloud-sdk, multipass, …)
  - `databases` **[N]**: 2 formulae (mysql, postgresql@17)
- **Language toolchains** (via `./dev-tools.sh`, each one its own `[Y]`/`[N]` prompt):
  - Python → `~/.pyenv/`
  - Node.js → `~/.nvm/`
  - Ruby → installed rubies in `~/.rubies/`; `chruby` + `ruby-install` are Homebrew-managed (`$HOMEBREW_PREFIX/share/chruby`, `$HOMEBREW_PREFIX/bin`)
  - Rust → `~/.rustup/`, `~/.cargo/`
  - Swift → `~/.swiftly/`
  - .NET → `/usr/local/share/dotnet/` (via brew cask; `sudo` for first install)
  - Java (OpenJDK), Go, Conda/Miniforge, uv, bun, pnpm, deno — individual prompts
- **Security choices** (`harden`, never asked during install): the package managers' own settings files, `~/.claude/settings.json`, `~/.homebrew/brew.env` with a LaunchAgent and `~/.local/share/brew-cooldown/`, and one macOS setting each for `proxy` and `airplay`.
- **MacPorts** → `/opt/local/`. Every install and every update needs `sudo`.
- **Nix** → `/nix/` APFS volume + `/etc/nix/` + `LaunchDaemons` + `_nixbld1..32` users + `nixbld` group + edits to `/etc/synthetic.conf` and `/etc/fstab`. **System-wide, daemon-based, `sudo` required, 10–20 min.** Largest footprint of anything we offer.

**Never touched** (apart from what a step in `harden` names, if you turn it on):

- Existing Homebrew formulae/casks you installed yourself — `update` only upgrades by default; `brew autoremove` and `gem cleanup` run only when you opt in via `MACSMITH_CLEAN_BREW=1` / `MACSMITH_CLEAN_GEM=1`.
- Project-local files (`package.json`, `Gemfile`, `go.mod`, `.swift-version`, `.python-version`, `.nvmrc`, …).
- System Ruby at `/usr/bin/ruby`, system Python, macOS defaults, login items.
- `~/.ssh/`, `~/.gnupg/`, `~/.aws/`, and everything in `~/.config/` except `starship.toml` when it's missing.
- `/Applications/`, `/Library/`, `/System/` — macsmith never edits existing files here. (Package managers and vendor installers you opt into still write their own: Homebrew casks install apps, Ollama's installer replaces `/Applications/Ollama.app`, Nix/MacPorts add system components and launch daemons.)

**Reversing it**:

- `harden off <step>` — takes back what that step wrote. Do this before `uninstall-macsmith`, which leaves those settings alone, apart from the Homebrew delay.
- `uninstall-macsmith` — turns the Homebrew delay off, removes the 6 commands, `~/.local/share/macsmith/`, the managed `.zprofile` block, and offers to restore `~/.zshrc` from the oldest non-macsmith backup. Does NOT touch Homebrew or language toolchains.
- `uninstall-profile <name>` — `brew uninstall` a sysadmin profile's formulae + casks.
- `uninstall-nix` — full Nix removal including the APFS volume (the volume-delete step always requires typing `yes` — `--yes` on everything else, never there).
- Language toolchains: removed by their own tools (`rm -rf ~/.pyenv`, `brew uninstall go`, `rustup self uninstall`, …).

</details>

## Why not just …

| Tool | macsmith adds |
| --- | --- |
| **`brew bundle`** | Language version managers, shell config, an `update` that understands every ecosystem |
| **`chezmoi`** | macsmith installs chezmoi itself for dotfile sync — they're orthogonal |
| **`nix-darwin`** | No Nix language to learn; imperative but idempotent |
| **Your own dotfiles repo** | A starting point + a maintenance loop. Fork it |

## Options

- `MACSMITH_REF=<tag>` — pin the bootstrap to a specific release (reproducible installs)
- `MACSMITH_UPDATE_CHECK=1` — opt in to a daily update check on shell start (off by default)
- `NONINTERACTIVE=1` — run without prompts, accepting each prompt's default (`[Y]` => yes, `[N]` => no)
- `MACSMITH_YES=1` — explicit unattended mode; answer "yes" to every prompt
- `MACSMITH_SKIP_PROFILES=1` — `install.sh` skips the optional sysadmin profiles
- `MACSMITH_FIX_RUBY_GEMS=1` — auto-fix Ruby gem permissions during `update` (on by default; set `0` to disable)
- `MACSMITH_ALLOW_CHECKSUM_ONLY_UPGRADE=1` — ⚠️ allow `upgrade` when GitHub provenance cannot be verified (off by default)
- `MACSMITH_ALLOW_UNSIGNED_UPGRADE=1` — ⚠️ opt `upgrade` into downloading GitHub's **unverified** zipball when a tag has no checksummed release asset (off by default; normal releases ship a verified `.sha256`)
- `MACSMITH_CLEAN_PYENV` / `MACSMITH_CLEAN_NVM` / `MACSMITH_CLEAN_CHRUBY` / `MACSMITH_CLEAN_SWIFTLY` — `update` installs every new runtime release, so by default it also removes the *superseded* ones: older releases of a line that still has a newer install (Python and Ruby `X.Y`, Node and Swift by major version). It keeps the active and default versions (and, for pyenv, the global it just rotated away from, until the next `update`, since its pip installs are not migrated), anything in `MACSMITH_{PYENV,NVM,CHRUBY,SWIFTLY}_KEEP="ver1,ver2"`, and every version a `.python-version`/`.nvmrc`/`.node-version`/`.ruby-version`/`.swift-version` pin or a virtualenv still uses, as found by a scan of `$HOME` six levels deep (Poetry's env cache included; pins elsewhere belong in `*_KEEP`). Set `=0` to keep everything; `=1` (pyenv/nvm/chruby) widens pruning to every version except the active one and `*_KEEP`, ignoring pins (pyenv virtualenvs are never removed).
- `MACSMITH_CLEAN_BREW=1` / `MACSMITH_CLEAN_GEM=1` — **opt in** to `brew autoremove` / `gem cleanup` during `update` (off by default; otherwise `update` prints what `brew autoremove` *would* remove but deletes nothing, so a dependency-only formula or old gem version a project relies on is never removed unattended).
- `MACSMITH_UPDATE_WORKDIR=<dir>` — safe working directory for `update` package-manager calls
- `MACSMITH_ALLOW_PROJECT_MODIFY=1` — explicit opt-in to run `update` from the current project directory

## Your own customizations

macsmith manages `~/.zshrc`. Put your aliases and exports in `~/.zshrc.local` — it's sourced last so your edits survive reinstalls. Fresh installs also harvest existing `alias`/`export` lines from your old `~/.zshrc` into `~/.zshrc.local` automatically; secret-shaped exports (`*_TOKEN`, `*_SECRET`, `*_KEY`, …) are deliberately skipped — grab those from the timestamped backup next to your new `~/.zshrc`.

**Prompt themes:** `starship preset --list` to browse, `starship preset <name> -o ~/.config/starship.toml` to apply. Examples: `tokyo-night`, `gruvbox-rainbow`, `pastel-powerline`, `catppuccin-powerline`, `pure-preset`.

## Ghostty terminal (optional)

The optional image assets are available only in a source checkout and are
excluded from release ZIPs until their redistribution provenance is documented
in `ASSETS.md`.

```bash
brew install --cask ghostty
mkdir -p ~/.config/ghostty
cp "Ghostty config.txt" ~/.config/ghostty/config
cp background/terminal-background.png ~/.config/ghostty/terminal-background.png
# Ghostty doesn't expand ~ or $HOME — point the background image at your real home:
sed -i '' "s|/Users/CHANGE_ME|$HOME|" ~/.config/ghostty/config
```

The bundled config enables Ghostty's `ssh-terminfo` shell-integration feature, which installs Ghostty's own `xterm-ghostty` terminfo on remote hosts on first connect, so `xterm-ghostty: unknown terminal type` never appears over SSH.

## Troubleshooting

If the VS Code terminal shows corrupted glyphs, use its canvas renderer and an installed Nerd Font:

```jsonc
"terminal.integrated.gpuAcceleration": "canvas",
"terminal.integrated.fontFamily": "MesloLGS NF"
```

Reload VS Code after changing the settings, or use `"gpuAcceleration": "off"` if corruption remains.

## Requirements

macOS 13 Ventura or later, on Apple Silicon or Intel. CI runs the core install
(no profiles, language toolchains or `update`), the read-only commands, the
uninstaller dry-runs and the regression suite on macOS 15 and macOS 26 (Apple
Silicon).

Since September 2026, Homebrew treats Intel Macs and macOS 13–14 as
[Tier 3](https://docs.brew.sh/Support-Tiers): no upstream CI and no new
bottles. On those setups some formulae (e.g. `fzf`) may have to build from
source or fail to install, so they are best-effort and tested only by hand
(see Manual Testing in [CONTRIBUTING.md](CONTRIBUTING.md)).

## Uninstalling

Two bundled scripts, both defensive with `--dry-run` and `--yes` flags. Run `--dry-run` first to see exactly what will change.

### Remove macsmith itself

`uninstall-macsmith` removes what macsmith installed (binaries in `~/.local/bin/`, `~/.local/share/macsmith/`, the managed PATH block in `~/.zprofile`), turns the Homebrew delay off if it is on, and offers to restore `~/.zshrc` from the oldest non-macsmith-managed backup (skips `.zshrc.backup.*` files that look like they were made by a prior macsmith run so you get your original pre-macsmith config, not a macsmith template). Also offers to remove `~/.config/starship.toml`. It **keeps** Homebrew, any installed formulae/casks, language toolchains (pyenv/nvm/chruby/rustup/swiftly/go/…), `~/.zshrc.local`, and every file you created.

```bash
uninstall-macsmith --dry-run     # show what will change
uninstall-macsmith               # interactive
uninstall-macsmith --yes         # non-interactive
```

### Remove Nix (macOS)

`uninstall-nix` cleanly removes a multi-user Nix install: launch daemons, `_nixbld*` users, `/etc/nix`, `/etc/synthetic.conf`, `/etc/fstab`, and the `Nix Store` APFS volume. Auto-detects the Determinate Systems installer and prefers `sudo /nix/nix-installer uninstall` when present.

```bash
uninstall-nix --dry-run
uninstall-nix
uninstall-nix --yes
```

Both scripts are installed to `~/.local/bin/` by `./install.sh`. From a clone, you can also run `./scripts/uninstall-macsmith.sh` or `./scripts/uninstall-nix-macos.sh` directly. **macOS-only.** The Nix script re-execs under `sudo`; the APFS volume deletion always requires interactive confirmation typed as `yes` — `--yes` on `uninstall-nix` skips the other prompts but never that one. Read the scripts before running. A reboot is recommended after uninstalling Nix.

## License

[MIT](LICENSE).

---

If macsmith saved you an afternoon, a ⭐ is the tip jar.

[![GitHub stars](https://img.shields.io/github/stars/26zl/macsmith?style=social)](https://github.com/26zl/macsmith/stargazers)
[![GitHub forks](https://img.shields.io/github/forks/26zl/macsmith?style=social)](https://github.com/26zl/macsmith/fork)
