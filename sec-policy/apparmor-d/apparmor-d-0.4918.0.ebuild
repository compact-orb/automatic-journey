# Copyright 2026 Gentoo Authors
# Distributed under the terms of the GNU General Public License v2

EAPI=8

inherit go-module shell-completion systemd

EGO_SUM=(
	"github.com/davecgh/go-spew v1.1.0/go.mod"
	"github.com/davecgh/go-spew v1.1.1"
	"github.com/davecgh/go-spew v1.1.1/go.mod"
	"github.com/fsnotify/fsnotify v1.10.1"
	"github.com/fsnotify/fsnotify v1.10.1/go.mod"
	"github.com/pmezard/go-difflib v1.0.0"
	"github.com/pmezard/go-difflib v1.0.0/go.mod"
	"github.com/stretchr/objx v0.1.0/go.mod"
	"github.com/stretchr/objx v0.4.0/go.mod"
	"github.com/stretchr/objx v0.5.0/go.mod"
	"github.com/stretchr/objx v0.5.2/go.mod"
	"github.com/stretchr/testify v1.11.1"
	"github.com/stretchr/testify v1.11.1/go.mod"
	"github.com/stretchr/testify v1.7.1/go.mod"
	"github.com/stretchr/testify v1.8.0/go.mod"
	"github.com/stretchr/testify v1.8.4/go.mod"
	"golang.org/x/sys v0.47.0"
	"golang.org/x/sys v0.47.0/go.mod"
	"gopkg.in/check.v1 v0.0.0-20161208181325-20d25e280405/go.mod"
	"gopkg.in/ini.v1 v1.67.3"
	"gopkg.in/ini.v1 v1.67.3/go.mod"
	"gopkg.in/yaml.v3 v3.0.0-20200313102051-9f266ea9e77c/go.mod"
	"gopkg.in/yaml.v3 v3.0.1"
	"gopkg.in/yaml.v3 v3.0.1/go.mod"
)
go-module_set_globals

MY_PN="apparmor.d"
MY_P="${MY_PN}-${PV}"

DESCRIPTION="Full set of AppArmor profiles and abstractions from apparmor.d"
HOMEPAGE="https://github.com/roddhjav/apparmor.d"
SRC_URI="
	https://github.com/roddhjav/${MY_PN}/releases/download/v${PV}/${MY_P}.tar.gz
	${EGO_SUM_SRC_URI}
"

LICENSE="GPL-2"
SLOT="0"
KEYWORDS="~amd64 ~arm64"
IUSE="+tools"
# Upstream tests require a live AppArmor kernel/parser and Debian-specific paths
RESTRICT="test"

RDEPEND="
	>=sys-apps/apparmor-5.0
	sec-policy/apparmor-profiles[minimal]
"
BDEPEND="
	dev-lang/go
"

S="${WORKDIR}/${MY_P}"

PATCHES=(
	"${FILESDIR}/${P}-fix-directives-order.patch"
)

src_prepare() {
	default

	local f
	local -a sshd_profiles=(
		apparmor.d/groups/ssh/sshd
		apparmor.d/groups/ssh/sshd-session
		apparmor.d/groups/ssh/sshd-auth
	)
	local -a ssh_helper_profiles=(
		apparmor.d/groups/ssh/ssh
		apparmor.d/groups/ssh/ssh-keygen
		apparmor.d/groups/ssh/ssh-sk-helper
	)

	# Gentoo net-misc/openssh installs helpers in /usr/lib64/misc
	sed -i -e 's|{openssh,ssh}|{openssh,ssh,misc}|g' \
		"${sshd_profiles[@]}" || die "failed to patch sshd paths"
	for f in "${sshd_profiles[@]}"; do
		grep -qF '{openssh,ssh,misc}' "${f}" \
			|| die "failed to verify sshd path patch in ${f}"
	done

	sed -i -e 's|{,ssh/}|{,ssh/,misc/}|g' \
		"${ssh_helper_profiles[@]}" || die "failed to patch ssh helper paths"
	for f in "${ssh_helper_profiles[@]}"; do
		grep -qF '{,ssh/,misc/}' "${f}" \
			|| die "failed to verify ssh helper path patch in ${f}"
	done

	# Include ARM64 tokens in @{arch} for aarch64 hosts
	sed -i -e 's|^@{arch}=x86\[-_\]64 x64 amd64 i386 i686$|& aarch64 arm64|' \
		apparmor.d/tunables/multiarch.d/system || die "failed to patch @{arch}"
	grep -q 'aarch64' apparmor.d/tunables/multiarch.d/system \
		|| die "failed to verify @{arch} patch"
}

src_compile() {
	ego build -o bin/prebuild ./cmd/prebuild

	# apparmor.d has no native Gentoo target; DISTRIBUTION=arch matches
	# Gentoo's merged-usr systemd layout best for AppArmor 5.0 (ABI 5.0)
	DISTRIBUTION=arch ./bin/prebuild --abi 5 --version 5.0 \
		--buildir .build || die "prebuild failed"

	if use tools; then
		ego build -o bin/aa-install ./cmd/aa-install
		ego build -o bin/aa-log ./cmd/aa-log
		ego build -o bin/aa-mode ./cmd/aa-mode
	fi
}

src_install() {
	# Base abstractions and tunables (merged with apparmor-profiles[minimal])
	insinto /etc/apparmor.d/abstractions
	doins -r .build/apparmor.d/abstractions/*

	insinto /etc/apparmor.d/tunables
	doins -r .build/apparmor.d/tunables/*

	# Systemd drop-in configs for confined services
	local system_unit_dir="$(systemd_get_systemunitdir)"
	local user_unit_dir="$(systemd_get_userunitdir)"
	local file service

	for file in .build/systemd/system/*; do
		[[ -f "${file}" ]] || continue
		service="$(basename "${file}")"
		insinto "${system_unit_dir#"${EPREFIX}"}/${service}.d"
		newins "${file}" apparmor.conf
	done

	for file in .build/systemd/user/*; do
		[[ -f "${file}" ]] || continue
		service="$(basename "${file}")"
		insinto "${user_unit_dir#"${EPREFIX}"}/${service}.d"
		newins "${file}" apparmor.conf
	done

	# Vendor aa-install defaults (modes, flags.d, ignore.d, overwrite.d)
	insinto /usr/share/apparmor
	doins -r .build/share/apparmor/*

	# Prebuilt profile collection in /usr/share/apparmor.d/
	insinto /usr/share/apparmor.d
	doins -r .build/apparmor.d/{groups,mappings,namespaces,profiles-*}

	if use tools; then
		dobin bin/aa-install bin/aa-log bin/aa-mode
		doman share/man/man1/aa-install.1 \
			share/man/man1/aa-mode.1 \
			share/man/man8/aa-log.8
		dobashcomp share/bash-completion/completions/aa-install \
			share/bash-completion/completions/aa-log \
			share/bash-completion/completions/aa-mode
		dozshcomp share/zsh/site-functions/_aa-install.zsh \
			share/zsh/site-functions/_aa-log.zsh \
			share/zsh/site-functions/_aa-mode.zsh
	fi

	# Runtime state directories
	keepdir /etc/apparmor.d/local
	keepdir /etc/apparmor.d/disable
}

pkg_postinst() {
	if [[ -z ${ROOT} ]] && systemd_is_booted; then
		systemctl daemon-reload \
			|| ewarn "systemctl daemon-reload failed; run manually."
	fi

	if [[ -z ${REPLACING_VERSIONS} ]]; then
		elog "apparmor.d profiles have been installed."
		if use tools; then
			elog "To install profiles into /etc/apparmor.d in complain mode:"
			elog "  DISTRIBUTION=arch aa-install -i -c"
		else
			elog "Enable USE=\"tools\" to install the aa-install management tool."
		fi
		elog "Make sure apparmor.service is enabled:"
		elog "  systemctl enable --now apparmor.service"
	elif [[ -z ${ROOT} && -f /etc/apparmor/install.db ]] && use tools; then
		elog "Refreshing installed AppArmor profiles..."
		if DISTRIBUTION=arch /usr/bin/aa-install --install --no-reload; then
			if systemctl is-active --quiet apparmor.service 2>/dev/null; then
				/usr/share/apparmor/apparmor_load.sh || {
					ewarn "AppArmor profile reload failed; reload manually:"
					ewarn "  /usr/share/apparmor/apparmor_load.sh"
					ewarn "  or: systemctl reload apparmor.service"
				}
			fi
		else
			ewarn "aa-install failed; run manually:"
			ewarn "  DISTRIBUTION=arch aa-install --install"
		fi
	fi
}
