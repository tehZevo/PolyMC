#!/bin/sh -eux
# Packages for the headless e2e workflows (Arch container).
#   deps.sh build   build tools and libraries for a Release build
#   deps.sh run     what the launch tests need (Xvfb, software GL)
# Set E2E_JAVA=<major> to also install a system JDK for "run".

case "${1:-}" in
build)
	pacman -Syu --noconfirm --needed \
		base-devel ccache cmake git ninja zstd \
		jdk21-openjdk libarchive zlib \
		qt6-base qt6-imageformats qt6-svg
	;;
run)
	pacman -Syu --noconfirm --needed \
		libarchive mesa python qt6-base qt6-imageformats qt6-svg \
		libxcursor libxi libxtst \
		xorg-server-xvfb xorg-xrandr zstd
	if [ -n "${E2E_JAVA:-}" ]; then
		pacman -S --noconfirm --needed "jdk${E2E_JAVA}-openjdk"
	fi
	;;
*)
	echo "usage: $0 build|run" >&2
	exit 1
	;;
esac
