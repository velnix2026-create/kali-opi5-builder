#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "ERROR: Run as root (sudo bash $0)"
  exit 1
fi

BUILD_VER="6.0_FULL_GNOME_AUR_GPU"
WORKDIR="/opt/arch-opi5plus-build"
STATE_DIR="${WORKDIR}/state"
OUT_IMG="${WORKDIR}/archlinux-orangepi5plus-RK3588-${BUILD_VER}-UEFI.img"
MNT="${WORKDIR}/mnt"
ROOTFS="${WORKDIR}/rootfs"
KSRC_DIR="${WORKDIR}/linux-src"

ALARM_HOST="os.archlinuxarm.org"
ALARM_URL="http://${ALARM_HOST}/os/ArchLinuxARM-aarch64-latest.tar.gz"
DEFAULT_USER="cloner"
DEFAULT_PASS="farzad"
VNC_PASS="farzad"
HOSTNAME_STR="archlinux"
IMG_SIZE_GB="14"
LOOPDEV=""

mkdir -p "${WORKDIR}" "${STATE_DIR}" "${MNT}" "${ROOTFS}" "${KSRC_DIR}"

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
    losetup -d "${LOOPDEV}" 2>/dev/null || true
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
    parted gdisk dosfstools e2fsprogs libarchive-tools \
    ca-certificates curl xz-utils zstd device-tree-compiler \
    build-essential bc bison flex libssl-dev libelf-dev dwarves \
    ncurses-dev kmod cpio git rsync u-boot-tools qemu-user-static
}

step_fetch_kernel() {
  cd "${KSRC_DIR}"
  if [[ ! -d "linux-rockchip/.git" ]]; then
    local gh="github.com"
    local repo="Joshua-Riek/linux-rockchip.git"
    git clone --depth=1 -b noble "https://${gh}/${repo}" || \
    git clone --depth=1 -b noble "https://ghfast.top{gh}/${repo}"
  fi
}

step_compile_kernel() {
  cd "${KSRC_DIR}/linux-rockchip"
  make ARCH=arm64 rockchip_linux_defconfig
  ./scripts/config --file .config --disable CONFIG_WERROR || true
  make ARCH=arm64 olddefconfig

  make ARCH=arm64 -j$(nproc) Image dtbs modules
  make -s ARCH=arm64 kernelrelease > "${STATE_DIR}/kernel_version.txt"
}

step_rootfs() {
  local kver
  kver="$(cat "${STATE_DIR}/kernel_version.txt")"
  cd "${KSRC_DIR}/linux-rockchip"

  if [[ ! -d "${ROOTFS}/usr/bin" ]]; then
    curl -fL "${ALARM_URL}" -o "${WORKDIR}/alarm-aarch64.tar.gz"
    bsdtar -xpf "${WORKDIR}/alarm-aarch64.tar.gz" -C "${ROOTFS}"
    rm -f "${WORKDIR}/alarm-aarch64.tar.gz"
  fi

  rm -rf "${ROOTFS}/boot/"*

  make ARCH=arm64 INSTALL_MOD_PATH="${ROOTFS}" modules_install

  mkdir -p "${ROOTFS}/boot/dtbs/${kver}/rockchip"
  cp arch/arm64/boot/Image "${ROOTFS}/boot/vmlinuz-${kver}"
  cp arch/arm64/boot/dts/rockchip/rk3588-orangepi-5-plus.dtb "${ROOTFS}/boot/dtbs/${kver}/rockchip/"
  cp .config "${ROOTFS}/boot/config-${kver}"
  cp System.map "${ROOTFS}/boot/System.map-${kver}"

  mkdir -p "${ROOTFS}/usr/lib" "${ROOTFS}/usr/include"
  local raw_gh="githubusercontent.com"
  local knn_base="https://${raw_gh}/airockchip/rknn-toolkit2/master/rknpu2/runtime/Linux/librknn_api"
  curl -fsSL "${knn_base}/aarch64/librknnrt.so" -o "${ROOTFS}/usr/lib/librknnrt.so" || true
  curl -fsSL "${knn_base}/include/rknn_api.h" -o "${ROOTFS}/usr/include/rknn_api.h" || true

  cat > "${ROOTFS}/etc/fstab" <<'FSTAB'
LABEL=ARCH_ROOT   /           ext4    defaults,noatime,errors=remount-ro  0  1
LABEL=ARCH_BOOT   /boot       ext4    defaults,noatime                    0  2
LABEL=EFI         /boot/efi   vfat    umask=0077                          0  0
LABEL=ARCH_SWAP   none        swap    sw                                  0  0
FSTAB

  echo "${HOSTNAME_STR}" > "${ROOTFS}/etc/hostname"
  cat > "${ROOTFS}/etc/hosts" <<HOSTS
127.0.0.1 localhost
127.0.1.1 ${HOSTNAME_STR}
::1       localhost ip6-localhost ip6-loopback
HOSTS

  cp /etc/resolv.conf "${ROOTFS}/etc/resolv.conf"
}

step_image_and_grub() {
  local kver
  kver="$(cat "${STATE_DIR}/kernel_version.txt")"

  rm -f "${OUT_IMG}"
  truncate -s "${IMG_SIZE_GB}G" "${OUT_IMG}"

  parted -s "${OUT_IMG}" mklabel gpt
  parted -s "${OUT_IMG}" mkpart EFI fat32 1MiB 513MiB
  parted -s "${OUT_IMG}" set 1 esp on
  parted -s "${OUT_IMG}" mkpart ARCH_BOOT ext4 513MiB 1537MiB
  parted -s "${OUT_IMG}" mkpart ARCH_SWAP linux-swap 1537MiB 2561MiB
  parted -s "${OUT_IMG}" mkpart ARCH_ROOT ext4 2561MiB 100%

  LOOPDEV="$(losetup --find --show --partscan "${OUT_IMG}")"
  partprobe "${LOOPDEV}" || true
  sleep 2

  mkfs.vfat -F 32 -n "EFI" "${LOOPDEV}p1"
  mkfs.ext4 -F -L "ARCH_BOOT" "${LOOPDEV}p2"
  mkswap -L "ARCH_SWAP" "${LOOPDEV}p3"
  mkfs.ext4 -F -L "ARCH_ROOT" "${LOOPDEV}p4"

  mount "${LOOPDEV}p4" "${MNT}"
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

  chroot "${MNT}" /bin/bash -e <<CHROOT_EOF
export LANG=C.UTF-8

pacman-key --init
pacman-key --populate archlinuxarm
pacman -Rdd --noconfirm linux-aarch64 linux-aarch64-headers 2>/dev/null || true

sed -i 's/^#ParallelDownloads/ParallelDownloads/' /etc/pacman.conf

pacman -Syu --noconfirm
pacman -S --noconfirm --needed \
  sudo base-devel mkinitcpio grub efibootmgr \
  networkmanager openssh bluez bluez-utils \
  linux-firmware wireless-regdb \
  wpa_supplicant wireless_tools iw pciutils usbutils i2c-tools can-utils \
  mesa vulkan-panfrost \
  gnome gdm gvfs gvfs-mtp ntfs-3g firefox noto-fonts noto-fonts-emoji \
  xorg-server xorg-xinit xf86-video-fbdev xf86-video-dummy \
  x11vnc net-tools zstd p7zip cloud-guest-utils exfatprogs \
  nano vim jq git curl wget gpsd rfkill tmux htop btop fastfetch

ldconfig
depmod -a "${kver}"
mkinitcpio -k "${kver}" -g "/boot/initramfs-${kver}.img"

echo "en_US.UTF-8 UTF-8" > /etc/locale.gen
locale-gen
echo "LANG=en_US.UTF-8" > /etc/locale.conf

userdel -r alarm 2>/dev/null || true
groupadd -f netdev
groupadd -f bluetooth
groupadd -f plugdev
groupadd -f dialout
groupadd -f i2c

if ! id -u "${DEFAULT_USER}" >/dev/null 2>&1; then
  useradd -m -s /bin/bash -G wheel,netdev,bluetooth,video,render,plugdev,dialout,i2c "${DEFAULT_USER}"
fi
echo "${DEFAULT_USER}:${DEFAULT_PASS}" | chpasswd
echo "root:${DEFAULT_PASS}" | chpasswd
echo "${DEFAULT_USER} ALL=(ALL:ALL) NOPASSWD: ALL" > "/etc/sudoers.d/90-${DEFAULT_USER}"
chmod 0440 "/etc/sudoers.d/90-${DEFAULT_USER}"

# Build & Install yay-bin (AUR Helper) as DEFAULT_USER
su - "${DEFAULT_USER}" -c '
  cd /tmp
  git clone https://aur.archlinux.org/yay.git
  cd yay-bin
  makepkg -si --noconfirm
  cd /tmp && rm -rf yay-bin
'

# Add BlackArch repository
BA_HOST="blackarch.org"
curl -fsSL "https://\${BA_HOST}/strap.sh" -o /tmp/strap.sh
chmod +x /tmp/strap.sh
/tmp/strap.sh || true
rm -f /tmp/strap.sh

mkdir -p /etc/gdm
cat > /etc/gdm/custom.conf <<GDMCONF
[daemon]
WaylandEnable=false
DefaultSession=gnome-xorg.desktop
AutomaticLoginEnable=true
AutomaticLogin=${DEFAULT_USER}
GDMCONF

mkdir -p /etc/dconf/profile
cat > /etc/dconf/profile/user <<DPROF
user-db:user
system-db:local
DPROF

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
    Driver "dummy"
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

cat > /etc/systemd/system/grow-rootfs.service <<GROWSVC
[Unit]
Description=Auto Expand Root Partition on First Boot
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/bin/bash -c 'ROOT_PART=\$(findmnt -n -o SOURCE /); DISK=\$(lsblk -no PKNAME "\$ROOT_PART"); PART_NUM=\$(cat /sys/class/block/\$(basename "\$ROOT_PART")/partition); growpart "/dev/\$DISK" "\$PART_NUM" && resize2fs "\$ROOT_PART" && systemctl disable grow-rootfs.service'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
GROWSVC

systemctl enable NetworkManager
systemctl enable bluetooth
systemctl enable sshd
systemctl enable gdm
systemctl enable x11vnc.service
systemctl enable grow-rootfs.service

grub-install --target=arm64-efi --efi-directory=/boot/efi --bootloader-id=arch --removable --no-nvram

cat > /boot/grub/grub.cfg <<GRUBCFG
set default=0
set timeout=3

menuentry "Arch Linux ARM (${kver}) - Orange Pi 5 Plus (RK3588)" {
    insmod gzio
    insmod part_gpt
    insmod ext2
    search --no-floppy --label --set=root ARCH_BOOT
    linux /vmlinuz-${kver} root=LABEL=ARCH_ROOT rw rootwait console=tty0 console=ttyS2,1500000
    initrd /initramfs-${kver}.img
    devicetree /dtbs/${kver}/rockchip/rk3588-orangepi-5-plus.dtb
}
GRUBCFG

pacman -Scc --noconfirm
CHROOT_EOF

  cleanup
  trap - EXIT
}

run_step "01_deps" "Install dependencies" step_deps


run_step "02_fetch" "Fetch RK3588 kernel source" step_fetch_kernel
run_step "03_compile" "Compile kernel and drivers" step_compile_kernel
run_step "04_rootfs" "Build Arch Linux arm64 rootfs + NPU runtime" step_rootfs
run_step "05_image" "Build 4-partition UEFI GRUB image + GNOME AUR VNC" step_image_and_grub

echo "=========================================="
echo "SUCCESS: ${OUT_IMG}"
echo "User/Pass: ${DEFAULT_USER} / ${DEFAULT_PASS} | VNC Port: 5900 (${VNC_PASS})"
echo "=========================================="
