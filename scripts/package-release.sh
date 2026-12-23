#!/bin/sh
# Builds, signs, notarizes and zips a release. Publishes nothing.
# Needs SIGN_IDENTITY, plus an App Store Connect key: NOTARY_KEY (path), NOTARY_KEY_ID, NOTARY_ISSUER.
set -eu
cd "$(dirname "$0")/.."
: "${SIGN_IDENTITY:?}" "${NOTARY_KEY:?}" "${NOTARY_KEY_ID:?}" "${NOTARY_ISSUER:?}"
scripts/build-app.sh
version=$(sed -n 's/^let version = "\(.*\)"$/\1/p' Sources/memwhere/main.swift)
zip="build/Memwhere-$version.zip"
rm -f "$zip"
ditto -c -k --keepParent build/Memwhere.app "$zip"
xcrun notarytool submit "$zip" --key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER" --wait
xcrun stapler staple build/Memwhere.app
rm "$zip"
ditto -c -k --keepParent build/Memwhere.app "$zip"
spctl --assess --type execute --verbose build/Memwhere.app
shasum -a 256 "$zip"
