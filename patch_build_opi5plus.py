from pathlib import Path
import re, shutil, datetime

p = Path("/opt/kali-opi5plus-build/build_kali_opi5plus.sh")
shutil.copy2(p, p.with_name(f"{p.name}.bak.{datetime.datetime.now():%Y%m%d_%H%M%S}"))
s = p.read_text(encoding="utf-8")

s = re.sub(r'# --- AUTO_FW_INJECT_START ---.*?# --- AUTO_FW_INJECT_END ---\n?', '', s, flags=re.S)
s = s.replace("cat > /etc/grub.d/40_custom <<GRUBCUST", "cat > /etc/grub.d/40_custom <<'GRUBCUST'")
s = s.replace("exec tail -n +3 \\$0", "exec tail -n +3 $0")
s = re.sub(r'parted -s "\$OUT_IMG" mkpart primary linux-swap \S+ \S+', 'parted -s "$OUT_IMG" mkpart primary linux-swap 2049MiB 34817MiB', s)
s = re.sub(r'parted -s "\$OUT_IMG" mkpart primary ext4 34817MiB \S+', 'parted -s "$OUT_IMG" mkpart primary ext4 34817MiB 100%', s)

block = '''# --- AUTO_FW_INJECT_START ---
sync_opi5plus_firmware() {
  local target_dir="${MNT:-}"
  [[ -z "$target_dir" || ! -d "${target_dir}/usr" ]] && target_dir="${ROOTFS:-/opt/kali-opi5plus-build/rootfs}"
  local cache_dir="${WORKDIR:-/opt/kali-opi5plus-build}/firmware-cache"
  local ksrc="${KSRC_DIR:-/opt/kali-opi5plus-build/linux-src}"
  mkdir -p "$cache_dir" "${target_dir}/lib/firmware"
  local proxy_args=() p_url="${HTTPS_PROXY:-${https_proxy:-${HTTP_PROXY:-${http_proxy:-}}}}"
  [[ -n "$p_url" ]] && proxy_args+=(--proxy "$p_url")
  if [[ -d "$ksrc" ]]; then
    for kdir in "$ksrc"/linux-*; do
      [[ -d "$kdir" ]] || continue
      if [[ -f "${kdir}/scripts/config" && -f "${kdir}/.config" ]]; then
        local syms="CONFIG_ARCH_ROCKCHIP CONFIG_ROCKCHIP_MBOX CONFIG_ROCKCHIP_PM_DOMAINS CONFIG_ROCKCHIP_GRF CONFIG_ROCKCHIP_IOMMU CONFIG_ROCKCHIP_DW_HDMI CONFIG_ROCKCHIP_DW_DP CONFIG_ROCKCHIP_LVDS CONFIG_ROCKCHIP_MIPI_DSI CONFIG_DRM_ROCKCHIP CONFIG_ROCKCHIP_VOP2 CONFIG_DRM_DW_HDMI_I2S_AUDIO CONFIG_DRM_DISPLAY_CONNECTOR CONFIG_DRM_PANEL_SIMPLE CONFIG_DRM_PANTHOR CONFIG_DRM_ACCEL_ROCKET CONFIG_VIDEO_ROCKCHIP_RGA CONFIG_VIDEO_ROCKCHIP_MPP CONFIG_VIDEO_ROCKCHIP_MPP_SERVICE CONFIG_ROCKCHIP_MPP_VPU CONFIG_ROCKCHIP_MPP_RKVDEC CONFIG_ROCKCHIP_MPP_RKVENC CONFIG_PCIE_ROCKCHIP_HOST CONFIG_PCIE_ROCKCHIP_DW_HOST CONFIG_PHY_ROCKCHIP_NANENG_USB3 CONFIG_PHY_ROCKCHIP_USBDP CONFIG_PHY_ROCKCHIP_TYPEC CONFIG_PHY_ROCKCHIP_SNPS_PCIE3 CONFIG_PHY_ROCKCHIP_INNO_USB2 CONFIG_MMC_DW_ROCKCHIP CONFIG_SPI_ROCKCHIP CONFIG_PWM_ROCKCHIP CONFIG_ROCKCHIP_SARADC CONFIG_CAN_ROCKCHIP CONFIG_I2C_RK3X CONFIG_RTC_DRV_RK808 CONFIG_RTC_DRV_HYM8563 CONFIG_SND_SOC_ROCKCHIP CONFIG_SND_SOC_ROCKCHIP_I2S_TDM CONFIG_SND_SOC_ROCKCHIP_SPDIF CONFIG_SND_SOC_ES8316 CONFIG_SND_SOC_ES8388 CONFIG_IR_GPIO_CIR CONFIG_IR_RC6_DECODER CONFIG_IR_NEC_DECODER CONFIG_R8169 CONFIG_RTL8152 CONFIG_RTL8153_ECM CONFIG_USB_NET_AX88179_178A CONFIG_USB_RTL8152 CONFIG_BT_HCIBTUSB CONFIG_BT_HCIUART CONFIG_BT_HCIUART_SERDEV CONFIG_BT_HCIUART_RTL CONFIG_CFG80211 CONFIG_MAC80211 CONFIG_RTW88 CONFIG_RTW88_CORE CONFIG_RTW89 CONFIG_RTW89_CORE CONFIG_RTW89_8852BE CONFIG_RTL_SDR CONFIG_DVB_USB_RTL28XXU CONFIG_MEDIA_SDR_SUPPORT CONFIG_USB_STORAGE CONFIG_USB_UAS CONFIG_USB_XHCI_PCI CONFIG_USB_DWC3 CONFIG_USB_DWC3_ROCKCHIP CONFIG_VFIO CONFIG_VFIO_PCI CONFIG_KVM"
        local sym
        for sym in $syms; do
          "${kdir}/scripts/config" --file "${kdir}/.config" --enable "$sym" >/dev/null 2>&1 || true
        done
        make -C "$kdir" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- olddefconfig >/dev/null 2>&1 || true
        make -C "$kdir" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- -j"$(nproc)" Image dtbs modules >/dev/null 2>&1 || true
        local kver
        kver="$(make -s -C "$kdir" ARCH=arm64 kernelrelease 2>/dev/null || true)"
        if [[ -n "$kver" ]]; then
          make -C "$kdir" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- INSTALL_MOD_PATH="$target_dir" modules_install >/dev/null 2>&1 || true
          mkdir -p "${target_dir}/boot/dtbs/${kver}/rockchip"
          cp -f "${kdir}/arch/arm64/boot/Image" "${target_dir}/boot/vmlinuz-${kver}" 2>/dev/null || true
          cp -f "${kdir}/arch/arm64/boot/dts/rockchip/"*.dtb "${target_dir}/boot/dtbs/${kver}/rockchip/" 2>/dev/null || true
        fi
      fi
    done
  fi
  if chroot "$target_dir" /bin/bash -c 'command -v apt-get >/dev/null 2>&1' 2>/dev/null; then
    local pkgs="firmware-linux firmware-linux-nonfree firmware-misc-nonfree firmware-realtek firmware-iwlwifi firmware-atheros firmware-mediatek firmware-brcm80211 firmware-ti-connectivity firmware-zd1211 firmware-sof-signed firmware-amd-graphics wireless-regdb alsa-utils pipewire wireplumber v4l-utils i2c-tools spi-tools gpiod can-utils rtl-sdr soapysdr-tools gr-osmosdr ir-keytable rc-keytable lirc mesa-vulkan-drivers mesa-utils"
    local avail="" pkg
    for pkg in $pkgs; do chroot "$target_dir" apt-cache show "$pkg" >/dev/null 2>&1 && avail="$avail $pkg"; done
    [[ -n "$avail" ]] && chroot "$target_dir" /bin/bash -c "DEBIAN_FRONTEND=noninteractive apt-get update -qq && apt-get install -y --no-install-recommends$avail" || true
  fi
  for d in "/lib/firmware/rtw88" "/lib/firmware/rtw89" "/lib/firmware/rtl_nic" "/lib/firmware/iwlwifi"* "/lib/firmware/ath10k" "/lib/firmware/ath11k" "/lib/firmware/mediatek" "/lib/firmware/brcm" "/lib/firmware/dvb"* "/lib/firmware/v4l-"* "/lib/firmware/rockchip" "/lib/firmware/arm"; do
    for m in $d; do [[ -d "$m" ]] && { mkdir -p "${target_dir}/lib/firmware/${m#/lib/firmware/}"; cp -rn "$m/." "${target_dir}/lib/firmware/${m#/lib/firmware/}/" 2>/dev/null || true; }; done
  done
  for rel in "arm/mali/arch14.8/mali_csffw.bin" "rtl_nic/rtl8125a-3.fw" "rtl_nic/rtl8125b-2.fw" "rtl_nic/rtl8152-1.fw" "rtl_nic/rtl8157-1.fw" "rtl_nic/rtl8159-1.fw" "regulatory.db" "regulatory.db.p7s"; do
    local dst="${target_dir}/lib/firmware/${rel}" found="" ok=0
    mkdir -p "$(dirname "$dst")"
    [[ -s "$dst" ]] && continue
    for c in "/lib/firmware/${rel}" "/usr/lib/firmware/${rel}" "${cache_dir}/${rel}"; do [[ -s "$c" ]] && { found="$c"; break; }; done
    if [[ -n "$found" ]]; then cp -f "$found" "$dst"
    elif command -v curl >/dev/null 2>&1; then
      for u in "https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain/${rel}" "https://gitlab.com/kernel-firmware/linux-firmware/-/raw/main/${rel}"; do
        curl -fsSL --max-time 30 "${proxy_args[@]}" "$u" -o "$dst" && [[ -s "$dst" ]] && { cp -f "$dst" "${cache_dir}/${rel}" 2>/dev/null || true; ok=1; break; }
      done
      [[ "$ok" -eq 0 ]] && rm -f "$dst"
    fi
  done
  for kdir in "${target_dir}/lib/modules/"*; do
    [[ -d "$kdir" ]] || continue
    chroot "$target_dir" depmod -a "$(basename "$kdir")" 2>/dev/null || true
  done
}
# --- AUTO_FW_INJECT_END ---
'''

s = s.replace("run_step ", block + "\nrun_step ", 1) if "run_step " in s else block + "\n" + s
if "update-initramfs" in s and "sync_opi5plus_firmware\n  update-initramfs" not in s:
    s = s.replace("update-initramfs", "sync_opi5plus_firmware\n  update-initramfs", 1)

p.write_text(s, encoding="utf-8")
print("PATCHED_OK")
