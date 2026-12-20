#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later

# Builds the telephony bridge daemon (guest/telephony, arm64e, iOS SDK) into
# build/guest-telephony/idroid-telephony, ad hoc signed with its entitlements.
set -eu
cd "$(dirname "$0")/.."
O=build/guest-telephony
mkdir -p "$O"
T="$O/idroid-telephony.new"
rm -f "$T"
trap 'rm -f "$T"' EXIT
xcrun -sdk iphoneos clang -arch arm64e -miphoneos-version-min=27.0 -O1 -Wall -fobjc-arc \
  -framework Foundation -framework CallKit guest/telephony/idroid-telephony.m -o "$T"
codesign -f -s - --entitlements guest/telephony/entitlements.plist "$T"
mv "$T" "$O/idroid-telephony"
D="$O/idroid-telephony.dylib.new"
rm -f "$D"
xcrun -sdk iphoneos clang -arch arm64e -miphoneos-version-min=27.0 -O1 -Wall -fobjc-arc -shared \
  -install_name /usr/libexec/idroid-telephony.dylib \
  -framework Foundation guest/telephony/idroid-telephony-hook.m -o "$D"
codesign -f -s - "$D"
mv "$D" "$O/idroid-telephony.dylib"
ls -l "$O/idroid-telephony" "$O/idroid-telephony.dylib"
