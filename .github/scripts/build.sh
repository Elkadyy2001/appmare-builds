#!/usr/bin/env bash
# AppMare Build Script — handles all platforms
# Usage: bash build.sh <platform>
# Platforms: Androidnewapk | androidkeystore | playnew | playkey | IOS | MAC | Windows | Web | WebServer | WebBrowser | WebCloudRunDeploy | WebAzureDeploy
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
# fastlane is on GitHub's Macs, not on its Linux machines (Android builds run there).
need_fastlane() { command -v fastlane >/dev/null 2>&1 || sudo gem install fastlane --no-document -q; }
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

# ── iOS / Mac workload together with the Xcode it was made for ────────────
# The iOS SDK 27.3 only builds with Xcode 27.3. A new workload is out before GitHub has its Xcode, so the newest pair that
# is really on this machine is used: first today's workload, then the last one known to work with an older Xcode.
xcode_for_workload() {   # platform (iOS | MacCatalyst) → path of the matching Xcode, or nothing
    local root need
    root=$(dirname "$(readlink -f "$(command -v dotnet)" 2>/dev/null || command -v dotnet)")
    need=$(ls -d "$root/packs/Microsoft.$1.Sdk.net${DOTNET_MAJOR}.0_"* "$HOME/.dotnet/packs/Microsoft.$1.Sdk.net${DOTNET_MAJOR}.0_"* 2>/dev/null | sed 's/.*_//' | sort -V | tail -1 || true)
    [ -n "$need" ] || return 0
    ls -d "/Applications/Xcode_${need}.app" "/Applications/Xcode_${need}."*.app 2>/dev/null | sort -V | tail -1 || true
}
install_apple_workload() {   # workload id, platform
    local found version
    echo ">>> Xcodes here: $(ls -d /Applications/Xcode*.app | tr '\n' ' ')"
    dotnet workload install "$1"   # (with --skip-manifest-update it installed the workload of an older preview)
    found=$(xcode_for_workload "$2")
    for version in 11.0.100.1; do
        [ -n "$found" ] && break
        echo ">>> No Xcode here for today's $1; trying workload set $version"
        dotnet workload uninstall "$1" || true
        rm -rf "$(dirname "$(command -v dotnet)")/packs/Microsoft.$2.Sdk.net"* "$HOME/.dotnet/packs/Microsoft.$2.Sdk.net"*
        dotnet workload install "$1" --version "$version"
        found=$(xcode_for_workload "$2")
    done
    [ -n "$found" ] || { echo "error: no Xcode on this machine fits the $1 workload"; exit 1; }
    echo ">>> Using $found"
    sudo xcode-select -s "$found"
    xcodebuild -version
}

# ── Is every library the app needs inside it? ─────────────────────────────
# An app with a missing one is built and uploaded without an error, and closes as soon as it is opened.
check_libraries() {   # App.app
    local root missing
    root="$1"; [ -d "$root/Contents" ] && root="$root/Contents"
    missing=$(cd "$root"; { find . -type f \( -path "*/Frameworks/*" -o -path "*/MacOS/*" -o -name "*.dylib" \); find . -maxdepth 1 -type f; } | while read -r file; do
        file -b "$file" | grep -q Mach-O || continue
        otool -L "$file" 2>/dev/null | awk '/^\t@rpath/ && !/weak\)/{print $1}' | while read -r need; do
            need="${need#@rpath/}"
            [ "${need#libswift}" = "$need" ] || continue
            [ -e "Frameworks/$need" ] || [ -e "$need" ] || [ -e "MonoBundle/$need" ] || echo "$(basename "$file") needs $need"
        done
    done | sort -u)
    [ -z "$missing" ] || { echo "error: the app would close as soon as it is opened, libraries are missing: $(echo "$missing" | tr '\n' ';')"; exit 1; }
    echo ">>> Every library is in the app"
}

# ── Keychain setup (iOS + macOS) ───────────────────────────────────────────
setup_keychain() {
    security create-keychain -p 2001 build.keychain
    security default-keychain -s build.keychain
    security list-keychains -s build.keychain
    security unlock-keychain -p 2001 build.keychain
    security set-keychain-settings -t 3600 -u build.keychain
}

# ── Apple signing: certificate and profile from the customer's App Store Connect key (apple_signing.py) ──
install_apple_signing() {   # bundle id, ios | mac → PROFILE_NAME
    local out=/tmp/apple-signing file
    rm -rf "$out"; mkdir -p "$out"
    python3 -m venv /tmp/signing-env
    /tmp/signing-env/bin/pip install -q pycryptodome==3.23.0   # fixed: another version could compute another key
    NEEDS_PUSH=$(grep -rqs "aps-environment" SampleApp/Platforms/*/Entitlements.plist && echo 1 || echo 0) \
        /tmp/signing-env/bin/python "$GITHUB_WORKSPACE/.github/scripts/apple_signing.py" "$1" "$2" "$out"

    for file in AppleWWDRCAG2 AppleWWDRCAG3 AppleWWDRCAG4 AppleWWDRCAG6; do   # Apple's own certificates in between
        curl -fsSL -o "$out/$file.crt" "https://www.apple.com/certificateauthority/$file.cer" && security import "$out/$file.crt" -k build.keychain >/dev/null 2>&1 || true
    done
    security import "$out/key.pem" -k build.keychain -T /usr/bin/codesign -T /usr/bin/productbuild -T /usr/bin/productsign -T /usr/bin/security
    for file in "$out"/*.cer; do security import "$file" -k build.keychain; done
    rm -f "$out/key.pem"
    security set-key-partition-list -S apple-tool:,apple:,codesign:,productbuild:,productsign: -s -k 2001 build.keychain >/dev/null
    for file in "$HOME/Library/MobileDevice/Provisioning Profiles" "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"; do
        mkdir -p "$file"; cp "$out"/*provision* "$file/"
    done
    PROFILE_NAME=$(cat "$out/profile-name.txt")
}

# ── Open an .apk on an Android phone (emulator) and see that it stays open ──
open_on_android() {   # app.apk
    local sdk="${ANDROID_HOME:-/usr/local/lib/android/sdk}" image="system-images;android-35;google_apis;x86_64" id pid
    local adb="$sdk/platform-tools/adb"
    id=$(detect_bundle_id)
    echo 'KERNEL=="kvm", GROUP="kvm", MODE="0666", OPTIONS+="static_node=kvm"' | sudo tee /etc/udev/rules.d/99-kvm.rules >/dev/null
    sudo udevadm control --reload-rules; sudo udevadm trigger --name-match=kvm
    yes | "$sdk/cmdline-tools/latest/bin/sdkmanager" "$image" emulator platform-tools >/dev/null 2>&1 || true
    export ANDROID_AVD_HOME=/tmp/avd; mkdir -p "$ANDROID_AVD_HOME"
    echo no | "$sdk/cmdline-tools/latest/bin/avdmanager" create avd -n testphone -k "$image" -d pixel_7 --force >/dev/null
    "$sdk/emulator/emulator" -avd testphone -no-window -no-audio -no-boot-anim -no-snapshot -gpu swiftshader_indirect -memory 4096 >/tmp/emulator.log 2>&1 &
    timeout 300 "$adb" wait-for-device shell 'while [ -z "$(getprop sys.boot_completed)" ]; do sleep 2; done' || { tail -20 /tmp/emulator.log; echo "error: the Android phone did not start (not the app's fault)"; exit 1; }
    "$adb" install -r "$1"
    "$adb" logcat -c || true
    "$adb" shell monkey -p "$id" -c android.intent.category.LAUNCHER 1 >/dev/null
    sleep 45
    "$adb" exec-out screencap -p > "$PWD/first-screen.png" || true
    set_env "creds-path" "$PWD/first-screen.png"
    pid=$("$adb" shell pidof "$id" | tr -d '\r' || true)
    if [ -z "$pid" ] || "$adb" logcat -d -b crash | grep -q "$id"; then
        "$adb" logcat -d -b crash | tail -80; "$adb" logcat -d | grep -iE "FATAL|AndroidRuntime|mono-rt|dotnet|DOTNET|UNHANDLED" | tail -60
        echo "error: the app closed by itself after it was opened on an Android phone"; exit 1
    fi
    echo ">>> The app opened on an Android phone and stayed open"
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

# Mauneo's patcher targets the final .NET 11 runtime, alongside the pinned RC SDK.
ensure_final_runtime() {
    if [ "$(detect_dotnet_major)" = 11 ] && ! dotnet --list-runtimes | grep -q 'Microsoft.NETCore.App 11.0.0 \['; then
        curl -fsSL https://dot.net/v1/dotnet-install.sh | bash -s -- --runtime dotnet --version 11.0.0 --install-dir "$HOME/.dotnet"
    fi
}

publish_web_server() {
    DOTNET_MAJOR=$(detect_dotnet_major)
    install_dotnet "$DOTNET_MAJOR"
    ensure_final_runtime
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

# ── Website that runs in the visitor's browser (Mauneo Browser) ────────────
# The public package AppMare.Mauneo.Maui.Browser turns SampleApp into plain files (JavaScript); no key or secret is needed.
# Packaged as web-site.tar.gz with one folder, wwwroot/: AppMare's hosting only sends the files.
MAUNEO_BROWSER_VERSION="${MAUNEO_BROWSER_VERSION:-1.4.2-preview.4}"
build_web_browser() {
    download_project
    install_dotnet "$(detect_dotnet_major)"
    ensure_final_runtime
    ensure_maui_sdk_pack
    node --version

    local title dir=SampleApp.WebBrowser
    title=$({ grep -oE '<ApplicationTitle>[^<]+' SampleApp/SampleApp.csproj || true; } | head -1 | sed -E 's/<[^>]+>//')
    mkdir -p "$dir"
    # Mauneo was called MauiWeb: projects written with the old name get today's, or the server's library would come along and the
    # app would not start in a browser. (AppMare.MauiWeb.X 1.2.2 -> AppMare.Mauneo.X, namespace MauiWeb -> Mauneo.)
    find SampleApp SampleApp.Web -type f \( -name '*.cs' -o -name '*.csproj' -o -name '*.xaml' \) -not -path '*/obj/*' -not -path '*/bin/*' -print0 |
        V="$MAUNEO_BROWSER_VERSION" xargs -0 perl -pi -e 's/AppMare\.MauiWeb(\.\w+)?" Version="[^"]+"/"AppMare.Mauneo".($1 || ".Maui")."\" Version=\"$ENV{V}\""/ge; s/AppMare\.Mauneo(\.\w+)" Version="[^"]+"/AppMare.Mauneo$1" Version="$ENV{V}"/g; s/(?<!AppMare)(?<!AppMare\.)MauiWeb/Mauneo/g'
    # WebPages.cs (written by AppMare's export) gives each page its address. The names of the add-ons are those of SampleApp.Web.
    cat > "$dir/$dir.csproj" <<PROJECT
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net11.0</TargetFramework>
    <SkipValidateMauiImplicitPackageReferences>true</SkipValidateMauiImplicitPackageReferences>
    <SatelliteResourceLanguages>en</SatelliteResourceLanguages>
    <RestoreAdditionalProjectSources>\$(RestoreAdditionalProjectSources);\$(MSBuildThisFileDirectory)../SampleApp/local_packages</RestoreAdditionalProjectSources>
    <MauneoTitle>${title:-Website}</MauneoTitle>
    <MauneoSetup>WebPages.Register</MauneoSetup>
  </PropertyGroup>
  <ItemGroup>
    <Compile Include="../SampleApp.Web/WebPages.cs" />
    <ProjectReference Include="../SampleApp/SampleApp.csproj" />
    <PackageReference Include="AppMare.Mauneo.Maui.Browser" Version="$MAUNEO_BROWSER_VERSION" />
    <PackageReference Include="AppMare.Mauneo.Toolkit" Version="$MAUNEO_BROWSER_VERSION" />
    <PackageReference Include="AppMare.Mauneo.Maps" Version="$MAUNEO_BROWSER_VERSION" />
  </ItemGroup>
</Project>
PROJECT
    # AppMareWebsite=true: the app project builds only net11.0 (no mobile workloads needed here).
    dotnet publish "$dir/$dir.csproj" -c Release -p:AppMareWebsite=true
    local site="$dir/bin/Release/net11.0/publish/wwwroot"
    [ -f "$site/index.html" ] || { echo "error: the website has no pages"; exit 1; }

    rm -rf web-site && mkdir -p web-site
    cp -R "$site" web-site/wwwroot
    tar czf web-site.tar.gz -C web-site .
    echo ">>> Website built: $(du -sh web-site | cut -f1)"
}

# ═══════════════════════════════════════════════════════════════════════════
# Platform builds
# ═══════════════════════════════════════════════════════════════════════════

case "$PLATFORM" in

# ─────────────────────────────────────────────────────────────────────────
# Android: generate new keystore → APK + AAB only
# ─────────────────────────────────────────────────────────────────────────
Androidnewapk|AndroidCheck)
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

    # AppMare's own tests: does the app open on a phone and stay open? (never offered in the app)
    if [ "$PLATFORM" = AndroidCheck ]; then open_on_android "$APK"; exit 0; fi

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
    need_fastlane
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
    need_fastlane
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
    install_apple_workload maui-ios iOS
    BUNDLE_ID=$(detect_bundle_id)

    setup_keychain
    install_apple_signing "$BUNDLE_ID" ios

    CODE_SIGNING_KEY=$(security find-identity -p codesigning -v build.keychain | grep '"' | head -n1 | awk -F '"' '{print $2}' || true)
    [ -n "$CODE_SIGNING_KEY" ] || { echo "error: the signing certificate could not be used on this machine"; exit 1; }

    dotnet publish SampleApp/SampleApp.csproj -f "net${DOTNET_MAJOR}.0-ios" -c Release \
        -p:TargetFrameworks="net${DOTNET_MAJOR}.0-ios" \
        -p:ArchiveOnBuild=true \
        -p:RuntimeIdentifier=ios-arm64 \
        -p:CodesignKey="$CODE_SIGNING_KEY" \
        -p:CodesignProvision="$PROFILE_NAME"

    check_libraries "$(find SampleApp/bin/Release/net${DOTNET_MAJOR}.0-ios/ios-arm64 -maxdepth 1 -name "*.app" | head -1)"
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
# iOS without an Apple key: only proves that the app builds (AppMare's own tests; the app never offers it).
# ─────────────────────────────────────────────────────────────────────────
IOSCheck)
    download_project
    DOTNET_MAJOR=$(detect_dotnet_major)
    install_dotnet "$DOTNET_MAJOR"
    install_apple_workload maui-ios iOS
    # Push and the like need a profile, and this build has none.
    for f in SampleApp/Platforms/*/Entitlements.plist; do printf '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict></dict></plist>' > "$f"; done
    dotnet publish SampleApp/SampleApp.csproj -f "net${DOTNET_MAJOR}.0-ios" -c Release \
        -p:TargetFrameworks="net${DOTNET_MAJOR}.0-ios" -p:RuntimeIdentifier=ios-arm64 -p:EnableCodeSigning=false -p:ArchiveOnBuild=false -p:BuildIpa=true
    check_libraries "$(find SampleApp/bin/Release/net${DOTNET_MAJOR}.0-ios/ios-arm64 -maxdepth 1 -name "*.app" | head -1)"
    IPA=$(find SampleApp/bin/Release -name "*.ipa" | head -1)
    [ -n "$IPA" ] || { echo "error: no .ipa was made"; exit 1; }
    set_env "ipa-path" "$IPA"

    # A build that is made can still close at launch (iOS 27 closes an app without a scene): open it on an iPhone here.
    BUNDLE_ID=$(detect_bundle_id)
    dotnet build SampleApp/SampleApp.csproj -f "net${DOTNET_MAJOR}.0-ios" -c Release \
        -p:TargetFrameworks="net${DOTNET_MAJOR}.0-ios" -p:RuntimeIdentifier=iossimulator-arm64 -p:EnableCodeSigning=false
    APP=$(find SampleApp/bin/Release/net${DOTNET_MAJOR}.0-ios/iossimulator-arm64 -maxdepth 1 -name "*.app" | head -1)
    PHONE=$(xcrun simctl list devices available -j | jq -r '[.devices | to_entries | sort_by(.key | capture("iOS-(?<a>[0-9]+)-(?<b>[0-9]+)") // {a:"0",b:"0"} | (.a|tonumber)*100 + (.b|tonumber)) | reverse | .[].value[] | select(.name | test("^iPhone [0-9]+"))][0].udid')
    xcrun simctl boot "$PHONE" || true
    xcrun simctl bootstatus "$PHONE" -b >/dev/null
    find "$APP" \( -name "*.framework" -o -name "*.dylib" \) -print0 | xargs -0 -I{} codesign -f -s - {} 2>/dev/null || true
    codesign -f -s - "$APP"
    xcrun simctl install "$PHONE" "$APP"
    touch /tmp/before-launch
    PID=$(xcrun simctl launch --stdout=/tmp/app.out --stderr=/tmp/app.err "$PHONE" "$BUNDLE_ID" | awk '{print $NF}' || true)
    sleep 30
    xcrun simctl io "$PHONE" screenshot "$PWD/first-screen.png" || true
    set_env "pkg-path" "$PWD/first-screen.png"
    if ! kill -0 "${PID:-999999}" 2>/dev/null; then
        echo ">>> What the app wrote:"; tail -60 /tmp/app.out /tmp/app.err 2>/dev/null || true
        echo ">>> Opened again, with its console:"
        ( xcrun simctl launch --console-pty "$PHONE" "$BUNDLE_ID" > /tmp/app.console 2>&1 & c=$!; sleep 20; kill $c 2>/dev/null ) || true
        tail -80 /tmp/app.console || true
        xcrun simctl spawn "$PHONE" log show --last 3m --style compact --predicate 'process == "SampleApp"' 2>/dev/null | grep -iE " (E|F) |exception|abort|reason" | tail -40 || true
        echo ">>> Crash reports:"
        for f in $(find ~/Library/Logs/DiagnosticReports "$HOME/Library/Developer/CoreSimulator/Devices/$PHONE" -name "*.ips" -newer /tmp/before-launch 2>/dev/null | head -2); do
            tail -n +2 "$f" | jq -r '"\(.procName) \(.exception) \(.termination)", (.asi // {} | tostring), (.lastExceptionBacktrace // [] | .[0:14][] | "  \(.symbol // .imageOffset)"), (.faultingThread as $t | .threads[$t].frames[0:25][] | "  \(.symbol // .imageOffset)")' || head -c 4000 "$f"
        done
        xcrun simctl spawn "$PHONE" log show --last 2m --style compact --predicate 'process == "SampleApp" OR eventMessage CONTAINS "'"$BUNDLE_ID"'"' 2>/dev/null | grep -iE "error|fault|exception|terminat|scene|crash|abort" | tail -40 || true
        echo "error: the app closed by itself after it was opened on an iPhone"; exit 1
    fi
    echo ">>> The app opened on an iPhone and stayed open"
    echo ">>> What it wrote:"; grep -a "^\[" /tmp/app.out | tail -20 || true
    ;;

# The same for the Mac.
MACCheck)
    download_project
    DOTNET_MAJOR=$(detect_dotnet_major)
    install_dotnet "$DOTNET_MAJOR"
    install_apple_workload maui-maccatalyst MacCatalyst
    # Push and the like need a profile, and this build has none.
    for f in SampleApp/Platforms/*/Entitlements.plist; do printf '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict></dict></plist>' > "$f"; done
    dotnet publish SampleApp/SampleApp.csproj -f "net${DOTNET_MAJOR}.0-maccatalyst" -c Release \
        -p:TargetFrameworks="net${DOTNET_MAJOR}.0-maccatalyst" -p:EnableCodeSigning=false -p:EnablePackageSigning=false -p:CreatePackage=true
    PKG=$(find SampleApp/bin/Release -name "*.pkg" | head -1)
    [ -n "$PKG" ] || { echo "error: no .pkg was made"; exit 1; }
    set_env "pkg-path" "$PKG"
    APP=$(find SampleApp/bin/Release -name "*.app" -maxdepth 5 | grep -v "maccatalyst-x64" | head -1)
    codesign -f -s - --deep "$APP"
    "$APP/Contents/MacOS/"* > /tmp/mac-app.log 2>&1 &
    PID=$!; sleep 25
    kill -0 "$PID" 2>/dev/null || { tail -40 /tmp/mac-app.log; echo "error: the app closed by itself after it was opened on a Mac"; exit 1; }
    kill "$PID"; echo ">>> The app opened on a Mac and stayed open"
    ;;

# ─────────────────────────────────────────────────────────────────────────
# macOS → Mac App Store / TestFlight
# ─────────────────────────────────────────────────────────────────────────
MAC)
    download_project
    DOTNET_MAJOR=$(detect_dotnet_major)
    install_dotnet "$DOTNET_MAJOR"
    install_apple_workload maui-maccatalyst MacCatalyst
    BUNDLE_ID=$(detect_bundle_id)

    setup_keychain
    install_apple_signing "$BUNDLE_ID" mac

    CODE_SIGNING_KEY=$(security find-identity -p codesigning -v build.keychain | grep 'Apple Distribution' | head -n1 | awk -F '"' '{print $2}' || true)
    PKG_SIGNING_KEY=$(security find-identity -v build.keychain | grep 'Mac Developer Installer' | head -n1 | awk -F '"' '{print $2}' || true)
    [ -n "$CODE_SIGNING_KEY" ] && [ -n "$PKG_SIGNING_KEY" ] || { echo "error: the signing certificates could not be used on this machine"; exit 1; }

    dotnet publish SampleApp/SampleApp.csproj -f "net${DOTNET_MAJOR}.0-maccatalyst" -c Release \
        -p:TargetFrameworks="net${DOTNET_MAJOR}.0-maccatalyst" \
        -p:CreatePackage=true \
        -p:EnableCodeSigning=true \
        -p:EnablePackageSigning=true \
        -p:CodesignKey="$CODE_SIGNING_KEY" \
        -p:CodesignProvision="$PROFILE_NAME" \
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
    # (an "if", not "&&": as the last line it made the script end with 1 for every Cloud Run / Azure site, so a good build
    # counted as failed and was never deployed)
    if [ -z "${WEB_DEPLOY_TARGET:-}" ]; then notify "✅ Website built"; fi
    ;;

# ─────────────────────────────────────────────────────────────────────────
# Website that runs in the visitor's browser → web-site.tar.gz
# ─────────────────────────────────────────────────────────────────────────
WebBrowser)
    build_web_browser
    set_env "web-artifact" "web-site.tar.gz"
    notify "✅ Website built"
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
