#!/usr/bin/env bash
# AppMare Build Script — handles all platforms
# Usage: bash build.sh <platform>
# Platforms: Androidnewapk | androidkeystore | playnew | playkey | IOS | MAC | Windows | Web | WebServer | WebCloudRunDeploy | WebAzureDeploy
set -euo pipefail

PLATFORM="${1:?Usage: build.sh <platform>}"

# ── Detect .NET major version from csproj ─────────────────────────────────
# grep -E only: the macOS runners ship BSD grep, which has no -P.
detect_dotnet_major() {
    grep -oE 'net[0-9]+\.0' SampleApp/SampleApp.csproj | grep -oE '[0-9]+' | sort -rn | head -1
}

# ── Detect bundle ID from csproj ──────────────────────────────────────────
detect_bundle_id() {
    { grep -oE '<ApplicationId>[^<]+' SampleApp/SampleApp.csproj || \
      grep -oE '<BundleIdentifier>[^<]+' SampleApp/SampleApp.csproj || true; } | head -1 | sed -E 's/<[^>]+>//'
}

# ── Install .NET SDK ───────────────────────────────────────────────────────
# .NET 11 is pinned: the newest preview (rc.3) fails every build with NETSDK1147 (maui-tizen).
# Override with DOTNET_SDK_VERSION when moving to a newer SDK.
DOTNET11_SDK_VERSION="${DOTNET_SDK_VERSION:-11.0.100-rc.2.26504.105}"
sdk_version_args() {
    if [ "$1" = "11" ]; then
        [ "$2" = "ps" ] && echo "-Version $DOTNET11_SDK_VERSION" || echo "--version $DOTNET11_SDK_VERSION"
    else
        [ "$2" = "ps" ] && echo "-Channel $1.0" || echo "--channel $1.0"
    fi
}
install_dotnet() {
    local major="$1"
    echo ">>> Installing .NET ${major}.0..."
    case "$(uname -s)" in
        MINGW*|MSYS*|CYGWIN*)
            # dotnet-install.sh can't detect Git Bash on Windows; use the PowerShell installer.
            curl -fsSL -o dotnet-install.ps1 https://dot.net/v1/dotnet-install.ps1
            # The installer shells out to tar; Git Bash's GNU tar reads "C:" as a remote
            # host, so put Windows' own tar.exe (System32) first for this call.
            PATH="/c/Windows/System32:$PATH" powershell -NoProfile -ExecutionPolicy Bypass -File dotnet-install.ps1 \
                $(sdk_version_args "$major" ps) -InstallDir "$(cygpath -w "$HOME/.dotnet")"
            export DOTNET_ROOT="$(cygpath -w "$HOME/.dotnet")"
            ;;
        *)
            curl -fsSL https://dot.net/v1/dotnet-install.sh | \
                bash -s -- $(sdk_version_args "$major" sh) --install-dir "$HOME/.dotnet"
            export DOTNET_ROOT="$HOME/.dotnet"
            ;;
    esac
    export PATH="$HOME/.dotnet:$PATH"
    dotnet --version
}

# ── Download and extract project ZIP ──────────────────────────────────────
download_project() {
    # Skip download if already extracted (e.g., after AI auto-fix retry)
    if [ -f "SampleApp/SampleApp.csproj" ]; then
        echo ">>> Project already exists, skipping download to preserve fixes"
        return
    fi
    echo ">>> Downloading project..."
    wget -q -O AppName.zip "$PROJECTURL"
    command -v 7z &>/dev/null || brew install sevenzip -q
    7z x AppName.zip -y -bd
}

# ── OneSignal notification ─────────────────────────────────────────────────
notify() {
    local msg="$1"
    curl -sf --location 'https://api.onesignal.com/notifications' \
        --header 'Content-Type: application/json' \
        --header "Authorization: Basic ${ONESIGNALAPI}" \
        --data "{
            \"app_id\": \"897e14e3-7897-4206-aa80-ee2fd35c7c0d\",
            \"include_subscription_ids\": [\"${ONESIGNAL_SUB_ID}\"],
            \"contents\": {\"en\": \"${msg}\"}
        }" || true
}

# ── Keychain setup (iOS + macOS) ───────────────────────────────────────────
setup_keychain() {
    security create-keychain -p 2001 build.keychain
    security default-keychain -s build.keychain
    security list-keychains -s build.keychain
    security unlock-keychain -p 2001 build.keychain
    security set-keychain-settings -t 3600 -u build.keychain
}

# ── Apple signing via fastlane cert + sigh (no git repo needed) ────────────
install_apple_signing() {
    local bundle_id="$1"
    local platform="${2:-ios}"   # ios | macos

    local api_key_json
    api_key_json=$(jq -n \
        --arg key       "$APIKEY" \
        --arg key_id    "$KEYID" \
        --arg issuer_id "$ISSUERID" \
        '{key: $key, key_id: $key_id, issuer_id: $issuer_id, in_house: false}')

    # Download/create distribution certificate → installs into keychain
    fastlane cert \
        --api_key "$api_key_json" \
        --platform "$platform" \
        --output_path /tmp/certs

    security set-key-partition-list \
        -S apple-tool:,apple:,codesign: \
        -s -k 2001 build.keychain

    # Download/create provisioning profile → installs into ~/Library/MobileDevice/Provisioning Profiles/
    fastlane sigh \
        --api_key "$api_key_json" \
        --app_identifier "$bundle_id" \
        --platform "$platform" \
        --output_path /tmp/profiles \
        --skip_install false
}

# ── Set artifact paths as GitHub env vars ─────────────────────────────────
set_env() { echo "${1}=${2}" >> "$GITHUB_ENV"; }

# ── Website (MauiWeb): the app on a server, pages sent as real HTML ───────
# SampleApp.Web published with NativeAOT for linux-x64: one native binary, no .dll files.
# Packaged in web-site/ (binary "site", Resources/, Dockerfile) and web-site.tar.gz, which the
# deploy steps (Cloud Run, Azure App Service) take from here.
# The binary links against the build machine's glibc: built on Ubuntu 22.04 (glibc 2.35) it also
# runs on Debian 12 (Azure App Service's image, glibc 2.36) and on anything newer.
# A fresh .NET 11 SDK has no Microsoft.Maui.Sdk pack, so a net11.0 project with UseMaui fails with
# NETSDK1147 ("maui-tizen" is just the first workload that contains it). Install only that pack,
# at the version of the MAUI workload manifest in use — no mobile or Tizen workloads needed.
ensure_maui_sdk_pack() {
    dotnet workload update >/dev/null 2>&1 || true
    local root="${DOTNET_ROOT:-$HOME/.dotnet}" manifest version dest
    manifest=$(ls -d "$root"/sdk-manifests/*/microsoft.net.sdk.maui/* 2>/dev/null | sort -V | tail -1)
    [ -z "$manifest" ] && return 0
    version=$(basename "$manifest")
    dest="$root/packs/Microsoft.Maui.Sdk/$version"
    [ -d "$dest" ] && return 0
    echo ">>> Installing Microsoft.Maui.Sdk pack $version"
    mkdir -p "$dest"
    curl -fsSL "https://api.nuget.org/v3-flatcontainer/microsoft.maui.sdk/$version/microsoft.maui.sdk.$version.nupkg" -o /tmp/maui-sdk.nupkg
    (cd "$dest" && unzip -q -o /tmp/maui-sdk.nupkg)
}

publish_web_server() {
    DOTNET_MAJOR=$(detect_dotnet_major)
    install_dotnet "$DOTNET_MAJOR"
    # The MauiWeb patcher targets the final .NET 11 runtime, alongside the pinned RC SDK.
    if [ "$DOTNET_MAJOR" = 11 ] && ! dotnet --list-runtimes | grep -q 'Microsoft.NETCore.App 11.0.0 \['; then
        curl -fsSL https://dot.net/v1/dotnet-install.sh | bash -s -- --runtime dotnet --version 11.0.0 --install-dir "$HOME/.dotnet"
    fi
    # NativeAOT links with clang; zlib for System.IO.Compression.
    if ! command -v clang &>/dev/null || ! dpkg -s zlib1g-dev &>/dev/null; then
        $SUDO apt-get update -qq && DEBIAN_FRONTEND=noninteractive $SUDO apt-get install -y -qq clang zlib1g-dev
    fi
    command -v unzip &>/dev/null || { $SUDO apt-get update -qq && DEBIAN_FRONTEND=noninteractive $SUDO apt-get install -y -qq unzip; }
    ensure_maui_sdk_pack
    # AppMareWebsite=true: the app project builds only net11.0 (no mobile workloads needed here).
    dotnet publish SampleApp.Web/SampleApp.Web.csproj -c Release -r linux-x64 -p:AppMareWebsite=true -o out/web
}

build_web_server() {
    download_project
    if [ -z "${APPMARE_IN_CONTAINER:-}" ] && command -v docker &>/dev/null; then
        # The runner keeps a .NET SDK too: the auto-fix agent builds there.
        install_dotnet "$(detect_dotnet_major)"
        ensure_maui_sdk_pack
        mkdir -p "$HOME/.nuget/packages"
        docker run --rm -e APPMARE_IN_CONTAINER=1 -e DOTNET_CLI_TELEMETRY_OPTOUT=1 -e DOTNET_NOLOGO=1 \
            -v "$PWD:/w" -v "$HOME/.nuget/packages:/root/.nuget/packages" -w /w ubuntu:22.04 bash -c '
                set -e
                apt-get update -qq
                DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl ca-certificates libicu70 clang zlib1g-dev unzip >/dev/null
                status=0
                bash .github/scripts/build.sh WebPublish || status=$?
                # Hand the outputs back to the runner user.
                chown -R '"$(id -u):$(id -g)"' /w /root/.nuget/packages
                exit $status'
    else
        SUDO=$(command -v sudo || true) publish_web_server
    fi

    rm -rf web-site && mkdir -p web-site
    cp out/web/SampleApp.Web web-site/site
    chmod +x web-site/site
    [ -d out/web/Resources ] && cp -R out/web/Resources web-site/
    [ -d out/web/wwwroot ] && cp -R out/web/wwwroot web-site/
    # Never ship symbols or managed leftovers.
    find web-site -name "*.dll" -o -name "*.pdb" -o -name "*.dbg" | xargs rm -f

    cat > web-site/Dockerfile <<'DOCKER'
# The site is one native binary: only the OS libraries .NET needs (glibc, OpenSSL, ICU).
FROM mcr.microsoft.com/dotnet/runtime-deps:10.0-noble
WORKDIR /app
COPY . .
ENV PORT=8080
EXPOSE 8080
USER $APP_UID
ENTRYPOINT ["/app/site"]
DOCKER

    tar czf web-site.tar.gz -C web-site .
    ls -la web-site
    echo ">>> Website built: $(du -sh web-site | cut -f1)"
}

# ═══════════════════════════════════════════════════════════════════════════
# Platform builds
# ═══════════════════════════════════════════════════════════════════════════

case "$PLATFORM" in

# ─────────────────────────────────────────────────────────────────────────
# Android: generate new keystore → APK + AAB only
# ─────────────────────────────────────────────────────────────────────────
Androidnewapk)
    download_project
    DOTNET_MAJOR=$(detect_dotnet_major)
    install_dotnet "$DOTNET_MAJOR"
    dotnet workload install maui-android

    # A retry runs in the same workspace; keytool refuses to overwrite an alias.
    rm -f "$(pwd)/AppMare.keystore"
    keytool -genkeypair -v \
        -keystore "$(pwd)/AppMare.keystore" \
        -keyalg RSA -keysize 2048 -validity 365000 \
        -storepass "$KEYSTOREPASS" \
        -alias    "$KEYSTOREALIAS" \
        -dname    "cn=Appmare"

    dotnet publish SampleApp/SampleApp.csproj -f "net${DOTNET_MAJOR}.0-android" -c Release \
        -p:TargetFrameworks="net${DOTNET_MAJOR}.0-android" \
        -p:AndroidKeyStore=true \
        -p:AndroidSigningKeyStore="$(pwd)/AppMare.keystore" \
        -p:AndroidSigningKeyAlias="$KEYSTOREALIAS" \
        -p:AndroidSigningKeyPass="$KEYSTOREPASS" \
        -p:AndroidSigningStorePass="$KEYSTOREPASS"

    AAB=$(find SampleApp/bin/Release/net${DOTNET_MAJOR}.0-android/publish -name "*Signed*.aab" | head -1)
    APK=$(find SampleApp/bin/Release/net${DOTNET_MAJOR}.0-android/publish -name "*Signed*.apk" | head -1)
    printf "Alias: %s\nPassword: %s\nSave this keystore for future publishes.\n" \
        "$KEYSTOREALIAS" "$KEYSTOREPASS" > KeyStoreCredentials.txt

    set_env "aab-path"   "$AAB"
    set_env "apk-path"   "$APK"
    set_env "key-path"   "$(pwd)/AppMare.keystore"
    set_env "creds-path" "KeyStoreCredentials.txt"

    notify "✅ Android APK/AAB build complete"
    ;;

# ─────────────────────────────────────────────────────────────────────────
# Android: existing keystore → APK + AAB only
# ─────────────────────────────────────────────────────────────────────────
androidkeystore)
    download_project
    DOTNET_MAJOR=$(detect_dotnet_major)
    install_dotnet "$DOTNET_MAJOR"
    dotnet workload install maui-android

    wget -q -O "$(pwd)/AppMare.keystore" "$KEYURL"

    dotnet publish SampleApp/SampleApp.csproj -f "net${DOTNET_MAJOR}.0-android" -c Release \
        -p:TargetFrameworks="net${DOTNET_MAJOR}.0-android" \
        -p:AndroidKeyStore=true \
        -p:AndroidSigningKeyStore="$(pwd)/AppMare.keystore" \
        -p:AndroidSigningKeyAlias="$KEYSTOREALIAS" \
        -p:AndroidSigningKeyPass="$KEYSTOREPASS" \
        -p:AndroidSigningStorePass="$KEYSTOREPASS"

    AAB=$(find SampleApp/bin/Release/net${DOTNET_MAJOR}.0-android/publish -name "*Signed*.aab" | head -1)
    APK=$(find SampleApp/bin/Release/net${DOTNET_MAJOR}.0-android/publish -name "*Signed*.apk" | head -1)

    set_env "aab-path" "$AAB"
    set_env "apk-path" "$APK"

    notify "✅ Android APK/AAB build complete"
    ;;

# ─────────────────────────────────────────────────────────────────────────
# Play Store: generate new keystore → upload to Play
# ─────────────────────────────────────────────────────────────────────────
playnew)
    download_project
    DOTNET_MAJOR=$(detect_dotnet_major)
    install_dotnet "$DOTNET_MAJOR"
    dotnet workload install maui-android
    BUNDLE_ID=$(detect_bundle_id)

    # A retry runs in the same workspace; keytool refuses to overwrite an alias.
    rm -f "$(pwd)/AppMare.keystore"
    keytool -genkeypair -v \
        -keystore "$(pwd)/AppMare.keystore" \
        -keyalg RSA -keysize 2048 -validity 365000 \
        -storepass "$KEYSTOREPASS" \
        -alias    "$KEYSTOREALIAS" \
        -dname    "cn=Appmare"

    dotnet publish SampleApp/SampleApp.csproj -f "net${DOTNET_MAJOR}.0-android" -c Release \
        -p:TargetFrameworks="net${DOTNET_MAJOR}.0-android" \
        -p:AndroidKeyStore=true \
        -p:AndroidSigningKeyStore="$(pwd)/AppMare.keystore" \
        -p:AndroidSigningKeyAlias="$KEYSTOREALIAS" \
        -p:AndroidSigningKeyPass="$KEYSTOREPASS" \
        -p:AndroidSigningStorePass="$KEYSTOREPASS"

    AAB=$(find SampleApp/bin/Release/net${DOTNET_MAJOR}.0-android/publish -name "*Signed*.aab" | head -1)
    printf "Alias: %s\nPassword: %s\nSave this keystore for future publishes.\n" \
        "$KEYSTOREALIAS" "$KEYSTOREPASS" > KeyStoreCredentials.txt

    # Deploy via fastlane supply (pre-installed on macOS runners)
    echo "$PLAYDATA" > /tmp/play-key.json
    fastlane supply \
        --aab "$AAB" \
        --json_key /tmp/play-key.json \
        --package_name "$BUNDLE_ID" \
        --track "${PLAY_TRACK:-production}"

    set_env "aab-path"   "$AAB"
    set_env "key-path"   "$(pwd)/AppMare.keystore"
    set_env "creds-path" "KeyStoreCredentials.txt"

    notify "✅ Play Store upload complete (${PLAY_TRACK:-production})"
    ;;

# ─────────────────────────────────────────────────────────────────────────
# Play Store: existing keystore → upload to Play
# ─────────────────────────────────────────────────────────────────────────
playkey)
    download_project
    DOTNET_MAJOR=$(detect_dotnet_major)
    install_dotnet "$DOTNET_MAJOR"
    dotnet workload install maui-android
    BUNDLE_ID=$(detect_bundle_id)

    wget -q -O "$(pwd)/AppMare.keystore" "$KEYURL"

    dotnet publish SampleApp/SampleApp.csproj -f "net${DOTNET_MAJOR}.0-android" -c Release \
        -p:TargetFrameworks="net${DOTNET_MAJOR}.0-android" \
        -p:AndroidKeyStore=true \
        -p:AndroidSigningKeyStore="$(pwd)/AppMare.keystore" \
        -p:AndroidSigningKeyAlias="$KEYSTOREALIAS" \
        -p:AndroidSigningKeyPass="$KEYSTOREPASS" \
        -p:AndroidSigningStorePass="$KEYSTOREPASS"

    AAB=$(find SampleApp/bin/Release/net${DOTNET_MAJOR}.0-android/publish -name "*Signed*.aab" | head -1)

    echo "$PLAYDATA" > /tmp/play-key.json
    fastlane supply \
        --aab "$AAB" \
        --json_key /tmp/play-key.json \
        --package_name "$BUNDLE_ID" \
        --track "${PLAY_TRACK:-production}"

    set_env "aab-path" "$AAB"

    notify "✅ Play Store upload complete (${PLAY_TRACK:-production})"
    ;;

# ─────────────────────────────────────────────────────────────────────────
# iOS → App Store / TestFlight
# ─────────────────────────────────────────────────────────────────────────
IOS)
    download_project
    DOTNET_MAJOR=$(detect_dotnet_major)
    install_dotnet "$DOTNET_MAJOR"
    dotnet workload install maui-ios --skip-manifest-update
    BUNDLE_ID=$(detect_bundle_id)

    sudo xcode-select -s "$(ls -d /Applications/Xcode_*.app | sort -V | tail -1)" || true

    setup_keychain
    install_apple_signing "$BUNDLE_ID" "ios"

    CODE_SIGNING_KEY=$(security find-identity -p codesigning -v \
        | grep '"' | head -n1 | awk -F '"' '{print $2}')
    PROFILE=$(ls ~/Library/MobileDevice/Provisioning\ Profiles/*.mobileprovision 2>/dev/null | head -1)

    dotnet publish SampleApp/SampleApp.csproj -f "net${DOTNET_MAJOR}.0-ios" -c Release \
        -p:TargetFrameworks="net${DOTNET_MAJOR}.0-ios" \
        -p:ArchiveOnBuild=true \
        -p:RuntimeIdentifier=ios-arm64 \
        -p:CodesignKey="$CODE_SIGNING_KEY" \
        -p:CodesignProvision="$PROFILE"

    IPA=$(find SampleApp/bin/Release/net${DOTNET_MAJOR}.0-ios/ios-arm64/publish \
        -name "*.ipa" | head -1)

    mkdir -p ~/private_keys
    echo "$APIKEY" > ~/private_keys/AuthKey_${KEYID}.p8

    xcrun altool --validate-app -f "$IPA" -t ios \
        --apiKey "$KEYID" --apiIssuer "$ISSUERID"
    xcrun altool --upload-app   -f "$IPA" -t ios \
        --apiKey "$KEYID" --apiIssuer "$ISSUERID"

    set_env "ipa-path" "$IPA"

    notify "✅ iOS App Store upload complete"
    ;;

# ─────────────────────────────────────────────────────────────────────────
# macOS → Mac App Store / TestFlight
# ─────────────────────────────────────────────────────────────────────────
MAC)
    download_project
    DOTNET_MAJOR=$(detect_dotnet_major)
    install_dotnet "$DOTNET_MAJOR"
    dotnet workload install maui-maccatalyst --skip-manifest-update
    BUNDLE_ID=$(detect_bundle_id)

    setup_keychain
    install_apple_signing "$BUNDLE_ID" "macos"

    CODE_SIGNING_KEY=$(security find-identity -p codesigning -v \
        | grep 'Apple Distribution' | head -n1 | awk -F '"' '{print $2}')
    PKG_SIGNING_KEY=$(security find-identity -p macappstore -v \
        | grep '3rd Party Mac Developer Installer' | head -n1 | awk -F '"' '{print $2}')
    PROFILE=$(ls ~/Library/MobileDevice/Provisioning\ Profiles/*.mobileprovision 2>/dev/null | head -1)

    dotnet publish SampleApp/SampleApp.csproj -f "net${DOTNET_MAJOR}.0-maccatalyst" -c Release \
        -p:TargetFrameworks="net${DOTNET_MAJOR}.0-maccatalyst" \
        -p:CreatePackage=true \
        -p:EnableCodeSigning=true \
        -p:EnablePackageSigning=true \
        -p:CodesignKey="$CODE_SIGNING_KEY" \
        -p:CodesignProvision="$PROFILE" \
        -p:PackageSigningKey="$PKG_SIGNING_KEY"

    PKG=$(find SampleApp/bin/Release/net${DOTNET_MAJOR}.0-maccatalyst/publish \
        -name "*.pkg" | head -1)

    mkdir -p ~/private_keys
    echo "$APIKEY" > ~/private_keys/AuthKey_${KEYID}.p8

    xcrun altool --validate-app -f "$PKG" -t osx \
        --apiKey "$KEYID" --apiIssuer "$ISSUERID"
    xcrun altool --upload-app   -f "$PKG" -t osx \
        --apiKey "$KEYID" --apiIssuer "$ISSUERID"

    set_env "pkg-path" "$PKG"

    notify "✅ macOS App Store upload complete"
    ;;

# ─────────────────────────────────────────────────────────────────────────
# Windows → single EXE
# ─────────────────────────────────────────────────────────────────────────
Windows)
    echo ">>> Downloading project (Windows)..."
    curl -fsSL -o AppName.zip "$PROJECTURL"

    if command -v 7z &>/dev/null; then
        7z x AppName.zip -y -bd
    else
        powershell -Command "Expand-Archive -Path AppName.zip -DestinationPath . -Force"
    fi

    DOTNET_MAJOR=$(detect_dotnet_major)
    install_dotnet "$DOTNET_MAJOR"
    dotnet workload install maui-windows

    dotnet publish SampleApp/SampleApp.csproj \
        -f "net${DOTNET_MAJOR}.0-windows10.0.19041.0" \
        -p:TargetFrameworks="net${DOTNET_MAJOR}.0-windows10.0.19041.0" \
        -c Release \
        -p:RuntimeIdentifierOverride=win-x64 \
        -p:WindowsPackageType=None \
        -p:WindowsAppSDKSelfContained=true \
        -p:PublishSingleFile=true \
        --self-contained true \
        -p:PublishTrimmed=true \
        -p:TrimMode=partial

    EXE=$(find SampleApp/bin/Release/net${DOTNET_MAJOR}.0-windows10.0.19041.0/win-x64/publish \
        -name "*.exe" | head -1)

    set_env "exe-path" "$EXE"

    notify "✅ Windows build complete"
    ;;

# ─────────────────────────────────────────────────────────────────────────
# Web → WASM via Avalonia.Controls.Maui → Firebase Hosting
# ─────────────────────────────────────────────────────────────────────────
Web)
    download_project
    DOTNET_MAJOR=$(detect_dotnet_major)
    install_dotnet "$DOTNET_MAJOR"
    dotnet workload install wasm-tools
    
    dotnet workload restore SampleApp/SampleApp.csproj

    dotnet publish SampleApp.Browser/SampleApp.Browser.csproj -f "net${DOTNET_MAJOR}.0-browser" -c Release

    export WWWROOT=$(find . -path "*/publish/wwwroot" -type d | head -1)

    # Deploy via Firebase Hosting REST API (Python stdlib — no npm/firebase-tools)
    python3 "$(dirname "$0")/firebase_deploy.py"

    set_env "web-url" "https://${FIREBASE_PROJECT_ID}.web.app"
    notify "✅ Web app live at https://${FIREBASE_PROJECT_ID}.web.app"
    ;;

# ─────────────────────────────────────────────────────────────────────────
# Website (MauiWeb) → web-site.tar.gz artifact; deploy targets build on this
# ─────────────────────────────────────────────────────────────────────────
# Inside the Ubuntu 22.04 container of build_web_server.
WebPublish)
    SUDO="" publish_web_server
    ;;

WebServer)
    build_web_server
    set_env "web-artifact" "web-site.tar.gz"
    # A deploy target reports when the site is live instead.
    [ -z "${WEB_DEPLOY_TARGET:-}" ] && notify "✅ Website built"
    ;;

# ─────────────────────────────────────────────────────────────────────────
# Website → the member's Google Cloud Run (after WebServer built web-site/).
# A separate step from the build: only it holds AppMare's deploy key.
# ─────────────────────────────────────────────────────────────────────────
WebCloudRunDeploy)
    [ -f web-site/site ] || { echo "web-site/ is missing: run build.sh WebServer first"; exit 1; }
    CLOUDRUN="$(dirname "$0")/cloudrun_deploy.py"
    # AppMare's own registry and service account (the member gave it access to their project).
    IMAGE=$(python3 "$CLOUDRUN" image)
    REGISTRY="${IMAGE%%/*}"
    python3 "$CLOUDRUN" token | docker login -u oauth2accesstoken --password-stdin "https://${REGISTRY}"
    docker build -t "$IMAGE" web-site
    docker push "$IMAGE"
    WEB_URL=$(python3 "$CLOUDRUN" deploy "$IMAGE")
    echo ">>> Website live at $WEB_URL"
    set_env "web-url" "$WEB_URL"
    notify "✅ Website live at $WEB_URL"
    ;;

# ─────────────────────────────────────────────────────────────────────────
# Website → the member's Azure App Service (after WebServer built web-site/).
# A separate step from the build: only it holds the member's Microsoft sign-in.
# ─────────────────────────────────────────────────────────────────────────
WebAzureDeploy)
    [ -f web-site/site ] || { echo "web-site/ is missing: run build.sh WebServer first"; exit 1; }
    WEB_URL=$(python3 "$(dirname "$0")/azure_deploy.py" deploy web-site)
    echo ">>> Website live at $WEB_URL"
    set_env "web-url" "$WEB_URL"
    notify "✅ Website live at $WEB_URL"
    ;;

*)
    echo "Unknown platform: $PLATFORM"
    exit 1
    ;;
esac
