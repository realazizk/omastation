#!/bin/sh
# Updates an AUR package from packaging/aur/<pkg> and pushes it to the AUR.
#   packaging/aur/publish.sh omastation-bin [VERSION]   # after the v<VERSION> release is out
#   packaging/aur/publish.sh omastation-git
# VERSION defaults to build.zig.zon's. Set DRY_RUN=1 to stop before the push.
set -eu
pkg=${1:?usage: publish.sh omastation-bin|omastation-git [VERSION]}
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
dir=$here/$pkg
[ -f "$dir/PKGBUILD" ] || { echo "no $dir/PKGBUILD" >&2; exit 1; }
version=${2:-$(sed -n 's/^ *\.version = "\([^"]*\)",$/\1/p' "$root/build.zig.zon")}

# The install script is shared with packaging/omastation (omastation-bin's adds a CPU check).
[ "$pkg" = omastation-git ] && cp "$root/packaging/omastation/omastation.install" "$dir/omastation-git.install"

if [ "$pkg" = omastation-bin ]; then
	old=$(sed -n 's/^pkgver=//p' "$dir/PKGBUILD")
	[ "$old" = "$version" ] || sed -i "s/^pkgver=.*/pkgver=$version/; s/^pkgrel=.*/pkgrel=1/" "$dir/PKGBUILD"
	(cd "$dir" && updpkgsums && rm -f omastation-*.pkg.tar.zst)
fi
(cd "$dir" && makepkg --printsrcinfo > .SRCINFO)

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
git clone -q "ssh://aur@aur.archlinux.org/$pkg.git" "$work/$pkg"
find "$work/$pkg" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} +
cp "$dir/PKGBUILD" "$dir/.SRCINFO" "$dir/$pkg.install" "$work/$pkg/"
cd "$work/$pkg"
git add -A
if git diff --cached --quiet; then
	echo "$pkg: the AUR already has this"
	exit 0
fi
if ! git rev-parse -q --verify HEAD >/dev/null; then msg="Initial import"
elif [ "$pkg" = omastation-bin ]; then msg="Update to $version"
else msg=Update; fi
git commit -q -m "$msg"
git --no-pager show --stat HEAD
[ -n "${DRY_RUN:-}" ] && { echo "DRY_RUN: not pushed"; exit 0; }
git push -q origin HEAD:master
echo "$pkg: pushed to https://aur.archlinux.org/packages/$pkg"
