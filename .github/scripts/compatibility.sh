#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Run from the checkout root on Linux x86-64. Keep dependencies out of ELPA.
set -euo pipefail

source .github/scripts/terminal-pins.sh
ghostel_ref=$ghostel_pin
export HARQIN_PROFILE=${1:-pinned}
case $HARQIN_PROFILE in
  pinned) herdrel_ref=$herdrel_pin ;;
  legacy) herdrel_ref=3200202252a50f8396f13af05eef9c55dfd6bf14 ;;
  upstream)
    ghostel_ref=${GHOSTEL_HEAD:-HEAD}
    herdrel_ref=${HERDREL_HEAD:-HEAD}
    ;;
  *) echo "Usage: $0 [pinned|legacy|upstream]" >&2; exit 2 ;;
esac

work=$(mktemp -d "${RUNNER_TEMP:-/tmp}/harqin-ci.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
export GIT_TERMINAL_PROMPT=0

# Fetch a single commit per dependency and record the resolved revision.
checkout() {
  local dir="$work/$1" repo="$2" ref="$3"
  git init -q "$dir"
  git -C "$dir" fetch -q --depth=1 --no-tags "https://github.com/$repo.git" "$ref"
  git -C "$dir" checkout -q --detach FETCH_HEAD
  printf '%s %s\n' "$repo" "$(git -C "$dir" rev-parse HEAD)"
}

checkout herdrel ChyuWei/herdrel "$herdrel_ref"
checkout ghostel dakra/ghostel "$ghostel_ref"
checkout compat emacs-compat/compat 90880f81419577e1d3f68424d2a3adf31e6d663e
checkout avy abo-abo/avy 933d1f36cca0f71e4acb5fac707e9ae26c536264
checkout meow meow-edit/meow aa8aec19e70369b547176e625f5b95c4a8565e8e

# The release module must match the Ghostel Lisp bridge.
module="$work/ghostel/ghostel-module.so"
curl -fsSL --retry 3 --proto '=https' \
  https://github.com/dakra/ghostel/releases/download/v0.68.0/ghostel-module-x86_64-linux.so \
  -o "$module"
printf '%s  %s\n' 702105178762519de6ff8dab178b9b131610dd9ee0d44626bd0197f121d96536 "$module" | sha256sum -c -
echo 0.68.0 > "$work/ghostel/ghostel-module.version"

# A final empty path component retains the Emacs built-ins, including Transient.
export HOME="$work/home" EMACS_PACKAGE_DIR="$work/elpa"
mkdir -p "$HOME" "$EMACS_PACKAGE_DIR"
export EMACSLOADPATH="$work/herdrel:$work/ghostel/lisp:$work/compat:$work/avy:$work/meow:"
"${EMACS:-emacs}" -Q --batch --eval "(progn
  (require 'herdrel)
  (require 'avy)
  (require 'meow)
  (setq ghostel-module-auto-install nil)
  (herdrel-vt-ensure-ghostel)
  (message \"Ghostel module %s, minimum %s\" (ghostel--module-version) ghostel--minimum-module-version)
  (when (version< (ghostel--module-version) ghostel--minimum-module-version)
    (error \"Ghostel requires a newer native module\"))
  (message \"Verified Herdrel and Ghostel on Emacs %s\" emacs-version))" \
  -l .github/scripts/check-terminal-api.el
make test
