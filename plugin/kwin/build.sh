#!/bin/sh
set -eu

src=${1:-/usr/share/omastation/kwin-plugin}
out=${2:-}
if [ -z "$out" ]; then
	plugindir=
	if command -v qtpaths6 >/dev/null 2>&1; then
		plugindir=$(qtpaths6 --plugin-dir 2>/dev/null || true)
	fi
	if [ -z "$plugindir" ] && command -v qmake6 >/dev/null 2>&1; then
		plugindir=$(qmake6 -query QT_INSTALL_PLUGINS 2>/dev/null || true)
	fi
	if [ -z "$plugindir" ]; then
		plugindir=$(pkg-config --variable=plugindir Qt6Core 2>/dev/null || true)
	fi
	if [ -n "$plugindir" ]; then
		out="$plugindir/kwin/plugins/omastation.so"
	elif [ -d /usr/lib64/qt6/plugins/kwin/plugins ]; then
		out=/usr/lib64/qt6/plugins/kwin/plugins/omastation.so
	else
		out=/usr/lib/qt6/plugins/kwin/plugins/omastation.so
	fi
fi
cxx=${CXX:-g++}
omastation_bin=${OMASTATION_BINARY:-/usr/bin/omastation}

if [ ! -f /usr/include/kwin/plugin.h ] || [ ! -f /usr/include/kwin/config-kwin.h ]; then
	echo "omastation-kwin-plugin-build: KWin headers not found under /usr/include/kwin" >&2
	exit 1
fi

moc=${MOC:-}
if [ -z "$moc" ]; then
	for cand in \
		"$(pkg-config --variable=libexecdir Qt6Core 2>/dev/null || true)/moc" \
		/usr/lib/qt6/moc \
		/usr/libexec/qt6/moc \
		/usr/lib64/qt6/moc \
		"$(command -v moc-qt6 2>/dev/null || true)" \
		"$(command -v moc 2>/dev/null || true)"; do
		if [ -n "$cand" ] && [ -x "$cand" ]; then
			moc=$cand
			break
		fi
	done
fi
if [ -z "$moc" ]; then
	echo "omastation-kwin-plugin-build: Qt 6 moc not found" >&2
	exit 1
fi

qt_cflags=$(pkg-config --cflags Qt6Core Qt6DBus Qt6Gui)
qt_libs=$(pkg-config --libs Qt6Core Qt6DBus Qt6Gui)
for mod in Qt6Qml Qt6Quick Qt6Widgets; do
	if pkg-config --exists "$mod" 2>/dev/null; then
		qt_cflags="$qt_cflags $(pkg-config --cflags "$mod")"
	fi
done

extra_inc="-I/usr/include/kwin"
for d in \
	/usr/include/KF6/KCoreAddons \
	/usr/include/KF6/KConfig \
	/usr/include/KF6/KConfigCore \
	/usr/include/KF6/KWindowSystem \
	/usr/include/libdrm; do
	if [ -d "$d" ]; then
		extra_inc="$extra_inc -I$d"
	fi
done

kwin_ver=$(sed -n 's/^#define KWIN_PLUGIN_VERSION_STRING "\([^"]*\)"/\1/p' /usr/include/kwin/config-kwin.h | head -n 1)

nounique=
if echo 'int x;' | $cxx -x c++ -fno-gnu-unique -fsyntax-only - 2>/dev/null; then
	nounique=-fno-gnu-unique
fi

testing_flag=
if [ "${OMASTATION_TESTING:-0}" = "1" ]; then
	testing_flag=-DOMASTATION_TESTING=1
fi

outdir=$(dirname "$out")
mkdir -p "$outdir"
tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/omastation-kwin-build.XXXXXX")
tmpout=$(mktemp "$outdir/.omastation-kwin.XXXXXX")
trap 'rm -rf "$tmpdir" "$tmpout"' EXIT

"$moc" -I"$src" $extra_inc $qt_cflags \
	-o "$tmpdir/omastation-kwin.moc" \
	"$src/omastation-kwin.cpp"

$cxx -std=c++23 -O2 -fPIC -shared $nounique -Wall -Wextra \
	-I"$tmpdir" -I"$src" $extra_inc $qt_cflags \
	-DOMASTATION_BINARY="\"$omastation_bin\"" \
	$testing_flag \
	"$src/omastation-kwin.cpp" \
	-lkwin $qt_libs \
	-o "$tmpout"

chmod 0755 "$tmpout"
mv -f "$tmpout" "$out"
rm -rf "$tmpdir"
trap - EXIT
echo "omastation-kwin-plugin-build: $out for KWin ${kwin_ver:-?}"
