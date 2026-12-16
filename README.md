kubuntu-native-gaming-toolchain
=============================

[![ShellCheck](https://github.com/TheFourthDimens/kubuntu-native-gaming-toolchain/actions/workflows/shellcheck.yml/badge.svg?branch=main)](https://github.com/TheFourthDimens/kubuntu-native-gaming-toolchain/actions/workflows/shellcheck.yml)
[![Semgrep Security Scan](https://github.com/TheFourthDimens/kubuntu-native-gaming-toolchain/actions/workflows/semgrep.yml/badge.svg?branch=main)](https://github.com/TheFourthDimens/kubuntu-native-gaming-toolchain/actions/workflows/semgrep.yml)

Personal scripts and systemd units for running a custom CachyOS/BORE `-march=native` kernel, native `-march=native` core libraries, a custom `Proton-znver5` build (based on `proton-cachyos`), and persistent NVIDIA power/clock settings on Kubuntu.

Disclaimer:
This pipeline is intended for power users who wish to squeeze every ounce of performance out of their hardware. It is not recommended on systems older than Zen 4 architectures (or Intel equivalents, e.g., Alder Lake/Raptor Lake+) due to compile times and reliance on newer instruction sets like AVX-512 (note that `build-proton-znver5` also defaults to `-march=znver5` unless edited). If you are experiencing bugs for a specific distribution maintainer and want to report them upstream, reboot into the stock kernel first in order to verify whether the issue is reproducible there, as distribution and upstream kernel maintainers will not accept bug reports from patched or custom kernel stacks.

Tested on:
- Kubuntu 26.10 (UEFI Secure Boot + AppArmor enabled)
- AMD Ryzen 7 9700X (`znver5`)
- NVIDIA RTX 4070 Ti SUPER

Layout:
- `kernel/` - Only builds when kernel.org and BORE scheduler patch versions match in parity for the selected track (`stable` or `testing`), verifies PGP tags/signatures, builds with `CONFIG_X86_NATIVE_CPU=y` (`-march=native`), tests NVIDIA DKMS compilation in a temp dir, signs `vmlinuz` with a local MOK key, and publishes `.deb` packages to `/var/local/kernel-repo`.
- `native-repo/` - Background systemd service triggered by `apt` that rebuilds `libzstd`, `zlib`, `lz4`, and `openssl` (`amd64` + `i386`) with `-march=native -O3` into `/var/local/native-repo`. Includes `native-build-watch` to monitor progress.
- `proton/` - Takes an installed `proton-cachyos-*` folder in `~/.local/share/Steam/compatibilitytools.d/` and rebuilds `dxvk`, `vkd3d-proton`, and `netborg-afps` low-latency DLLs via `mingw-w64` into `Proton-znver5` (edit `-march=znver5` in `build-proton-znver5` if building for another CPU architecture).
- `gpu-tuning/` - Systemd oneshot service (`nvidia-power-limit.service`) that sets persistence mode, power limit, clock bounds, and NVML offsets on boot via `/etc/native-toolchain.conf`.
- `config/` - Default configuration template (`native-toolchain.conf.example`) copied to `/etc/native-toolchain.conf` on initial install.

Before running:
- Edit `AllowedCPUs` in `native-repo/native-repo-builder.service` to match your CPU cores/threads.
- Plug in any USB peripherals, controllers, webcams, or external drives before building the kernel (`make localmodconfig` disables modules for unplugged devices beyond the pinned generic class-compliant USB Audio/MIDI, HID/VR, Bluetooth, KVM, and LUKS2/NVMe drivers).
- Have `proton-cachyos` installed in `~/.local/share/Steam/compatibilitytools.d/` before running `build-proton-znver5`.

Install:

Each directory (`kernel/`, `native-repo/`, `proton/`, `gpu-tuning/`) can be installed individually, or you can install everything at once with:
```bash
sudo ./install.sh
```

Dependencies (downloaded automatically):
- `install.sh` enables `i386` multiarch and `deb-src` in `/etc/apt/sources.list.d/ubuntu.sources`, installs `build-essential`, `bc`, `bison`, `flex`, `libssl-dev`, `libelf-dev`, `dwarves`, `ccache`, `debhelper`, `equivs`, `dpkg-dev`, `apt-utils`, `gnupg`, `curl`, `git`, `python3`, `sbsigntool`, `mokutil`, `openssl`, `rustc`, `rust-src`, `bindgen`, `clang`, `lld`, `llvm`, `rustfmt`, `clippy`, `meson`, `ninja-build`, `gcc-multilib`, and `g++-multilib`, and runs `apt-get build-dep` for `libzstd`, `zlib`, `lz4`, and `openssl`.
- `build-proton-znver5` temporarily installs `mingw-w64`, `mingw-w64-tools`, and `glslang-tools` while compiling and removes them automatically when finished.

Post-install:
- If Secure Boot is enabled, **do NOT reboot** into a custom kernel until you enroll `/etc/kernel/mok/kernel-mok.der`: run `sudo mokutil --import /etc/kernel/mok/kernel-mok.der` (it will prompt you to set a one-time enrollment passkey), then reboot and select **Enroll MOK > Continue > Yes** in the blue UEFI MOK Manager screen to enter that passkey (if a BIOS update or CMOS reset clears UEFI MOK keys, boot the stock Ubuntu kernel and repeat this step).
- Edit `/etc/native-toolchain.conf` if you want custom GPU power limits or clock offsets (defaults are conservative), then run `sudo systemctl restart nvidia-power-limit.service`.
- Keep the stock Ubuntu kernel (`linux-generic`) installed and updated alongside the custom kernel as a fallback in GRUB.

Usage:
- Update kernel & native libraries: `sudo apt update && sudo apt upgrade` (hooks prompt you to choose between `stable` and `testing` (`-rc`) kernels whenever new releases/BORE patches drop, automatically sign the resulting kernel image with your enrolled MOK key for Secure Boot, and trigger background `-march=native` library rebuilds; for the initial kernel build, run `sudo /usr/local/sbin/build-local-kernel-repo.sh` for stable or `sudo /usr/local/sbin/build-local-kernel-repo.sh testing` for `-rc`; add `--verify-only` before `stable` or `testing` to test downloads, PGP signatures, and BORE patch application in a temporary sandbox without modifying system files, `--force` to rebuild the current version reusing cached source/ccache, or `--clean` to purge cached kernel sources, ccache, and state for a cold rebuild; kernels are built with Clang ThinLTO + `-O3` (`-march=native`) when LLVM is available and `/etc/dkms/nvidia.conf` automatically routes NVIDIA DKMS builds through `clang` and `ld.lld`)
- Watch background native library builds: `native-build-watch`
- Build custom Proton DLLs: `build-proton-znver5` (or `build-proton-znver5 --master` for latest git HEAD)

Uninstall:
```bash
sudo ./uninstall.sh
```

Note: Compile times vary depending on CPU core count, storage speed, and ccache state (first builds take noticeably longer than incremental or point-release rebuilds).

This also removes EAC v2 compatibility for any games that run it (due to proprietary kernel image signage for stock Ubuntu, CachyOS, Fedora, etc.), but who gives a damn (that's why you have the stock kernel as a backup silly).
