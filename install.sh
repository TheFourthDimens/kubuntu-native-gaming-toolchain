#!/usr/bin/env bash
set -euo pipefail

if [[ "$EUID" -ne 0 ]]; then
  echo "Please run as root: sudo ./install.sh"
  exit 1
fi

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "Installing build & signing dependencies..."
dpkg --add-architecture i386
[[ -f /etc/apt/sources.list.d/ubuntu.sources ]] && sed -i -E 's/^Types: deb$/Types: deb deb-src/' /etc/apt/sources.list.d/ubuntu.sources
apt-get update
apt-get install -y build-essential bc bison flex libssl-dev libelf-dev dwarves \
  ccache debhelper equivs dpkg-dev apt-utils gnupg curl git python3 \
  sbsigntool mokutil openssl rustc rust-src bindgen clang lld llvm rustfmt clippy \
  meson ninja-build gcc-multilib g++-multilib
apt-get build-dep -y libzstd zlib lz4 openssl

mkdir -p /etc/dkms/framework.conf.d
install -m 0644 "$REPO_DIR/kernel/llvm-kernel.conf" /etc/dkms/framework.conf.d/llvm-kernel.conf
if [[ ! -f /etc/dkms/nvidia.conf ]] || grep -q "Installed by kubuntu-native-gaming-toolchain" /etc/dkms/nvidia.conf; then
  install -m 0644 "$REPO_DIR/kernel/nvidia.conf" /etc/dkms/nvidia.conf
else
  echo "Warning: /etc/dkms/nvidia.conf already exists and was not installed by this toolchain; leaving untouched."
fi
echo "Initializing local APT signing key & repositories..."
mkdir -p /var/local/kernel-repo /var/local/native-repo /etc/apt/keyrings /root/apt-repo-key
chmod 700 /root/apt-repo-key
if ! gpg --homedir /root/apt-repo-key --list-secret-keys 2>/dev/null | grep -q sec; then
  gpg --homedir /root/apt-repo-key --batch --passphrase '' \
    --quick-generate-key "Local Native Repo <root@localhost>" default default never
fi
gpg --homedir /root/apt-repo-key --export | gpg --dearmor --yes -o /etc/apt/keyrings/local-native-repo.gpg
cp -f /etc/apt/keyrings/local-native-repo.gpg /etc/apt/keyrings/local-kernel-repo.gpg

cat > /etc/apt/sources.list.d/local-native-repos.sources << 'SOURCES'
Types: deb
URIs: file:/var/local/kernel-repo
Suites: ./
Signed-By: /etc/apt/keyrings/local-kernel-repo.gpg

Types: deb
URIs: file:/var/local/native-repo
Suites: ./
Signed-By: /etc/apt/keyrings/local-native-repo.gpg
SOURCES

id -u nativebuilder >/dev/null 2>&1 || useradd -r -m -s /usr/sbin/nologin nativebuilder

echo "Generating Secure Boot MOK signing keypair..."
mkdir -p /etc/kernel/mok
chmod 700 /etc/kernel/mok
if [[ ! -f /etc/kernel/mok/kernel-mok.priv ]]; then
  openssl req -new -x509 -newkey rsa:4096 -keyout /etc/kernel/mok/kernel-mok.priv \
    -out /etc/kernel/mok/kernel-mok.pem -nodes -days 36500 \
    -subj "/CN=Custom Native Kernel MOK/"
  openssl x509 -in /etc/kernel/mok/kernel-mok.pem -outform DER -out /etc/kernel/mok/kernel-mok.der
  chmod 600 /etc/kernel/mok/kernel-mok.priv
  echo "[!] Enroll /etc/kernel/mok/kernel-mok.der via: mokutil --import /etc/kernel/mok/kernel-mok.der"
fi

echo "Fetching official kernel PGP signing keys..."
TMP_GPG=$(mktemp -d)
chmod 700 "$TMP_GPG"
KEY_BASE=$(printf '%s://%s.%s.%s/pub/scm/docs/kernel/pgpkeys.git/plain/keys' 'https' 'git' 'kernel' 'org')
curl -fsSL --proto '=https' --tlsv1.2 "${KEY_BASE}/647F28654894E3BD457199BE38DBBDC86092693E.asc" \
  | gpg --homedir "$TMP_GPG" --batch --import
curl -fsSL --proto '=https' --tlsv1.2 "${KEY_BASE}/ABAF11C65A2970B130ABE3C479BE3E4300411886.asc" \
  | gpg --homedir "$TMP_GPG" --batch --import
gpg --homedir "$TMP_GPG" --export \
  647F28654894E3BD457199BE38DBBDC86092693E \
  ABAF11C65A2970B130ABE3C479BE3E4300411886 > /etc/kernel-signing-keys.gpg
rm -rf "$TMP_GPG"

echo "Installing scripts, APT hooks, and systemd units..."
install -m 700 "$REPO_DIR/kernel/build-local-kernel-repo.sh" /usr/local/sbin/
install -m 755 "$REPO_DIR/kernel/check-custom-kernel-pre-update.sh" /usr/local/sbin/
install -m 644 "$REPO_DIR/kernel/99custom-kernel-check" /etc/apt/apt.conf.d/
install -m 755 "$REPO_DIR/kernel/zz-autoremove-custom-znver5" /etc/kernel/postinst.d/
mkdir -p /etc/kernel/postrm.d
ln -sf /etc/kernel/postinst.d/zz-autoremove-custom-znver5 /etc/kernel/postrm.d/zz-autoremove-custom-znver5
install -m 755 "$REPO_DIR/kernel/zz-sign-custom-kernel" /etc/kernel/postinst.d/

install -m 755 "$REPO_DIR/native-repo/build-native-repo.sh" /usr/local/sbin/
install -m 755 "$REPO_DIR/native-repo/native-build-watch" /usr/local/bin/
install -m 644 "$REPO_DIR/native-repo/99-native-repo-builder" /etc/apt/apt.conf.d/
install -m 644 "$REPO_DIR/native-repo/native-repo-builder.service" /etc/systemd/system/

install -m 755 "$REPO_DIR/proton/build-proton-znver5" /usr/local/bin/

install -m 755 "$REPO_DIR/gpu-tuning/nvidia-tune.sh" /usr/local/bin/
install -m 644 "$REPO_DIR/gpu-tuning/nvidia-power-limit.service" /etc/systemd/system/
mkdir -p /etc/systemd/system/nvidia-persistenced.service.d
install -m 644 "$REPO_DIR/gpu-tuning/shutdown-order.conf" /etc/systemd/system/nvidia-persistenced.service.d/
[[ ! -f /etc/native-toolchain.conf ]] && install -m 644 "$REPO_DIR/config/native-toolchain.conf.example" /etc/native-toolchain.conf

systemctl daemon-reload
systemctl enable nvidia-power-limit.service
echo "Installation complete!"
