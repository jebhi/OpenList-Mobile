#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
archive=ios-web-dist.tar.gz
url=https://github.com/OpenListTeam/OpenList-Frontend/releases/download/v4.2.10/openlist-frontend-dist-v4.2.10.tar.gz
digest=4e137046ef350ca847bff145824ed2ffe9948a05c39a6e269b80c69eb13fc636
if [ ! -s "$archive" ]; then
  curl --fail --show-error --silent --location --retry 5 --retry-all-errors --connect-timeout 20 --max-time 180 -o "$archive" "$url"
fi
echo "$digest  $archive" | shasum -a 256 -c -
rm -rf dist
mkdir -p dist ../public
tar -zxf "$archive" -C dist
test -f dist/index.html
rm -rf ../public/dist
mv dist ../public/
rm -f "$archive"
echo "Verified web assets installed successfully"
