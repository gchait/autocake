#!/usr/bin/env bash
# Prepare an AUR submission, pausing for each step you do yourself. It pushes
# to neither GitHub nor the AUR.
#
# Usage: ./publish.sh [VERSION]
#   VERSION defaults to pkgver in PKGBUILD.
#
# Needs git, curl, sha256sum, awk and makepkg, so run it on Arch.

set -euo pipefail

REPO_ROOT=$(cd "$(dirname "$0")" && pwd)
cd "${REPO_ROOT}"

PKGVER=$(awk -F= '/^pkgver=/{print $2; exit}' PKGBUILD)
VERSION="${1:-${PKGVER}}"
TAG="v${VERSION}"

# From PKGBUILD, so that a fork only has to change it there.
REPO_URL=$(awk -F'"' '/^url=/{print $2; exit}' PKGBUILD)

step() { printf '\n=== %s ===\n' "$*"; }
prompt() {
  printf '%s ' "$*"
  read -r _
}

step "Preflight"
[ -f PKGBUILD ] || {
  echo "ERROR: run from repo root" >&2
  exit 1
}
BRANCH=$(git rev-parse --abbrev-ref HEAD)
[ "${BRANCH}" = main ] || {
  echo "ERROR: on branch ${BRANCH}, not main" >&2
  exit 1
}
[ -z "$(git status --porcelain)" ] || {
  echo "ERROR: working tree dirty; commit or stash first" >&2
  exit 1
}
[ "${PKGVER}" = "${VERSION}" ] || {
  echo "ERROR: PKGBUILD pkgver=${PKGVER} differs from requested ${VERSION}" >&2
  exit 1
}
echo "OK: clean tree, on main, PKGBUILD pkgver=${VERSION}"

step "Local tag ${TAG}"
if git rev-parse --verify --quiet "refs/tags/${TAG}" > /dev/null; then
  echo "tag ${TAG} already exists locally, reusing"
else
  git tag -a "${TAG}" -m "autocake ${TAG}"
  echo "created annotated tag ${TAG}"
fi

step "Push tag to GitHub"
echo "Run this yourself (in any terminal):"
echo "    git push origin ${TAG}"
prompt "Press Enter once the tag is pushed (Ctrl-C to abort)."

step "Verify GitHub serves the tarball"
TARBALL_URL="${REPO_URL}/archive/refs/tags/${TAG}.tar.gz"
TARBALL_PATH="/tmp/autocake-${TAG}.tar.gz"
HTTP=$(curl -fsSL -o "${TARBALL_PATH}" -w '%{http_code}' "${TARBALL_URL}" 2> /dev/null || echo "fail")
if [ "${HTTP}" != 200 ]; then
  echo "ERROR: tarball not reachable (HTTP ${HTTP}) at:" >&2
  echo "    ${TARBALL_URL}" >&2
  echo "Did you push the tag?" >&2
  exit 1
fi
SHA=$(sha256sum "${TARBALL_PATH}" | awk '{print $1}')
echo "tarball OK"
echo "sha256: ${SHA}"

# The real hash goes only into the AUR's copy of PKGBUILD.
step "Stage AUR repo at /tmp/autocake-aur"
AURDIR="/tmp/autocake-aur"
rm -rf "${AURDIR}"
git clone "ssh://aur@aur.archlinux.org/autocake.git" "${AURDIR}" || {
  echo "ERROR: AUR clone failed. Verify your SSH key is registered at" >&2
  echo "  https://aur.archlinux.org/account/" >&2
  exit 1
}
cp PKGBUILD autocake.install "${AURDIR}/"
awk -v sha="${SHA}" '
  /^sha256sums=/ { print "sha256sums=('"'"'" sha "'"'"')"; next }
  { print }
' "${AURDIR}/PKGBUILD" > "${AURDIR}/PKGBUILD.tmp" && mv "${AURDIR}/PKGBUILD.tmp" "${AURDIR}/PKGBUILD"

step "Generate .SRCINFO"
(cd "${AURDIR}" && makepkg --printsrcinfo > .SRCINFO)

step "Push to AUR (run yourself)"
cat << EOF
cd ${AURDIR}
git add PKGBUILD .SRCINFO autocake.install
git commit -m "Release ${VERSION}"
git push
EOF
