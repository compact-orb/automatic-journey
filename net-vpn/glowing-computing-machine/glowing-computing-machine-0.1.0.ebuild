# Copyright 2026 Gentoo Authors
# Distributed under the terms of the GNU General Public License v2

EAPI=8

inherit systemd toolchain-funcs

DESCRIPTION="Windscribe WireGuard split-tunneler, P2P mesh, Unbound DoT DNS, and control server"
HOMEPAGE="https://github.com/compact-orb/glowing-computing-machine"
SRC_URI="https://github.com/compact-orb/glowing-computing-machine/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz"

LICENSE="MIT"
SLOT="0"
KEYWORDS="~amd64 ~arm64"
IUSE="test"
RESTRICT="!test? ( test )"

RDEPEND="
	acct-group/gcm-control
	acct-user/gcm-control
	app-misc/jq
	dev-db/sqlite:=
	dev-libs/openssl:=
	net-dns/unbound
	net-firewall/nftables
	net-misc/curl[ssl]
	net-vpn/wireguard-tools
	sys-apps/iproute2
	sys-apps/systemd[resolvectl]
"
DEPEND="
	${RDEPEND}
	dev-cpp/nlohmann_json
	dev-libs/boost
"
BDEPEND="
	test? ( dev-lang/python )
	virtual/pkgconfig
"

src_compile() {
	emake \
		CXX="$(tc-getCXX)" \
		control-server
}

src_test() {
	emake \
		CXX="$(tc-getCXX)" \
		-C control-server test-unit
	./tests/lint.sh || die
	./tests/unit_hashed_cidr.sh || die
	./tests/test_windscribe_api.sh || die
	./tests/test_p2p_control.sh || die
}

src_install() {
	emake \
		BINDIR="${EPREFIX}/usr/bin" \
		CONTROL_GROUP="gcm-control" \
		DESTDIR="${D}" \
		LIBDIR="${EPREFIX}/usr/lib/gcm" \
		LOCALSTATEDIR="${EPREFIX}/var" \
		NM_CONFDIR="${EPREFIX}/etc/NetworkManager/conf.d" \
		PREFIX="${EPREFIX}/usr" \
		SYSCONFDIR="${EPREFIX}/etc" \
		SYSCTL_CONFDIR="${EPREFIX}/etc/sysctl.d" \
		SYSTEMD_UNITDIR="${EPREFIX}$(systemd_get_systemunitdir)" \
		install
	dodoc README.md
}

pkg_postinst() {
	if [[ -z "${ROOT}" ]]; then
		if command -v sysctl >/dev/null 2>&1; then
			sysctl --load "${EROOT}/etc/sysctl.d/90-gcm.conf" \
				>/dev/null 2>&1 || true
		fi
		if command -v nmcli >/dev/null 2>&1; then
			nmcli general reload >/dev/null 2>&1 || true
		fi
		if systemd_is_booted; then
			systemctl daemon-reload >/dev/null 2>&1 || true
		fi
	fi

	elog "Quick setup:"
	elog "  1. Edit ${EROOT}/etc/gcm/config.env and ${EROOT}/etc/gcm/excludes.cidr"
	elog "  2. Authenticate Windscribe: gcm login (or set WS_INET_ENABLED=0 for P2P-only)"
	elog "  3. Start tunnel: systemctl enable --now gcm-tunnel.service"
	elog "  4. Control server secrets go in ${EROOT}/etc/gcm-control/{control,bootstrap}.secret (0600)"
}
