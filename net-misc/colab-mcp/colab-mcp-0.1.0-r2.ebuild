# Copyright 2026 Gentoo Authors
# Distributed under the terms of the GNU General Public License v2

EAPI=8

DISTUTILS_USE_PEP517=setuptools
PYTHON_COMPAT=( python3_{11..14} )

inherit distutils-r1 systemd

DESCRIPTION="Single-user MCP broker for Google Colab, tokens, and Bunny S3"
HOMEPAGE="https://github.com/compact-orb/laughing-octo-spork"
SRC_URI="
	https://github.com/compact-orb/laughing-octo-spork/archive/refs/tags/v${PV}.tar.gz -> ${P}.tar.gz
"
S="${WORKDIR}/laughing-octo-spork-${PV}"

LICENSE="Unlicense"
SLOT="0"
KEYWORDS="~amd64 ~arm64"

RDEPEND="dev-python/cryptography[${PYTHON_USEDEP}]"

distutils_enable_tests unittest

python_install_all() {
	distutils-r1_python_install_all
	systemd_dounit "${FILESDIR}/${PN}.service"

	keepdir "/etc/${PN}"
	fperms 0700 "/etc/${PN}"
	fowners root:root "/etc/${PN}"
}

pkg_postinst() {
	if [[ -z ${REPLACING_VERSIONS} ]]; then
		elog "Create /etc/${PN}/colab_adc.json (root:root, mode 0600) with"
		elog "type=authorized_user and quota_project_id before starting"
		elog "${PN}.service (startup is skipped via ConditionPathExists="
		elog "when colab_adc.json is missing)."
		elog "Optional providers: gcp_sa.json, github_app.{json,pem},"
		elog "and bunny_s3.json in /etc/${PN}/ (root:root, mode 0600)."
		elog "Credential files in /etc/${PN}/ must be regular files"
		elog "(systemd LoadCredential=ID:DIR ignores symlinks)."
		elog "Optionally configure non-secret settings in /etc/${PN}.env."
		elog "Then enable the service:"
		elog "  systemctl enable --now ${PN}.service"
	else
		local v
		for v in ${REPLACING_VERSIONS}; do
			if ver_test "${v}" -lt 0.1.0-r2; then
				ewarn "Upgrading ${PN} to 0.1.0-r2 moves the optional"
				ewarn "EnvironmentFile path from /etc/${PN}/${PN}.env"
				ewarn "to /etc/${PN}.env. Move any existing env file"
				ewarn "before restarting ${PN}.service."
				break
			fi
		done
	fi
}
