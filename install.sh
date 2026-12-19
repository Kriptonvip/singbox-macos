#!/bin/sh
# Local sing-box + loopback web panel + Blanc VLESS subscription refresh.
# Supports Intel macOS 10.13+ and Apple Silicon macOS 11+.
set -eu

APP_NAME="sing-box"
LABEL="com.codex.sing-box"
PANEL_LABEL="com.codex.sing-box-monitor"
ROOT="$HOME/Library/Application Support/sing-box"
BIN_DIR="$HOME/.local/bin"
CONFIG="$ROOT/config.json"
URL_FILE="$HOME/.config/sing-box/blanc-subscription.url"
PANEL_DIR="$ROOT/panel"
AGENTS="$HOME/Library/LaunchAgents"
BACKUP="$ROOT/backups/$(date +%Y%m%d-%H%M%S)"
VERSION="${SINGBOX_VERSION:-1.14.10}"
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
NEED_BOOTSTRAP=0

say() { printf '[sing-box-kit] %s\n' "$*"; }
die() { printf '[sing-box-kit] ERROR: %s\n' "$*" >&2; exit 1; }

case "$(uname -s)" in Darwin) ;; *) die "macOS only" ;; esac
ARCH=$(uname -m)
OS_VERSION=$(/usr/bin/sw_vers -productVersion)
OS_MAJOR=$(printf '%s' "$OS_VERSION" | /usr/bin/cut -d. -f1)
OS_MINOR=$(printf '%s' "$OS_VERSION" | /usr/bin/cut -d. -f2)
if [ "$ARCH" = x86_64 ]; then
  if [ "$OS_MAJOR" -eq 10 ]; then [ "$OS_MINOR" -ge 13 ] || die "Intel build requires macOS 10.13+"; fi
  [ "$OS_MAJOR" -ge 10 ] || die "unsupported macOS version"
  ASSET="sing-box-${VERSION}-darwin-amd64-legacy-macos-10.13.tar.gz"
elif [ "$ARCH" = arm64 ] && [ "$OS_MAJOR" -ge 11 ]; then
  ASSET="sing-box-${VERSION}-darwin-arm64.tar.gz"
else
  die "unsupported architecture/OS: $ARCH / $(/usr/bin/sw_vers -productVersion)"
fi

[ -f "$SCRIPT_DIR/monitor.rb" ] || die "monitor.rb missing from kit"
[ -f "$SCRIPT_DIR/refresh-blanc-subscription.rb" ] || die "refresh updater missing from kit"
command -v curl >/dev/null 2>&1 || die "curl is required"
command -v ruby >/dev/null 2>&1 || die "system Ruby is required"

if [ ! -f "$URL_FILE" ]; then
  say "Enter BlancVPN subscription URL (input hidden)."
  printf 'Subscription URL: '
  /bin/stty -echo
  IFS= read -r SUB_URL
  /bin/stty echo
  printf '\n'
  case "$SUB_URL" in https://8e57c848.blanc0mba.link/s/*) ;; *) die "URL host/path is not the expected BlancVPN subscription" ;; esac
  /bin/mkdir -p "$(dirname "$URL_FILE")"
  /bin/chmod 700 "$(dirname "$URL_FILE")"
  umask 077
  printf '%s\n' "$SUB_URL" > "$URL_FILE"
  unset SUB_URL
  /bin/chmod 600 "$URL_FILE"
fi

if [ ! -f "$CONFIG" ]; then
  /bin/mkdir -p "$ROOT" "$PANEL_DIR" "$AGENTS" "$BIN_DIR"
  /bin/chmod 700 "$ROOT"
  NEED_BOOTSTRAP=1
fi

/bin/mkdir -p "$ROOT" "$PANEL_DIR" "$AGENTS" "$BIN_DIR" "$BACKUP"
/bin/chmod 700 "$ROOT" "$BACKUP"
if [ -f "$CONFIG" ]; then /bin/cp -p "$CONFIG" "$BACKUP/config.json"; fi
for f in "$AGENTS/$LABEL.plist" "$AGENTS/$PANEL_LABEL.plist"; do
  if [ -f "$f" ]; then /bin/cp -p "$f" "$BACKUP/"; fi
done
if [ -f "$AGENTS/com.codex.sing-box-subscription-refresh.plist" ]; then
  /bin/cp -p "$AGENTS/com.codex.sing-box-subscription-refresh.plist" "$BACKUP/"
fi
if [ -x "$BIN_DIR/sing-box" ]; then /bin/cp -p "$BIN_DIR/sing-box" "$BACKUP/sing-box"; fi

say "Downloading official sing-box $VERSION asset: $ASSET"
TMP=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/sing-box-kit.XXXXXX")
trap '/bin/rm -rf "$TMP"' EXIT HUP INT TERM
URL="https://github.com/SagerNet/sing-box/releases/download/v${VERSION}/${ASSET}"
/usr/bin/curl --fail --location --proto '=https' --max-time 120 "$URL" -o "$TMP/sing-box.tar.gz" || die "download failed"
/usr/bin/tar -xzf "$TMP/sing-box.tar.gz" -C "$TMP"
FOUND=$(/usr/bin/find "$TMP" -type f -name sing-box -perm -111 | /usr/bin/head -1)
[ -n "$FOUND" ] || die "archive does not contain sing-box binary"
/usr/bin/install -m 0755 "$FOUND" "$BIN_DIR/sing-box.new"
"$BIN_DIR/sing-box.new" version >/dev/null || die "downloaded binary failed to execute"
/bin/mv -f "$BIN_DIR/sing-box.new" "$BIN_DIR/sing-box"

if [ "$NEED_BOOTSTRAP" -eq 1 ]; then
  say "Building initial config from the private subscription..."
  say "The complete generated config is kept only under $ROOT."
  "$SCRIPT_DIR/bootstrap-config.sh" "$URL_FILE" "$CONFIG" "$BIN_DIR/sing-box" "$VERSION" "$ARCH" "$OS_MAJOR"
fi

say "Validating config with installed binary..."
"$BIN_DIR/sing-box" check -c "$CONFIG"

if ! /usr/bin/ruby -e 'require "webrick"' >/dev/null 2>&1; then
  say "Installing WEBrick Ruby gem for panel compatibility..."
  /usr/bin/gem install --user-install webrick -v 1.8.1 --no-document || die "WEBrick gem install failed"
fi

if ! /usr/bin/ruby "$SCRIPT_DIR/refresh-blanc-subscription.rb" --dry-run >/dev/null 2>&1; then
  say "Subscription dry-run is not applicable yet or failed; no subscription overwrite performed"
fi

/usr/bin/install -m 0700 "$SCRIPT_DIR/monitor.rb" "$PANEL_DIR/monitor.rb"
/usr/bin/install -m 0700 "$SCRIPT_DIR/refresh-blanc-subscription.rb" "$ROOT/refresh-blanc-subscription.rb"

cat > "$TMP/$LABEL.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$LABEL</string>
<key>ProgramArguments</key><array><string>$BIN_DIR/sing-box</string><string>run</string><string>-c</string><string>$CONFIG</string></array>
<key>RunAtLoad</key><true/><key>KeepAlive</key><true/>
<key>StandardOutPath</key><string>$ROOT/sing-box.log</string>
<key>StandardErrorPath</key><string>$ROOT/sing-box.err</string>
</dict></plist>
EOF
cat > "$TMP/$PANEL_LABEL.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$PANEL_LABEL</string>
<key>ProgramArguments</key><array><string>/usr/bin/ruby</string><string>$PANEL_DIR/monitor.rb</string></array>
<key>EnvironmentVariables</key><dict>
<key>SINGBOX_CONFIG</key><string>$CONFIG</string>
<key>SINGBOX_API</key><string>http://127.0.0.1:9090</string>
<key>SINGBOX_MONITOR_STATE</key><string>$ROOT/panel-state</string>
<key>SINGBOX_MONITOR_LOG</key><string>$ROOT/panel.log</string>
</dict>
<key>RunAtLoad</key><true/><key>KeepAlive</key><true/>
<key>StandardOutPath</key><string>$ROOT/panel.log</string>
<key>StandardErrorPath</key><string>$ROOT/panel.log</string>
</dict></plist>
EOF
cat > "$TMP/com.codex.sing-box-subscription-refresh.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>com.codex.sing-box-subscription-refresh</string>
<key>ProgramArguments</key><array><string>/usr/bin/ruby</string><string>$ROOT/refresh-blanc-subscription.rb</string></array>
<key>EnvironmentVariables</key><dict>
<key>SINGBOX_CONFIG</key><string>$CONFIG</string>
<key>SINGBOX_SUBSCRIPTION_FILE</key><string>$URL_FILE</string>
<key>SINGBOX_BIN</key><string>$BIN_DIR/sing-box</string>
<key>SINGBOX_LAUNCHD_SERVICE</key><string>gui/$(/usr/bin/id -u)/$LABEL</string>
</dict>
<key>RunAtLoad</key><true/><key>StartInterval</key><integer>43200</integer>
<key>StandardOutPath</key><string>$ROOT/subscription-refresh.log</string>
<key>StandardErrorPath</key><string>$ROOT/subscription-refresh.log</string>
</dict></plist>
EOF
/usr/bin/plutil -lint "$TMP/$LABEL.plist" "$TMP/$PANEL_LABEL.plist"
/usr/bin/install -m 0644 "$TMP/$LABEL.plist" "$AGENTS/$LABEL.plist"
/usr/bin/install -m 0644 "$TMP/$PANEL_LABEL.plist" "$AGENTS/$PANEL_LABEL.plist"
/usr/bin/plutil -lint "$TMP/com.codex.sing-box-subscription-refresh.plist"
/usr/bin/install -m 0644 "$TMP/com.codex.sing-box-subscription-refresh.plist" "$AGENTS/com.codex.sing-box-subscription-refresh.plist"

say "Loading user LaunchAgents (no root/LaunchDaemon needed)."
/bin/launchctl unload "$AGENTS/$LABEL.plist" >/dev/null 2>&1 || true
/bin/launchctl load "$AGENTS/$LABEL.plist"
/bin/launchctl unload "$AGENTS/$PANEL_LABEL.plist" >/dev/null 2>&1 || true
/bin/launchctl load "$AGENTS/$PANEL_LABEL.plist"
/bin/launchctl unload "$AGENTS/com.codex.sing-box-subscription-refresh.plist" >/dev/null 2>&1 || true
/bin/launchctl load "$AGENTS/com.codex.sing-box-subscription-refresh.plist"
/bin/sleep 3
/usr/bin/curl --fail --silent --max-time 5 http://127.0.0.1:8765/ >/dev/null || die "panel did not start; see $ROOT/panel.log"
say "Installed. Panel listens on loopback only: http://127.0.0.1:8765"
say "Backup: $BACKUP"
say "Logs: $ROOT/sing-box.log, $ROOT/sing-box.err, $ROOT/panel.log"
say "Subscription auto-refresh: at login and every 12 hours"
