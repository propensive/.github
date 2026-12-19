#!/usr/bin/env bash
#
# Install the commands this repository runs, at no less than the versions named in etc/tools
# (see deps.py): each is an application released from propensive/<name> with an `install.sh`
# asset — the installer https://propensive.dev/<name> serves — which downloads the executable
# for this machine, verifies its digest and puts it on the path. A tool whose release has no
# installer (a compiler plugin, say) is a jar, installed by sync-deps.sh instead, and is
# skipped here.
#
# A version in etc/tools is a MINIMUM for a command: one already on the path which says, to
# `--version`, that it is that version or a later one is left as it is, so that a machine keeps
# one installation of each tool, whichever repository it is working in, and never has a newer
# one replaced by an older. A command which is missing, older, or does not say what it is, is
# installed at the version named — which is therefore what a clean machine, such as CI's, runs.
#
# Usage: etc/shared tools.sh          (or `make tools`)
#
# Environment: TOOLS_EXACT=1 installs the version named whatever is on the path, as a clean
# machine would have it. The installers honour their own (PREFIX, for one); see each release's
# notes.

set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

# The version the command `$1` on the path says it is — the last dotted number `--version`
# prints — or nothing, if there is no such command or it says none.
present() {
  command -v "$1" >/dev/null 2>&1 || return 0
  "$1" --version 2>/dev/null </dev/null | grep -oE '[0-9]+(\.[0-9]+)+' | tail -n 1 || true
}

# Whether version `$1` is at least version `$2`, by their numbers in turn; one absent is 0.
atleast() {
  local IFS=.
  local -a have=($1) want=($2)
  local i h w
  for ((i = 0; i < ${#have[@]} || i < ${#want[@]}; i++)); do
    h=${have[i]:-0}
    w=${want[i]:-0}
    if ((10#$h > 10#$w)); then return 0; fi
    if ((10#$h < 10#$w)); then return 1; fi
  done
  return 0
}

installed=0
kept=0
while IFS=$'\t' read -r repo version; do
  [[ -z "$repo" ]] && continue
  name=${repo##*/}

  if [[ -z "${TOOLS_EXACT:-}" ]]; then
    found=$(present "$name")
    if [[ -n "$found" ]] && atleast "$found" "$version"; then
      echo "tools: $name $found is installed, which is at least $version"
      kept=$((kept + 1))
      continue
    fi
  fi

  url="https://github.com/$repo/releases/download/$version/install.sh"
  if ! curl -fsSL -o "/tmp/$name-install-$version.sh" "$url" 2>/dev/null; then
    echo "tools: $repo $version has no install.sh; a jar-only tool, left to sync-deps.sh"
    continue
  fi
  echo "tools: installing $name $version"
  sh "/tmp/$name-install-$version.sh"
  installed=$((installed + 1))
done < <("$PROPENSIVE_SHARED" deps.py tools)

echo "tools: $installed commands installed from etc/tools, $kept already recent enough"
