#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later

# Builds the Android gallery sync daemon (guest/photos, arm64e, iOS SDK) into
# build/guest-photos/idroid-photos, ad hoc signed with its entitlements.
set -eu
cd "$(dirname "$0")/.."
O=build/guest-photos
mkdir -p "$O"
T="$O/idroid-photos.new"
rm -f "$T"
trap 'rm -f "$T"' EXIT
xcrun -sdk iphoneos clang -arch arm64e -miphoneos-version-min=27.0 -O1 -Wall -fobjc-arc \
  -framework Foundation -framework Photos guest/photos/idroid-photos.m -o "$T"
codesign -f -s - --entitlements guest/photos/entitlements.plist "$T"
mv "$T" "$O/idroid-photos"
ls -l "$O/idroid-photos"
