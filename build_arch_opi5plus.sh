
#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "ERROR: Run this script as root (sudo bash $0)"
  exit 1
fi

BUILD_VER="${BUILD_VER:-7.3}"
WORKDIR="${WORKDIR:-/opt/arch-opi5plus-build}"
OUT_IMG="${OUT_IMG:-${WORKDIR}/Arch-Linux-OrangePi5Plus-RK3588-v${BUILD_VER}-UEFI.img}"
MNT="${MNT:-${WORKDIR}/mnt}"
ROOTFS="${ROOTFS:-${WORKDIR}/rootfs}"
KSRC_DIR="${KSRC_DIR:-${WORKDIR}/linux-src}"
ARCHIVE_DIR="${ARCHIVE_DIR:-${WORKDIR}/kernel-archive}"

KALI_MIRROR="${KALI_MIRROR:-http://http.kali.org/kali}"
KALI_SUITE="${KALI_SUITE:-kali-rolling}"
DEFAULT_USER="${DEFAULT_USER:-arch}"
DEFAULT_PASS="${DEFAULT_PASS:-arch}"
VNC_PASS="${VNC_PASS:-kali1234}"
HOSTNAME_STR="${HOSTNAME_STR:-arch-opi5plus}"
IMG_SIZE_GB="${IMG_SIZE_GB:-16}"

mkdir -p "$WORKDIR" "$MNT" "$ROOTFS" "$KSRC_DIR" "$ARCHIVE_DIR"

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

echo "[1/9] Installing required host build dependencies..."
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
  debootstrap parted gdisk dosfstools e2fsprogs \
  qemu-user-static binfmt-support wget curl xz-utils zstd ca-certificates \
  build-essential bc bison flex libssl-dev libelf-dev dwarves \
  ncurses-dev kmod cpio git rsync u-boot-tools \
  gcc-aarch64-linux-gnu libc6-dev-arm64-cross

echo "[2/9] Fetching latest upstream stable kernel from kernel.org..."
LATEST_KVER="$(curl -fsSL https://www.kernel.org/releases.json \
  | grep -oE '"version":\s*"[0-9]+\.[0-9]+(\.[0-9]+)?"' \
  | head -n1 | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' || true)"

if [[ -z "$LATEST_KVER" ]]; then
  echo "ERROR: Could not detect latest stable kernel version from kernel.org."
  exit 1
fi

KMAJOR="$(echo "$LATEST_KVER" | cut -d. -f1)"
KTAR="linux-${LATEST_KVER}.tar.xz"
KURL="https://cdn.kernel.org/pub/linux/kernel/v${KMAJOR}.x/${KTAR}"

echo "Latest upstream kernel detected: ${LATEST_KVER}"
cd "$KSRC_DIR"
if [[ ! -s "$KTAR" ]]; then
  wget -q --show-progress -O "$KTAR" "$KURL"
fi
rm -rf "linux-${LATEST_KVER}"
tar -xf "$KTAR"
cd "linux-${LATEST_KVER}"

echo "[3/9] Configuring comprehensive arm64/aarch64 + RK3588 kernel (=y)..."
make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- defconfig

./scripts/config --file .config \
  --enable CONFIG_MODULES \
  --enable CONFIG_MODULE_UNLOAD \
  --enable CONFIG_LOCALVERSION_AUTO \
  --enable CONFIG_ARM64 \
  --enable CONFIG_ARM64_VA_BITS_48 \
  --enable CONFIG_ARM64_4K_PAGES \
  --enable CONFIG_ARCH_ROCKCHIP \
  --enable CONFIG_ROCKCHIP_MBOX \
  --enable CONFIG_ROCKCHIP_PM_DOMAINS \
  --enable CONFIG_ROCKCHIP_GRF \
  --enable CONFIG_ROCKCHIP_IOMMU \
  --enable CONFIG_ROCKCHIP_DW_HDMI \
  --enable CONFIG_ROCKCHIP_DW_DP \
  --enable CONFIG_ROCKCHIP_LVDS \
  --enable CONFIG_ROCKCHIP_MIPI_DSI \
  --enable CONFIG_DRM_DW_MIPI_DSI \
  --enable CONFIG_GPIOLIB \
  --enable CONFIG_GPIO_SYSFS \
  --enable CONFIG_GPIO_CDEV \
  --enable CONFIG_GPIO_ROCKCHIP \
  --enable CONFIG_PINCTRL \
  --enable CONFIG_PINCTRL_ROCKCHIP \
  --enable CONFIG_INPUT_KEYBOARD \
  --enable CONFIG_KEYBOARD_GPIO \
  --enable CONFIG_KEYBOARD_GPIO_POLLED \
  --enable CONFIG_LEDS_CLASS \
  --enable CONFIG_LEDS_GPIO \
  --enable CONFIG_RTC_CLASS \
  --enable CONFIG_RTC_DRV_RK808 \
  --enable CONFIG_RTC_DRV_HYM8563 \
  --enable CONFIG_I2C \
  --enable CONFIG_I2C_CHARDEV \
  --enable CONFIG_I2C_RK3X \
  --enable CONFIG_SPI \
  --enable CONFIG_SPI_SPIDEV \
  --enable CONFIG_SPI_ROCKCHIP \
  --enable CONFIG_PWM \
  --enable CONFIG_PWM_SYSFS \
  --enable CONFIG_PWM_ROCKCHIP \
  --enable CONFIG_ROCKCHIP_SARADC \
  --enable CONFIG_SERIAL_8250 \
  --enable CONFIG_SERIAL_8250_CONSOLE \
  --enable CONFIG_SERIAL_8250_DW \
  --enable CONFIG_SERIAL_OF_PLATFORM \
  --enable CONFIG_CAN \
  --enable CONFIG_CAN_DEV \
  --enable CONFIG_CAN_ROCKCHIP \
  --enable CONFIG_CAN_MCP251X \
  --enable CONFIG_PCI \
  --enable CONFIG_PCIEPORTBUS \
  --enable CONFIG_PCIE_ROCKCHIP \
  --enable CONFIG_PCIE_ROCKCHIP_HOST \
  --enable CONFIG_PCIE_ROCKCHIP_DW_HOST \
  --enable CONFIG_NVME_CORE \
  --enable CONFIG_BLK_DEV_NVME \
  --enable CONFIG_SATA_AHCI \
  --enable CONFIG_SATA_AHCI_PLATFORM \
  --enable CONFIG_AHCI_DWC \
  --enable CONFIG_PHY_ROCKCHIP_NANENG_COMBO_PHY \
  --enable CONFIG_PHY_ROCKCHIP_NANENG_USB3 \
  --enable CONFIG_PHY_ROCKCHIP_USBDP \
  --enable CONFIG_PHY_ROCKCHIP_TYPEC \
  --enable CONFIG_PHY_ROCKCHIP_SNPS_PCIE3 \
  --enable CONFIG_PHY_ROCKCHIP_INNO_USB2 \
  --enable CONFIG_ROCKCHIP_IPA \
  --enable CONFIG_MMC_BLOCK \
  --enable CONFIG_MMC_DW \
  --enable CONFIG_MMC_DW_ROCKCHIP \
  --enable CONFIG_MMC_SDHCI \
  --enable CONFIG_MMC_SDHCI_OF_DWCMSHC \
  --enable CONFIG_KVM \
  --enable CONFIG_KVM_ARM_HOST \
  --enable CONFIG_VHOST_NET \
  --enable CONFIG_VFIO \
  --enable CONFIG_VFIO_PCI \
  --enable CONFIG_VFIO_PLATFORM \
  --enable CONFIG_DRM \
  --enable CONFIG_DRM_ROCKCHIP \
  --enable CONFIG_ROCKCHIP_VOP2 \
  --enable CONFIG_DRM_DW_HDMI_I2S_AUDIO \
  --enable CONFIG_DRM_DISPLAY_CONNECTOR \
  --enable CONFIG_DRM_DISPLAY_DP_AUX_BUS \
  --enable CONFIG_DRM_BRIDGE \
  --enable CONFIG_DRM_BRIDGE_AUX_HPD_BRIDGE \
  --enable CONFIG_DRM_PANEL_SIMPLE \
  --enable CONFIG_DRM_PANFROST \
  --enable CONFIG_DRM_PANTHOR \
  --enable CONFIG_FB \
  --enable CONFIG_FB_EFI \
  --enable CONFIG_FB_SIMPLE \
  --enable CONFIG_FRAMEBUFFER_CONSOLE \
  --enable CONFIG_DRM_ACCEL \
  --enable CONFIG_DRM_ACCEL_ROCKET \
  --enable CONFIG_MEDIA_SUPPORT \
  --enable CONFIG_VIDEO_DEV \
  --enable CONFIG_V4L2_MEM2MEM_DEV \
  --enable CONFIG_VIDEO_ROCKCHIP_RGA \
  --enable CONFIG_ROCKCHIP_CIF \
  --enable CONFIG_ROCKCHIP_ISP \
  --enable CONFIG_ROCKCHIP_MPP_SERVICE \
  --enable CONFIG_ROCKCHIP_MPP_VPU \
  --enable CONFIG_ROCKCHIP_MPP_RKVDEC \
  --enable CONFIG_ROCKCHIP_MPP_RKVENC \
  --enable CONFIG_USB \
  --enable CONFIG_USB_XHCI_HCD \
  --enable CONFIG_USB_XHCI_PCI \
  --enable CONFIG_USB_XHCI_PLATFORM \
  --enable CONFIG_USB_EHCI_HCD \
  --enable CONFIG_USB_EHCI_HCD_PLATFORM \
  --enable CONFIG_USB_OHCI_HCD \
  --enable CONFIG_USB_OHCI_HCD_PLATFORM \
  --enable CONFIG_USB_DWC3 \
  --enable CONFIG_USB_DWC3_ROCKCHIP \
  --enable CONFIG_USB_DWC3_OF_SIMPLE \
  --enable CONFIG_USB_DWC3_GADGET \
  --enable CONFIG_USB_DWC3_HOST \
  --enable CONFIG_USB_DWC3_DUAL_ROLE \
  --enable CONFIG_USB_DWC2 \
  --enable CONFIG_USB_ROLE_SWITCH \
  --enable CONFIG_USB_HUB_USB251XB \
  --enable CONFIG_USB_STORAGE \
  --enable CONFIG_USB_UAS \
  --enable CONFIG_USB_SERIAL \
  --enable CONFIG_USB_SERIAL_CP210X \
  --enable CONFIG_USB_SERIAL_FTDI_SIO \
  --enable CONFIG_USB_SERIAL_PL2303 \
  --enable CONFIG_USB_ACM \
  --enable CONFIG_USB_NET_DRIVERS \
  --enable CONFIG_USB_USBNET \
  --enable CONFIG_USB_NET_AX8817X \
  --enable CONFIG_USB_NET_AX88179_178A \
  --enable CONFIG_USB_NET_CDCETHER \
  --enable CONFIG_USB_NET_RNDIS_HOST \
  --enable CONFIG_USB_RTL8152 \
  --enable CONFIG_TYPEC \
  --enable CONFIG_TYPEC_TCPM \
  --enable CONFIG_TYPEC_FUSB302 \
  --enable CONFIG_TYPEC_UCSI \
  --enable CONFIG_TYPEC_DP_ALTMODE \
  --enable CONFIG_RC_CORE \
  --enable CONFIG_RC_DEVICES \
  --enable CONFIG_IR_GPIO_CIR \
  --enable CONFIG_IR_RC_DECODER \
  --enable CONFIG_IR_NEC_DECODER \
  --enable CONFIG_IR_RC5_DECODER \
  --enable CONFIG_IR_RC6_DECODER \
  --enable CONFIG_IR_SONY_DECODER \
  --enable CONFIG_NETDEVICES \
  --enable CONFIG_ETHERNET \
  --enable CONFIG_NET_VENDOR_REALTEK \
  --enable CONFIG_R8169 \
  --enable CONFIG_REALTEK_PHY \
  --enable CONFIG_NET_VENDOR_STMICRO \
  --enable CONFIG_STMMAC_ETH \
  --enable CONFIG_DWMAC_ROCKCHIP \
  --enable CONFIG_SOUND \
  --enable CONFIG_SND \
  --enable CONFIG_SND_SOC \
  --enable CONFIG_SND_SOC_SIMPLE_CARD \
  --enable CONFIG_SND_SOC_AUDIO_GRAPH_CARD \
  --enable CONFIG_SND_SOC_ROCKCHIP \
  --enable CONFIG_SND_SOC_ROCKCHIP_I2S \
  --enable CONFIG_SND_SOC_ROCKCHIP_I2S_TDM \
  --enable CONFIG_SND_SOC_ROCKCHIP_PDM \
  --enable CONFIG_SND_SOC_ROCKCHIP_SPDIF \
  --enable CONFIG_SND_SOC_ES8316 \
  --enable CONFIG_SND_SOC_ES8388 \
  --enable CONFIG_SND_SOC_HDMI_CODEC \
  --enable CONFIG_BT \
  --enable CONFIG_BT_RFCOMM \
  --enable CONFIG_BT_BNEP \
  --enable CONFIG_BT_HIDP \
  --enable CONFIG_BT_HCIBTUSB \
  --enable CONFIG_BT_HCIBTUSB_RTL \
  --enable CONFIG_BT_HCIUART \
  --enable CONFIG_BT_HCIUART_SERDEV \
  --enable CONFIG_BT_HCIUART_RTL \
  --enable CONFIG_WLAN \
  --enable CONFIG_WIRELESS \
  --enable CONFIG_CFG80211 \
  --enable CONFIG_CFG80211_WEXT \
  --enable CONFIG_MAC80211 \
  --enable CONFIG_MAC80211_MESH \
  --enable CONFIG_MAC80211_LEDS \
  --enable CONFIG_RFKILL \
  --enable CONFIG_RTW88 \
  --enable CONFIG_RTW88_CORE \
  --enable CONFIG_RTW88_USB \
  --enable CONFIG_RTW89 \
  --enable CONFIG_RTW89_CORE \
  --enable CONFIG_RTW89_PCI \
  --enable CONFIG_MT76_CORE \
  --enable CONFIG_MT76_USB \
  --enable CONFIG_MT7921_COMMON \
  --enable CONFIG_MT7921U \
  --enable CONFIG_RTL8XXXU \
  --enable CONFIG_RTL8XXXU_UNTESTED \
  --enable CONFIG_ATH9K_HTC \
  --enable CONFIG_RT2X00 \
  --enable CONFIG_RT2800USB \
  --enable CONFIG_RT2800USB_RT3573 \
  --enable CONFIG_RT2800USB_UNKNOWN \
  --enable CONFIG_EFI \
  --enable CONFIG_EFI_STUB \
  --enable CONFIG_EFIVAR_FS \
  --enable CONFIG_FAT_FS \
  --enable CONFIG_VFAT_FS \
  --enable CONFIG_EXT4_FS \
  --enable CONFIG_F2FS_FS \
  --enable CONFIG_BTRFS_FS \
  --enable CONFIG_XFS_FS \
  --enable CONFIG_EXFAT_FS \
  --enable CONFIG_NTFS3_FS \
  --enable CONFIG_CIFS \
  --enable CONFIG_NFS_FS \
  --enable CONFIG_NLS_CODEPAGE_437 \
  --enable CONFIG_NLS_ISO8859_1 \
  --enable CONFIG_SQUASHFS \
  --enable CONFIG_OVERLAY_FS \
  --enable CONFIG_FUSE_FS \
  --enable CONFIG_TMPFS \
  --enable CONFIG_TMPFS_POSIX_ACL \
  --enable CONFIG_PROC_FS \
  --enable CONFIG_SYSFS \
  --enable CONFIG_DEVTMPFS \
  --enable CONFIG_DEVTMPFS_MOUNT \
  --enable CONFIG_SWAP \
  --enable CONFIG_BLK_DEV_DM \
  --enable CONFIG_DM_CRYPT \
  --enable CONFIG_NETFILTER \
  --enable CONFIG_NF_CONNTRACK \
  --enable CONFIG_IP_NF_IPTABLES \
  --enable CONFIG_IP_NF_FILTER \
  --enable CONFIG_IP_NF_NAT \
  --enable CONFIG_IP6_NF_IPTABLES \
  --enable CONFIG_NF_TABLES \
  --enable CONFIG_BRIDGE_NETFILTER \
  --enable CONFIG_WIREGUARD \
  --enable CONFIG_TUN \
  --enable CONFIG_BRIDGE \
  --enable CONFIG_VETH \
  --enable CONFIG_BLK_DEV_LOOP \
  --enable CONFIG_BLK_DEV_NBD \
  --enable CONFIG_CRYPTO_USER_API_HASH \
  --enable CONFIG_CRYPTO_USER_API_SKCIPHER \
  --enable CONFIG_CRYPTO_XTS \
  --enable CONFIG_CRYPTO_AES \
  --enable CONFIG_CRYPTO_SHA256 \
  --enable CONFIG_NAMESPACES \
  --enable CONFIG_NET_NS \
  --enable CONFIG_PID_NS \
  --enable CONFIG_USER_NS \
  --enable CONFIG_CGROUPS \
  --enable CONFIG_IO_URING \
  --enable CONFIG_IO_URING_ZCRX

make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- olddefconfig
cp .config "${ARCHIVE_DIR}/kernel-${LATEST_KVER}-opi5plus-arm64.config"


# --- Enable ARM64 & RK3588 drivers cleanly ---
if [ -f .config ]; then
  ./scripts/config --file .config \
    --disable CONFIG_WERROR \
    --enable CONFIG_MODULES \
    --enable CONFIG_MODULE_UNLOAD \
    --enable CONFIG_ARCH_ROCKCHIP \
    --enable CONFIG_ROCKCHIP_MBOX \
    --enable CONFIG_ROCKCHIP_PM_DOMAINS \
    --enable CONFIG_ROCKCHIP_GRF \
    --enable CONFIG_ROCKCHIP_IOMMU \
    --enable CONFIG_ROCKCHIP_DW_HDMI \
    --enable CONFIG_ROCKCHIP_DW_DP \
    --enable CONFIG_ROCKCHIP_LVDS \
    --enable CONFIG_ROCKCHIP_MIPI_DSI \
    --enable CONFIG_DRM_ROCKCHIP \
    --enable CONFIG_DRM_DW_HDMI \
    --enable CONFIG_DRM_PANFROST \
    --enable CONFIG_DRM_PANTHOR \
    --enable CONFIG_PCIE_DW_ROCKCHIP \
    --enable CONFIG_PCIE_DW_ROCKCHIP_HOST \
    --enable CONFIG_PHY_ROCKCHIP_SNPS_PCIE3 \
    --enable CONFIG_PHY_ROCKCHIP_INNO_USB2 \
    --enable CONFIG_PHY_ROCKCHIP_USBDP \
    --enable CONFIG_PHY_ROCKCHIP_NANENG_COMBO_PHY \
    --enable CONFIG_PHY_ROCKCHIP_NANENG_USB3 \
    --enable CONFIG_USB_XHCI_HCD \
    --enable CONFIG_USB_XHCI_PLATFORM \
    --enable CONFIG_USB_DWC3 \
    --enable CONFIG_USB_DWC3_ROCKCHIP \
    --enable CONFIG_BLK_DEV_NVME \
    --enable CONFIG_NVME_CORE \
    --enable CONFIG_SATA_AHCI \
    --enable CONFIG_SATA_AHCI_PLATFORM \
    --enable CONFIG_SND_SOC_ROCKCHIP \
    --enable CONFIG_SND_SOC_ROCKCHIP_I2S_TDM \
    --enable CONFIG_R8169 \
    --enable CONFIG_DWMAC_ROCKCHIP \
    --enable CONFIG_CFG80211 \
    --enable CONFIG_MAC80211 \
    --enable CONFIG_BT \
    --enable CONFIG_BT_HCIBTUSB \
    --enable CONFIG_BT_HCIUART \
    --enable CONFIG_GPIO_ROCKCHIP \
    --enable CONFIG_PINCTRL_ROCKCHIP \
    --enable CONFIG_I2C_RK3X \
    --enable CONFIG_SPI_ROCKCHIP \
    --enable CONFIG_PWM_ROCKCHIP \
    --enable CONFIG_ROCKCHIP_SARADC \
    --enable CONFIG_MMC_DW_ROCKCHIP
  python3 - <<'PYSET'
from pathlib import Path

cfg = Path(".config")
prefixes = (
    "CONFIG_ARCH_ROCKCHIP",
    "CONFIG_PCIE_",
    "CONFIG_BLK_DEV_NVME",
    "CONFIG_NVME_",
    "CONFIG_USB_",
    "CONFIG_PHY_ROCKCHIP_",
    "CONFIG_TYPEC",
    "CONFIG_DRM_",
    "CONFIG_SND_",
    "CONFIG_SOUND",
    "CONFIG_NET_VENDOR_",
    "CONFIG_R8169",
    "CONFIG_DWMAC",
    "CONFIG_STMMAC",
    "CONFIG_USB_NET_",
    "CONFIG_WLAN",
    "CONFIG_CFG80211",
    "CONFIG_MAC80211",
    "CONFIG_BT",
    "CONFIG_GPIO_",
    "CONFIG_PINCTRL_",
    "CONFIG_I2C",
    "CONFIG_SPI",
    "CONFIG_PWM",
    "CONFIG_RTC_",
    "CONFIG_MMC_",
)
lines = []
for line in cfg.read_text(encoding="utf-8", errors="ignore").splitlines():
    sym = line.split("=", 1)[0].lstrip("# ").strip()
    if sym.startswith(prefixes):
        if line.startswith("# ") and line.endswith(" is not set"):
            lines.append(f"{sym}=y")
        elif "=" in line:
            k, v = line.split("=", 1)
            lines.append(f"{k}=y" if v in ("m", "n", "y") else line)
        else:
            lines.append(line)
    else:
        lines.append(line)
cfg.write_text("\n".join(lines) + "\n", encoding="utf-8")
PYSET
  make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- oldconfig
fi

echo "[4/9] Compiling arm64 kernel, dtbs, and modules using $(nproc) cores..."
make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- -j"$(nproc)" Image dtbs modules

echo "[5/9] Bootstrapping Kali Linux arm64 rootfs..."
rm -rf "$ROOTFS"
wget -q --show-progress -O "${WORKDIR}/ArchLinuxARM-aarch64-latest.tar.gz" "http://os.archlinuxarm.org/os/ArchLinuxARM-aarch64-latest.tar.gz"
tar -xpf "${WORKDIR}/ArchLinuxARM-aarch64-latest.tar.gz" -C "$ROOTFS"

make ARCH=arm64 \
  INSTALL_MOD_PATH="$ROOTFS" modules_install

mkdir -p "${ROOTFS}/dtbs/${LATEST_KVER}/rockchip"
cp arch/arm64/boot/Image "${ROOTFS}/boot/vmlinuz-${LATEST_KVER}"
cp arch/arm64/boot/dts/rockchip/*.dtb "${ROOTFS}/dtbs/${LATEST_KVER}/rockchip/" 2>/dev/null || true
cp .config "${ROOTFS}/boot/config-${LATEST_KVER}"
cp System.map "${ROOTFS}/boot/System.map-${LATEST_KVER}"

mkdir -p "${ROOTFS}/root/kernel-archive"
cp "${ARCHIVE_DIR}/kernel-${LATEST_KVER}-opi5plus-arm64.config" "${ROOTFS}/root/kernel-archive/"
echo "$LATEST_KVER" > "${ROOTFS}/root/KERNEL_VERSION.txt"

echo "[6/9] Creating 4-partition GPT disk image (EFI, Boot, Swap, Root)..."
truncate -s "${IMG_SIZE_GB}G" "$OUT_IMG"

parted -s "$OUT_IMG" mklabel gpt
parted -s "$OUT_IMG" mkpart ESP fat32 1MiB 1025MiB
parted -s "$OUT_IMG" set 1 esp on
parted -s "$OUT_IMG" mkpart primary ext4 1025MiB 2049MiB
parted -s "$OUT_IMG" mkpart primary linux-swap 2049MiB 3073MiB
parted -s "$OUT_IMG" mkpart primary ext4 3073MiB 100%

LOOPDEV="$(losetup --find --show --partscan "$OUT_IMG")"
sleep 2

mkfs.vfat -F 32 -n "EFI" "${LOOPDEV}p1"
mkfs.ext4 -F -L "ARCH_BOOT" "${LOOPDEV}p2"
mkswap -L "ARCH_SWAP" "${LOOPDEV}p3"
mkfs.ext4 -F -L "ARCH_ROOT" "${LOOPDEV}p4"

mount "${LOOPDEV}p4" "$MNT"
mkdir -p "${MNT}/boot"
mount "${LOOPDEV}p2" "$MNT/boot"
mkdir -p "${MNT}/boot/efi"
mount "${LOOPDEV}p1" "$MNT/boot/efi"

echo "[7/9] Copying Kali rootfs and kernel files to partitioned image..."
rsync -aHAX --numeric-ids "${ROOTFS}/" "${MNT}/"

cat > "${MNT}/etc/fstab" <<'EOF'
LABEL=ARCH_ROOT /         ext4 defaults,noatime,errors=remount-ro 0 1
LABEL=ARCH_BOOT /boot     ext4 defaults,noatime                   0 2
LABEL=EFI       /boot/efi vfat umask=0077                        0 2
LABEL=ARCH_SWAP none      swap sw                                  0 0
EOF

echo "$HOSTNAME_STR" > "${MNT}/etc/hostname"
cat > "${MNT}/etc/hosts" <<EOF
127.0.0.1 localhost
127.0.1.1 ${HOSTNAME_STR}
::1       localhost ip6-localhost ip6-loopback
EOF

cat > "${MNT}/etc/apt/sources.list" <<EOF
deb ${KALI_MIRROR} ${KALI_SUITE} main contrib non-free non-free-firmware
EOF

echo "[8/9] Configuring Kali packages, GNOME, x11vnc, GRUB, Resize & Post-Flash Auto-Update..."
mount --bind /dev "${MNT}/dev"
mount --bind /dev/pts "${MNT}/dev/pts"
mount -t proc proc "${MNT}/proc"
mount -t sysfs sysfs "${MNT}/sys"

cat > "${MNT}/usr/local/sbin/kali-firstboot-resize.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

ROOT_PART="$(findmnt -n -o SOURCE /)"
DISK_DEV="$(lsblk -no PKNAME "$ROOT_PART" | head -n1)"
DISK_PATH="/dev/${DISK_DEV}"

if [[ -z "$DISK_DEV" || ! -b "$DISK_PATH" ]]; then
  echo "Could not determine root block device."
  exit 1
fi

sgdisk -e "$DISK_PATH" || true
partprobe "$DISK_PATH" || true
sleep 2

DISK_BYTES="$(blockdev --getsize64 "$DISK_PATH")"
DISK_MIB="$((DISK_BYTES / 1024 / 1024))"

if [[ "$DISK_MIB" -gt 40000 ]]; then
  swapoff -a || true
  sgdisk -d 4 -d 3 "$DISK_PATH"
  sgdisk -n 3:2049MiB:+32768MiB -t 3:8200 -c 3:"SWAP" "$DISK_PATH"
  sgdisk -n 4:34817MiB:0 -t 4:8300 -c 4:"ROOT" "$DISK_PATH"
  partprobe "$DISK_PATH" || true
  sleep 2

  if [[ "$DISK_PATH" == *"nvme"* || "$DISK_PATH" == *"mmcblk"* ]]; then
    P3="${DISK_PATH}p3"
    P4="${DISK_PATH}p4"
  else
    P3="${DISK_PATH}3"
    P4="${DISK_PATH}4"
  fi

  mkswap -L "ARCH_SWAP" "$P3"
  swapon "$P3"
  resize2fs "$P4"
fi

systemctl disable kali-firstboot-resize.service || true
rm -f /etc/systemd/system/kali-firstboot-resize.service
EOF
chmod +x "${MNT}/usr/local/sbin/kali-firstboot-resize.sh"

cat > "${MNT}/etc/systemd/system/kali-firstboot-resize.service" <<'EOF'
[Unit]
Description=Kali First-Boot 32GB Swap & Root Partition Expansion
DefaultDependencies=no
After=local-fs.target
Before=systemd-user-sessions.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/kali-firstboot-resize.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

cat > "${MNT}/usr/local/sbin/kali-postflash-update.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

for _ in $(seq 1 30); do
  if curl -fsSL --max-time 3 http://http.kali.org/kali/README >/dev/null 2>&1; then
    break
  fi
  sleep 2
done

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" dist-upgrade
apt-get autoremove -y
apt-get clean

systemctl disable kali-postflash-update.service || true
rm -f /etc/systemd/system/kali-postflash-update.service
EOF
chmod +x "${MNT}/usr/local/sbin/kali-postflash-update.sh"

cat > "${MNT}/etc/systemd/system/kali-postflash-update.service" <<'EOF'
[Unit]
Description=Kali Post-Flash Full System Update
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/kali-postflash-update.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

cp /etc/resolv.conf "${MNT}/etc/resolv.conf"
chroot "$MNT" /bin/bash -e <<CHROOT_EOF
export LC_ALL=C.UTF-8
export LANG=C.UTF-8

pacman-key --init
pacman-key --populate archlinuxarm
pacman -Rns --noconfirm linux-aarch64 || true
pacman -Syu --noconfirm

pacman -S --noconfirm --needed \
  base-devel sudo grub efibootmgr mkinitcpio zstd \
  networkmanager openssh bluez bluez-utils \
  gptfdisk e2fsprogs dosfstools \
  iw wireless_tools pciutils usbutils lshw rfkill tmux curl wget git vim nano jq \
  mesa vulkan-panfrost \
  gnome xorg-server x11vnc

echo "en_US.UTF-8 UTF-8" > /etc/locale.gen
locale-gen
echo "LANG=en_US.UTF-8" > /etc/locale.conf

if ! id -u "${DEFAULT_USER}" >/dev/null 2>&1; then
  useradd -m -s /bin/bash -G wheel,rfkill,video,uucp "${DEFAULT_USER}"
fi
echo "${DEFAULT_USER}:${DEFAULT_PASS}" | chpasswd
echo "root:${DEFAULT_PASS}" | chpasswd
echo "%wheel ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/wheel
chmod 0440 /etc/sudoers.d/wheel

mkdir -p /etc/gdm
cat > /etc/gdm/custom.conf <<GDMCONF
[daemon]
WaylandEnable=false
AutomaticLoginEnable=True
AutomaticLogin=${DEFAULT_USER}
GDMCONF

mkdir -p /etc/x11vnc
x11vnc -storepasswd "${VNC_PASS}" /etc/x11vnc/vncpwd
chmod 600 /etc/x11vnc/vncpwd

cat > /etc/systemd/system/x11vnc.service <<'VNCSVC'
[Unit]
Description=x11vnc Remote Desktop Service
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

systemctl enable NetworkManager sshd bluetooth gdm x11vnc.service kali-firstboot-resize.service

mkinitcpio -k "${LATEST_KVER}" -g "/boot/initramfs-${LATEST_KVER}.img"

grub-install --target=arm64-efi --efi-directory=/boot/efi --bootloader-id=Arch --removable --no-nvram

cat > /boot/grub/grub.cfg <<GRUBCFG
set timeout=3
set default=0

menuentry "Arch Linux (${LATEST_KVER}) - Orange Pi 5 Plus (RK3588)" {
    insmod gzio
    insmod part_gpt
    insmod ext2
    search --no-floppy --label --set=root ARCH_BOOT
    linux /vmlinuz-${LATEST_KVER} root=LABEL=ARCH_ROOT rw rootwait console=tty0 console=ttyS2,1500000
    initrd /initramfs-${LATEST_KVER}.img
    devicetree /dtbs/${LATEST_KVER}/rockchip/rk3588-orangepi-5-plus.dtb
}
GRUBCFG

pacman -Scc --noconfirm
CHROOT_EOF
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C.UTF-8
export LANG=C.UTF-8

apt-get update
apt-get install -y --no-install-recommends \
  grub-efi-arm64 grub-efi-arm64-bin efibootmgr initramfs-tools systemd-sysv udev dbus sudo locales tzdata console-setup zstd \
  network-manager openssh-server firmware-linux firmware-linux-nonfree \
  firmware-atheros firmware-realtek firmware-mediatek bluez bluetooth \
  gdisk cloud-guest-utils e2fsprogs dosfstools \
  iw wireless-tools aircrack-ng wifite hcxdumptool hcxtools macchanger \
  pciutils usbutils lshw rfkill tmux curl wget git vim nano jq \
  mesa-vulkan-drivers mesa-utils libgl1-mesa-dri \
  kali-desktop-gnome xorg xserver-xorg x11vnc

if [[ -f /lib/firmware/regulatory.db ]]; then
  update-initramfs -c -k "${LATEST_KVER}"
fi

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
systemctl enable kali-firstboot-resize.service
systemctl enable kali-postflash-update.service

update-initramfs -c -k "${LATEST_KVER}"

cat > /etc/default/grub <<'GRUBDEF'
GRUB_DEFAULT=0
GRUB_TIMEOUT=3
GRUB_DISTRIBUTOR="Kali"
GRUB_CMDLINE_LINUX_DEFAULT="console=tty0 console=ttyS2,1500000 rw rootwait fsck.repair=yes"
GRUB_CMDLINE_LINUX=""
GRUBDEF

grub-install --target=arm64-efi --efi-directory=/boot/efi --bootloader-id=kali --removable --no-nvram

cat > /boot/grub/grub.cfg <<GRUBCFG
set timeout=3
set default=0

menuentry "Kali Linux (${LATEST_KVER}) - Orange Pi 5 Plus (RK3588)" {
    insmod gzio
    insmod part_gpt
    insmod ext2
    search --no-floppy --label --set=root ARCH_BOOT
    linux /vmlinuz-${LATEST_KVER} root=LABEL=ARCH_ROOT rw rootwait console=tty0 console=ttyS2,1500000
    initrd /initrd.img-${LATEST_KVER}
    devicetree /dtbs/${LATEST_KVER}/rockchip/rk3588-orangepi-5-plus.dtb
}
GRUBCFG

apt-get clean
rm -rf /var/lib/apt/lists/*
CHROOT_EOF

echo "[9/9] Finalizing image and unmounting..."
cleanup
trap - EXIT

echo "================================================================="
echo "SUCCESS: Kali Linux arm64 UEFI+GRUB image built at:"
echo "  ${OUT_IMG}"
echo "Saved Kernel .config archive:"
echo "  ${ARCHIVE_DIR}/kernel-${LATEST_KVER}-opi5plus-arm64.config"
echo "Login: ${DEFAULT_USER} / ${DEFAULT_PASS} (root / ${DEFAULT_PASS}) | VNC port: 5900"
echo "================================================================="
