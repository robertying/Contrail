#!/bin/sh
# Builds Contrail.exe for 64-bit Windows: a single self-contained exe in windows/build/ that carries
# sslocal, v2ray-plugin, Xray, and the rule lists. Runs on macOS, Linux, or Windows (Git Bash) with the .NET SDK
# (on a Mac: brew install dotnet).
#   windows/build.sh
set -e
cd "$(dirname "$0")"
../deps/fetch.sh windows
export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
[ -z "$DOTNET_ROOT" ] && [ -d /opt/homebrew/opt/dotnet/libexec ] && export DOTNET_ROOT=/opt/homebrew/opt/dotnet/libexec
rm -rf build
# The build number is 100 plus the number of commits, so it only goes up, the same commit always gets the same
# one, and it stays above the build numbers of earlier releases.
BUILD=$((100 + $(git rev-list --count HEAD 2>/dev/null || echo 0)))
dotnet publish Contrail.csproj -c Release -o build --nologo -p:BuildNumber="$BUILD"
ls -lh build/Contrail.exe
# To compare with Get-FileHash on the PC, since the exe isn't signed.
if command -v sha256sum >/dev/null; then sha256sum build/Contrail.exe; else shasum -a 256 build/Contrail.exe; fi
