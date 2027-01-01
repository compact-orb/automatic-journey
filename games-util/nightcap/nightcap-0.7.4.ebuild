# Copyright 2026 Gentoo Authors
# Distributed under the terms of the GNU General Public License v2

EAPI=8

inherit cmake git-r3 xdg

DESCRIPTION="Android x86-64 Roblox compatibility runtime for Linux"
HOMEPAGE="https://github.com/CoderDayton/nightcap"
EGIT_REPO_URI="https://github.com/CoderDayton/nightcap.git"
EGIT_COMMIT="e635b65576ea76fb6444fe81b893457ef96af010"

LICENSE="Apache-2.0"
SLOT="0"
KEYWORDS="-* ~amd64"

# dev-libs/libxml2 provides xmllint invoked during the build.
BDEPEND="
	dev-libs/libxml2
	virtual/pkgconfig
"
COMMON_DEPEND="
	dev-libs/capstone:=
	dev-libs/elfutils
	dev-libs/glib:2
	dev-libs/libutf8proc:=
	dev-libs/libyaml
	dev-libs/openssl:=
	gui-libs/gtk:4
	>=gui-libs/libadwaita-1.6:1
	media-libs/fontconfig
	media-libs/libglvnd
	media-libs/libplacebo:=
	media-libs/libpng:0=
	>=media-libs/libsdl3-3.4
	media-libs/sdl3-ttf
	media-libs/vulkan-loader
	media-video/ffmpeg:=
	net-libs/libsoup:3.0
	net-libs/webkit-gtk:6=
	net-misc/curl
	virtual/minizip:=
	virtual/zlib:=
"
RDEPEND="
	${COMMON_DEPEND}
	x11-themes/hicolor-icon-theme
"
DEPEND="
	${COMMON_DEPEND}
	dev-cpp/nlohmann_json
"

src_prepare() {
	cmake_src_prepare
	# glibc's _FORTIFY_SOURCE declares __vsprintf_chk/__vsnprintf_chk with
	# throw(), conflicting with Bionic's unannotated ABI export shims.
	# -D_FORTIFY_SOURCE=0 prevents Gentoo's fortify.h from re-enabling it.
	cat <<- 'EOF' >> CMakeLists.txt || die

		target_compile_options(
			mocktail_bionic_abi_exports
			PRIVATE -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0
		)
	EOF
}

src_configure() {
	local mycmakeargs=(
		-DBUILD_TESTING=OFF
		# Skip the FreeBSD socket helper on Linux builds.
		-DMOCKTAIL_BUILD_FREEBSD_SOCKET_HELPER=OFF
	)
	cmake_src_configure
}
