#!/usr/bin/env bash
set -euo pipefail

KVER="${KVER:-$(cat /opt/kali-opi5plus-build/state/kernel_version.txt 2>/dev/null | tr -d '[:space:]')}"
KVER="${KVER:-$(ls -1 /opt/kali-opi5plus-build/rootfs/lib/modules 2>/dev/null | head -n1)}"
KVER="${KVER:-$(uname -r)}"

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "ERROR: Run as root (sudo bash $0)"
  exit 1
fi

BUILD_VER="8.0-FULL-GNOME-NPU"
WORKDIR="/opt/kali-opi5plus-build"
STATE_DIR="${WORKDIR}/state"
OUT_IMG="${WORKDIR}/Kali-OrangePi5Plus-RK3588-v${BUILD_VER}-UEFI.img"
MNT="${WORKDIR}/mnt"
ROOTFS="${WORKDIR}/rootfs"
KSRC_DIR="${WORKDIR}/linux-src"

KALI_MIRROR="${KALI_MIRROR:-http://mirrors.tuna.tsinghua.edu.cn/kali/}"
KALI_SUITE="kali-rolling"
DEFAULT_USER="cloner"
DEFAULT_PASS="farzad"
VNC_PASS="farzad"
HOSTNAME_STR="kali"
IMG_SIZE_GB="50"
LOOPDEV=""

mkdir -p "$WORKDIR" "$STATE_DIR" "$MNT" "$ROOTFS" "$KSRC_DIR"

cleanup() {
  set +e
  sync
  umount -lf "${MNT}/boot/efi" 2>/dev/null || true
  umount -lf "${MNT}/boot" 2>/dev/null || true
  umount -lf "${MNT}/dev/pts" 2>/dev/null || true
  umount -lf "${MNT}/dev" 2>/dev/null || true
  umount -lf "${MNT}/proc" 2>/dev/null || true
  umount -lf "${MNT}/sys" 2>/dev/null || true
  umount -lf "${MNT}" 2>/dev/null || true
  if [[ -n "${LOOPDEV:-}" ]]; then
    losetup -d "$LOOPDEV" 2>/dev/null || true
  fi
}
trap cleanup EXIT

run_step() {
  local step_id="$1"
  local step_title="$2"
  shift 2
  local marker="${STATE_DIR}/${step_id}.done"

  if [[ -f "$marker" ]]; then
    echo "[SKIP] ${step_title}"
    return 0
  fi

  echo "[RUN] ${step_title}"
  "$@"
  touch "$marker"
  echo "[DONE] ${step_title}"
}

step_deps() {
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-overwrite" --no-install-recommends \
    debootstrap parted gdisk dosfstools e2fsprogs \
    wget curl xz-utils zstd ca-certificates device-tree-compiler \
    build-essential bc bison flex libssl-dev libelf-dev dwarves \
    ncurses-dev kmod cpio git rsync u-boot-tools
}

step_fetch_kernel() {
  cd "$KSRC_DIR"
  if [[ ! -d "linux-rockchip/.git" ]]; then
    local gh="https://github.com"
    local repo="Joshua-Riek/linux-rockchip.git"
    git clone --depth=1 -b noble "${gh}/${repo}" || \
    git clone --depth=1 -b noble "https://ghfast.top/${gh}/${repo}"
  fi
}

step_compile_kernel() {
  cd "${KSRC_DIR}/linux-rockchip"
  make ARCH=arm64 rockchip_linux_defconfig
  ./scripts/config --file .config --disable CONFIG_WERROR || true
  # --- KERNEL_CONFIG_PATCH_OPI5PLUS ---
  CFG=".config"
  SC="./scripts/config"

  if [ -f "$CFG" ] && [ -x "$SC" ]; then
    cp -f "$CFG" "${CFG}.bak.$(date +%Y%m%d_%H%M%S)"

    OK_OPTS=(
    CONFIG_SND_SOC_AW87XXX
    CONFIG_SND_SOC_ES8328
    CONFIG_SND_SOC_ES8328_I2C
    CONFIG_ROCKCHIP_DW_MIPI_DSI
    CONFIG_MT76x2_COMMON
    CONFIG_MT76x2E
    CONFIG_MT76x2U
      CONFIG_SECURITY_LANDLOCK
      CONFIG_SECURITY_APPARMOR
      CONFIG_SECURITY_YAMA
      CONFIG_DM_CRYPT
      CONFIG_ROCKCHIP_RGA2
      CONFIG_IR_GPIO_CIR
      CONFIG_USB_DWC3
      CONFIG_USB_DWC3_DUAL_ROLE
      CONFIG_ATH11K
      CONFIG_ATH11K_PCI
      CONFIG_RT2800USB
      CONFIG_MACVTAP
      CONFIG_TAP
    )

    for opt in "${OK_OPTS[@]}"; do
      "$SC" --file "$CFG" --enable "$opt" 2>/dev/null || true
    done

    AUTO_SYMS=$(
      grep -rnE "config (ROCKCHIP_DW_MIPI_DSI|DRM_ROCKCHIP_DSI|SND_SOC_ES8388|SND_SOC_ES8328|SND_SOC_ES8328_I2C|SND_SOC_AW87XXX|SND_SOC_AW8733[0-9A-Z_]*|MT76x2U|MT76x2_COMMON)" \
        drivers sound 2>/dev/null \
      | sed -E 's/.*config ([A-Z0-9_]+).*/CONFIG_\1/' \
      | sort -u
    )

    for sym in $AUTO_SYMS; do
      "$SC" --file "$CFG" --enable "$sym" 2>/dev/null || true
    done
  fi
  # --- END KERNEL_CONFIG_PATCH_OPI5PLUS ---

  make ARCH=arm64 olddefconfig

  make ARCH=arm64 -j6 Image dtbs modules
  make -s ARCH=arm64 kernelrelease > "${STATE_DIR}/kernel_version.txt"
}

step_rootfs() {
  local kver
  kver="$(cat "${STATE_DIR}/kernel_version.txt")"
  cd "${KSRC_DIR}/linux-rockchip"

  if [[ ! -d "${ROOTFS}/usr/bin" ]]; then
    debootstrap --arch=arm64 --include=kali-archive-keyring,ca-certificates,gnupg \
      "$KALI_SUITE" "$ROOTFS" "$KALI_MIRROR"
  fi

  make ARCH=arm64 INSTALL_MOD_PATH="$ROOTFS" modules_install

  mkdir -p "${ROOTFS}/boot/dtbs/${kver}/rockchip"
  cp arch/arm64/boot/Image "${ROOTFS}/boot/vmlinuz-${kver}"
  cp arch/arm64/boot/dts/rockchip/rk3588-orangepi-5-plus.dtb "${ROOTFS}/boot/dtbs/${kver}/rockchip/"
  cp .config "${ROOTFS}/boot/config-${kver}"
  cp System.map "${ROOTFS}/boot/System.map-${kver}"

  mkdir -p "${ROOTFS}/usr/lib" "${ROOTFS}/usr/include"
  local rknn_base="https://raw.githubusercontent/com/airockchip/rknn-toolkit2/master/rknpu2/runtime/Linux/librknn_api"
  curl -fsSL "${rknn_base}/aarch64/librknnrt.so" -o "${ROOTFS}/usr/lib/librknnrt.so" || \
  curl -fsSL "https://ghfast.top/${rknn_base}/aarch64/librknnrt.so" -o "${ROOTFS}/usr/lib/librknnrt.so" || true
  curl -fsSL "${rknn_base}/include/rknn_api.h" -o "${ROOTFS}/usr/include/rknn_api.h" || true

  cat > "${ROOTFS}/etc/fstab" <<'FSTAB'
LABEL=KALI_ROOT   /           ext4  defaults,noatime,errors=remount-ro  0 1
LABEL=KALI_BOOT   /boot       ext4  defaults,noatime                    0 2
LABEL=EFI         /boot/efi   vfat  umask=0077                          0 2
LABEL=KALI_SWAP   none        swap  sw                                  0 0
FSTAB

  echo "$HOSTNAME_STR" > "${ROOTFS}/etc/hostname"
  cat > "${ROOTFS}/etc/hosts" <<HOSTS
127.0.0.1 localhost
127.0.1.1 ${HOSTNAME_STR}
::1       localhost ip6-localhost ip6-loopback
HOSTS

  cat > "${ROOTFS}/etc/apt/sources.list" <<SOURCES
deb ${KALI_MIRROR} ${KALI_SUITE} main contrib non-free non-free-firmware
SOURCES
}

step_image_and_grub() {
  local kver
  kver="$(cat "${STATE_DIR}/kernel_version.txt")"

  rm -f "$OUT_IMG"
  truncate -s "${IMG_SIZE_GB}G" "$OUT_IMG"

  parted -s "$OUT_IMG" mklabel gpt
  parted -s "$OUT_IMG" mkpart EFI fat32 1MiB 1025MiB
  parted -s "$OUT_IMG" set 1 esp on
  parted -s "$OUT_IMG" mkpart KALI_BOOT ext4 1025MiB 2049MiB
  parted -s "$OUT_IMG" mkpart KALI_SWAP linux-swap 2049MiB 34817MiB
  parted -s "$OUT_IMG" mkpart KALI_ROOT ext4 34817MiB 100%

  LOOPDEV="$(losetup --find --show --partscan "$OUT_IMG")"
  partprobe "$LOOPDEV" || true
  sleep 2

  mkfs.vfat -F 32 -n "EFI" "${LOOPDEV}p1"
  mkfs.ext4 -F -L "KALI_BOOT" "${LOOPDEV}p2"
  mkswap -L "KALI_SWAP" "${LOOPDEV}p3"
  mkfs.ext4 -F -L "KALI_ROOT" "${LOOPDEV}p4"

  mount "${LOOPDEV}p4" "$MNT"
  mkdir -p "${MNT}/boot"
  mount "${LOOPDEV}p2" "${MNT}/boot"
  mkdir -p "${MNT}/boot/efi"
  mount "${LOOPDEV}p1" "${MNT}/boot/efi"

  rsync -aHAX --numeric-ids "${ROOTFS}/" "${MNT}/"

  mkdir -p "${MNT}/lib/firmware"
  cp -rn /lib/firmware/* "${MNT}/lib/firmware/" 2>/dev/null || true

  mount --bind /dev "${MNT}/dev"
  mount --bind /dev/pts "${MNT}/dev/pts"
  mount -t proc proc "${MNT}/proc"
  mount -t sysfs sysfs "${MNT}/sys"

  chroot "$MNT" /bin/bash -e <<CHROOT_EOF
export DEBIAN_FRONTEND=noninteractive
export LANG=C.UTF-8

apt-get update
apt-get install -y -o Dpkg::Options::="--force-overwrite" --no-install-recommends \
  systemd-sysv udev dbus dbus-x11 sudo locales initramfs-tools \
  grub-efi-arm64 grub-common \
  network-manager openssh-server bluetooth bluez \
  firmware-misc-nonfree firmware-realtek firmware-iwlwifi \
  firmware-mediatek wireless-regdb \
  wpasupplicant wireless-tools iw pciutils usbutils i2c-tools spi-tools can-utils \
  mesa-vulkan-drivers mesa-utils libgl1-mesa-dri \
  kali-linux-headless kali-desktop-gnome gdm3 \
  xorg xserver-xorg-core xserver-xorg-video-fbdev xserver-xorg-video-dummy \
  x11vnc net-tools tzdata console-setup zstd gdisk cloud-guest-utils wifite aircrack-ng macchanger e2fsprogs xserver-xorg nano vim jq  git curl wget dosfstools hcxdumptool hcxtools lshw tmux rfkill

ldconfig
depmod -a "${kver}"
update-initramfs -c -k "${kver}"

echo "en_US.UTF-8 UTF-8" > /etc/locale.gen
locale-gen
update-locale LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8

if ! id -u "${DEFAULT_USER}" >/dev/null 2>&1; then
  useradd -m -s /bin/bash -G sudo,netdev,bluetooth,video,render,plugdev,dialout,i2c "${DEFAULT_USER}"
fi
echo "${DEFAULT_USER}:${DEFAULT_PASS}" | chpasswd
echo "root:${DEFAULT_PASS}" | chpasswd
echo "${DEFAULT_USER} ALL=(ALL) NOPASSWD:ALL" > "/etc/sudoers.d/90-${DEFAULT_USER}"
chmod 0440 "/etc/sudoers.d/90-${DEFAULT_USER}"

mkdir -p /etc/gdm3
cat > /etc/gdm3/daemon.conf <<GDMCONF
[daemon]
WaylandEnable=false
DefaultSession=gnome-xorg.desktop
AutomaticLoginEnable=true
AutomaticLogin=${DEFAULT_USER}
GDMCONF

mkdir -p /etc/dconf/db/local.d
cat > /etc/dconf/db/local.d/00-no-blank <<DCONF
[org/gnome/desktop/session]
idle-delay=uint32 0

[org/gnome/desktop/screensaver]
lock-enabled=false
idle-activation-enabled=false
DCONF
dconf update || true

mkdir -p /etc/X11/xorg.conf.d
cat > /etc/X11/xorg.conf.d/10-headless-fallback.conf <<XORGCONF
Section "Device"
    Identifier "Configured Video Device"
    Driver "fbdev"
EndSection
XORGCONF

mkdir -p /etc/x11vnc
x11vnc -storepasswd "${VNC_PASS}" /etc/x11vnc/vncpwd
chmod 600 /etc/x11vnc/vncpwd

cat > /etc/systemd/system/x11vnc.service <<VNCSVC
[Unit]
Description=x11vnc Remote Desktop for GNOME Xorg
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
VNCSVC

systemctl enable NetworkManager
systemctl enable bluetooth
systemctl enable ssh
systemctl enable gdm3
systemctl enable x11vnc.service

grub-install --target=arm64-efi --efi-directory=/boot/efi --bootloader-id=kali --removable --no-nvram

cat > /boot/grub/grub.cfg <<GRUBCFG
set default=0
set timeout=3

menuentry "Kali Linux (${kver}) - Orange Pi 5 Plus (RK3588)" {
    insmod gzio
    insmod part_gpt
    insmod ext2
    search --no-floppy --label --set=root KALI_BOOT
    linux /vmlinuz-${kver} root=LABEL=KALI_ROOT rw rootwait console=tty0 console=ttyS2,1500000
    initrd /initrd.img-${kver}
    devicetree /dtbs/${kver}/rockchip/rk3588-orangepi-5-plus.dtb
}
GRUBCFG

apt-get clean
rm -rf /var/lib/apt/lists/*
CHROOT_EOF

cleanup
trap - EXIT
}

run_step "01_deps" "Install dependencies" step_deps
run_step "02_fetch" "Fetch RK3588 kernel source" step_fetch_kernel
run_step "03_compile" "Compile kernel and drivers" step_compile_kernel
run_step "04_rootfs" "Build Kali arm64 rootfs + NPU runtime" step_rootfs
run_step "05_image" "Build 4-partition UEFI GRUB image + GNOME VNC" step_image_and_grub

echo "========================================================"
echo "SUCCESS: ${OUT_IMG}"
echo "User/Pass: ${DEFAULT_USER} / ${DEFAULT_PASS} | VNC Port: 5900 (${VNC_PASS})"
echo "========================================================"