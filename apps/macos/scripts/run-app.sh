#!/usr/bin/env bash
set -euo pipefail

# Builds the native Pomo macOS app bundle and launches it.
#
# Pomo consumes the local HudsonKit ("Hudson") package. HUDSONKIT_WITH_VOICE=0
# keeps Hudson's manifest from pulling its optional vox/Termini git dependencies,
# so the build is fully offline.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
app_name="Pomo"
product_name="Pomo"
# Local dev builds get a `.dev` bundle id + label so they don't collide with an
# installed Pomo — LaunchServices would otherwise dedupe launches (and `pomo://`
# routing) to the wrong copy. DMG/release builds (build-dmg.sh) override these
# back to the canonical id, so signing / notarization / installs are unaffected.
bundle_id="${POMO_BUNDLE_ID:-dev.pomo.hud.dev}"
display_name="${POMO_DISPLAY_NAME:-Pomo Dev}"
app_path="${POMO_APP_PATH:-}"
support_dir="${POMO_SUPPORT_DIR:-Pomo}"
url_scheme="${POMO_URL_SCHEME:-pomo}"

# Derive the version from the app's own git tags rather than a fixed fallback.
# A hardcoded default made every dev build stamp an ancient number, so a build
# from today's source read as *older* than an installed release and looked stale
# in the menu bar / Settings.
#
# `--match 'v[0-9]*'` is required: this is a monorepo and `git describe --tags`
# alone picks up sibling namespaces like `cli-v0.3.7`.
#   short  -> 0.2.9                        (CFBundleShortVersionString)
#   build  -> 0.2.9-24-g27c1db5-dirty      (CFBundleVersion; commits ahead + sha)
# so a dev build is always identifiable, and `-dirty` says it has uncommitted
# source. POMO_VERSION still overrides both (build-dmg.sh relies on that).
derive_version() {
  local described
  described="$(git -C "$repo_root" describe --tags --match 'v[0-9]*' --dirty 2>/dev/null || true)"
  if [[ -z "$described" ]]; then
    # No tag reachable (shallow clone, no git); stay honest instead of inventing.
    local sha
    sha="$(git -C "$repo_root" rev-parse --short HEAD 2>/dev/null || echo unknown)"
    printf '0.0.0\t0.0.0-g%s\n' "$sha"
    return
  fi
  printf '%s\t%s\n' "${described%%-*}" "$described"
}

if [[ -n "${POMO_VERSION:-}" ]]; then
  version="$POMO_VERSION"
  build_version="$POMO_VERSION"
else
  _derived="$(derive_version)"
  version="${_derived%%$'\t'*}"       # 0.2.9
  version="${version#v}"              # strip the tag's leading v
  build_version="${_derived#*$'\t'}"  # 0.2.9-24-g27c1db5-dirty
  build_version="${build_version#v}"
fi

configuration=release
restart=false
# Prefer a stable Developer ID when one is available. Accessibility permission
# is bound to the app's code requirement; ad-hoc signing changes that identity
# on every rebuild and can leave a stale or missing System Settings row.
# Contributors without a signing identity still get a launchable ad-hoc build.
default_sign_identity() {
  if [[ -n "${POMO_SIGN_IDENTITY:-}" ]]; then
    printf '%s\n' "$POMO_SIGN_IDENTITY"
    return
  fi

  local identity
  identity="$({ security find-identity -v -p codesigning 2>/dev/null || true; } \
    | sed -n 's/^[[:space:]]*[0-9]*)[[:space:]]*\([A-F0-9]\{40\}\)[[:space:]]*"Developer ID Application:[^"]*".*/\1/p' \
    | head -n 1)"
  printf '%s\n' "${identity:--}"
}

sign_identity="$(default_sign_identity)"

pomo_process_lines() {
  ps -axo pid=,command= | awk -v app="$app_name" '$0 ~ "/" app "\\.app/Contents/MacOS/" app "$"'
}

parse_process_line() {
  local line="$1"
  line="${line#"${line%%[![:space:]]*}"}"
  local pid="${line%%[[:space:]]*}"
  local command="${line#"$pid"}"
  command="${command#"${command%%[![:space:]]*}"}"
  printf '%s\t%s\n' "$pid" "$command"
}

stop_pomo_processes() {
  local line parsed pid
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    parsed="$(parse_process_line "$line")"
    pid="${parsed%%$'\t'*}"
    [[ -n "$pid" ]] || continue
    kill "$pid" 2>/dev/null || true
  done < <(pomo_process_lines)
}

wait_for_pomo_processes_to_exit() {
  local attempt
  for attempt in {1..20}; do
    if [[ -z "$(pomo_process_lines)" ]]; then
      return 0
    fi
    sleep 0.1
  done
}

stop_other_pomo_processes() {
  local expected_executable="$1"
  local line parsed pid command
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    parsed="$(parse_process_line "$line")"
    pid="${parsed%%$'\t'*}"
    command="${parsed#*$'\t'}"
    [[ -n "$pid" && "$command" != "$expected_executable" ]] || continue
    echo "  Stopping duplicate $app_name at $command"
    kill "$pid" 2>/dev/null || true
  done < <(pomo_process_lines)
}

copy_framework() {
  local framework_name="$1"
  local search_root="$2"
  local destination="$3"
  local source

  source="$(find "$search_root" -maxdepth 8 -path "*/$framework_name" -type d 2>/dev/null | head -n 1 || true)"
  if [[ -z "$source" ]]; then
    return 1
  fi

  ditto "$source" "$destination/$framework_name"
  return 0
}

bundle_swiftpm_frameworks() {
  local executable="$1"
  local build_bin_dir="$2"
  local frameworks_dir="$app_path/Contents/Frameworks"
  local framework_names=()
  local framework_name

  while IFS= read -r framework_name; do
    framework_names+=("$framework_name")
  done < <(
    otool -L "$executable" |
      awk '/@rpath\/.*\.framework\// { split($1, parts, "/"); print parts[2] }' |
      sort -u
  )

  if (( ${#framework_names[@]} == 0 )); then
    return 0
  fi

  mkdir -p "$frameworks_dir"
  for framework_name in "${framework_names[@]}"; do
    if copy_framework "$framework_name" "$build_bin_dir" "$frameworks_dir"; then
      continue
    fi
    if copy_framework "$framework_name" "$repo_root/.build/artifacts" "$frameworks_dir"; then
      continue
    fi

    echo "Could not find required framework: $framework_name" >&2
    exit 1
  done

  if ! otool -l "$executable" | grep -q '@executable_path/../Frameworks'; then
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$executable"
  fi
}

usage() {
  cat <<EOF
Usage: run-app.sh [--amp] [--debug] [--restart] [--no-open] [--sign IDENTITY]

  --debug     Build the debug configuration (faster iteration)
  --amp       Build and launch the Pomo Amp music-player variant
  --yamp      Legacy alias for --amp
  --restart   Quit a running copy of this app before launching
  --no-open   Build + bundle only; don't launch
  --sign IDENTITY  Code-sign with IDENTITY. Defaults to POMO_SIGN_IDENTITY,
                   then an installed Developer ID, then ad-hoc ("-").
EOF
}

open_app=true
while [[ $# -gt 0 ]]; do
  case "$1" in
    --amp|--yamp)
      app_name="Pomo Amp"
      product_name="PomoAmp"
      bundle_id="${POMO_BUNDLE_ID:-dev.pomo.amp.dev}"
      display_name="${POMO_DISPLAY_NAME:-Pomo Amp Dev}"
      support_dir="${POMO_SUPPORT_DIR:-Pomo Amp}"
      url_scheme="${POMO_URL_SCHEME:-pomo-amp}"
      shift
      ;;
    --debug) configuration=debug; shift ;;
    --restart) restart=true; shift ;;
    --no-open) open_app=false; shift ;;
    --sign)
      if [[ $# -lt 2 || "${2:-}" == --* ]]; then
        echo "--sign requires an identity, for example: --sign -" >&2
        usage
        exit 64
      fi
      sign_identity="$2"
      shift 2
      ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 64 ;;
  esac
done

if [[ -z "$app_path" ]]; then
  app_path="$repo_root/dist/$app_name.app"
fi

cd "$repo_root"
export HUDSONKIT_WITH_VOICE=0

icon_icns="$repo_root/Resources/AppIcon.icns"
if [[ ! -f "$icon_icns" ]]; then
  echo "▸ Generating app icon…"
  swift "$repo_root/scripts/generate-app-icon.swift" || echo "  (icon generation failed, continuing without icon)"
fi

# Build the cookie helper (rookie) — optional; enables `login import`.
cookie_helper="$repo_root/tools/cookie-helper/target/release/pomo-cookies"
if command -v cargo >/dev/null 2>&1; then
  echo "▸ Building cookie helper (rookie)…"
  ( cd "$repo_root/tools/cookie-helper" && cargo build --release ) >/dev/null 2>&1 \
    || echo "  (cookie helper build failed; 'login import' will be unavailable)"
fi

echo "▸ Building $app_name ($configuration)…"
build_args=()
if [[ "$configuration" == "release" ]]; then
  build_args+=(-c release)
fi
swift build ${build_args[@]+"${build_args[@]}"} --product "$product_name"
build_bin_dir="$(swift build ${build_args[@]+"${build_args[@]}"} --show-bin-path)"
bin_path="$build_bin_dir/$product_name"

echo "▸ Assembling $app_name.app…"
rm -rf "$app_path"
mkdir -p "$app_path/Contents/MacOS" "$app_path/Contents/Resources"
cp "$bin_path" "$app_path/Contents/MacOS/$app_name"
chmod +x "$app_path/Contents/MacOS/$app_name"
bundle_swiftpm_frameworks "$app_path/Contents/MacOS/$app_name" "$build_bin_dir"

# Bundle the HudsonKit frameworks next to the executable. The binary links them
# via @rpath (which includes Contents/MacOS), so without this the app aborts at
# launch with "Library not loaded: @rpath/HudsonUI.framework".
bin_dir="$(dirname "$bin_path")"
for fw in "$bin_dir"/*.framework; do
  [ -e "$fw" ] || continue
  ditto "$fw" "$app_path/Contents/MacOS/$(basename "$fw")"
done

if [[ -f "$icon_icns" ]]; then
  cp "$icon_icns" "$app_path/Contents/Resources/AppIcon.icns"
fi

if [[ -f "$cookie_helper" ]]; then
  cp "$cookie_helper" "$app_path/Contents/MacOS/pomo-cookies"
  chmod +x "$app_path/Contents/MacOS/pomo-cookies"
fi

cat > "$app_path/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>$app_name</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>$bundle_id</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>$display_name</string>
  <key>CFBundleDisplayName</key>
  <string>$display_name</string>
  <key>PomoProductName</key>
  <string>$app_name</string>
  <key>PomoSupportDirectory</key>
  <string>$support_dir</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>$version</string>
  <key>CFBundleVersion</key>
  <string>$build_version</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSAudioCaptureUsageDescription</key>
  <string>Pomo Amp can optionally analyze playback audio to animate the visualizer. Audio is not saved.</string>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key>
      <string>$bundle_id</string>
      <key>CFBundleURLSchemes</key>
      <array>
        <string>$url_scheme</string>
      </array>
    </dict>
  </array>
</dict>
</plist>
PLIST

if [[ -n "$sign_identity" ]]; then
  if ! command -v codesign >/dev/null 2>&1; then
    echo "codesign is required for --sign." >&2
    exit 69
  fi

  echo "▸ Signing $app_name.app…"
  codesign_args=(--force --deep --sign "$sign_identity")
  if [[ "$sign_identity" != "-" ]]; then
    codesign_args+=(--options runtime --timestamp)
  fi
  codesign "${codesign_args[@]}" "$app_path"
  codesign --verify --deep --strict --verbose=2 "$app_path"
fi

# Strip the quarantine flag so the locally-built bundle launches without a
# Gatekeeper prompt. Signed release builds still need notarization for sharing.
"$repo_root/scripts/dequarantine-app.sh" "$app_path" >/dev/null 2>&1 || true

echo "▸ Built $app_path"
if [[ -n "$sign_identity" ]]; then
  echo "  Signed with: $sign_identity"
  echo "  For distribution, notarize and staple the app before publishing."
else
  echo "  Unsigned build. If macOS blocks it after moving or copying, run:"
  printf '  scripts/dequarantine-app.sh %q\n' "$app_path"
  echo "  Use the path to the copy you actually open, such as /Applications/$app_name.app."
fi

if [[ "$restart" == true ]]; then
  stop_pomo_processes
  wait_for_pomo_processes_to_exit
fi

if [[ "$open_app" == true ]]; then
  echo "▸ Launching…"
  open "$app_path"
  if [[ "$restart" == true ]]; then
    sleep 0.7
    stop_other_pomo_processes "$app_path/Contents/MacOS/$app_name"
  fi
fi
