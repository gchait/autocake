#!/usr/bin/env bash
# Install the latest release of autocake with `make install`, or remove it.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/gchait/autocake/main/install.sh | sudo bash
#   curl -fsSL https://raw.githubusercontent.com/gchait/autocake/main/install.sh | sudo bash -s -- uninstall
#
# Reads:
#   PREFIX            install root (default: /usr/local)
#   SYSTEMDDIR        unit directory (default: /etc/systemd/system)
#   AUTOCAKE_VERSION  tag to install (default: the latest)

set -euo pipefail

REPO="gchait/autocake"
PREFIX="${PREFIX:-/usr/local}"
SYSTEMDDIR="${SYSTEMDDIR:-/etc/systemd/system}"
BINDIR="${PREFIX}/bin"
ACTION="${1:-install}"

if [ "$(id -u)" -ne 0 ]; then
  command -v sudo > /dev/null 2>&1 || {
    echo "ERROR: must run as root, and sudo is not available" >&2
    exit 1
  }
  SUDO=sudo
else
  SUDO=
fi

case "${ACTION}" in
install)
  for cmd in curl tar make install sed; do
    command -v "${cmd}" > /dev/null 2>&1 || {
      echo "ERROR: missing dependency: ${cmd}" >&2
      exit 1
    }
  done

  VERSION="${AUTOCAKE_VERSION:-latest}"
  if [ "${VERSION}" = latest ]; then
    # The tag feed needs neither a GitHub Release nor the rate-limited API. Only
    # v<digit> tags count, since a floating tag such as `nightly` could come
    # first.
    VERSION=$(curl -fsSL "https://github.com/${REPO}/tags.atom" |
      grep -oE '/releases/tag/v[0-9][^"]*' |
      sed -n '1s|/releases/tag/||p')
    if [ -z "${VERSION}" ]; then
      echo "ERROR: cannot resolve latest tag; set AUTOCAKE_VERSION explicitly" >&2
      exit 1
    fi
  fi
  PKGVER="${VERSION#v}"

  TMP=$(mktemp -d)
  trap 'rm -rf "${TMP}"' EXIT

  echo "Downloading autocake ${VERSION}..."
  curl -fsSL "https://github.com/${REPO}/archive/refs/tags/${VERSION}.tar.gz" |
    tar -xz -C "${TMP}"
  cd "${TMP}/autocake-${PKGVER}"

  echo "Installing to ${BINDIR} (unit at ${SYSTEMDDIR})..."
  ${SUDO} make install PREFIX="${PREFIX}" SYSTEMDDIR="${SYSTEMDDIR}"

  # Needed when this replaces a unit systemd has already loaded.
  ${SUDO} systemctl daemon-reload 2> /dev/null || true

  cat << EOF

autocake ${VERSION} installed.
  Run on demand:        sudo autocake
  Tear down shaping:    sudo autocake-off
  Apply at every boot:  sudo systemctl enable --now autocake.service

EOF
  ;;
uninstall)
  echo "Removing autocake from ${BINDIR}..."
  ${SUDO} systemctl disable --now autocake.service 2> /dev/null || true
  ${SUDO} rm -f "${BINDIR}/autocake" "${BINDIR}/autocake-off"
  ${SUDO} rm -f "${SYSTEMDDIR}/autocake.service"
  ${SUDO} systemctl daemon-reload 2> /dev/null || true
  echo "Removed."
  ;;
*)
  echo "Usage: install.sh [install|uninstall]" >&2
  exit 1
  ;;
esac
