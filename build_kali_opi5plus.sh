#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "ERROR: Please run as root (sudo bash $0)"
  exit 1
fi

# ==============================================================================
# Main Configuration (Partitions, Credentials, Paths)
# ==============================================================================
BUILD_VER="1.0-KALI-FULL-HW"
WORKDIR="/home/cloner/build_image_opi5plus"
STATE_DIR="${WORKDIR}/state"
OUT_IMG="${WORKDIR}/Kali-OrangePi5Plus-RK3588-${BUILD_VER}-UEFI.img"
MNT="${WORKDIR}/mnt"
ROOTFS="${WORKDIR}/rootfs"
KSRC_DIR="${WORKDIR}/src"

KALI_MIRROR="http://http.kali.org/kali"
KALI_SUITE="kali-rolling"

DEFAULT_USER="cloner"
DEFAULT_PASS="farzad"
ROOT_PASS="farzad"
VNC_PASS="farzad"
HOSTNAME_STR="kali"
IMG_SIZE_GB="50"
LOOPDEV=""

mkdir -p "${WORKDIR}" "${STATE_DIR}" "${MNT}" "${ROOTFS}" "${KSRC_DIR}"

HOST_ARCH="$(uname -m)"
if [[ "${HOST_ARCH}" == "aarch64" ]]; then
  CROSS_OPT=""
else
  CROSS_OPT="CROSS_COMPILE=aarch64-linux-gnu-"
fi

# ==============================================================================
# Cleanup & Resilient Network Functions (Auto-Resume, Infinite Retry)
# ==============================================================================
cleanup() {
  local rc=$?
  set +e
  umount -lf "${MNT}/boot/efi" 2>/dev/null || true
  umount -lf "${MNT}/boot" 2>/dev/null || true
  umount -lf "${MNT}/dev/pts" 2>/dev/null || true
  umount -lf "${MNT}/dev" 2>/dev/null || true
  umount -lf "${MNT}/proc" 2>/dev/null || true
  umount -lf "${MNT}/sys" 2>/dev/null || true
  umount -lf "${MNT}" 2>/dev/null || true
  if [[ -n "${LOOPDEV}" ]]; then
    losetup -d "${LOOPDEV}" 2>/dev/null || true
  fi
  return "${rc}"
}
trap cleanup EXIT

wait_for_net() {
  while ! curl -fsI --connect-timeout 5 --max-time 10 "${KALI_MIRROR}/dists/${KALI_SUITE}/Release" >/dev/null 2>&1; do
    echo "[WAIT-NET] Network unreachable. Retrying in 5s (Press Ctrl+C to abort)..."
    sleep 5
  done
}

smart_git_clone() {
  local repo_path="$1"
  local branch="$2"
  local dest="$3"
  local urls=(
    "https://github.com/${repo_path}.git"
  )
  local idx=0
  while true; do
    wait_for_net
    local current_url="${urls[$idx]}"
    echo "[GIT] Fetching ${repo_path} (branch: ${branch}) from ${current_url} ..."
    if [[ -d "${dest}/.git" ]]; then
      git -C "${dest}" remote set-url origin "${current_url}"
      if git -C "${dest}" fetch --depth=1 origin "${branch}" && git -C "${dest}" checkout -B "${branch}" FETCH_HEAD; then
        echo "[OK] Repository fetched successfully: ${dest}"
        return 0
      fi
    else
      rm -rf "${dest}"
      if git clone --depth=1 -b "${branch}" "${current_url}" "${dest}"; then
        echo "[OK] Repository cloned successfully: ${dest}"
        return 0
      fi
    fi
    echo "[RETRY] Git transfer interrupted. Cleaning partial data and retrying in 5s..."
    rm -rf "${dest}"
    idx=$(( (idx + 1) % ${#urls[@]} ))
    sleep 5
  done
}

run_step() {
  local step_id="$1"
  local step_title="$2"
  local fn="$3"
  local marker="${STATE_DIR}/${step_id}.done"
  if [[ -f "${marker}" ]]; then
    echo "============================================================"
    echo "[SKIP] ${step_title} (Already completed)"
    echo "============================================================"
    return 0
  fi
  echo "============================================================"
  echo "[START] ${step_title}"
  echo "============================================================"
  "${fn}"
  touch "${marker}"
  echo "[DONE] ${step_title}"
}

# ==============================================================================
# Step 1: Install Host Dependencies
# ==============================================================================
step_deps() {
   dpkg --add-architecture arm64
    echo "deb [arch=arm64] http://ubuntu.com noble main restricted universe multiverse" | sudo tee /etc/apt/sources.list.d/arm64.list
    echo "deb [arch=arm64] http://ubuntu.com noble-updates main restricted universe multiverse" | sudo tee -a /etc/apt/sources.list.d/arm64.list
    export DEBIAN_FRONTEND=noninteractive
  while true; do
    wait_for_net
    if apt-get update && apt-get install -y --no-install-recommends \
      debootstrap parted gdisk dosfstools e2fsprogs \
      wget curl xz-utils zstd ca-certificates gnupg \
      build-essential bc bison flex libssl-dev libelf-dev dwarves \
      ncurses-dev kmod cpio git rsync u-boot-tools device-tree-compiler \
      qemu-user-static binfmt-support gcc-aarch64-linux-gnu grub-efi-arm64-bin; then
      break
    fi
    echo "[RETRY] Dependency installation failed. Retrying in 5s..."
    sleep 5
  done
  update-binfmts --enable qemu-aarch64 2>/dev/null || true
}

# ==============================================================================
# Step 2: Fetch Official Rockchip 6.1 Kernel & Orange Pi Firmware
# ==============================================================================
step_fetch_sources() {
  smart_git_clone "orangepi-xunlong/linux-orangepi" "orange-pi-6.1-rk35xx" "${KSRC_DIR}/linux-orangepi"
  smart_git_clone "orangepi-xunlong/firmware" "master" "${KSRC_DIR}/orangepi-firmware"
}

# ==============================================================================
# Step 3: Enable All Modules (allmodconfig + Full RK3588 Hardware) & Compile
# ==============================================================================
step_compile_kernel() {
  cd "${KSRC_DIR}/linux-orangepi"

  make ARCH=arm64 ${CROSS_OPT} allmodconfig
  ./scripts/kconfig/merge_config.sh -m .config arch/arm64/configs/rockchip_linux_defconfig
  make ARCH=arm64 ${CROSS_OPT} olddefconfig

  local cfg=".config"
  local force_yes=(
    ARCH_ROCKCHIP ARM64_VA_BITS_48 CPU_FREQ ARM_ROCKCHIP_CPUFREQ
    MFD_RK806 MFD_RK806_I2C MFD_RK806_SPI REGULATOR_RK806
    ROCKCHIP_THERMAL SENSORS_PWM_FAN PWM_ROCKCHIP
    RTC_DRV_HYM8563 RC_CORE IR_GPIO_CIR KEYBOARD_ADC LEDS_GPIO LEDS_PWM
    MTD MTD_SPI_NOR SPI_ROCKCHIP_SFC MMC DW_MMC DW_MMC_ROCKCHIP MMC_SDHCI MMC_SDHCI_OF_DWCMSHC
    PCIE_ROCKCHIP_HOST PCIE_DW_ROCKCHIP PHY_ROCKCHIP_NANENG_COMBO_PHY PHY_ROCKCHIP_PCIE
    USB USB_XHCI_HCD USB_EHCI_HCD USB_OHCI_HCD USB_DWC3 USB_DWC3_ROCKCHIP
    TYPEC TYPEC_TCPM TYPEC_FUSB302 PHY_ROCKCHIP_INNO_USB2 PHY_ROCKCHIP_USBDP
    DRM DRM_ROCKCHIP ROCKCHIP_DW_HDMI_QP ROCKCHIP_DW_MIPI_DSI2
    DRM_MALI_DISPLAY MALI_BIFROST MALI_CSF_SUPPORT
    ROCKCHIP_RKNPU ROCKCHIP_MPP_SERVICE ROCKCHIP_MPP_VDPU1 ROCKCHIP_MPP_VDPU2
    ROCKCHIP_MPP_VEPU1 ROCKCHIP_MPP_VEPU2 ROCKCHIP_MPP_RKVDEC ROCKCHIP_MPP_RKVDEC2
    ROCKCHIP_MPP_RKVENC ROCKCHIP_MPP_RKVENC2 VIDEO_ROCKCHIP_RGA VIDEO_ROCKCHIP_HDMIRX
    VIDEO_ROCKCHIP_CIF VIDEO_ROCKCHIP_ISP
    SOUND SND_SOC SND_SOC_ROCKCHIP SND_SOC_ROCKCHIP_I2S_TDM SND_SOC_ES8388
    SND_SOC_HDMI_CODEC SND_SIMPLE_CARD
    NETDEVICES ETHERNET NET_VENDOR_REALTEK R8169
    WIRELESS CFG80211 MAC80211 MAC80211_MESH RFKILL
    BT BT_RFCOMM BT_BNEP BT_HIDP BT_HCIBTUSB BT_HCIUART
    TUN TAP VETH BRIDGE VLAN_8021Q BONDING WIREGUARD
    NETFILTER NF_TABLES IP_NF_IPTABLES IP6_NF_IPTABLES
    EXT4_FS BTRFS_FS XFS_FS VFAT_FS EXFAT_FS NTFS3_FS FUSE_FS OVERLAY_FS SQUASHFS
    SECURITY SECURITY_LANDLOCK SECURITY_APPARMOR SECURITY_YAMA DM_CRYPT
    GPIO_SYSFS GPIO_CDEV I2C_CHARDEV SPI_SPIDEV
  )

  for opt in "${force_yes[@]}"; do
    ./scripts/config --file "${cfg}" --enable "${opt}" 2>/dev/null || true
  done

  ./scripts/config --file "${cfg}" --disable WERROR COMPILE_TEST DEBUG_INFO
  ./scripts/config --file "${cfg}" --disable WERROR COMPILE_TEST DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT
  ./scripts/config --file "${cfg}" --disable SYSTEM_TRUSTED_KEYS
  ./scripts/config --file "${cfg}" --disable SYSTEM_REVOCATION_KEYS
  ./scripts/config --file "${cfg}" --set-str SYSTEM_TRUSTED_KEYS ""
  ./scripts/config --file "${cfg}" --set-str SYSTEM_REVOCATION_KEYS ""

  make ARCH=arm64 ${CROSS_OPT} olddefconfig
  make -j"$(nproc)" ARCH=arm64 ${CROSS_OPT} Image dtbs modules

  local real_kver
  real_kver="$(make -s ARCH=arm64 ${CROSS_OPT} kernelrelease)"
  echo "${real_kver}" > "${STATE_DIR}/kernel_version.txt"
  echo "[INFO] Compiled kernel version: ${real_kver}"
}

# ==============================================================================
# Step 4: Build Kali ARM64 RootFS & Install Kernel Modules + Firmware
# ==============================================================================
step_rootfs() {
  local kver
  kver="$(cat "${STATE_DIR}/kernel_version.txt")"
  cd "${KSRC_DIR}/linux-orangepi"

  if [[ ! -x "${ROOTFS}/usr/bin/bash" ]]; then
    while true; do
      wait_for_net
      echo "[DEBOOTSTRAP] Building Kali Linux ARM64 base system (stage 1)..."
      if debootstrap --arch=arm64 --foreign --components=main,contrib,non-free,non-free-firmware \
        "${KALI_SUITE}" "${ROOTFS}" "${KALI_MIRROR}"; then
        break
      fi
      echo "[RETRY] Debootstrap stage 1 interrupted. Wiping partial rootfs and restarting..."
      rm -rf "${ROOTFS:?}"/*
      sleep 5
    done

    if [[ "${HOST_ARCH}" != "aarch64" ]]; then
      cp -f /usr/bin/qemu-aarch64-static "${ROOTFS}/usr/bin/"
    fi

    while true; do
      wait_for_net
      echo "[DEBOOTSTRAP] Configuring Kali Linux ARM64 base system (stage 2)..."
      if chroot "${ROOTFS}" /debootstrap/debootstrap --second-stage; then
        break
      fi
      echo "[RETRY] Debootstrap stage 2 interrupted. Retrying in 5s..."
      sleep 5
    done
  fi

  rm -rf "${ROOTFS}/lib/modules/${kver}"
  make ARCH=arm64 ${CROSS_OPT} INSTALL_MOD_PATH="${ROOTFS}" modules_install

  mkdir -p "${ROOTFS}/lib/firmware"
  cp -rf "${KSRC_DIR}/orangepi-firmware/"* "${ROOTFS}/lib/firmware/"

  mkdir -p "${ROOTFS}/boot/dtbs/${kver}/rockchip/overlay"
  cp -f arch/arm64/boot/Image "${ROOTFS}/boot/vmlinuz-${kver}"
  cp -f arch/arm64/boot/dts/rockchip/rk3588-orangepi-5-plus.dtb "${ROOTFS}/boot/dtbs/${kver}/rockchip/"
  cp -f arch/arm64/boot/dts/rockchip/overlay/*.dtbo "${ROOTFS}/boot/dtbs/${kver}/rockchip/overlay/" 2>/dev/null || true
  cp -f .config "${ROOTFS}/boot/config-${kver}"
  cp -f System.map "${ROOTFS}/boot/System.map-${kver}"

  mkdir -p "${ROOTFS}/etc/modules-load.d"
  cat <<'EOF' > "${ROOTFS}/etc/modules-load.d/rk3588-opi5plus.conf"
rknpu
bifrost_kbase
rockchip_rga
rk_hdmirx
snd_soc_es8388
snd_soc_hdmi_codec
pcie_dw_rockchip
r8169
EOF

  cat <<'EOF' > "${ROOTFS}/etc/fstab"
LABEL=KALI_ROOT / ext4 defaults,noatime,errors=remount-ro 0 1
LABEL=KALI_BOOT /boot ext4 defaults,noatime 0 2
LABEL=KALI_EFI /boot/efi vfat umask=0077 0 2
LABEL=KALI_SWAP none swap sw 0 0
EOF

  echo "${HOSTNAME_STR}" > "${ROOTFS}/etc/hostname"
  cat <<EOF > "${ROOTFS}/etc/hosts"
127.0.0.1 localhost
127.0.1.1 ${HOSTNAME_STR}
::1       localhost ip6-localhost ip6-loopback
EOF

  mkdir -p "${ROOTFS}/etc/apt"
  cat <<EOF > "${ROOTFS}/etc/apt/sources.list"
deb ${KALI_MIRROR} ${KALI_SUITE} main contrib non-free non-free-firmware
EOF
}

# ==============================================================================
# Step 5: Build 50GB 4-Partition GPT Image, GNOME Xorg + Synced VNC & GRUB
# ==============================================================================
step_image_and_grub() {
  local kver
  kver="$(cat "${STATE_DIR}/kernel_version.txt")"

  rm -f "${OUT_IMG}"
  truncate -s "${IMG_SIZE_GB}G" "${OUT_IMG}"

  parted -s "${OUT_IMG}" mklabel gpt
  parted -s "${OUT_IMG}" mkpart EFI fat32 1MiB 1025MiB
  parted -s "${OUT_IMG}" set 1 esp on
  parted -s "${OUT_IMG}" mkpart KALI_BOOT ext4 1025MiB 2049MiB
  parted -s "${OUT_IMG}" mkpart KALI_SWAP linux-swap 2049MiB 18433MiB
  parted -s "${OUT_IMG}" mkpart KALI_ROOT ext4 18433MiB 100%

  LOOPDEV="$(losetup --find --show --partscan "${OUT_IMG}")"
  partprobe "${LOOPDEV}" || true
  sleep 2

  mkfs.vfat -F 32 -n "KALI_EFI" "${LOOPDEV}p1"
  mkfs.ext4 -F -L "KALI_BOOT" "${LOOPDEV}p2"
  mkswap -L "KALI_SWAP" "${LOOPDEV}p3"
  mkfs.ext4 -F -L "KALI_ROOT" "${LOOPDEV}p4"

  mount "${LOOPDEV}p4" "${MNT}"
  mkdir -p "${MNT}/boot"
  mount "${LOOPDEV}p2" "${MNT}/boot"
  mkdir -p "${MNT}/boot/efi"
  mount "${LOOPDEV}p1" "${MNT}/boot/efi"

  rsync -aHAX --numeric-ids "${ROOTFS}/" "${MNT}/"

  mkdir -p "${MNT}/etc"
  rm -f "${MNT}/etc/resolv.conf"
  printf "nameserver 1.1.1.1
nameserver 8.8.8.8
" > "${MNT}/etc/resolv.conf"

  mount --bind /dev "${MNT}/dev"
  mount --bind /dev/pts "${MNT}/dev/pts"
  mount -t proc proc "${MNT}/proc"
  mount -t sysfs sys "${MNT}/sys"

  cat <<EOF > "${MNT}/etc/build_env.sh"
export TARGET_KVER="${kver}"
export DEFAULT_USER="${DEFAULT_USER}"
export DEFAULT_PASS="${DEFAULT_PASS}"
export ROOT_PASS="${ROOT_PASS}"
export VNC_PASS="${VNC_PASS}"
EOF
  chmod 600 "${MNT}/etc/build_env.sh"

  chroot "${MNT}" /bin/bash -e <<'CHROOT_EOF'
source /etc/build_env.sh
export DEBIAN_FRONTEND=noninteractive

while true; do
  if apt-get update && apt-get install -y -o Dpkg::Options::="--force-overwrite" --no-install-recommends \
    systemd systemd-sysv udev dbus curl sudo locales initramfs-tools \
    grub-efi-arm64 grub-common efibootmgr \
    network-manager wireless-regdb iw rfkill bluetooth bluez \
    wpasupplicant wireless-tools pciutils usbutils i2c-tools spi-tools can-utils \
    openssh-server pulseaudio pavucontrol alsa-utils \
    kali-desktop-gnome gdm3 \
    xorg xserver-xorg-core xserver-xorg-video-fbdev xserver-xorg-video-dummy \
    x11vnc net-tools iproute2 console-setup zstd gdisk cloud-guest-utils \
    aircrack-ng macchanger jq git wget htop tmux nmap; then
    break
  fi
  echo "[RETRY] Package installation inside chroot interrupted. Retrying in 5s..."
  sleep 5
done

depmod -a "${TARGET_KVER}"
update-initramfs -c -k "${TARGET_KVER}"

sed -i 's/^# *en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen
echo "LANG=en_US.UTF-8" > /etc/locale.conf

echo "root:${ROOT_PASS}" | chpasswd
if ! id -u "${DEFAULT_USER}" >/dev/null 2>&1; then
  useradd -m -s /bin/bash -G sudo,netdev,bluetooth,video,audio,render,plugdev,dialout,i2c "${DEFAULT_USER}"
fi
echo "${DEFAULT_USER}:${DEFAULT_PASS}" | chpasswd
echo "${DEFAULT_USER} ALL=(ALL) NOPASSWD: ALL" > "/etc/sudoers.d/90-${DEFAULT_USER}"
chmod 0440 "/etc/sudoers.d/90-${DEFAULT_USER}"

mkdir -p /etc/gdm3
cat <<EOF > /etc/gdm3/daemon.conf
[daemon]
WaylandEnable=false
DefaultSession=gnome-xorg.desktop
AutomaticLoginEnable=true
AutomaticLogin=${DEFAULT_USER}
EOF

mkdir -p /etc/dconf/db/local.d
cat <<'EOF' > /etc/dconf/db/local.d/00-no-blank
[org/gnome/desktop/session]
idle-delay=uint32 0

[org/gnome/desktop/screensaver]
lock-enabled=false
idle-activation-enabled=false
EOF
dconf update || true

mkdir -p /etc/X11/xorg.conf.d
cat <<'EOF' > /etc/X11/xorg.conf.d/10-rockchip-fbdev.conf
Section "Device"
    Identifier  "Rockchip Video Device"
    Driver      "fbdev"
    Option      "fbdev" "/dev/fb0"
EndSection
EOF

mkdir -p /etc/x11vnc
x11vnc -storepasswd "${VNC_PASS}" /etc/x11vnc/vncpwd
chmod 600 /etc/x11vnc/vncpwd

cat <<'EOF' > /etc/systemd/system/x11vnc.service
[Unit]
Description=x11vnc Remote Desktop Synced with Primary Display (:0)
After=display-manager.service network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStartPre=/bin/sleep 5
ExecStart=/usr/bin/x11vnc -display :0 -auth guess -forever -loop -noxdamage -repeat -rfbauth /etc/x11vnc/vncpwd -rfbport 5900 -shared
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

systemctl enable NetworkManager
systemctl enable bluetooth
systemctl enable ssh
systemctl enable gdm3
systemctl enable x11vnc.service

grub-install --target=arm64-efi --efi-directory=/boot/efi --bootloader-id=kali --removable --no-nvram
grub-install --target=arm64-efi --efi-directory=/boot/efi --bootloader-id=kali --no-nvram || true

mkdir -p /boot/grub
cat <<EOF > /boot/grub/grub.cfg
set default=0
set timeout=3

menuentry "Kali Linux (${TARGET_KVER}) - Orange Pi 5 Plus (RK3588 Full HW)" {
    insmod gzio
    insmod part_gpt
    insmod ext2
    search --no-floppy --label --set=root KALI_BOOT
    linux /vmlinuz-${TARGET_KVER} root=LABEL=KALI_ROOT rw rootwait console=tty0 console=ttyS2,1500000 clk_ignore_unused
    initrd /initrd.img-${TARGET_KVER}
    devicetree /dtbs/${TARGET_KVER}/rockchip/rk3588-orangepi-5-plus.dtb
}
EOF

rm -f /etc/build_env.sh
apt-get clean
rm -rf /var/lib/apt/lists/*
CHROOT_EOF

  rm -f "${MNT}/usr/bin/qemu-aarch64-static"

  sync
  cleanup
  trap - EXIT
}

# ==============================================================================
# Execute All Steps Sequentially with Crash/Network Recovery
# ==============================================================================
run_step "01_deps" "Install host dependencies" step_deps
run_step "02_fetch" "Fetch Orange Pi 6.1 RK3588 kernel & firmware" step_fetch_sources
run_step "03_compile" "Compile full-module kernel & drivers" step_compile_kernel
run_step "04_rootfs" "Build Kali arm64 rootfs & install modules" step_rootfs
run_step "05_image" "Build 4-partition UEFI GRUB image + GNOME + VNC" step_image_and_grub

echo "============================================================"
echo "SUCCESS: ${OUT_IMG}"
echo "User/Pass: ${DEFAULT_USER} / ${DEFAULT_PASS} | Root Pass: ${ROOT_PASS}"
echo "VNC Port: 5900 (Password: ${VNC_PASS}) - Synced with Display :0"
echo "============================================================"
