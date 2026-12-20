#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "ERROR: Run this script as root (sudo bash $0)"
  exit 1
fi

BUILD_VER="${BUILD_VER:-7.3}"
WORKDIR="${WORKDIR:-/opt/kali-opi5plus-build}"
STATE_DIR="${STATE_DIR:-${WORKDIR}/state}"
PATCH_DIR="${PATCH_DIR:-${WORKDIR}/patches}"
OUT_IMG="${OUT_IMG:-${WORKDIR}/Kali-Linux-OrangePi5Plus-RK3588-v${BUILD_VER}-UEFI.img}"
MNT="${MNT:-${WORKDIR}/mnt}"
ROOTFS="${ROOTFS:-${WORKDIR}/rootfs}"
KSRC_DIR="${KSRC_DIR:-${WORKDIR}/linux-src}"
ARCHIVE_DIR="${ARCHIVE_DIR:-${WORKDIR}/kernel-archive}"
KALI_MIRROR="${KALI_MIRROR:-http://http.kali.org/kali}"
KALI_SUITE="${KALI_SUITE:-kali-rolling}"
DEFAULT_USER="${DEFAULT_USER:-kali}"
DEFAULT_PASS="${DEFAULT_PASS:-kali}"
VNC_PASS="${VNC_PASS:-kali1234}"
HOSTNAME_STR="${HOSTNAME_STR:-kali-opi5plus}"
IMG_SIZE_GB="${IMG_SIZE_GB:-64}"
FORCE_STEP="${FORCE_STEP:-}"

mkdir -p "$WORKDIR" "$STATE_DIR" "$PATCH_DIR" "$MNT" "$ROOTFS" "$KSRC_DIR" "$ARCHIVE_DIR"
LOOPDEV=""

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

  if [[ "$FORCE_STEP" != "$step_id" && -f "$marker" ]]; then
    echo "[SKIP] ${step_title} (already completed)"
    return 0
  fi

  echo "[RUN]  ${step_title}"
  "$@"
  touch "$marker"
  echo "[DONE] ${step_title}"
}

step_deps() {
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    debootstrap parted gdisk dosfstools e2fsprogs \
    qemu-user-binfmt binfmt-support wget curl xz-utils zstd ca-certificates \
    build-essential bc bison flex libssl-dev libelf-dev dwarves \
    ncurses-dev kmod cpio git rsync u-boot-tools \
    gcc-aarch64-linux-gnu libc6-dev-arm64-cross
}

step_fetch_kernel() {
  local kver
  if [[ -s "${STATE_DIR}/kernel_version.txt" ]]; then
    kver="$(cat "${STATE_DIR}/kernel_version.txt")"
  else
    kver="$(curl -fsSL https://www.kernel.org/releases.json \
      | grep -oE '"version":\s*"[0-9]+\.[0-9]+(\.[0-9]+)?"' \
      | head -n1 | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' || true)"
    [[ -n "$kver" ]] || { echo "ERROR: Could not detect latest stable kernel version."; exit 1; }
    echo "$kver" > "${STATE_DIR}/kernel_version.txt"
  fi

  local kmajor ktar kurl
  kmajor="$(echo "$kver" | cut -d. -f1)"
  ktar="linux-${kver}.tar.xz"
  kurl="https://cdn.kernel.org/pub/linux/kernel/v${kmajor}.x/${ktar}"

  cd "$KSRC_DIR"
  if [[ ! -s "$ktar" ]]; then
    wget -q --show-progress -O "$ktar" "$kurl"
  fi

  if [[ ! -d "linux-${kver}" ]]; then
    tar -xf "$ktar"
  fi

  cd "${KSRC_DIR}/linux-${kver}"
  shopt -s nullglob
  for p in "${PATCH_DIR}"/*.patch; do
    local pname pmarker
    pname="$(basename "$p")"
    pmarker="${STATE_DIR}/patch_${pname}.applied"
    if [[ ! -f "$pmarker" ]]; then
      echo "Applying patch: ${pname}"
      patch -p1 --forward < "$p"
      touch "$pmarker"
    fi
  done
  shopt -u nullglob
}

step_config_kernel() {
  local kver kdir
  kver="$(cat "${STATE_DIR}/kernel_version.txt")"
  kdir="${KSRC_DIR}/linux-${kver}"
  cd "$kdir"

  if [[ ! -f .config ]]; then
    make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- defconfig
  fi

  set +e
  ./scripts/config --file .config --disable CONFIG_WERROR >/dev/null 2>&1 || true

  local -a enables=(
    CONFIG_MODULES CONFIG_MODULE_UNLOAD CONFIG_LOCALVERSION_AUTO
    CONFIG_ARM64 CONFIG_ARM64_VA_BITS_48 CONFIG_ARM64_4K_PAGES
    CONFIG_ARCH_ROCKCHIP CONFIG_ROCKCHIP_MBOX CONFIG_ROCKCHIP_PM_DOMAINS
    CONFIG_ROCKCHIP_GRF CONFIG_ROCKCHIP_IOMMU CONFIG_ROCKCHIP_DW_HDMI
    CONFIG_ROCKCHIP_DW_DP CONFIG_ROCKCHIP_LVDS CONFIG_ROCKCHIP_MIPI_DSI
    CONFIG_DRM_DW_MIPI_DSI CONFIG_GPIOLIB CONFIG_GPIO_SYSFS CONFIG_GPIO_CDEV
    CONFIG_GPIO_ROCKCHIP CONFIG_PINCTRL CONFIG_PINCTRL_ROCKCHIP
    CONFIG_INPUT_KEYBOARD CONFIG_KEYBOARD_GPIO CONFIG_KEYBOARD_GPIO_POLLED
    CONFIG_LEDS_CLASS CONFIG_LEDS_GPIO CONFIG_RTC_CLASS CONFIG_RTC_DRV_RK808
    CONFIG_RTC_DRV_HYM8563 CONFIG_I2C CONFIG_I2C_CHARDEV CONFIG_I2C_RK3X
    CONFIG_SPI CONFIG_SPI_SPIDEV CONFIG_SPI_ROCKCHIP CONFIG_PWM
    CONFIG_PWM_SYSFS CONFIG_PWM_ROCKCHIP CONFIG_ROCKCHIP_SARADC
    CONFIG_SERIAL_8250 CONFIG_SERIAL_8250_CONSOLE CONFIG_SERIAL_8250_DW
    CONFIG_SERIAL_OF_PLATFORM CONFIG_CAN CONFIG_CAN_DEV CONFIG_CAN_ROCKCHIP
    CONFIG_CAN_MCP251X CONFIG_PCI CONFIG_PCIEPORTBUS CONFIG_PCIE_ROCKCHIP
    CONFIG_PCIE_ROCKCHIP_HOST CONFIG_PCIE_ROCKCHIP_DW_HOST CONFIG_NVME_CORE
    CONFIG_BLK_DEV_NVME CONFIG_SATA_AHCI CONFIG_SATA_AHCI_PLATFORM
    CONFIG_AHCI_DWC CONFIG_PHY_ROCKCHIP_NANENG_COMBO_PHY
    CONFIG_PHY_ROCKCHIP_NANENG_USB3 CONFIG_PHY_ROCKCHIP_USBDP
    CONFIG_PHY_ROCKCHIP_TYPEC CONFIG_PHY_ROCKCHIP_SNPS_PCIE3
    CONFIG_PHY_ROCKCHIP_INNO_USB2 CONFIG_ROCKCHIP_IPA CONFIG_MMC_BLOCK
    CONFIG_MMC_DW CONFIG_MMC_DW_ROCKCHIP CONFIG_MMC_SDHCI
    CONFIG_MMC_SDHCI_OF_DWCMSHC CONFIG_KVM CONFIG_KVM_ARM_HOST CONFIG_VHOST_NET
    CONFIG_VFIO CONFIG_VFIO_PCI CONFIG_VFIO_PLATFORM CONFIG_DRM
    CONFIG_DRM_ROCKCHIP CONFIG_ROCKCHIP_VOP2 CONFIG_DRM_DW_HDMI_I2S_AUDIO
    CONFIG_DRM_DISPLAY_CONNECTOR CONFIG_DRM_DISPLAY_DP_AUX_BUS
    CONFIG_DRM_BRIDGE CONFIG_DRM_BRIDGE_AUX_HPD_BRIDGE
    CONFIG_DRM_PANEL_SIMPLE CONFIG_DRM_PANFROST CONFIG_DRM_PANTHOR
    CONFIG_FB CONFIG_FB_EFI CONFIG_FB_SIMPLE CONFIG_FRAMEBUFFER_CONSOLE
    CONFIG_DRM_ACCEL CONFIG_DRM_ACCEL_ROCKET CONFIG_MEDIA_SUPPORT
    CONFIG_VIDEO_DEV CONFIG_V4L2_MEM2MEM_DEV CONFIG_VIDEO_ROCKCHIP_RGA
    CONFIG_ROCKCHIP_CIF CONFIG_ROCKCHIP_ISP CONFIG_ROCKCHIP_MPP_SERVICE
    CONFIG_ROCKCHIP_MPP_VPU CONFIG_ROCKCHIP_MPP_RKVDEC
    CONFIG_ROCKCHIP_MPP_RKVENC CONFIG_USB CONFIG_USB_XHCI_HCD
    CONFIG_USB_XHCI_PCI CONFIG_USB_XHCI_PLATFORM CONFIG_USB_EHCI_HCD
    CONFIG_USB_EHCI_HCD_PLATFORM CONFIG_USB_OHCI_HCD CONFIG_USB_OHCI_HCD_PLATFORM
    CONFIG_USB_DWC3 CONFIG_USB_DWC3_ROCKCHIP CONFIG_USB_DWC3_OF_SIMPLE
    CONFIG_USB_DWC3_GADGET CONFIG_USB_DWC3_HOST CONFIG_USB_DWC3_DUAL_ROLE
    CONFIG_USB_DWC2 CONFIG_USB_ROLE_SWITCH CONFIG_USB_HUB_USB251XB
    CONFIG_USB_STORAGE CONFIG_USB_UAS CONFIG_USB_SERIAL CONFIG_USB_SERIAL_CP210X
    CONFIG_USB_SERIAL_FTDI_SIO CONFIG_USB_SERIAL_PL2303 CONFIG_USB_ACM
    CONFIG_USB_NET_DRIVERS CONFIG_USB_USBNET CONFIG_USB_NET_AX8817X
    CONFIG_USB_NET_AX88179_178A CONFIG_USB_NET_CDCETHER CONFIG_USB_NET_RNDIS_HOST
    CONFIG_USB_RTL8152 CONFIG_TYPEC CONFIG_TYPEC_TCPM CONFIG_TYPEC_FUSB302
    CONFIG_TYPEC_UCSI CONFIG_TYPEC_DP_ALTMODE CONFIG_RC_CORE CONFIG_RC_DEVICES
    CONFIG_IR_GPIO_CIR CONFIG_IR_RC_DECODER CONFIG_IR_NEC_DECODER
    CONFIG_IR_RC5_DECODER CONFIG_IR_RC6_DECODER CONFIG_IR_SONY_DECODER
    CONFIG_NETDEVICES CONFIG_ETHERNET CONFIG_NET_VENDOR_REALTEK
    CONFIG_R8169 CONFIG_REALTEK_PHY CONFIG_NET_VENDOR_STMICRO
    CONFIG_STMMAC_ETH CONFIG_DWMAC_ROCKCHIP CONFIG_SOUND CONFIG_SND
    CONFIG_SND_SOC CONFIG_SND_SOC_SIMPLE_CARD CONFIG_SND_SOC_AUDIO_GRAPH_CARD
    CONFIG_SND_SOC_ROCKCHIP CONFIG_SND_SOC_ROCKCHIP_I2S
    CONFIG_SND_SOC_ROCKCHIP_I2S_TDM CONFIG_SND_SOC_ROCKCHIP_PDM
    CONFIG_SND_SOC_ROCKCHIP_SPDIF CONFIG_SND_SOC_ES8316 CONFIG_SND_SOC_ES8388
    CONFIG_SND_SOC_HDMI_CODEC CONFIG_BT_RFCOMM CONFIG_BT_BNEP CONFIG_BT_HIDP
    CONFIG_BT_HCIBTUSB_RTL CONFIG_BT_HCIUART_SERDEV CONFIG_BT_HCIUART_RTL
    CONFIG_WLAN CONFIG_WIRELESS CONFIG_CFG80211_WEXT CONFIG_MAC80211_MESH
    CONFIG_MAC80211_LEDS CONFIG_RFKILL CONFIG_RTW88_CORE CONFIG_RTW89_CORE
    CONFIG_RTW89_PCI CONFIG_MT7921_COMMON CONFIG_RTL8XXXU_UNTESTED
    CONFIG_RT2800USB_RT3573 CONFIG_RT2800USB_UNKNOWN CONFIG_EFI CONFIG_EFI_STUB
    CONFIG_EFIVAR_FS CONFIG_FAT_FS CONFIG_VFAT_FS CONFIG_EXT4_FS CONFIG_F2FS_FS
    CONFIG_BTRFS_FS CONFIG_XFS_FS CONFIG_EXFAT_FS CONFIG_NTFS3_FS CONFIG_CIFS
    CONFIG_NFS_FS CONFIG_NLS_CODEPAGE_437 CONFIG_NLS_ISO8859_1 CONFIG_SQUASHFS
    CONFIG_OVERLAY_FS CONFIG_FUSE_FS CONFIG_TMPFS CONFIG_TMPFS_POSIX_ACL
    CONFIG_PROC_FS CONFIG_SYSFS CONFIG_DEVTMPFS CONFIG_DEVTMPFS_MOUNT
    CONFIG_SWAP CONFIG_BLK_DEV_DM CONFIG_DM_CRYPT CONFIG_NETFILTER
    CONFIG_NF_CONNTRACK CONFIG_IP_NF_IPTABLES CONFIG_IP_NF_FILTER
    CONFIG_IP_NF_NAT CONFIG_IP6_NF_IPTABLES CONFIG_NF_TABLES
    CONFIG_BRIDGE_NETFILTER CONFIG_WIREGUARD CONFIG_TUN CONFIG_BRIDGE
    CONFIG_VETH CONFIG_BLK_DEV_LOOP CONFIG_BLK_DEV_NBD
    CONFIG_CRYPTO_USER_API_HASH CONFIG_CRYPTO_USER_API_SKCIPHER
    CONFIG_CRYPTO_XTS CONFIG_CRYPTO_AES CONFIG_CRYPTO_SHA256
    CONFIG_NAMESPACES CONFIG_NET_NS CONFIG_PID_NS CONFIG_USER_NS
    CONFIG_CGROUPS CONFIG_IO_URING
  )

  local -a modules=(
    CONFIG_BT CONFIG_BT_HCIBTUSB CONFIG_BT_HCIUART CONFIG_CFG80211
    CONFIG_MAC80211 CONFIG_RTW88 CONFIG_RTW88_USB CONFIG_RTW89
    CONFIG_RTW89_8852BE CONFIG_MT76_CORE CONFIG_MT76_USB CONFIG_MT7921U
    CONFIG_RTL8XXXU CONFIG_ATH9K_HTC CONFIG_RT2X00 CONFIG_RT2800USB
  )

  for sym in "${enables[@]}"; do
    ./scripts/config --file .config --enable "$sym" >/dev/null 2>&1 || echo "[WARN] skip enable $sym"
  done

  for sym in "${modules[@]}"; do
    ./scripts/config --file .config --module "$sym" >/dev/null 2>&1 || echo "[WARN] skip module $sym"
  done
  set -e

  make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- olddefconfig || { echo "[ERR] olddefconfig failed"; return 1; }
  cp .config "${ARCHIVE_DIR}/kernel-${kver}-opi5plus-arm64.config"

  echo "--- RK3588 key config check ---"
  grep -E 'CONFIG_DRM_PANTHOR|CONFIG_ROCKCHIP_VOP2|CONFIG_R8169|CONFIG_RTW89_8852BE' .config || true
}

step_compile_kernel() {
  local kver
  kver="$(cat "${STATE_DIR}/kernel_version.txt")"
  cd "${KSRC_DIR}/linux-${kver}"
  make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- -j"$(nproc)" Image dtbs modules
}

step_rootfs() {
  local kver
  kver="$(cat "${STATE_DIR}/kernel_version.txt")"
  cd "${KSRC_DIR}/linux-${kver}"

  if [[ ! -d "${ROOTFS}/usr" ]]; then
    debootstrap --arch=arm64 --include=kali-archive-keyring,ca-certificates,gnupg \
      "$KALI_SUITE" "$ROOTFS" "$KALI_MIRROR"
  fi

  make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- \
    INSTALL_MOD_PATH="$ROOTFS" modules_install

  mkdir -p "${ROOTFS}/boot/dtbs/${kver}/rockchip"
  cp arch/arm64/boot/Image "${ROOTFS}/boot/vmlinuz-${kver}"
  cp arch/arm64/boot/dts/rockchip/*.dtb "${ROOTFS}/boot/dtbs/${kver}/rockchip/" 2>/dev/null || true
  cp .config "${ROOTFS}/boot/config-${kver}"
  cp System.map "${ROOTFS}/boot/System.map-${kver}"

  mkdir -p "${ROOTFS}/root/kernel-archive"
  cp "${ARCHIVE_DIR}/kernel-${kver}-opi5plus-arm64.config" "${ROOTFS}/root/kernel-archive/"
  echo "$kver" > "${ROOTFS}/root/KERNEL_VERSION.txt"

  cat > "${ROOTFS}/etc/fstab" <<'EOF'
LABEL=KALI_ROOT /         ext4 defaults,noatime,errors=remount-ro 0 1
LABEL=KALI_BOOT /boot     ext4 defaults,noatime                   0 2
LABEL=EFI       /boot/efi vfat umask=0077                        0 2
LABEL=KALI_SWAP none      swap sw                                  0 0
EOF

  echo "$HOSTNAME_STR" > "${ROOTFS}/etc/hostname"
  cat > "${ROOTFS}/etc/hosts" <<EOF
127.0.0.1 localhost
127.0.1.1 ${HOSTNAME_STR}
::1       localhost ip6-localhost ip6-loopback
EOF

  cat > "${ROOTFS}/etc/apt/sources.list" <<EOF
deb ${KALI_MIRROR} ${KALI_SUITE} main contrib non-free non-free-firmware
EOF
}

step_image_and_grub() {
  local kver
  kver="$(cat "${STATE_DIR}/kernel_version.txt")"

  truncate -s "${IMG_SIZE_GB}G" "$OUT_IMG"
  parted -s "$OUT_IMG" mklabel gpt
  parted -s "$OUT_IMG" mkpart ESP fat32 1MiB 1025MiB
  parted -s "$OUT_IMG" set 1 esp on
  parted -s "$OUT_IMG" mkpart primary ext4 1025MiB 2049MiB
  parted -s "$OUT_IMG" mkpart primary linux-swap 2049MiB 34817MiB
  parted -s "$OUT_IMG" mkpart primary ext4 34817MiB 100%

  LOOPDEV="$(losetup --find --show --partscan "$OUT_IMG")"
  sleep 2

  mkfs.vfat -F 32 -n "EFI" "${LOOPDEV}p1"
  mkfs.ext4 -F -L "KALI_BOOT" "${LOOPDEV}p2"
  mkswap -L "KALI_SWAP" "${LOOPDEV}p3"
  mkfs.ext4 -F -L "KALI_ROOT" "${LOOPDEV}p4"

  mount "${LOOPDEV}p4" "$MNT"
  mkdir -p "${MNT}/boot"
  mount "${LOOPDEV}p2" "$MNT/boot"
  mkdir -p "${MNT}/boot/efi"
  mount "${LOOPDEV}p1" "$MNT/boot/efi"

  rsync -aHAX --numeric-ids "${ROOTFS}/" "${MNT}/"

  mount --bind /dev "${MNT}/dev"
  mount --bind /dev/pts "${MNT}/dev/pts"
  mount -t proc proc "${MNT}/proc"
  mount -t sysfs sysfs "${MNT}/sys"

  chroot "$MNT" /bin/bash -e <<CHROOT_EOF
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C.UTF-8
export LANG=C.UTF-8

apt-get update
apt-get install -y --no-install-recommends \
  systemd-sysv udev dbus sudo locales tzdata console-setup zstd \
  grub-efi-arm64 grub-common \
  network-manager openssh-server firmware-misc-nonfree \
  firmware-atheros firmware-realtek firmware-mediatek wireless-regdb bluetooth \
  gdisk cloud-guest-utils e2fsprogs dosfstools \
  iw wireless-tools aircrack-ng wifite hcxdumptool hcxtools macchanger \
  pciutils usbutils lshw rfkill tmux curl wget git vim nano jq \
  mesa-vulkan-drivers mesa-utils libgl1-mesa-dri \
  kali-desktop-gnome xorg xserver-xorg x11vnc

depmod -a "${kver}"

echo "en_US.UTF-8 UTF-8" > /etc/locale.gen
locale-gen
update-locale LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8

if ! id -u "${DEFAULT_USER}" >/dev/null 2>&1; then
  useradd -m -s /bin/bash -G sudo,netdev,bluetooth,video,render,plugdev,dialout "${DEFAULT_USER}"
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

mkdir -p /etc/x11vnc
x11vnc -storepasswd "${VNC_PASS}" /etc/x11vnc/vncpwd
chmod 600 /etc/x11vnc/vncpwd

cat > /etc/systemd/system/x11vnc.service <<'VNCSVC'
[Unit]
Description=x11vnc Remote Desktop Service for GNOME Xorg
After=display-manager.service network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/bin/x11vnc -auth guess -forever -loop -noxdamage -repeat -rfbauth /etc/x11vnc/vncpwd -rfbport 5900 -shared
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
VNCSVC

systemctl enable NetworkManager
systemctl enable ssh
systemctl enable bluetooth
systemctl enable gdm3
systemctl enable x11vnc.service

sync_opi5plus_firmware
  update-initramfs -c -k "${kver}"

cat > /etc/default/grub <<'GRUBDEF'
GRUB_DEFAULT=0
GRUB_TIMEOUT=3
GRUB_DISTRIBUTOR="Kali"
GRUB_CMDLINE_LINUX_DEFAULT="console=tty0 console=ttyS2,1500000 rw rootwait fsck.repair=yes"
GRUB_CMDLINE_LINUX=""
GRUBDEF

grub-install --target=arm64-efi --efi-directory=/boot/efi --bootloader-id=kali --removable --no-nvram

cat > /etc/grub.d/40_custom <<'GRUBCUST'
#!/bin/sh
exec tail -n +3 $0

menuentry "Kali Linux (${kver}) - Orange Pi 5 Plus (RK3588)" --class kali --class gnu-linux --class gnu --class os {
    insmod gzio
    insmod part_gpt
    insmod ext2
    search --no-floppy --label --set=root KALI_BOOT
    linux /vmlinuz-${kver} root=LABEL=KALI_ROOT rw rootwait console=tty0 console=ttyS2,1500000
    initrd /initrd.img-${kver}
    if [ -f /dtbs/${kver}/rockchip/rk3588-orangepi-5-plus.dtb ]; then
        devicetree /dtbs/${kver}/rockchip/rk3588-orangepi-5-plus.dtb
    fi
}
GRUBCUST
chmod +x /etc/grub.d/40_custom
update-grub

apt-get clean
rm -rf /var/lib/apt/lists/*
CHROOT_EOF

  cleanup
  trap - EXIT
}

# --- AUTO_FW_INJECT_START ---
sync_opi5plus_firmware() {
  local target_dir="${MNT:-}"
  if [[ -z "$target_dir" || ! -d "${target_dir}/usr" ]]; then
    target_dir="${ROOTFS:-/opt/kali-opi5plus-build/rootfs}"
  fi
  local cache_dir="${WORKDIR:-/opt/kali-opi5plus-build}/firmware-cache"
  mkdir -p "$cache_dir" "${target_dir}/lib/firmware"

  local proxy_args=()
  local p_url="${HTTPS_PROXY:-${https_proxy:-${HTTP_PROXY:-${http_proxy:-}}}}"
  [[ -n "$p_url" ]] && proxy_args+=(--proxy "$p_url")

  if chroot "$target_dir" /bin/bash -c 'command -v apt-get >/dev/null 2>&1' 2>/dev/null; then
    local -a fw_pkgs=(
      firmware-linux-nonfree firmware-misc-nonfree firmware-realtek
      firmware-iwlwifi firmware-atheros firmware-mediatek
      firmware-brcm80211 firmware-ti-connectivity firmware-zd1211
      firmware-sof-signed wireless-regdb
    )
    local avail="" pkg
    for pkg in "${fw_pkgs[@]}"; do
      chroot "$target_dir" apt-cache show "$pkg" >/dev/null 2>&1 && avail="${avail} ${pkg}"
    done
    if [[ -n "$avail" ]]; then
      echo "[FW] Installing Kali firmware packages:${avail}"
      chroot "$target_dir" /bin/bash -c "DEBIAN_FRONTEND=noninteractive apt-get update -qq && apt-get install -y --no-install-recommends${avail}" || echo "[FW-WARN] Some apt firmware packages failed"
    fi
  fi

  local dir_cand match rel_dir
  for dir_cand in "/lib/firmware/rtw88" "/lib/firmware/rtw89" "/lib/firmware/rtl_nic" "/lib/firmware/iwlwifi"* "/lib/firmware/ath10k" "/lib/firmware/ath11k" "/lib/firmware/mediatek" "/lib/firmware/brcm"; do
    for match in $dir_cand; do
      if [[ -d "$match" ]]; then
        rel_dir="${match#/lib/firmware/}"
        mkdir -p "${target_dir}/lib/firmware/${rel_dir}"
        cp -rn "$match/." "${target_dir}/lib/firmware/${rel_dir}/" 2>/dev/null || true
      fi
    done
  done

  local -a fw_rels=(
    "arm/mali/arch14.8/mali_csffw.bin"
    "rtl_nic/rtl8157-1.fw"
    "rtl_nic/rtl8159-1.fw"
    "rtl_nic/rtl8152-1.fw"
    "regulatory.db"
    "regulatory.db.p7s"
  )
  local rel dst found ok url u1 u2
  for rel in "${fw_rels[@]}"; do
    dst="${target_dir}/lib/firmware/${rel}"
    mkdir -p "$(dirname "$dst")"
    [[ -s "$dst" ]] && continue
    found=""
    for cand in "/lib/firmware/${rel}" "/usr/lib/firmware/${rel}" "${cache_dir}/${rel}"; do
      [[ -s "$cand" ]] && { found="$cand"; break; }
    done
    if [[ -n "$found" ]]; then
      cp -f "$found" "$dst"
      echo "[FW] Copied ${rel} from ${found}"
    elif command -v curl >/dev/null 2>&1; then
      u1="https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain/${rel}"
      u2="https://gitlab.com/kernel-firmware/linux-firmware/-/raw/main/${rel}"
      ok=0
      for url in "$u1" "$u2"; do
        if curl -fsSL --max-time 30 "${proxy_args[@]}" "$url" -o "$dst" && [[ -s "$dst" ]]; then
          cp -f "$dst" "${cache_dir}/${rel}" 2>/dev/null || true
          echo "[FW] Downloaded ${rel}"
          ok=1
          break
        fi
      done
      [[ "$ok" -eq 0 ]] && { rm -f "$dst"; echo "[FW-WARN] Missing ${rel}"; }
    else
      echo "[FW-WARN] Missing ${rel}"
    fi
  done
}
# --- AUTO_FW_INJECT_END ---

run_step "01_deps" "Installing build dependencies" step_deps
run_step "02_fetch" "Fetching kernel source and applying patches" step_fetch_kernel
run_step "03_config" "Configuring arm64 + RK3588 + RTL8852BE" step_config_kernel
run_step "04_compile" "Compiling kernel, dtbs, and modules" step_compile_kernel
run_step "05_rootfs" "Preparing Kali arm64 rootfs and modules" step_rootfs
run_step "06_image" "Building 4-partition UEFI GRUB image" step_image_and_grub

FINAL_KVER="$(cat "${STATE_DIR}/kernel_version.txt")"
echo "================================================================="
echo "SUCCESS: Kali Linux arm64 UEFI+GRUB image built at:"
echo "  ${OUT_IMG}"
echo "Saved Kernel .config archive:"
echo "  ${ARCHIVE_DIR}/kernel-${FINAL_KVER}-opi5plus-arm64.config"
echo "Login: ${DEFAULT_USER} / ${DEFAULT_PASS} (root / ${DEFAULT_PASS}) | VNC port: 5900"
echo "================================================================="
