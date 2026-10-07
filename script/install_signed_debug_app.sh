#!/usr/bin/env bash
set -euo pipefail

APP_NAME="CodexQuotaGlass"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT="$ROOT_DIR/CodexQuotaGlass.xcodeproj"
DERIVED_DATA="$ROOT_DIR/DerivedData"
CONFIGURATION="${CONFIGURATION:-Release}"
DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
BUILT_APP="$DERIVED_DATA/Build/Products/$CONFIGURATION/$APP_NAME.app"
INSTALL_APP="/Applications/$APP_NAME.app"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
WIDGET_APPEX="Contents/PlugIns/CodexQuotaWidgets.appex"
WIDGET_BUNDLE_ID="com.local.CodexQuotaGlass.CodexQuotaWidgets"
REFRESH_WIDGET_HOSTS=0

case "${1:-}" in
  "") ;;
  --refresh-widgets) REFRESH_WIDGET_HOSTS=1 ;;
  *)
    echo "usage: $0 [--refresh-widgets]" >&2
    exit 2
    ;;
esac

export DEVELOPER_DIR

xcodebuild \
  -project "$PROJECT" \
  -scheme "$APP_NAME" \
  -configuration "$CONFIGURATION" \
  -derivedDataPath "$DERIVED_DATA" \
  build

pkill -x "$APP_NAME" >/dev/null 2>&1 || true
pkill -x "CodexQuotaWidgets" >/dev/null 2>&1 || true

while IFS= read -r registered_widget; do
  [[ -n "$registered_widget" ]] || continue
  pluginkit -r "$registered_widget" >/dev/null 2>&1 || true
done < <(
  pluginkit -m -D -vvv 2>/dev/null \
    | awk -v bundle_id="$WIDGET_BUNDLE_ID" '
      index($0, bundle_id "(") { matched = 1; next }
      matched && /Path = / {
        sub(/^[[:space:]]*Path = /, "")
        print
        matched = 0
      }
    '
)

rm -rf "$INSTALL_APP"
ditto "$BUILT_APP" "$INSTALL_APP"

"$LSREGISTER" -f -R -trusted "$INSTALL_APP"
pluginkit -a "$INSTALL_APP/$WIDGET_APPEX"

pkill -x "CodexQuotaWidgets" >/dev/null 2>&1 || true
pkill -x "WidgetConfigurationExtension" >/dev/null 2>&1 || true
pkill -x "ThemeWidgetControlViewService" >/dev/null 2>&1 || true

if [[ "$REFRESH_WIDGET_HOSTS" == 1 ]]; then
  pkill -x "chronod" >/dev/null 2>&1 || true
  pkill -x "NotificationCenter" >/dev/null 2>&1 || true
fi

/usr/bin/open -n "$INSTALL_APP"

echo "Installed and launched $CONFIGURATION build at $INSTALL_APP"
echo "If the widget gallery is already open, close and reopen it, then search for Codex Quota."
