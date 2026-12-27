#!/bin/bash
# Local, unsigned test packages. Use a dedicated OpenWrt 25.12 SDK.
set -euo pipefail
project=$(cd "$(dirname "$0")/.." && pwd)
sdk=$(cd "${1:?Pass the dedicated OpenWrt SDK path}" && pwd)
test -e "$sdk/include/package.mk" && grep -q '^SDK:=1' "$sdk/Makefile" || {
    echo "Expected an OpenWrt SDK directory" >&2
    exit 1
}
if ! command -v po2lmo >/dev/null && [ ! -x "$sdk/staging_dir/host/bin/po2lmo" ]; then
    echo 'Install the LuCI host tool po2lmo first' >&2
    exit 1
fi

cd "$sdk"
stage=package/routerha-suite
mkdir "$stage"   # refuse to replace existing sources
trap 'rm -rf -- "$sdk/$stage"' EXIT
cp -R "$project/package" "$stage/package"
cp "$project/LICENSE" "$stage/LICENSE"
# Preserve an existing configuration. A fresh SDK only needs these two packages.
if [ ! -f .config ]; then
    printf '%s\n' 'CONFIG_PACKAGE_routerha=m' 'CONFIG_PACKAGE_luci-app-routerha=m' \
        '# CONFIG_SIGNED_PACKAGES is not set' '# CONFIG_ALL is not set' \
        '# CONFIG_ALL_NONSHARED is not set' '# CONFIG_ALL_KMODS is not set' >.config
fi
make defconfig
if grep -q '^CONFIG_SIGNED_PACKAGES=y' .config; then
    echo 'Use a separate SDK with CONFIG_SIGNED_PACKAGES disabled' >&2
    exit 1
fi
for pkg in routerha luci-app-routerha; do
    grep -Eq "^CONFIG_PACKAGE_${pkg}=[my]$" .config || { echo "Enable $pkg in SDK .config" >&2; exit 1; }
    make NO_DEPS=1 "$stage/package/$pkg/clean" "$stage/package/$pkg/compile"
done
version=$(awk -F:= '/^PKG_VERSION:=/{v=$2} /^PKG_RELEASE:=/{r=$2} END{print v "-r" r}' "$stage/package/version.mk")
mkdir -p "$project/dist"
for pkg in routerha luci-app-routerha; do
    file="$pkg-$version.apk"
    mapfile -t built < <(find bin -type f -name "$file")
    test "${#built[@]}" = 1 || { echo "Expected a single $file" >&2; exit 1; }
    cp "${built[0]}" "$project/dist/$file"
done
cd "$project/dist"
sha256sum "routerha-$version.apk" "luci-app-routerha-$version.apk" > SHA256SUMS
sha256sum -c SHA256SUMS
