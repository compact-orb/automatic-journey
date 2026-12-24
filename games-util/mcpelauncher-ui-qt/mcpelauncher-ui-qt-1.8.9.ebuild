# Copyright 2026 Gentoo Authors
# Distributed under the terms of the BSD 3-Clause License

EAPI=8

inherit cmake flag-o-matic git-r3 xdg-utils

DESCRIPTION="Minecraft Bedrock Launcher for Linux (UI)"
HOMEPAGE="https://github.com/minecraft-linux/mcpelauncher-ui-manifest"
EGIT_REPO_URI="https://github.com/minecraft-linux/mcpelauncher-ui-manifest.git"
# Upstream HEAD points to ng; git-r3 needs EGIT_BRANCH to fetch EGIT_COMMIT.
EGIT_BRANCH="qt6"
EGIT_COMMIT="7a9fddfb23883280f930cd195b4e652fc9c25419"

LICENSE="MIT GPL-3"
SLOT="0"
KEYWORDS="-* ~amd64"

BDEPEND="virtual/pkgconfig"
DEPEND="
	dev-cpp/abseil-cpp:=
	dev-libs/libzip:=
	dev-libs/openssl:=
	dev-libs/protobuf:=
	dev-qt/qtbase:6[concurrent,gui,widgets]
	dev-qt/qtdeclarative:6
	dev-qt/qtsvg:6
	dev-qt/qtwebengine:6[widgets]
	net-misc/curl
	virtual/zlib:=
"
RDEPEND="
	${DEPEND}
"
IDEPEND="dev-util/desktop-file-utils"

src_configure() {
	# Disable profile ThinLTO; linking static Qt/protobuf targets with
	# -flto* causes LTO symbol/link failures in mcpelauncher-ui-qt.
	filter-flags "-flto*"

	local mycmakeargs=(
		-DBUILD_SHARED_LIBS=OFF
		-DLAUNCHER_ENABLE_GLFW=OFF
		-Wno-dev
	)

	cmake_src_configure
}

pkg_postinst() {
	xdg_desktop_database_update
}

pkg_postrm() {
	xdg_desktop_database_update
}
