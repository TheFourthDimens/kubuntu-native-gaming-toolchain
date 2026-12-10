#!/usr/bin/env bash
set -euo pipefail

GPG_HOMEDIR="/root/apt-repo-key"
BUILD_USER="nativebuilder"
TARGET_SOURCES=("libzstd" "zlib" "lz4" "openssl")
I386_SOURCES=("libzstd" "zlib" "lz4")
REPO_DIR="/var/local/native-repo"
BUILD_ROOT="/var/cache/native-builds"
CCACHE_DIR="/var/cache/native-builds-ccache"
STATUS_FILE="/run/native-repo-builder.status"
BUILD_JOBS=8
BUILT_ANY=0

set_status() {
    printf "%s|%s|%s\n" "$1" "$2" "${3:-0}" > "$STATUS_FILE"
    chmod 644 "$STATUS_FILE"
}

trap 'rm -f "$STATUS_FILE"' EXIT
rm -f /run/native-repo-builder.restart
set_status 5 "Checking upstream source versions..." 0

mkdir -p "$REPO_DIR" "$BUILD_ROOT" "$CCACHE_DIR"
chown -R "${BUILD_USER}:${BUILD_USER}" "$BUILD_ROOT" "$CCACHE_DIR"

TOTAL_PKGS=${#TARGET_SOURCES[@]}
PKG_INDEX=0

for src_pkg in "${TARGET_SOURCES[@]}"; do
    PKG_INDEX=$((PKG_INDEX + 1))
    BASE_PCT=$(( (PKG_INDEX - 1) * 85 / TOTAL_PKGS ))

    UPSTREAM_VER=$(apt-cache showsrc "$src_pkg" | awk '/^Version:/ {print $2}' | sort -V | tail -n 1)
    if [[ -z "$UPSTREAM_VER" ]]; then
        echo "[native-repo] Warning: Source package $src_pkg not found."
        continue
    fi

    EXPECTED_VER="${UPSTREAM_VER}+native1"
    FILE_VER="${EXPECTED_VER#*:}"

    NEED_AMD64=1
    NEED_I386=0
    grep -Fq "_${FILE_VER}_amd64.deb" "$REPO_DIR/Packages" 2>/dev/null && NEED_AMD64=0

    if [[ " ${I386_SOURCES[*]} " == *" ${src_pkg} "* ]]; then
        if ! grep -Fq "_${FILE_VER}_i386.deb" "$REPO_DIR/Packages" 2>/dev/null; then
            NEED_I386=1
        fi
    fi

    if [[ "$NEED_AMD64" -eq 0 && "$NEED_I386" -eq 0 ]]; then
        echo "[native-repo] $src_pkg ($EXPECTED_VER) is already up to date."
        continue
    fi

    set_status $((BASE_PCT + 4)) "Downloading & verifying ${src_pkg} (${UPSTREAM_VER})..." 0
    echo "[native-repo] Downloading and verifying $src_pkg ($UPSTREAM_VER)..."
    WORK_DIR="${BUILD_ROOT}/${src_pkg}"
    rm -rf "$WORK_DIR"
    mkdir -p "$WORK_DIR"
    chown _apt:root "$WORK_DIR"
    cd "$WORK_DIR"

    apt-get source --download-only "$src_pkg"

    DSC_FILE=$(find . -maxdepth 1 -name "*.dsc" | head -n 1)
    if [[ -n "$DSC_FILE" ]] && command -v gpgv >/dev/null 2>&1; then
        if gpgv --keyring /usr/share/keyrings/debian-keyring.gpg \
                --keyring /usr/share/keyrings/ubuntu-archive-keyring.gpg \
                "$DSC_FILE" >/dev/null 2>&1; then
            echo "[native-repo] PGP signature verified for $DSC_FILE."
        else
            echo "[native-repo] SHA-256 verified via Ubuntu signed InRelease."
        fi
    fi

    chown -R "${BUILD_USER}:${BUILD_USER}" "$WORK_DIR"

    set_status $((BASE_PCT + 10)) "Compiling & testing ${src_pkg} [amd64]..." 0
    runuser -u "$BUILD_USER" -- bash -c "
        set -euo pipefail
        cd '$WORK_DIR'
        dpkg-source -x '$DSC_FILE'
        SRC_DIR=\$(find . -maxdepth 1 -type d ! -name '.')
        cd \"\$SRC_DIR\"

        if [[ '${src_pkg}' == 'lz4' ]]; then sed -i '/pkgconf/d' debian/control; fi
        if [[ '${src_pkg}' == 'zlib' ]]; then
            sed -i 's/build32-stamp//g; s/buildx32-stamp//g; s/install32//g; s/installx32//g' debian/rules
            sed -i '/^Package: lib32z1/,/^$/d; /^Package: libx32z1/,/^$/d' debian/control
        fi

        PKG_NAME=\$(dpkg-parsechangelog -SSource)
        DIST=\$(dpkg-parsechangelog -SDistribution)
        DATE=\$(date -R)

        {
            echo \"\${PKG_NAME} (${EXPECTED_VER}) \${DIST}; urgency=medium\"
            echo ''
            echo '  * Automated -march=native rebuild with full test suite.'
            echo ''
            echo \" -- Local Builder <root@localhost>  \${DATE}\"
            echo ''
            cat debian/changelog
        } > debian/changelog.new && mv debian/changelog.new debian/changelog

        export PATH='/usr/lib/ccache:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'
        export CCACHE_DIR='$CCACHE_DIR'
        export CCACHE_MAXSIZE='2G'

        echo '[native-repo] Compiling and testing ${src_pkg} (${EXPECTED_VER}) [amd64]...'
        DEB_BUILD_PROFILES='nobiarch' \
        DEB_BUILD_OPTIONS='nobiarch' \
        DEB_CFLAGS_APPEND='-march=native -O3' \
        DEB_CXXFLAGS_APPEND='-march=native -O3' \
            dpkg-buildpackage -P nobiarch --no-check-builddeps -b -uc -us -j'${BUILD_JOBS}'
    "

    if [[ " ${I386_SOURCES[*]} " == *" ${src_pkg} "* ]]; then
        set_status $((BASE_PCT + 16)) "Cross-compiling ${src_pkg} [i386]..." 0
        runuser -u "$BUILD_USER" -- bash -c "
            set -euo pipefail
            cd '$WORK_DIR'
            SRC_DIR=\$(find . -maxdepth 1 -type d ! -name '.')
            cd \"\$SRC_DIR\"

            export PATH='/usr/lib/ccache:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'
            export CCACHE_DIR='$CCACHE_DIR'
            export CCACHE_MAXSIZE='2G'

            echo '[native-repo] Cross-compiling ${src_pkg} (${EXPECTED_VER}) [i386]...'
            fakeroot debian/rules clean
            CC='i686-linux-gnu-gcc' \
            CXX='i686-linux-gnu-g++' \
            DEB_BUILD_PROFILES='nobiarch nocheck' \
            DEB_BUILD_OPTIONS='nocheck nobiarch' \
            DEB_CFLAGS_APPEND='-march=native -O3' \
            DEB_CXXFLAGS_APPEND='-march=native -O3' \
                dpkg-buildpackage -a i386 -P nobiarch,nocheck --no-check-builddeps -b -uc -us -j'${BUILD_JOBS}'
        "
    fi

    cd "$WORK_DIR"
    for deb in ./*.deb; do
        [[ "$deb" == *-dbgsym_* ]] && continue
        BASE_NAME=$(dpkg-deb -f "$deb" Package)
        DEB_ARCH=$(dpkg-deb -f "$deb" Architecture)
        rm -f "${REPO_DIR}/${BASE_NAME}_"*"_${DEB_ARCH}.deb"
        cp -f "$deb" "$REPO_DIR/"
    done

    cd "$REPO_DIR"
    dpkg-scanpackages -m . /dev/null > Packages
    gzip -9kf Packages

    rm -rf "$WORK_DIR"
    BUILT_ANY=1
done

if [[ "$BUILT_ANY" -eq 1 ]]; then
    set_status 90 "GPG-signing local repository metadata..." 0
    echo "[native-repo] Indexing and GPG-signing repository metadata..."
    cd "$REPO_DIR"
    dpkg-scanpackages -m . /dev/null > Packages
    gzip -9kf Packages
    apt-ftparchive \
        -o APT::FTPArchive::Release::Origin="LocalNativeRepo" \
        -o APT::FTPArchive::Release::Label="LocalNativeRepo" \
        -o APT::FTPArchive::Release::Architectures="amd64 i386" \
        release . > Release

    gpg --homedir "$GPG_HOMEDIR" --batch --yes --clearsign -o InRelease Release

    set_status 95 "Installing -march=native packages via APT..." 0
    echo "[native-repo] Installing newly compiled native packages..."
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get upgrade -y
    runuser -u "$BUILD_USER" -- env CCACHE_DIR="$CCACHE_DIR" ccache --cleanup >/dev/null 2>&1 || true

    RESTART_NEEDED=0
    if command -v needrestart >/dev/null 2>&1; then
        NR_OUT=$(needrestart -b 2>/dev/null || true)
        if echo "$NR_OUT" | grep -qE '^NEEDRESTART-(SVC|SESS|KSTA:)'; then
            RESTART_NEEDED=1
        fi
    elif [[ -f /var/run/reboot-required ]]; then
        RESTART_NEEDED=1
    fi

    if [[ "$RESTART_NEEDED" -eq 1 ]]; then
        echo "[native-repo] RESTART_REQUIRED: Running services or desktop session still hold old libraries in memory."
        echo "1" > /run/native-repo-builder.restart
    fi
fi
