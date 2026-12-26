# Copyright 2011-2026 Gentoo Authors
# Distributed under the terms of the GNU General Public License v2

EAPI=8

CHROMIUM_LANGS="af am ar bg bn ca cs da de el en-GB es es-419 et fa fi fil fr gu he
	hi hr hu id it ja kn ko lt lv ml mr ms nb nl pl pt-BR pt-PT ro ru sk sl sr
	sv sw ta te th tr uk ur vi zh-CN zh-TW"

PYTHON_COMPAT=( python3_{11..14} )

inherit chromium-2 desktop pax-utils python-any-r1 unpacker xdg

DESCRIPTION="The web browser from Google"
HOMEPAGE="https://www.google.com/chrome/"

if [[ ${PN} == google-chrome ]]; then
	MY_PN=${PN}-stable
else
	MY_PN=${PN}
fi

MY_P="${MY_PN}_${PV}-1"
SRC_URI="
	https://dl.google.com/linux/chrome/deb/pool/main/g/${MY_PN}/${MY_P}_amd64.deb
	https://lively-flower-f91a.compact-orb.workers.dev/local/libwidevinecdm.so -> libwidevinecdm-f6bc9e480f141416.so
"
S=${WORKDIR}

LICENSE="google-chrome"
SLOT="0"
KEYWORDS="-* amd64"

IUSE="qt6 selinux"

RESTRICT="bindist mirror strip"

RDEPEND="
	>=app-accessibility/at-spi2-core-2.46.0:2
	app-misc/ca-certificates
	dev-libs/expat
	dev-libs/glib:2
	dev-libs/nspr
	>=dev-libs/nss-3.26
	media-fonts/liberation-fonts
	media-libs/alsa-lib
	media-libs/mesa[gbm(+)]
	net-misc/curl
	net-print/cups
	sys-apps/dbus
	sys-libs/glibc
	sys-libs/libcap
	x11-libs/cairo
	x11-libs/gdk-pixbuf:2
	|| (
		x11-libs/gtk+:3[X]
		gui-libs/gtk:4[X]
	)
	x11-libs/libdrm
	>=x11-libs/libX11-1.5.0
	x11-libs/libXcomposite
	x11-libs/libXdamage
	x11-libs/libXext
	x11-libs/libXfixes
	x11-libs/libXrandr
	x11-libs/libxcb
	x11-libs/libxkbcommon
	x11-libs/libxshmfence
	x11-libs/pango
	x11-misc/xdg-utils
	qt6? ( dev-qt/qtbase:6[gui,widgets] )
	selinux? ( sec-policy/selinux-chromium )
"

BDEPEND="${PYTHON_DEPS}"

QA_PREBUILT="*"
QA_DESKTOP_FILE="usr/share/applications/google-chrome.*\\.desktop"
CHROME_HOME="opt/google/chrome${PN#google-chrome}"

pkg_nofetch() {
	eerror "Please wait 24 hours and sync the automatic-journey overlay before reporting a bug for google-chrome fetch failures."
}

pkg_pretend() {
	# Protect against people using autounmask overzealously
	use amd64 || die "${PN} only works on amd64."
}

pkg_setup() {
	chromium_suid_sandbox_check_kernel_config
	python-any-r1_pkg_setup
}

src_unpack() {
	:
}

upstream_src_install() {
	dodir /
	cd "${ED}" || die
	unpacker "${MY_P}_amd64.deb"

	mv usr/share/doc/${MY_PN} usr/share/doc/${PF} || die

	# Since M141 Google Chrome comes with its own bundled cron
	# scripts which invoke `apt` directly. Useless on Gentoo!
	rm -r etc/cron.daily || die "Failed to remove cron scripts"
	rm -r "${CHROME_HOME}"/cron || die "Failed to remove cron scripts"

	gzip -d usr/share/doc/${PF}/changelog.gz || die
	gzip -d usr/share/man/man1/${MY_PN}.1.gz || die
	if [[ -L usr/share/man/man1/google-chrome.1.gz ]]; then
		rm usr/share/man/man1/google-chrome.1.gz || die
		dosym ${MY_PN}.1 usr/share/man/man1/google-chrome.1
	fi

	pushd "${CHROME_HOME}/locales" > /dev/null || die
	chromium_remove_language_paks
	popd > /dev/null || die

	rm "${CHROME_HOME}/libqt5_shim.so" || die
	if ! use qt6; then
		rm "${CHROME_HOME}/libqt6_shim.so" || die
	fi

	local suffix=
	[[ ${PN} == google-chrome-beta ]] && suffix=_beta
	[[ ${PN} == google-chrome-unstable ]] && suffix=_dev

	local size
	for size in 16 24 32 48 64 128 256 ; do
		newicon -s ${size} "${CHROME_HOME}/product_logo_${size}${suffix}.png" ${PN}.png
	done

	pax-mark m "${CHROME_HOME}/chrome"
}

src_install() {
	upstream_src_install

	einfo "Patching Chrome UA Client Hints..."
	"${EPYTHON}" "${FILESDIR}/patch-chrome-uach.py" \
		"${ED}/${CHROME_HOME}/chrome" || \
		die "Failed to patch Chrome UA Client Hints"
	# Re-apply PaX markings; apply_patches_atomic() replaces the binary via
	# os.replace() and drops prior markings.
	pax-mark m "${ED}/${CHROME_HOME}/chrome"

	einfo "Installing ChromeOS Atlas libwidevinecdm.so..."
	insinto "/${CHROME_HOME}/WidevineCdm/_platform_specific/linux_x64"
	newins "${DISTDIR}/libwidevinecdm-f6bc9e480f141416.so" libwidevinecdm.so

	# Add ChromeOS User-Agent and GPU video acceleration flags
	local chrome_ua="Mozilla/5.0 (X11; CrOS x86_64 14541.0.0)"
	chrome_ua+=" AppleWebKit/537.36 (KHTML, like Gecko)"
	chrome_ua+=" Chrome/${PV%%.*}.0.0.0 Safari/537.36"
	local chrome_flags="--enable-features=AcceleratedVideoDecodeLinuxGL"
	chrome_flags+=",AcceleratedVideoDecodeLinuxZeroCopyGL"
	chrome_flags+=",AcceleratedVideoEncoder,VaapiOnNvidiaGPUs"

	dodir /etc/default
	cat <<- CONF > "${ED}/etc/default/google-chrome" || \
		die "Failed to write /etc/default/google-chrome"
	# ChromeOS User Agent for Widevine DRM streaming
	CHROME_USER_AGENT="${chrome_ua}"
	# Hardware video acceleration flags
	CHROME_FLAGS="${chrome_flags}"
	CONF

	local hook
	hook='if [[ -f /etc/default/google-chrome ]]; then\n'
	hook+='\tsource /etc/default/google-chrome\n'
	hook+='fi\n'
	hook+='if [[ -n "${CHROME_FLAGS:-}" ]]; then\n'
	hook+='\tset -- ${CHROME_FLAGS} "$@"\n'
	hook+='fi\n'
	hook+='if [[ -n "${CHROME_USER_AGENT:-}" ]]; then\n'
	hook+='\tset -- --user-agent="${CHROME_USER_AGENT}" "$@"\n'
	hook+='fi\n&'

	sed --in-place \
		"s|^exec -a .*|${hook}|" \
		"${ED}/${CHROME_HOME}/google-chrome" || \
		die "Failed to patch google-chrome launcher"
	grep --fixed-strings --quiet 'source /etc/default/google-chrome' \
		"${ED}/${CHROME_HOME}/google-chrome" || \
		die "Failed to verify google-chrome launcher patch"
}
