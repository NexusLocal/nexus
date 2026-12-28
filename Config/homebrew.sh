#!/bin/bash
# Gives a published release to Homebrew: it writes the recipe and the README of Config/Homebrew
# and .github/SECURITY.md into the repository NexusLocal/homebrew-tap, which accepts only signed
# commits. Config/release.sh runs it as its last step.
# Usage: Config/homebrew.sh 1.6.0
# Add --test to write and check the files, sign a commit in a temporary folder and push nothing.

set -euo pipefail

VERSION="${1:?Give the version, for example: Config/homebrew.sh 1.6.0}"
MODE="${2:-}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
RECIPE="$WORK/tap/Casks/nexus-app.rb"
trap 'rm -rf "$WORK"' EXIT

if [ -n "$MODE" ] && [ "$MODE" != "--test" ]; then
    echo "Unknown option $MODE. The only option is --test."
    exit 1
fi

EMAIL="$(git -C "$ROOT" config user.email)"
SIGNING_KEY="$(git -C "$ROOT" config --type=path user.signingkey)" || {
    echo "This repository has no SSH key for signed commits. Set user.signingkey."
    exit 1
}
echo "$EMAIL $(cat "$SIGNING_KEY")" > "$WORK/signers"

# The checksum of the file that a user downloads, not of the file on this Mac.
curl -fsSL -o "$WORK/Nexus.dmg" "https://github.com/NexusLocal/nexus/releases/download/v$VERSION/Nexus.dmg"
CHECKSUM="$(shasum -a 256 "$WORK/Nexus.dmg" | cut -d' ' -f1)"

if [ "$MODE" = "--test" ]; then
    git init -q "$WORK/tap"
else
    # The same SSH name of GitHub as this repository.
    git clone -q "$(git -C "$ROOT" remote get-url origin | sed 's|/nexus\.git$|/homebrew-tap.git|')" "$WORK/tap"
fi

mkdir -p "$WORK/tap/Casks" "$WORK/tap/.github"
cp "$ROOT/Config/Homebrew/README.md" "$WORK/tap/README.md"
cp "$ROOT/.github/SECURITY.md" "$WORK/tap/.github/SECURITY.md"
sed -e "s/^  version \"0\.0\.0\"$/  version \"$VERSION\"/" \
    -e "s/^  sha256 \"0*\"$/  sha256 \"$CHECKSUM\"/" \
    "$ROOT/Config/Homebrew/nexus-app.rb" > "$RECIPE"

grep -qx "  version \"$VERSION\"" "$RECIPE"
grep -qx "  sha256 \"$CHECKSUM\"" "$RECIPE"
brew style "$RECIPE"

git -C "$WORK/tap" add -A

if git -C "$WORK/tap" diff --cached --quiet; then
    echo "Homebrew has Nexus $VERSION already."
    exit 0
fi

git -C "$WORK/tap" \
    -c user.name="$(git -C "$ROOT" config user.name)" \
    -c user.email="$EMAIL" \
    -c gpg.format=ssh \
    -c user.signingkey="$SIGNING_KEY" \
    commit -q -S -m "Nexus $VERSION"
git -C "$WORK/tap" -c gpg.ssh.allowedSignersFile="$WORK/signers" verify-commit HEAD

if [ "$MODE" = "--test" ]; then
    cat "$RECIPE"
    echo "Nothing is pushed."
    exit 0
fi

git -C "$WORK/tap" push -q origin HEAD:main
echo "Homebrew has Nexus $VERSION: brew install --cask nexuslocal/tap/nexus-app"
