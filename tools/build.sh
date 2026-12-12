#!/bin/bash
# Builds dist/storage.policy-VERSION-x86_64-1.txz and dist/storage.policy.plg.
# Runs on an Unraid (Slackware) host: it needs makepkg. Use tools/remote-build.sh
# to build on a server from another machine.
#
# Usage: tools/build.sh VERSION
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=${1:?usage: tools/build.sh VERSION (e.g. 2026.12.12.4)}
[[ "$VERSION" =~ ^[0-9]{4}\.[0-9]{2}\.[0-9]{2}\.[0-9]+$ ]] || { echo "version must look like 2026.12.12.4" >&2; exit 2; }
command -v makepkg >/dev/null || { echo "makepkg not found: build on an Unraid host (tools/remote-build.sh)" >&2; exit 2; }
grep -q "^### $VERSION\$" CHANGELOG.md || { echo "CHANGELOG.md has no '### $VERSION' entry" >&2; exit 2; }

work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
pkgroot="$work/root"
mkdir -p "$pkgroot/install" "$pkgroot/usr/local/emhttp/plugins/storage.policy"
cp -a plugin/. "$pkgroot/usr/local/emhttp/plugins/storage.policy/"
cp package/doinst.sh "$pkgroot/install/doinst.sh"
chmod 0755 "$pkgroot/install/doinst.sh"
chown -R root:root "$pkgroot" 2>/dev/null || true
mkdir -p dist
txz="dist/storage.policy-$VERSION-x86_64-1.txz"
rm -f "$txz"
( cd "$pkgroot" && makepkg -l n -c n "$OLDPWD/$txz" >/dev/null )
sha=$(sha256sum "$txz" | cut -d' ' -f1)
base64 -w 76 "$txz" > "$work/b64"
sed -n '/^### /,$p' CHANGELOG.md > "$work/changes"
VERSION="$VERSION" SHA="$sha" B64="$work/b64" CH="$work/changes" php -r '
  $t=file_get_contents("package/storage.policy.plg.in");
  $t=str_replace(["@VERSION@","@SHA256@","@TXZ_B64@","@CHANGES@"],[getenv("VERSION"),getenv("SHA"),rtrim(file_get_contents(getenv("B64"))),rtrim(file_get_contents(getenv("CH")))],$t);
  if(preg_match("/@[A-Z0-9_]+@/",$t,$m)){fwrite(STDERR,"unreplaced placeholder $m[0]\n");exit(1);}
  if(!simplexml_load_string($t)){fwrite(STDERR,"generated plg is not valid XML\n");exit(1);}
  file_put_contents("dist/storage.policy.plg",$t);'
echo "built $txz (sha256 $sha) and dist/storage.policy.plg"
