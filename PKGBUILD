# Maintainer: Guy Chait <53366531+gchait@users.noreply.github.com>
pkgname=autocake
pkgver=0.2.1
pkgrel=1
pkgdesc="Fully automated SQM (cake) bandwidth tuner for Linux Wi-Fi workstations"
arch=('any')
url="https://github.com/gchait/autocake"
license=('MIT')
depends=('bash' 'iproute2' 'curl')
# No makedepends: building from the AUR assumes base-devel, which has them all.
source=("${pkgname}-${pkgver}.tar.gz::${url}/archive/v${pkgver}.tar.gz")
# publish.sh fills in the real hash in the AUR's copy.
sha256sums=('SKIP')
install=${pkgname}.install

package() {
  cd "${pkgname}-${pkgver}"

  # README.md explains the paths under Install.
  make install \
    DESTDIR="${pkgdir}" \
    PREFIX=/usr \
    SYSTEMDDIR=/usr/lib/systemd/system

  install -Dm644 LICENSE "${pkgdir}/usr/share/licenses/${pkgname}/LICENSE"
  install -Dm644 README.md "${pkgdir}/usr/share/doc/${pkgname}/README.md"
}
