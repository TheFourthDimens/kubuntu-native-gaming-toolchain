#!/usr/bin/env bash
set -euo pipefail

if [[ "$EUID" -ne 0 ]]; then
  echo "Please run as root: sudo ./uninstall.sh"
  exit 1
fi

echo "Stopping and disabling systemd services..."
systemctl disable --now nvidia-power-limit.service 2>/dev/null || true
systemctl stop native-repo-builder.service 2>/dev/null || true

echo "Removing installed scripts, hooks, and systemd units..."
rm -f /usr/local/sbin/build-local-kernel-repo.sh \
      /usr/local/sbin/check-custom-kernel-pre-update.sh \
      /usr/local/sbin/build-native-repo.sh \
      /usr/local/bin/native-build-watch \
      /usr/local/bin/build-proton-znver5 \
      /usr/local/bin/nvidia-tune.sh \
      /etc/apt/apt.conf.d/99custom-kernel-check \
      /etc/apt/apt.conf.d/01autoremove-custom-znver5 \
      /etc/apt/apt.conf.d/99-native-repo-builder \
      /etc/default/grub.d/99-cachy-default-kernel.cfg \
      /etc/kernel/postinst.d/zz-autoremove-custom-znver5 \
      /etc/kernel/postrm.d/zz-autoremove-custom-znver5 \
      /etc/kernel/postinst.d/zz-sign-custom-kernel \
      /etc/systemd/system/nvidia-power-limit.service \
      /etc/systemd/system/native-repo-builder.service \
      /etc/systemd/system/nvidia-persistenced.service.d/shutdown-order.conf \
      /etc/apt/sources.list.d/local-native-repos.sources \
      /etc/apt/keyrings/local-native-repo.gpg \
      /etc/apt/keyrings/local-kernel-repo.gpg \
      /etc/kernel-signing-keys.gpg \
      /etc/native-toolchain.conf \
      /etc/dkms/framework.conf.d/llvm-kernel.conf \
      /var/lib/local-kernel-repo-state

if [[ -f /etc/dkms/nvidia.conf ]] && grep -q "Installed by kubuntu-native-gaming-toolchain" /etc/dkms/nvidia.conf; then
  rm -f /etc/dkms/nvidia.conf
fi
rmdir --ignore-fail-on-non-empty /etc/systemd/system/nvidia-persistenced.service.d /etc/dkms/framework.conf.d 2>/dev/null || true
systemctl daemon-reload

echo "Removing local APT repositories, caches, and signing keys..."
rm -rf /var/local/kernel-repo \
       /var/local/native-repo \
       /var/cache/custom-kernel-build \
       /var/cache/ccache-kernel \
       /var/cache/native-builds \
       /var/cache/native-builds-ccache \
       /root/apt-repo-key \
       /etc/kernel/mok

userdel -r nativebuilder 2>/dev/null || true

apt-get update
echo "Uninstall complete."
echo "Note: To revert +native1 packages back to stock Ubuntu builds, run:"
echo "  apt-cache policy libzstd1 zlib1g liblz4-1 libssl3t64"
echo "and install the upstream Ubuntu version with: sudo apt-get install --allow-downgrades <pkg>=<ubuntu-version>"
echo "To remove custom kernels after rebooting into a stock kernel, run: sudo apt-get purge 'linux-*-cachy-znver5'"
