# Copyright 2026 Gentoo Authors
# Distributed under the terms of the BSD 3-Clause License

EAPI=8

inherit cmake flag-o-matic git-r3 toolchain-funcs

DESCRIPTION="Minecraft Bedrock Launcher for Linux"
HOMEPAGE="https://github.com/minecraft-linux/mcpelauncher-manifest"
EGIT_REPO_URI="https://github.com/minecraft-linux/mcpelauncher-manifest.git"
# Upstream HEAD points to ng; git-r3 needs EGIT_BRANCH to fetch EGIT_COMMIT.
EGIT_BRANCH="qt6"
EGIT_COMMIT="f2c0c9428e1dd1f0ec2a0db930b555eb2970d579"
SRC_URI="
	https://github.com/nlohmann/json/releases/download/v3.7.3/include.zip
		-> nlohmann-json-3.7.3.zip
"

LICENSE="MIT GPL-3"
SLOT="0"
KEYWORDS="-* ~amd64"

BDEPEND="
	app-arch/unzip
	llvm-core/clang:*
	llvm-core/lld
	llvm-core/llvm:*
	virtual/pkgconfig
"
DEPEND="
	dev-libs/libevdev
	dev-libs/libuv:=
	dev-qt/qtbase:6[gui,widgets]
	dev-qt/qtdeclarative:6
	dev-qt/qtwebengine:6[widgets]
	media-libs/libpng:=
	media-libs/libsdl3
	net-misc/curl
	virtual/zlib:=
	x11-libs/libXi
"
RDEPEND="
	${DEPEND}
	games-util/mcpelauncher-ui-qt
"

QA_PREBUILT="usr/share/mcpelauncher/lib/*"
QA_SONAME="usr/share/mcpelauncher/lib/*"

src_unpack() {
	git-r3_src_unpack
	mkdir --parents "${WORKDIR}/json" || die
	cd "${WORKDIR}/json" || die
	unpack nlohmann-json-3.7.3.zip
}

src_configure() {
	einfo "Forcing Toolchain to Clang/LLD"
	AR=llvm-ar
	CC=${CHOST}-clang
	CXX=${CHOST}-clang++
	LD=ld.lld
	NM=llvm-nm
	OBJDUMP=llvm-objdump
	RANLIB=llvm-ranlib
	append-cxxflags "-DNDEBUG"
	append-ldflags "-fuse-ld=lld"
	strip-unsupported-flags
	# Disable hardened _FORTIFY_SOURCE redirects to *_chk symbols, which
	# conflict with mcpelauncher's libc_shim/Bionic wrapper functions.
	append-flags -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0
	export HOST_CC="$(tc-getBUILD_CC)"
	export HOST_CXX="$(tc-getBUILD_CXX)"
	tc-export CC CXX LD AR NM OBJDUMP RANLIB PKG_CONFIG
	local mycmakeargs=(
		-DBUILD_SHARED_LIBS=OFF
		-DENABLE_DEV_PATHS=OFF
		-DFETCHCONTENT_SOURCE_DIR_NLOHMANN_JSON_EXT="${WORKDIR}/json"
		-DGAMEWINDOW_SYSTEM=SDL3
		-DSDL3_VENDORED=OFF
		-DUSE_GAMECONTROLLERDB=OFF
		-DUSE_OWN_CURL=OFF
		-Wno-dev
	)
	cmake_src_configure
}
