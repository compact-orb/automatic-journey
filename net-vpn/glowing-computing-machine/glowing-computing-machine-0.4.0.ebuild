# Copyright 2026 Gentoo Authors
# Distributed under the terms of the GNU General Public License v2

EAPI=8

PYTHON_COMPAT=( python3_{11..14} )
PYTHON_REQ_USE="sqlite"

inherit python-any-r1 systemd toolchain-funcs

DESCRIPTION="Windscribe WireGuard split-tunneler, P2P mesh, Unbound DoT DNS, and control server"
HOMEPAGE="https://github.com/compact-orb/glowing-computing-machine"
SRC_URI="https://github.com/compact-orb/glowing-computing-machine/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz"

LICENSE="Unlicense"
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
	sys-apps/systemd
"
DEPEND="
	${RDEPEND}
	dev-cpp/nlohmann_json
	dev-libs/boost
"
BDEPEND="
	test? (
		${PYTHON_DEPS}
		app-misc/jq
		dev-libs/openssl
		net-misc/curl[ssl]
		net-vpn/wireguard-tools
	)
"

pkg_setup() {
	if use test; then
		python-any-r1_pkg_setup
	fi
}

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
	"${EPYTHON}" -m unittest discover -s tests -p "test_*.py" -v || die
}

src_install() {
	local unitdir
	unitdir="$(systemd_get_systemunitdir)"
	emake \
		BINDIR="${EPREFIX}/usr/bin" \
		CONTROL_GROUP="gcm-control" \
		DESTDIR="${D}" \
		LIBDIR="${EPREFIX}/usr/lib/gcm" \
		LOCALSTATEDIR="${EPREFIX}/var" \
		NM_CONFDIR="${EPREFIX}/etc/NetworkManager/conf.d" \
		NM_DISPATCHERDIR="${EPREFIX}/usr/lib/NetworkManager/dispatcher.d" \
		PREFIX="${EPREFIX}/usr" \
		SYSCONFDIR="${EPREFIX}/etc" \
		SYSCTL_CONFDIR="${EPREFIX}/etc/sysctl.d" \
		SYSTEMD_UNITDIR="${EPREFIX}${unitdir#"${EPREFIX}"}" \
		SYSUSERSDIR="${EPREFIX}/usr/lib/sysusers.d" \
		install
	# Account creation is handled by acct-user/gcm-control and
	# acct-group/gcm-control rather than systemd-sysusers.
	rm -f "${ED}/usr/lib/sysusers.d/gcm-control.conf" || die
	dodoc README.md
}

pkg_postinst() {
	if [[ -z "${ROOT}" ]]; then
		if command -v sysctl >/dev/null 2>&1; then
			sysctl --load "${EROOT%/}/etc/sysctl.d/90-gcm.conf" >/dev/null \
				|| ewarn "sysctl --load ${EROOT%/}/etc/sysctl.d/90-gcm.conf failed; run manually."
		fi
		if command -v nmcli >/dev/null 2>&1 \
			&& systemd_is_booted \
			&& systemctl is-active --quiet NetworkManager.service 2>/dev/null
		then
			nmcli general reload \
				|| ewarn "nmcli general reload failed; run manually."
		fi
		if systemd_is_booted; then
			systemctl daemon-reload \
				|| ewarn "systemctl daemon-reload failed; run manually."
		fi
	fi

	elog "Quick setup:"
	elog "  1. Edit ${EROOT%/}/etc/gcm/config.env and ${EROOT%/}/etc/gcm/excludes.cidr"
	elog "  2. Authenticate Windscribe: gcm login (and gcm p2p login if WS_P2P_ENABLED=1)"
	elog "  3. For P2P, place bootstrap.secret and control.secret in ${EROOT%/}/etc/gcm/ (0600), then run: gcm p2p register --control-url <url>"
	elog "  4. Enable & start tunnel: gcm connect"
	elog "  5. Control server uses ${EROOT%/}/etc/gcm-control/{bootstrap,control}.secret and ${EROOT%/}/etc/gcm-control/config.env (0600)"
	elog "  6. Optional early-boot lockdown: systemctl enable gcm-boot-killswitch.service (unlock with gcm disconnect)"
	elog "Note: upgrades do not auto-restart active gcm services; restart gcm-tunnel / gcm-control manually when ready."
}
