#!/usr/bin/env bash
# Builds the Samsung TV package (build/tizen/tpk/*.tpk) with flutter-tizen.
# Extra arguments go to `flutter-tizen build tpk`, e.g. --debug or
# --security-profile NAME. See tizen/README.md.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

version="$(sed -n 's/^version:[[:space:]]*\([0-9.]*\).*/\1/p' pubspec.yaml)"
sed -i.bak "s/\(<manifest[^>]* version=\"\)[^\"]*\"/\1${version}\"/" tizen/tizen-manifest.xml
rm tizen/tizen-manifest.xml.bak

flutter-tizen pub get
flutter-tizen build tpk --device-profile tv --dart-define=TIZEN_BUILD=true "$@"
