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

# The TV player plugin needs a fix to its seeking (see the patch's header).
plugin="$(sed -n 's#.*"rootUri": "file://\(.*/video_player_videohole-[^"/]*\)".*#\1#p' .dart_tool/package_config.json)"
[[ -d "$plugin" ]] || { echo "video_player_videohole not found" >&2; exit 1; }
if ! grep -q plezy_last_seek_error "$plugin/tizen/src/media_player.cc"; then
  patch -d "$plugin" -p1 --no-backup-if-mismatch < tizen/patches/video_player_videohole_seek.patch
fi
flutter-tizen build tpk --device-profile tv --dart-define=TIZEN_BUILD=true "$@"

# Fix how the bundled SQLite is loaded, then sign the package again:
# - the one package:sqlite3 bundled cannot load on a TV (see build_sqlite.sh);
# - flutter-tizen looks for it under /opt/usr/globalapps, but a TV installs a
#   sideloaded app under /opt/usr/home/owner/apps_rw.
profile=""
args=("$@")
for i in "${!args[@]}"; do
  case "${args[$i]}" in
    --security-profile) profile="${args[$((i + 1))]}" ;;
    --security-profile=*) profile="${args[$i]#*=}" ;;
  esac
done

tpks=("$PWD"/build/tizen/tpk/*.tpk)
[[ ${#tpks[@]} -eq 1 ]] || { echo "Expected one package in build/tizen/tpk" >&2; exit 1; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
tizen/build_sqlite.sh "$work/lib"
manifest=res/flutter_assets/NativeAssetsManifest.json
(
  cd "$work"
  unzip -q "${tpks[0]}" "$manifest"
  grep -q /opt/usr/globalapps/ "$manifest" || { echo "Unexpected library path in $manifest" >&2; exit 1; }
  sed -i.bak 's#/opt/usr/globalapps/#/opt/usr/home/owner/apps_rw/#g' "$manifest"
  zip -q -d "${tpks[0]}" signature1.xml author-signature.xml
  zip -q "${tpks[0]}" lib/libsqlite3.so "$manifest"
)
tizen package -t tpk ${profile:+-s "$profile"} -- "${tpks[0]}"
