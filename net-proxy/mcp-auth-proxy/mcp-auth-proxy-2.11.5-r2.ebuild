# Copyright 2026 Gentoo Authors
# Distributed under the terms of the GNU General Public License v2

EAPI=8

inherit go-module systemd

DESCRIPTION="OAuth2/OIDC and password authenticating reverse proxy for MCP"
HOMEPAGE="https://github.com/sigbit/mcp-auth-proxy"
SRC_URI="
	https://github.com/sigbit/${PN}/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz
	https://github.com/compact-orb/automatic-journey/releases/download/deps/${PN}-${PV}/${P}-deps.tar.xz
"

LICENSE="MIT"
# Dependent Go module licenses
LICENSE+=" Apache-2.0 BSD BSD-2 ISC MPL-2.0"
SLOT="0"
KEYWORDS="~amd64 ~arm64"

BDEPEND=">=dev-lang/go-1.26.2"

src_compile() {
	local -x CGO_ENABLED=0
	ego build -trimpath -o "${PN}" .
}

src_install() {
	dobin "${PN}"
	einstalldocs
	systemd_dounit "${FILESDIR}/${PN}.service"
	systemd_dounit "${FILESDIR}/${PN}@.service"

	keepdir "/etc/${PN}"
	fperms 0750 "/etc/${PN}"
	fowners root:root "/etc/${PN}"
}

pkg_postinst() {
	if [[ -z ${REPLACING_VERSIONS} ]]; then
		elog "Configure non-secret settings in /etc/${PN}/${PN}.env"
		elog "(including MCP_AUTH_PROXY_TARGET=http://127.0.0.1:8001)"
		elog "and secrets (for example PASSWORD_HASH) in /etc/${PN}/secrets.env"
		elog "with mode 0600, owned by root:root (required by"
		elog "ConditionPathExists= on ${PN}.service)."
		elog "Then enable the service:"
		elog "  systemctl enable --now ${PN}.service"
		elog "For additional instances use ${PN}@<instance>.service with"
		elog "/etc/${PN}/<instance>.env and /etc/${PN}/<instance>.secrets.env"
		elog "(both required by ConditionPathExists=; secrets must be"
		elog "root:root, mode 0600)."
		elog "Each <instance>.env must set a unique LISTEN address to avoid"
		elog "colliding with port 8002 on ${PN}.service."
	fi
}
