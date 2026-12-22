#!/usr/bin/env bash
# Upgrade only Homebrew packages whose latest version is >= MIN_AGE_DAYS old.
# No -e: one failed brew/mise/API call counts as a failure and the run
# goes on to the next package; pipefail and -u still catch mistakes.
set -uo pipefail

# Associative arrays and [[ -v array[key] ]] (here and in lib/github-api.sh)
# need bash 4.3. macOS's /bin/bash is 3.2; `env bash` finds Homebrew's first.
if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 3))); then
  echo "$(basename "$0"): needs bash 4.3 or newer, this is $BASH_VERSION (brew install bash)" >&2
  exit 1
fi

# brew trust and brew.env live under XDG_CONFIG_HOME when it is set and in
# ~/.homebrew otherwise; match the shell's (.zshenv) when run without it.
export XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"

usage() {
  cat <<EOF
Usage: $(basename "$0") [--dry-run] [--help]

Upgrade Homebrew formulae and casks whose latest version is >= MIN_AGE_DAYS old.
GitHub API calls use the gh CLI login (or GITHUB_TOKEN) for 5000 req/hr, not 60.

A package whose installed version has a known CVE (see OSV_PACKAGES in
lib/osv-check.sh) bypasses the age gate immediately. A package is also held
back if any of its outdated dependencies haven't aged yet, even once its own
version has, and while upgrading it or a library brew upgrades with it would
strand an outdated installed dependent. Fails if a formula lost a library
during the run. Ends with brew autoremove and brew cleanup.

Options:
  --dry-run    Print what would be upgraded without making any changes:
               no brew update, no aged tap, against the formula data on disk.
  --help       Show this help message.

Environment variables:
  MIN_AGE_DAYS       Minimum age in days before upgrading (default: 14)
  MAX_COMMITS_BACK   Number of past commits to search for an aged version (default: 50)
  GITHUB_TOKEN       GitHub token (default: the gh CLI login)
EOF
  exit 0
}

# Shared helpers: output glyphs, GitHub API GET, OSV.dev CVE check and the
# self-updating casks this script upgrades.
_lib="$(dirname "$0")/lib"
# The linter runs without -x, so it cannot follow these (log.sh is also a
# rendered template).
# shellcheck disable=SC1091
source "$_lib/log.sh"
# shellcheck disable=SC1091
source "$_lib/github-api.sh"
# shellcheck disable=SC1091
source "$_lib/osv-check.sh"
# shellcheck disable=SC1091
source "$_lib/brew-updated-casks.sh"

DRY_RUN=0
for _arg in "$@"; do
  case "$_arg" in
  --dry-run) DRY_RUN=1 ;;
  --help | -h) usage ;;
  esac
done

_require brew jq

# Uses GitHub API since modern Homebrew (4.0+) doesn't clone taps locally.
# Authenticated via the gh CLI login (or GITHUB_TOKEN): 5000 req/hr, not 60.
#
# If the latest version hasn't aged yet, the script walks back through the last
# MAX_COMMITS_BACK commits and installs from the most recent aged one (n-1, n-2, …).

MIN_AGE_DAYS=${MIN_AGE_DAYS:-14}
# 50, not 10: mise's formula takes about 20 commits in 14 days, so 10 never
# reached an aged version and kept mise on 2026.11.14 into late December.
MAX_COMMITS_BACK=${MAX_COMMITS_BACK:-50}
NOW=$(date +%s)

# Since Homebrew 6.0 a plain `brew outdated`/`brew upgrade` also lists an
# auto_updates cask whenever its app bundle is older than the tap. That pulled
# self-updating apps into the age gate, whose fallback then installed an older
# aged version over the newer one the app had installed itself (Signal 8.30.0
# → 8.29.0, which then refused its own database). Turn it off: auto_updates
# casks enter only through BREW_UPDATED_CASKS below. A named
# `brew upgrade --cask` is always greedy, so this does not hold those back.
export HOMEBREW_NO_UPGRADE_AUTO_UPDATES_CASKS=1

# Local tap used to stage aged formula/cask files for installation.
AGED_TAP_NAME="local/aged"
AGED_TAP_DIR="$(brew --repository)/Library/Taps/local/homebrew-aged"

# Run-scoped state: the current outdated-package and pinned-formula sets
# (refreshed after real changes, not before every check), and summary
# counters printed at the end of the run. GitHub API responses are memoized
# in lib/github-api.sh.
declare -A _OUTDATED=()
declare -A _PINNED=()
declare -A _DRY_UNPINNED=() # formulas unpin_if_aged would unpin, in --dry-run
declare -A _RELINKED=()     # dependents already reinstalled this run, by relink_dependents (dedup)
declare -A _CVE=()          # OSV answers by pkg@version, so no package is queried twice
declare -A _RAW=()          # formula files by repo/sha/path, so no file is fetched twice
declare -A _BROKEN=()       # installed formulas missing a library, by scan_broken_linkage: the libraries
declare -A _DEPS=()         # brew deps output by package, by formula_deps
declare -a DEPS=()          # formula_deps' answer
declare -i _UPGRADED=0 _CVE_BYPASSED=0 _FALLBACK_INSTALLED=0 _UNPINNED=0 _SKIPPED=0 _WARNED=0 _FAILED=0

setup_aged_tap() {
  if [[ ! -d "${AGED_TAP_DIR}/Formula" ]]; then
    mkdir -p "${AGED_TAP_DIR}/Formula" "${AGED_TAP_DIR}/Casks"
    git -C "$AGED_TAP_DIR" init -q
    git -C "$AGED_TAP_DIR" commit --allow-empty -q -m "chore: init aged-tap"
    brew tap "$AGED_TAP_NAME" "$AGED_TAP_DIR" 2>/dev/null || true
  fi
  brew trust "$AGED_TAP_NAME" 2>/dev/null || true
}

# Maps a tap to the GitHub repository brew clones it from: `owner/name` is
# github.com/owner/homebrew-name, so third-party taps (terraform-linters/tap)
# are gated too. Prints nothing for local taps (the aged tap has no remote)
# and for anything that is not owner/name.
tap_to_repo() {
  case "$1" in
  homebrew/core) echo "Homebrew/homebrew-core" ;;
  homebrew/cask) echo "Homebrew/homebrew-cask" ;;
  local/* | */*/* | /* | */) echo "" ;;
  ?*/?*) echo "${1%%/*}/homebrew-${1#*/}" ;;
  *) echo "" ;;
  esac
}

# Extracts a formula/cask version from Ruby formula file content (stdin).
# Tries, in order: the top-level `version` field, a version embedded in the
# top-level `url` field, then a `tag:` field. Restricting to the top-level
# `url` (not the whole file) avoids matching unrelated numbers in nested
# patch/resource URLs (e.g. an API path like api.bitbucket.org/2.0/...).
# Prints the version and returns 0, or returns 1 if none was found.
extract_formula_version() {
  python3 -c '
import sys, re
c = sys.stdin.read()
# Top-level version field: exactly 2-space indent (not nested in resource/test blocks).
# Allow commas to match cask version strings like "6.11.0,207".
m = re.search(r"^  version\s+[\"'"'"']([\w.+\-,]+)[\"'"'"']", c, re.MULTILINE)
if m: print(m.group(1)); sys.exit(0)
um = re.search(r"^  url\s+[\"'"'"']([^\"'"'"']+)[\"'"'"']", c, re.MULTILINE)
if um:
    # Trailing suffix handles release-number (imagemagick: 7.1.2-30) and
    # single-letter point-release (tmux/openssl: 3.7c) version schemes.
    m = re.search(r"[-_/]v?([\d]+\.[\d]+(?:\.[\d]+)?(?:-\d+|[a-z])?)", um.group(1))
    if m: print(m.group(1)); sys.exit(0)
m = re.search(r"tag:\s*[\"'"'"']v?([\d]+\.[\d]+(?:\.[\d]+)*)[\"'"'"']", c)
if m: print(m.group(1)); sys.exit(0)
sys.exit(1)
'
}

# Prints the age in days of a commit from a GitHub commits-JSON blob (stdin).
# With no argument, uses the newest commit (data[0]). With a sha, finds that
# specific commit. Returns 1 if the blob is empty or the sha isn't found.
commit_age_days() {
  local date
  date=$(jq -er --arg sha "${1:-}" \
    'first(.[] | select($sha == "" or .sha == $sha) | .commit.committer.date)') || return 1
  iso_age_days "$date"
}

# Prints the shas of commits in a GitHub commits-JSON blob (stdin) that are
# at least MIN_AGE_DAYS old, newest first.
aged_commit_shas() {
  jq -r --argjson now "$NOW" --argjson min "$((MIN_AGE_DAYS * 86400))" \
    '.[] | select($now - (.commit.committer.date | fromdateiso8601) >= $min) | .sha'
}

# Fetches the formula/cask file $3 of repository $1 at commit $2 into
# RAW_BODY, memoized for the run (a failure too, so every caller sees the same
# answer); returns 1 if it could not be fetched. Call it directly, not in
# $(...), or the cache is lost.
fetch_raw() {
  local key="$1/$2/$3"
  if [[ ! -v _RAW[$key] ]]; then
    _RAW[$key]=$(curl -sf --max-time 10 "https://raw.githubusercontent.com/${1}/${2}/${3}") || _RAW[$key]=$'\x1f'
  fi
  RAW_BODY=${_RAW[$key]}
  [[ $RAW_BODY != $'\x1f' ]]
}

# Downloads what installing the staged aged file $2 (a cask when $3 is set)
# will need, so a download that fails does so before the installed version
# is uninstalled: an install that fails after it leaves nothing but the
# unaged latest to restore. Prints an error and returns 1 on failure; does
# nothing under --dry-run.
fetch_aged() {
  local label="$1" name="$2" is_cask="$3"
  ((DRY_RUN)) && return 0
  brew fetch ${is_cask:+--cask} "${AGED_TAP_NAME}/${name}" </dev/null >/dev/null 2>&1 && return 0
  _err "$label: could not download the aged version, skipping fallback"
  return 1
}

# Sets VERSION_AGE to the age in days of version $4, the latest, from the
# commits-JSON blob $3 for file $2 of repository $1: the age of the oldest
# commit in the blob that still carries it. Bottle rebuilds and metadata
# edits commit to the file without changing the version (on 2026-11-27 one
# homebrew-core commit added manifest_sha256 to every formula), so the newest
# commit's age would restart the clock on releases weeks old, and a formula
# that ships weekly would never age. When the blob holds only that version,
# its oldest commit is a lower bound. Falls back to the newest commit's age
# when the file at that commit does not parse to $4: the version cannot be
# traced. Returns 1 if the blob has no commit date. Call it directly, not in
# $(...), or the fetch_raw cache is lost.
version_age() {
  local repo="$1" path="$2" commits="$3" latest="$4" sha ver age
  VERSION_AGE=$(commit_age_days <<<"$commits") || return 1
  ((VERSION_AGE >= MIN_AGE_DAYS)) && return 0
  local -a shas
  mapfile -t shas < <(jq -r '.[].sha' <<<"$commits")
  fetch_raw "$repo" "${shas[0]}" "$path" || return 0
  ver=$(extract_formula_version <<<"$RAW_BODY" 2>/dev/null) || return 0
  [[ $ver == "$latest" ]] || return 0
  for sha in "${shas[@]:1}"; do
    fetch_raw "$repo" "$sha" "$path" || return 0
    ver=$(extract_formula_version <<<"$RAW_BODY" 2>/dev/null) || return 0
    [[ $ver == "$latest" ]] || return 0
    age=$(commit_age_days "$sha" <<<"$commits") || return 0
    VERSION_AGE=$age
    ((VERSION_AGE >= MIN_AGE_DAYS)) && return 0
  done
  return 0
}

# Prints tap, ruby_source_path, installed version (casks only; formulae get
# it from installed_formula_version), latest version and the app bundle's own
# version (casks only), separated by \x1f, from brew info JSON on stdin: v1
# (an array) for formulae, v2 for casks. The bundle version is what is really
# on disk: an app that updates itself moves it, while `installed` stays at
# whatever Homebrew last installed.
# \x1f, not a tab: read collapses runs of whitespace separators, which would
# shift the fields after an empty one. Read it with: IFS=$'\x1f' read -r ...
brew_meta() {
  jq -r 'if type == "array" then .[0] | [.tap, .ruby_source_path, "", .versions.stable, ""]
    else .casks[0] | [.tap, .ruby_source_path, (.installed // ""), .version,
      (.bundle_short_version // "")] end
    | map(. // "") | join("\u001f")'
}

# Returns 0 if version $1 is older than version $2. Cask versions such as
# 6.11.0,207 are compared on their first field, which is the one an app
# bundle reports.
version_lt() {
  local a="${1%%,*}" b="${2%%,*}"
  [[ $a != "$b" && $(printf '%s\n' "$a" "$b" | sort -V | head -n1) == "$a" ]]
}

# Prints "name version..." for every installed formula, one per line.
installed_versions() {
  brew list --formula --versions 2>/dev/null
}

# relink_pulled_in PKG BEFORE: rebuilds the installed dependents left
# missing a library by the dependencies the brew command just run upgraded
# along with PKG: every formula other than PKG it installed or changed
# (BEFORE is installed_versions from before it). dependents_ready let PKG
# through only if none of their outdated dependents was left behind, so
# this is the safety net; an up-to-date dependent's bottle was built against
# the new library already, so only one that fails `brew linkage --test` is
# rebuilt, not every dependent (openssl has dozens).
relink_pulled_in() {
  local pkg="$1" before="$2" name
  local -a changed=() dependents=()
  while IFS= read -r name; do
    [[ -n $name && $name != "$pkg" ]] && changed+=("$name")
  done < <(comm -13 <(sort <<<"$before") <(installed_versions | sort) | cut -d' ' -f1)
  # Each was just built against the others: none needs a reinstall as
  # another's dependent
  _RELINKED[$pkg]=1
  for name in "${changed[@]}"; do _RELINKED[$name]=1; done
  ((${#changed[@]})) || return 0
  local -A seen=()
  local dep
  for name in "${changed[@]}"; do
    while IFS= read -r dep; do
      [[ -n $dep && ! -v _RELINKED[$dep] && ! -v seen[$dep] ]] || continue
      seen[$dep]=1
      dependents+=("$dep")
    done < <(brew uses --installed --formula "$name" 2>/dev/null)
  done
  ((${#dependents[@]})) || return 0
  scan_broken_linkage "${dependents[@]}"
  for name in "${changed[@]}"; do
    _info "$name: upgraded along with $pkg — rebuilding any dependent it left without a library" "   "
    relink_dependents "$name" "" broken
  done
}

# Runs (or previews, under --dry-run) the upgrade of $pkg, then relinks its
# dependents and those of each dependency upgraded with it. On success
# increments the counter named by $3.
brew_upgrade() {
  local pkg="$1" is_cask="$2" before=""
  local -n counter="$3"
  if ((DRY_RUN)); then
    _info "[dry-run] would run: brew upgrade ${is_cask:+--cask }$pkg" "   "
  else
    before=$(installed_versions)
    if ! HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK=1 brew upgrade ${is_cask:+--cask} "$pkg" </dev/null; then
      _err "$pkg${is_cask:+ (cask)}: upgrade failed"
      ((_FAILED++))
      return 1
    fi
    refresh_outdated_cache
  fi
  ((counter++))
  relink_dependents "$pkg" "$is_cask"
  ((DRY_RUN)) || relink_pulled_in "$pkg" "$before"
}

# Returns 0 if OSV.dev lists a vulnerability for package $1 at version $2
# (has_vulnerability, lib/osv-check.sh), memoized for the run: a pinned
# formula is checked by unpin_if_aged and again when the main loop reaches it.
installed_vulnerable() {
  local key="$1@$2"
  if [[ ! -v _CVE[$key] ]]; then
    if has_vulnerability "$1" "$2"; then _CVE[$key]=1; else _CVE[$key]=0; fi
  fi
  ((_CVE[$key]))
}

# Prints the installed version of formula $1 without its _N revision suffix.
installed_formula_version() {
  brew list --versions "$1" 2>/dev/null | awk '{sub(/_[0-9]+$/, "", $2); print $2}'
}

# Refreshes the run-scoped snapshot of outdated packages used by deps_aged().
# Call once at startup and again after any real upgrade/install, not before
# every dependency check — brew outdated is not free to run repeatedly.
# scan_broken_linkage [FORMULA...]: fill _BROKEN from `brew linkage --test`,
# for every installed formula when none is named (3 s for 250 from brew's
# linkage cache, 35 s cold); naming some updates only their entries. A
# dependency upgraded outside this script (brew install, brew bundle) can
# bump the dylib a formula links against, and that formula fails to start
# until it is rebuilt. x265 4.3 left ffmpeg and
# libheif broken from 2026-09-08 until 2026-12-01, unnoticed.
scan_broken_linkage() {
  local -a pkgs=("$@")
  local line pkg="" lib in_broken=0
  if ((${#pkgs[@]})); then
    for pkg in "${pkgs[@]}"; do unset "_BROKEN[$pkg]"; done
    pkg=""
  else
    _BROKEN=()
    mapfile -t pkgs < <(brew list --formula 2>/dev/null)
  fi
  ((${#pkgs[@]})) || return 0
  # brew names each formula only when it checks several
  ((${#pkgs[@]} == 1)) && pkg=${pkgs[0]}
  while IFS= read -r line; do
    case $line in
    "==> Checking "*" linkage")
      pkg=${line#==> Checking }
      pkg=${pkg% linkage}
      in_broken=0
      ;;
    "Broken dependencies:"* | "Missing libraries:"*) in_broken=1 ;;
    "  "*)
      if ((in_broken)) && [[ -n $pkg ]]; then
        lib=${line#"${line%%[![:space:]]*}"}
        lib=${lib%% (*}
        _BROKEN[$pkg]+="${_BROKEN[$pkg]:+ }${lib##*/}"
      fi
      ;;
    *) in_broken=0 ;;
    esac
  done < <(brew linkage --test "${pkgs[@]}" 2>/dev/null)
}

# pinned_formulas: the pinned formulas, one per line, as a real run would see
# them: --dry-run leaves pinned what unpin_if_aged would have unpinned.
pinned_formulas() {
  local p
  while IFS= read -r p; do
    [[ -n $p && ! -v _DRY_UNPINNED[$p] ]] && printf '%s\n' "$p"
  done < <(brew list --pinned 2>/dev/null)
}

refresh_outdated_cache() {
  _OUTDATED=()
  local p
  while IFS= read -r p; do [[ -n $p ]] && _OUTDATED[$p]=1; done < <(brew outdated --quiet 2>/dev/null)
}

# Sets DEPS to the transitive dependencies of formula $1 (a cask's when $2
# is set), memoized for the run: the tap's files do not change after brew
# update, and deps_aged and dependents_ready both ask for most packages.
# Call it directly, not in $(...) or <(...), or the cache is lost.
formula_deps() {
  local key="${2:+cask:}$1"
  [[ -v _DEPS[$key] ]] || _DEPS[$key]=$(brew deps ${2:+--cask} "$1" 2>/dev/null)
  DEPS=()
  [[ -z ${_DEPS[$key]} ]] || mapfile -t DEPS <<<"${_DEPS[$key]}"
}

# Returns 0 if all outdated transitive dependencies of $pkg have aged enough
# (or carry a CVE in their installed version). Prints an info line for each
# blocking dep and returns 1 if any dep would be pulled in too early, is
# still pinned (brew refuses to upgrade past a pinned dependency), or could
# not be dated (the GitHub API failed or hit its rate limit).
deps_aged() {
  local pkg="$1" is_cask="${2:-}"
  local dep_list rc=0

  ((${#_OUTDATED[@]})) || return 0

  formula_deps "$pkg" "$is_cask"
  dep_list=("${DEPS[@]}")
  [[ ${#dep_list[@]} -eq 0 ]] && return 0

  for dep in "${dep_list[@]}"; do
    [[ -v _OUTDATED[$dep] ]] || continue
    if [[ -v _PINNED[$dep] ]]; then
      _info "dep $dep: pinned — not aged yet" "   "
      rc=1
      continue
    fi

    local dep_tap dep_ruby_path dep_latest dep_repo dep_age
    IFS=$'\x1f' read -r dep_tap dep_ruby_path _ dep_latest _ < <(brew info "$dep" --json 2>/dev/null | brew_meta) || continue
    dep_repo=$(tap_to_repo "$dep_tap")
    [[ -z $dep_repo || -z $dep_ruby_path ]] && continue

    if ! fetch_commits "$dep_repo" "$dep_ruby_path" ||
      ! version_age "$dep_repo" "$dep_ruby_path" "$GH_BODY" "$dep_latest"; then
      _info "dep $dep: could not date its latest version" "   "
      rc=1
      continue
    fi
    dep_age=$VERSION_AGE

    if ((dep_age < MIN_AGE_DAYS)); then
      local dep_ver
      dep_ver=$(installed_formula_version "$dep")
      if [[ -n $dep_ver ]] && installed_vulnerable "$dep" "$dep_ver"; then
        _warn "dep $dep: CVE in installed v${dep_ver} — allowing dependency upgrade" "   "
        continue
      fi
      _info "dep $dep: only ${dep_age}d old — not aged yet" "   "
      rc=1
    fi
  done

  return $rc
}

# Returns 0 if the installed formula $1 ships a shared library or a framework
# that a dependent could link against, and 1 if it ships none (a command-line
# tool such as tmux). An install that can't be found counts as a library, so
# dependents_ready stays conservative.
provides_shared_libs() {
  local prefix
  prefix=$(brew --prefix "$1" 2>/dev/null)
  [[ -n $prefix && -d $prefix ]] || return 0
  [[ -d $prefix/Frameworks ]] && return 0
  [[ -n $(find "$prefix/lib" \( -name '*.dylib' -o -name '*.so' -o -name '*.so.*' \) -print -quit 2>/dev/null) ]]
}

# Returns 0 if upgrading $pkg won't strand any installed dependent on a
# now-missing shared library version (e.g. a versioned dylib/SONAME bump).
# Blocks (returns 1, printing an info line per offender) if ANY installed
# dependent is itself outdated — hasn't aged into its own latest yet —
# regardless of whether that dependent could theoretically also upgrade
# right now: we can't generally tell in advance whether a given dependency
# bump will actually change something a dependent links against, so this
# errs conservative. The cost is that a leaf library's own aged upgrade can
# wait a few extra days for its dependents to individually catch up; the
# payoff is that upgrading $pkg here can never leave an already-working,
# already-installed dependent broken (see relink_dependents()'s doc comment
# for how that used to happen with x265 → ffmpeg). A formula that ships no
# shared library strands nothing, so its dependents never hold it back: tmux
# used to wait weeks on tmuxinator, which waited on a young ruby.
#
# The same holds for each outdated, unpinned dependency of $pkg (a cask's
# formula dependencies too): `brew upgrade` and `brew install` upgrade those
# along with it, so they are libraries changing in this step as much as
# $pkg is. An aged fallback of git-delta pulled llhttp 9.5.0 in on
# 2026-12-22; libgit2 and node, both held back by the gate, still linked
# libllhttp.9.4.dylib and stopped starting, and node took every tool run by
# it with them. A dependent that is itself part of the step ($pkg, or
# another dependency upgraded with it) is rebuilt with it, so it holds
# nothing back; a pinned dependency is never upgraded by brew.
dependents_ready() {
  local pkg="$1" is_cask="${2:-}"
  ((${#_OUTDATED[@]})) || return 0

  # The step: $pkg and the dependencies brew would upgrade with it. A cask
  # is not a library anything installed here links against.
  local -A step=([$pkg]=1)
  local -a libs=()
  [[ -z $is_cask ]] && libs=("$pkg")
  local d
  formula_deps "$pkg" "$is_cask"
  for d in "${DEPS[@]}"; do
    [[ -v _OUTDATED[$d] && ! -v _PINNED[$d] ]] || continue
    step[$d]=1
    libs+=("$d")
  done

  local lib dep rc=0 via
  local -a dependents
  for lib in "${libs[@]}"; do
    provides_shared_libs "$lib" || continue
    via=""
    [[ $lib != "$pkg" ]] && via=" of $lib (upgraded with $pkg)"
    mapfile -t dependents < <(brew uses --installed --formula "$lib" 2>/dev/null)
    for dep in "${dependents[@]}"; do
      [[ -v _OUTDATED[$dep] && ! -v step[$dep] ]] || continue
      # Holding $pkg back protects a dependent that works; one already missing
      # a library has nothing left to protect, and waiting on it can keep both
      # stuck (its own upgrade may need $lib's)
      if [[ -v _BROKEN[$dep] ]]; then
        _info "dependent $dep$via: already broken (missing ${_BROKEN[$dep]}) — not holding back $pkg" "   "
        continue
      fi
      _info "dependent $dep$via: not aged into its own upgrade yet — holding back $pkg to avoid breaking it" "   "
      rc=1
    done
  done

  return $rc
}

# Fetches the last MAX_COMMITS_BACK commits touching a formula file into
# GH_BODY; returns 1 on API failure (memoized, rate-limit aware). Call it
# directly, not in $(...), or the cache and rate-limit latch are lost.
fetch_commits() {
  github_api_get "https://api.github.com/repos/${1}/commits?path=${2}&per_page=${MAX_COMMITS_BACK}"
}

# Reinstalls installed dependents of $pkg so they relink against the version
# just upgraded/installed. deps_aged() already stops us from upgrading a
# package ahead of its own dependencies; this covers the opposite direction —
# a shared library (e.g. x265) can bump its versioned dylib (SONAME) on
# almost every release, and an already-installed dependent (e.g. ffmpeg) that
# hasn't aged into its own upgrade yet is left pointing at a .dylib file that
# no longer exists until something rebuilds it. De-duped via _RELINKED so a
# shared dependent isn't processed twice in one run and so recursion can't
# loop. With $3 set, only the dependents _BROKEN lists (relink_pulled_in).
#
# IMPORTANT: a bare `brew reinstall $dep` always installs whatever version is
# currently latest in the tap — homebrew-core formulae aren't multi-version,
# so there is no "reinstall the same older version" operation to ask for.
# For a $dep that hasn't itself aged into its latest version yet, that would
# silently upgrade it past its own age gate — the exact thing this script
# exists to prevent. So: only take the plain-reinstall shortcut when $dep is
# NOT outdated (its installed version already *is* the tap's latest, so
# reinstalling can't change its version — pure relink, no age implications).
# When $dep IS outdated, route it through upgrade_if_aged() instead, the same
# function the main loop would eventually reach it through — it upgrades $dep
# only if $dep's own age/CVE/fallback rules allow it, and already calls
# relink_dependents() itself on success, so transitive propagation happens
# for free. If $dep can't be safely upgraded yet, it's left as-is (possibly
# still broken) rather than bypassing its age gate — it will pick up the fix
# on its own next aged upgrade.
relink_dependents() {
  local pkg="$1" is_cask="${2:-}" only_broken="${3:-}"
  [[ -n $is_cask ]] && return # casks don't have compiled dependents here

  local dependents
  mapfile -t dependents < <(brew uses --installed --formula "$pkg" 2>/dev/null)
  for dep in "${dependents[@]}"; do
    [[ -v _RELINKED[$dep] ]] && continue
    [[ -n $only_broken && ! -v _BROKEN[$dep] ]] && continue
    _RELINKED[$dep]=1

    if [[ -v _OUTDATED[$dep] ]]; then
      _info "$dep: outdated dependent of updated $pkg — routing through age gate instead of a plain reinstall" "   "
      upgrade_if_aged "$dep"
      continue
    fi

    if ((DRY_RUN)); then
      _info "[dry-run] would run: brew reinstall $dep (relink against updated $pkg, same version)" "   "
      continue
    fi

    _info "$dep: relinking against updated $pkg (same version, no age impact)" "   "
    if HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK=1 brew reinstall "$dep" </dev/null; then
      refresh_outdated_cache
      relink_dependents "$dep"
    else
      _err "$dep: relink (reinstall) failed"
      ((_FAILED++))
    fi
  done
}

upgrade_if_aged() {
  local pkg="$1" is_cask="${2:-}"
  local label="$pkg${is_cask:+ (cask)}"

  # A formula still pinned from a previous run has neither an aged latest
  # nor a CVE (unpin_if_aged() unpinned those), so it reaches the fallback
  # below, which moves it to a newer aged version when there is one and
  # otherwise leaves the pin alone.

  # installed_version is reused for the CVE check and the fallback.
  local json tap ruby_path installed_version latest_version bundle_version
  if [[ -n $is_cask ]]; then
    json=$(brew info --cask "$pkg" --json=v2 2>/dev/null)
  else
    json=$(brew info "$pkg" --json 2>/dev/null)
  fi || {
    _warn "$label: brew info failed, skipping"
    ((_WARNED++))
    return
  }
  IFS=$'\x1f' read -r tap ruby_path installed_version latest_version bundle_version < <(brew_meta <<<"$json")
  [[ -z $is_cask ]] && installed_version=$(installed_formula_version "$pkg")

  # --require-sha in HOMEBREW_CASK_OPTS refuses a cask without a checksum
  # (sha256 :no_check), so its upgrade could only fail: warn and move on.
  if [[ -n $is_cask && " ${HOMEBREW_CASK_OPTS:-} " == *" --require-sha "* &&
    $(jq -r '.casks[0].sha256 // ""' <<<"$json") == no_check ]]; then
    _warn "$label: no checksum (sha256 :no_check), and HOMEBREW_CASK_OPTS has --require-sha — skipping"
    ((_WARNED++))
    return
  fi

  local repo
  repo=$(tap_to_repo "$tap")
  if [[ -z $repo || -z $ruby_path ]]; then
    _warn "$label: unknown tap '$tap', skipping"
    ((_WARNED++))
    return
  fi

  local commits_json
  fetch_commits "$repo" "$ruby_path" || {
    if ((GH_RATE_LIMITED)); then
      ((_SKIPPED++))
    else
      _warn "$label: could not fetch commit history, skipping"
      ((_WARNED++))
    fi
    return
  }
  commits_json="$GH_BODY"

  # Age in days of the latest version.
  local age_days
  version_age "$repo" "$ruby_path" "$commits_json" "$latest_version" || {
    _warn "$label: could not parse commit date, skipping"
    ((_WARNED++))
    return
  }
  age_days=$VERSION_AGE

  if ((age_days >= MIN_AGE_DAYS)); then
    if ! deps_aged "$pkg" "$is_cask"; then
      _info "$label: ${age_days}d old but has unaged dependencies — skipping"
      ((_SKIPPED++))
      return
    fi
    if ! dependents_ready "$pkg" "$is_cask"; then
      _info "$label: ${age_days}d old but has an unaged installed dependent — skipping"
      ((_SKIPPED++))
      return
    fi
    _ok "$label: ${age_days}d old — upgrading"
    brew_upgrade "$pkg" "$is_cask" _UPGRADED
    return
  fi

  # CVE check: bypass age gate if installed version has known vulnerabilities.
  if [[ -n $installed_version ]] && installed_vulnerable "$pkg" "$installed_version"; then
    if ! dependents_ready "$pkg" "$is_cask"; then
      _warn "$label: CVE in installed v${installed_version}, but an installed dependent hasn't aged yet — skipping to avoid breaking it (patch $pkg manually if this is urgent)"
      ((_SKIPPED++))
      return
    fi
    _warn "$label: CVE in installed v${installed_version} — bypassing age gate"
    brew_upgrade "$pkg" "$is_cask" _CVE_BYPASSED
    return
  fi

  # Latest hasn't aged yet — walk back through aged commits looking for a genuinely
  # older version (skip commits that only update bottles/metadata for the same version).
  if [[ -z $latest_version ]]; then
    _warn "$label: could not determine latest version, skipping fallback"
    ((_WARNED++))
    return
  fi

  # Sanity-check: verify the formula file at HEAD actually matches brew's reported version.
  # If it doesn't (e.g. ruby_source_path is stale / points to a legacy cask file),
  # our commit history walk would find wrong versions — skip fallback entirely.
  # A HEAD a release AHEAD of brew's version is fine: brew's index lags a
  # formula that releases every few days (mise: 2026.12.7 at HEAD, 2026.12.6
  # in the index), and the walk below reads only aged commits. Skipping it
  # kept mise on 2026.8.10 from August to December.
  local head_sha
  head_sha=$(jq -er '.[0].sha' <<<"$commits_json") || {
    _warn "$label: empty commit history, skipping"
    ((_WARNED++))
    return
  }
  local head_ver
  fetch_raw "$repo" "$head_sha" "$ruby_path" || {
    _warn "$label: could not fetch HEAD formula, skipping"
    ((_WARNED++))
    return
  }
  head_ver=$(extract_formula_version <<<"$RAW_BODY" 2>/dev/null)
  # Only skip if we successfully extracted a version AND it disagrees with brew info.
  # If extraction failed (empty), treat as inconclusive and proceed.
  if [[ -n $head_ver && $head_ver != "$latest_version" ]] && ! version_lt "$latest_version" "$head_ver"; then
    _info "$label: ruby_source_path version mismatch (got ${head_ver}, expected ${latest_version}) — skipping fallback"
    ((_SKIPPED++))
    return
  fi

  local formula_name
  formula_name=$(basename "$ruby_path" .rb)
  local subdir
  subdir="${is_cask:+Casks}"
  subdir="${subdir:-Formula}"
  local tap_file="${AGED_TAP_DIR}/${subdir}/${formula_name}.rb"

  # For each aged commit, download the formula and check if it carries a different version.
  local aged_sha="" aged_version="" sha
  while IFS= read -r sha; do
    fetch_raw "$repo" "$sha" "$ruby_path" || continue
    local ver
    ver=$(extract_formula_version <<<"$RAW_BODY" 2>/dev/null) || continue
    if [[ $ver != "$latest_version" ]]; then
      aged_sha="$sha"
      aged_version="$ver"
      # no_autobump! is refused outside the official taps, and only tells
      # Homebrew's own bump bot to leave the file alone: drop it.
      ((DRY_RUN)) || sed '/^[[:space:]]*no_autobump!/d' <<<"$RAW_BODY" >"$tap_file"
      break
    fi
  done < <(aged_commit_shas <<<"$commits_json")

  if [[ -z $aged_sha ]]; then
    _info "$label: only ${age_days}d old — skipping (no older version found in last ${MAX_COMMITS_BACK} commits)"
    ((_SKIPPED++))
    return
  fi

  # If the n-1 version is already installed, just pin it silently (formulas,
  # unless pinned already) or skip (casks).
  if [[ $aged_version == "$installed_version" ]]; then
    if [[ -z $is_cask && ! -v _PINNED[$pkg] ]]; then
      if ((DRY_RUN)); then
        _info "[dry-run] would run: brew pin $formula_name" "   "
      else
        brew pin "$formula_name" 2>/dev/null
      fi
    fi
    rm -f "$tap_file"
    ((_SKIPPED++))
    return
  fi

  # Never install a fallback older than what is already on disk: a version
  # installed outside this script, or one a cask's app installed by updating
  # itself (only its bundle version shows that), would be downgraded, and
  # apps that migrate their data (Signal's database) then refuse to start.
  local on_disk="$installed_version"
  [[ -n $bundle_version ]] && version_lt "$on_disk" "$bundle_version" && on_disk="$bundle_version"
  if [[ -n $on_disk ]] && ! version_lt "$on_disk" "$aged_version"; then
    _info "$label: aged fallback v${aged_version} is not newer than installed v${on_disk} — skipping (would downgrade)"
    rm -f "$tap_file"
    ((_SKIPPED++))
    return
  fi

  # Compute how old the aged commit is, for messaging.
  local aged_age_days
  aged_age_days=$(commit_age_days "$aged_sha" <<<"$commits_json" 2>/dev/null)

  # This only reports what was *found* — installation can still be blocked
  # below by dependents/pinned-deps checks, so don't say "installing" yet.
  _info "$label: latest v${latest_version} only ${age_days}d old — found aged fallback v${aged_version} (${aged_age_days}d old)"

  # Check that Homebrew can load the staged file before anything is
  # uninstalled: a load error found at install time used to leave the
  # formula missing, and restoring it installed the unaged latest.
  if ((! DRY_RUN)) && ! brew info ${is_cask:+--cask} --json=v2 "${AGED_TAP_NAME}/${formula_name}" &>/dev/null; then
    _err "$label: Homebrew cannot load the aged v${aged_version} file, skipping fallback"
    rm -f "$tap_file"
    ((_FAILED++))
    return
  fi

  # Formulas from homebrew/core conflict with same-named formulas in other taps.
  # Uninstall first; skip if other installed packages depend on this one.
  if [[ -z $is_cask ]]; then
    local dependents
    dependents=$(brew uses --installed "$pkg" 2>/dev/null | paste -sd' ' -)
    if [[ -n $dependents ]]; then
      _info "$label: skipping fallback — required by: ${dependents} (wait for it to age)"
      rm -f "$tap_file"
      ((_SKIPPED++))
      return
    fi
    # If any dependency is currently pinned, brew will refuse to install from a
    # different tap that requires the latest version of that dep.
    local blocked_by
    blocked_by=$(comm -12 \
      <(brew deps "$formula_name" 2>/dev/null | sort) \
      <(pinned_formulas | sort) |
      paste -sd' ' -)
    if [[ -n $blocked_by ]]; then
      _info "$label: skipping fallback — pinned dependencies: $blocked_by (wait for them to age)"
      rm -f "$tap_file"
      ((_SKIPPED++))
      return
    fi
  fi

  # Installing the aged file upgrades its outdated dependencies just as
  # `brew upgrade` does, so the same two rules apply: they must have aged,
  # and no outdated installed dependent of theirs may be left behind. The
  # fallback used to check neither (git-delta brought llhttp on 2026-12-22).
  if ! deps_aged "$pkg" "$is_cask"; then
    _info "$label: skipping fallback — unaged dependencies (wait for them to age)"
    rm -f "$tap_file"
    ((_SKIPPED++))
    return
  fi
  if ! dependents_ready "$pkg" "$is_cask"; then
    _info "$label: skipping fallback — a dependency it upgrades has an unaged installed dependent"
    rm -f "$tap_file"
    ((_SKIPPED++))
    return
  fi

  if [[ -z $is_cask ]]; then
    fetch_aged "$label" "$formula_name" "" || {
      rm -f "$tap_file"
      ((_FAILED++))
      return
    }
    if ((DRY_RUN)); then
      _info "[dry-run] would run: brew uninstall --ignore-dependencies --force $pkg" "   "
    else
      # Unpin first so pin state doesn't interfere with uninstall; a failure
      # below pins it again.
      brew unpin "$pkg" 2>/dev/null || true
      # --force removes every installed version: without it, a formula with
      # two kegs keeps the older one and stays registered.
      brew uninstall --ignore-dependencies --force "$pkg" </dev/null 2>/dev/null || {
        _err "$label: uninstall failed, skipping fallback"
        [[ -v _PINNED[$pkg] ]] && brew pin "$pkg" 2>/dev/null
        rm -f "$tap_file"
        ((_FAILED++))
        return
      }
      # Verify brew no longer considers the formula installed (uninstall can exit 0
      # yet leave the keg registered in some edge cases).
      if brew list "$pkg" &>/dev/null; then
        _err "$label: still registered after uninstall, skipping fallback"
        [[ -v _PINNED[$pkg] ]] && brew pin "$pkg" 2>/dev/null
        rm -f "$tap_file"
        ((_FAILED++))
        return
      fi
    fi
  fi

  if ((DRY_RUN)); then
    _info "[dry-run] would run: brew install ${is_cask:+--cask --force }${AGED_TAP_NAME}/${formula_name}" "   "
    ((_FALLBACK_INSTALLED++))
    relink_dependents "$pkg" "$is_cask"
    rm -f "$tap_file"
    return
  fi

  if [[ -n $is_cask ]] && ! fetch_aged "$label" "$formula_name" cask; then
    rm -f "$tap_file"
    ((_FAILED++))
    return
  fi

  _info "$label: installing v${aged_version} (${aged_age_days}d old)"
  local before
  before=$(installed_versions)
  # Casks need --force: the same token is already installed (from another
  # tap), and Homebrew otherwise refuses to install over it. .zshenv's
  # HOMEBREW_NO_INSTALL_UPGRADE=1 would still make that install do nothing,
  # exit 0 and print nothing, since the cask is installed and outdated: the
  # fallbacks counted on 2026-12-22 left rustdesk and antigravity-cli where
  # they were. A formula was uninstalled above, so it is not affected.
  if env -u HOMEBREW_NO_INSTALL_UPGRADE brew install ${is_cask:+--cask --force} "${AGED_TAP_NAME}/${formula_name}" </dev/null; then
    if [[ -n $is_cask ]]; then
      local now_version
      now_version=$(brew list --cask --versions "$formula_name" 2>/dev/null | awk '{print $2}')
      if [[ $now_version != "$aged_version" ]]; then
        _err "$label: the install reported success but left v${now_version:-?} in place of v${aged_version}"
        ((_FAILED++))
        rm -f "$tap_file"
        return
      fi
    else
      brew pin "$formula_name" 2>/dev/null || true
    fi
    ((_FALLBACK_INSTALLED++))
    refresh_outdated_cache
    relink_dependents "$pkg" "$is_cask"
    relink_pulled_in "$pkg" "$before"
  else
    _err "$label: fallback install failed"
    ((_FAILED++))
    # Restore the latest version so the package isn't left missing/broken.
    # The aged file loaded and downloaded beforehand, so this is left for an
    # install that fails for another reason, such as a source build.
    if [[ -z $is_cask ]]; then
      brew install "$pkg" </dev/null 2>/dev/null && {
        _ok "$label: restored latest from homebrew/core" "   "
        refresh_outdated_cache
      }
    else
      brew install --cask --force "$pkg" </dev/null 2>/dev/null && {
        _ok "$label: restored latest cask" "   "
        refresh_outdated_cache
      }
    fi
  fi
  rm -f "$tap_file"
}

# Unpin a formula if its latest version has aged past MIN_AGE_DAYS, or if
# OSV.dev lists a vulnerability for the version it is pinned at (an aged
# fallback from an earlier run must not keep a CVE on disk while the fix
# ages). Called before the main upgrade loop, which then reaches the formula
# through brew outdated: an aged latest upgrades normally, a CVE through the
# bypass. The CVE check does not depend on the GitHub API answering.
unpin_if_aged() {
  local pkg="$1"
  local json tap ruby_path latest repo age_days="" installed reason

  json=$(brew info "$pkg" --json 2>/dev/null) || return
  IFS=$'\x1f' read -r tap ruby_path _ latest _ < <(brew_meta <<<"$json")
  repo=$(tap_to_repo "$tap")
  if [[ -n $repo && -n $ruby_path ]] && fetch_commits "$repo" "$ruby_path" &&
    version_age "$repo" "$ruby_path" "$GH_BODY" "$latest"; then
    age_days=$VERSION_AGE
  fi

  if [[ -n $age_days ]] && ((age_days >= MIN_AGE_DAYS)); then
    reason="latest version now ${age_days}d old"
  else
    installed=$(installed_formula_version "$pkg")
    [[ -n $installed ]] && installed_vulnerable "$pkg" "$installed" || return
    reason="CVE in pinned v${installed}"
  fi

  if ((DRY_RUN)); then
    _info "$pkg: $reason — [dry-run] would unpin"
    _DRY_UNPINNED[$pkg]=1
    ((_UNPINNED++))
  elif brew unpin "$pkg" 2>/dev/null; then
    _ok "$pkg: $reason — unpinned"
    ((_UNPINNED++))
  fi
}

# The aged tap is local and has no origin; drop only that complaint. pipefail
# makes a failed update (offline, broken tap) fail the pipeline: warn and go
# on with the formula data already on disk. --dry-run changes nothing, so it
# skips both the update and the tap and reads the data already on disk.
if ((DRY_RUN)); then
  _info "dry-run — skipping brew update and the aged tap; using the formula data on disk"
else
  if ! brew update </dev/null 2>&1 | { grep -Ev "No remote 'origin' in .*/local/homebrew-aged" || true; }; then
    _warn "brew update failed — checking against the existing formula data"
  fi
  setup_aged_tap
fi
refresh_outdated_cache

_title "Unpinning aged formulas"
mapfile -t pinned < <(brew list --pinned 2>/dev/null)
for pkg in "${pinned[@]}"; do
  unpin_if_aged "$pkg"
done

# Snapshot currently-pinned formulas; used by upgrade_if_aged to skip them fast.
# In --dry-run, exclude formulas unpin_if_aged would have unpinned above (it
# didn't unpin for real), so the rest of the preview reflects a real run.
while IFS= read -r _p; do
  [[ -n $_p && ! -v _DRY_UNPINNED[$_p] ]] && _PINNED[$_p]=1
done < <(brew list --pinned 2>/dev/null)

# Before the upgrades: dependents_ready lets a broken dependent through
_title "Linkage"
scan_broken_linkage
# What was broken before this run, to tell from what it breaks (the summary)
declare -A _BROKEN_BEFORE=()
for _p in "${!_BROKEN[@]}"; do _BROKEN_BEFORE[$_p]=${_BROKEN[$_p]}; done
if ((${#_BROKEN[@]})); then
  _info "${#_BROKEN[@]} installed formula(s) missing a library: ${!_BROKEN[*]}"
else
  _ok "every installed formula finds its libraries"
fi

_title "Formulas"
mapfile -t formulas < <(brew outdated --formula --quiet)
for pkg in "${formulas[@]}"; do
  upgrade_if_aged "$pkg"
done

_title "Casks"
# With HOMEBREW_NO_UPGRADE_AUTO_UPDATES_CASKS set (top of this script),
# `brew outdated` skips auto_updates casks, leaving them to their own updater.
# BREW_UPDATED_CASKS (lib/brew-updated-casks.sh) have that updater turned off
# (Sparkle keys in .chezmoidata/macos.toml, `auto-update = off` in the Ghostty
# config) so they update here, age-gated.
# Other auto_updates casks keep self-updating: pulling them in would reinstall
# an aged version over a newer self-installed one.
mapfile -t casks < <(
  {
    brew outdated --cask --quiet
    brew outdated --cask --quiet --greedy-auto-updates |
      grep -Fx -f <(printf '%s\n' "${BREW_UPDATED_CASKS[@]}")
  } | sort -u
)
for cask in "${casks[@]}"; do
  upgrade_if_aged "$cask" cask
done

_title "Cleanup"
# Formulas no longer needed as dependencies, and old versions and downloads.
# Kept here because topgrade's brew cleanup runs only in its own brew steps,
# which this script replaces.
if ((DRY_RUN)); then
  _info "[dry-run] would run: brew autoremove, brew cleanup" "   "
else
  brew autoremove || {
    _warn "brew autoremove failed"
    ((_WARNED++))
  }
  brew cleanup || {
    _warn "brew cleanup failed"
    ((_WARNED++))
  }
fi

# rebuild_command FORMULA: the command that rebuilds a formula missing a
# library. brew reinstall refuses a pinned formula, and installs the latest
# version (of an outdated one too), which needs the latest of each pinned
# dependency: unpin those first.
rebuild_command() {
  local pkg="$1" pinned
  formula_deps "$pkg"
  pinned=$(comm -12 <(printf '%s\n' "$pkg" "${DEPS[@]}" | sort -u) <(pinned_formulas | sort) | paste -sd' ' -)
  echo "${pinned:+brew unpin $pinned && }brew reinstall $pkg"
}

# Every installed formula again: an upgrade or relink above may have rebuilt
# one that was broken, and none of them may have broken another. One broken
# by this run fails it, so topgrade reports the step.
scan_broken_linkage
if ((${#_BROKEN[@]})); then
  _title "Still broken"
  for _p in "${!_BROKEN[@]}"; do
    if [[ -v _BROKEN_BEFORE[$_p] ]]; then
      _warn "$_p: missing ${_BROKEN[$_p]} — it fails to start until rebuilt"
      ((_WARNED++))
    else
      _err "$_p: missing ${_BROKEN[$_p]} since this run — it fails to start until rebuilt"
      ((_FAILED++))
    fi
    _hint "rebuild it now, ahead of the age gate, with" "$(rebuild_command "$_p")"
  done
fi

_title "Summary"
((DRY_RUN)) && _info "dry-run — no changes were made; counts reflect what would have happened"
# shellcheck disable=SC2154 # _c_* colors come from lib/log.sh
{
  _count "Upgraded (age-gated):" "${_UPGRADED}" "$_c_ok"
  _count "Upgraded (CVE bypass):" "${_CVE_BYPASSED}" "$_c_ok"
  _count "Fallback installs:" "${_FALLBACK_INSTALLED}" "$_c_ok"
  _count "Unpinned (aged or CVE):" "${_UNPINNED}" "$_c_ok"
  _count "Skipped:" "${_SKIPPED}" "$_c_dim"
  _count "Warnings:" "${_WARNED}" "$_c_warn"
  _count "Failed:" "${_FAILED}" "$_c_red"
}

# Non-zero exit when an upgrade failed, so topgrade reports the step as failed.
((_FAILED == 0))
