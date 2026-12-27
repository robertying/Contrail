#!/bin/sh
# Downloads the pinned shadowsocks-rust (sslocal), v2ray-plugin and Xray release binaries, checks them
# against the SHA-256 sums below, and stages them with the current rule lists for an app build.
#   deps/fetch.sh macos     → deps/build/macos/{sslocal,v2ray-plugin,xray} (Apple silicon)
#   deps/fetch.sh windows   → deps/build/windows/{sslocal.exe,v2ray-plugin.exe,xray.exe} (x64)
# Both also stage deps/build/acl/ (sslocal rule lists) and deps/build/geo/ (Xray geoip.dat, geosite.dat).
# Downloads are cached in deps/cache/, so rebuilding doesn't fetch them again.
# To update a dependency, change its version, run this script, and copy the new sums it prints.
set -e
cd "$(dirname "$0")"

SS_VERSION=1.25.0          # https://github.com/shadowsocks/shadowsocks-rust/releases
V2RAY_PLUGIN_VERSION=1.5.0 # https://github.com/shadowsocks/v2ray-plugin/releases
XRAY_VERSION=26.12.22      # https://github.com/XTLS/Xray-core/releases
GEO_URL=https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download
ACL_URL=https://cdn.jsdelivr.net/gh/robertying/shadowsocks-acl@main
ACLS="chinalist gfwlist lanlist"

sum_for() {
  case "$1" in
    shadowsocks-v1.25.0.aarch64-apple-darwin.tar.xz) echo 58e0caf0cc9266c4ea226f38aa20fb28c1be12efc87a73cf5903197867555208 ;;
    shadowsocks-v1.25.0.x86_64-pc-windows-msvc.zip) echo 882151ea5c52941d4a3360ebd12c74c6d6bd1b599596089ef1811b379c705666 ;;
    v2ray-plugin-darwin-arm64-v1.5.0.tar.gz) echo 75812dddb360aed4148b5860998e5e9c4f7a7e622a4ab235fd6b26c068b4f571 ;;
    v2ray-plugin-windows-amd64-v1.5.0.tar.gz) echo 2a49c79681a77396dc3e3ad9976a248c8198eed4b1cd8425759056add893fbd5 ;;
    Xray-macos-arm64-v8a-v26.12.22.zip) echo c3557df4142391c5d10e9f05ef35bd7ed5ea0bb6e6d847eeb03ec350db2f130d ;;
    Xray-windows-64-v26.12.22.zip) echo 911102b2e68f91e38c44a54081657c25c586a1f4119a809b68e24c2e382a369d ;;
  esac
}

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }

# fetch <url> [cache name]: downloads into cache/ once and verifies the pinned sum.
fetch() {
  name=${2:-$(basename "$1")}
  mkdir -p cache
  if [ ! -f "cache/$name" ]; then
    echo "Downloading $name…" >&2
    curl -fsSL --retry 3 -o "cache/$name.part" "$1"
    mv "cache/$name.part" "cache/$name"
  fi
  want=$(sum_for "$name")
  got=$(sha256 "cache/$name")
  if [ -z "$want" ]; then
    echo "No pinned SHA-256 for $name (got $got). Add it to sum_for in deps/fetch.sh." >&2; exit 1
  fi
  if [ "$want" != "$got" ]; then
    rm -f "cache/$name"
    echo "SHA-256 mismatch for $name: expected $want, got $got" >&2; exit 1
  fi
  echo "cache/$name"
}

SS=https://github.com/shadowsocks/shadowsocks-rust/releases/download/v$SS_VERSION
V2=https://github.com/shadowsocks/v2ray-plugin/releases/download/v$V2RAY_PLUGIN_VERSION
XR=https://github.com/XTLS/Xray-core/releases/download/v$XRAY_VERSION
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

case "$1" in
  macos)
    out=build/macos; rm -rf "$out"; mkdir -p "$out"
    tar -xJf "$(fetch "$SS/shadowsocks-v$SS_VERSION.aarch64-apple-darwin.tar.xz")" -C "$out" sslocal
    tar -xzf "$(fetch "$V2/v2ray-plugin-darwin-arm64-v$V2RAY_PLUGIN_VERSION.tar.gz")" -C "$TMP"
    mv "$TMP/v2ray-plugin_darwin_arm64" "$out/v2ray-plugin"
    # Xray's release names don't carry the version, so the cache name adds it.
    unzip -qo "$(fetch "$XR/Xray-macos-arm64-v8a.zip" "Xray-macos-arm64-v8a-v$XRAY_VERSION.zip")" xray -d "$out"
    chmod 755 "$out/sslocal" "$out/v2ray-plugin" "$out/xray"
    ;;
  windows)
    out=build/windows; rm -rf "$out"; mkdir -p "$out"
    unzip -qo "$(fetch "$SS/shadowsocks-v$SS_VERSION.x86_64-pc-windows-msvc.zip")" sslocal.exe -d "$out"
    tar -xzf "$(fetch "$V2/v2ray-plugin-windows-amd64-v$V2RAY_PLUGIN_VERSION.tar.gz")" -C "$TMP"
    mv "$TMP/v2ray-plugin_windows_amd64.exe" "$out/v2ray-plugin.exe"
    unzip -qo "$(fetch "$XR/Xray-windows-64.zip" "Xray-windows-64-v$XRAY_VERSION.zip")" xray.exe -d "$out"
    ;;
  *)
    echo "usage: deps/fetch.sh macos|windows" >&2; exit 2 ;;
esac

# The rule lists are rebuilt weekly from public China IP and domain lists; the apps also update them
# on their own. A build bundles the current ones as the starting point. With KEEP_RULES=1 (package.sh
# sets it for the second build) the ones already staged are reused, so both packages bundle the same.
if [ -n "$KEEP_RULES" ] && [ -f build/acl/chinalist.acl ] && [ -f build/geo/geoip.dat ] && [ -f build/geo/geosite.dat ]; then
  echo "Reusing the staged rule lists and geo data" >&2
else
mkdir -p build/acl
for acl in $ACLS; do
  curl -fsSL --retry 3 -o "$TMP/$acl.acl" "$ACL_URL/$acl.acl"
  grep -q '^\[' "$TMP/$acl.acl" || { echo "Downloaded $acl.acl is not a rule list" >&2; exit 1; }
  mv "$TMP/$acl.acl" "build/acl/$acl.acl"
done

# Xray's geoip.dat and geosite.dat (geoip:cn, geosite:cn, geosite:gfw, …) from v2ray-rules-dat, rebuilt
# daily from the same kind of public lists; checked against the sums published with them.
mkdir -p build/geo
for dat in geoip geosite; do
  curl -fsSL --retry 3 -o "$TMP/$dat.dat" "$GEO_URL/$dat.dat"
  want=$(curl -fsSL --retry 3 "$GEO_URL/$dat.dat.sha256sum" | cut -d' ' -f1)
  [ "$(sha256 "$TMP/$dat.dat")" = "$want" ] || { echo "SHA-256 mismatch for $dat.dat" >&2; exit 1; }
  mv "$TMP/$dat.dat" "build/geo/$dat.dat"
done
fi

echo "sslocal $SS_VERSION, v2ray-plugin $V2RAY_PLUGIN_VERSION and Xray $XRAY_VERSION staged in deps/$out; rule lists in deps/build/acl and deps/build/geo" >&2
printf '%s\n' "$SS_VERSION" > build/ss-version
printf '%s\n' "$V2RAY_PLUGIN_VERSION" > build/v2ray-plugin-version
printf '%s\n' "$XRAY_VERSION" > build/xray-version
