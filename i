#!/usr/bin/env bash
# Arch Linux gaming install - run as root from the Arch live ISO
set -euo pipefail
trap 'echo; echo "ERROR on line $LINENO - install stopped. Send me this screen."' ERR
trap 'rm -f /mnt/root/vars.sh /mnt/root/chroot.sh' EXIT

[[ $EUID -eq 0 ]] || { echo "Run as root"; exit 1; }
ping -c1 -W3 archlinux.org >/dev/null || { echo "No internet. Check the Ethernet cable."; exit 1; }

if [[ -d /sys/firmware/efi/efivars ]]; then BOOT=uefi; else BOOT=bios; fi
echo "Boot mode: $BOOT"

echo
lsblk -dpno NAME,SIZE,MODEL,TRAN | grep -v -E '^/dev/(loop|sr)' || true
echo
read -rp "Disk to ERASE (example /dev/sda): " DISK
[[ -b $DISK ]] || { echo "Not a disk"; exit 1; }
MP=$(lsblk -no MOUNTPOINTS "$DISK" 2>/dev/null || true)
[[ $MP != *archiso* ]] || { echo "That is the installer USB!"; exit 1; }
read -rp "Type ERASE to wipe $DISK completely: " OK
[[ $OK == ERASE ]] || { echo "Cancelled"; exit 1; }

read -rp "Username (lowercase): " USERNAME
[[ $USERNAME =~ ^[a-z_][a-z0-9_-]*$ ]] || { echo "Bad username"; exit 1; }
read -rp "Hostname [archbox]: " HOST; HOST=${HOST:-archbox}
read -rsp "Password (used for you and root): " PASS; echo
read -rsp "Repeat password: " PASS2; echo
[[ $PASS == "$PASS2" && -n $PASS ]] || { echo "Passwords differ or empty"; exit 1; }
read -rp "Disable CPU security mitigations for a little extra speed? [y/N]: " MIT
TZ=Asia/Manila

timedatectl set-ntp true || true
sed -i 's/^#\?ParallelDownloads.*/ParallelDownloads = 10/' /etc/pacman.conf
reflector --country SG,JP,TW,HK --protocol https --latest 20 --sort rate \
  --save /etc/pacman.d/mirrorlist || echo "reflector failed, using default mirrors"

# ---------- partition ----------
umount -R /mnt 2>/dev/null || true
swapoff -a || true
wipefs -af "$DISK"
sgdisk --zap-all "$DISK"
if [[ $BOOT == uefi ]]; then
  sgdisk -n1:0:+1G -t1:ef00 -c1:EFI "$DISK"
  sgdisk -n2:0:0   -t2:8300 -c2:root "$DISK"
else
  sgdisk -n1:0:+1M -t1:ef02 -c1:BIOSBOOT "$DISK"
  sgdisk -n2:0:0   -t2:8300 -c2:root "$DISK"
  sgdisk -A 2:set:2 "$DISK"
fi
partprobe "$DISK"; udevadm settle; sleep 2
if [[ $DISK == *[0-9] ]]; then P=p; else P=""; fi
EFI="${DISK}${P}1"; ROOT="${DISK}${P}2"

# ---------- format + mount ----------
mkfs.ext4 -F -m 1 -L arch "$ROOT"
mount -o noatime "$ROOT" /mnt
if [[ $BOOT == uefi ]]; then
  mkfs.fat -F32 -n EFI "$EFI"
  mount --mkdir -o umask=0077 "$EFI" /mnt/boot
fi

# ---------- base system ----------
PKGS=(base linux-zen linux-lts linux-firmware amd-ucode lz4 nano sudo git base-devel networkmanager)
if [[ $BOOT == bios ]]; then PKGS+=(grub); fi
pacstrap -K /mnt "${PKGS[@]}"
genfstab -U /mnt > /mnt/etc/fstab

ROOT_UUID=$(blkid -s UUID -o value "$ROOT")
printf 'USERNAME=%q\nHOST=%q\nPASS=%q\nTZ=%q\nBOOT=%q\nDISK=%q\nROOT_UUID=%q\nMIT=%q\n' \
  "$USERNAME" "$HOST" "$PASS" "$TZ" "$BOOT" "$DISK" "$ROOT_UUID" "$MIT" > /mnt/root/vars.sh
chmod 600 /mnt/root/vars.sh

# ---------- everything inside the new system ----------
cat > /mnt/root/chroot.sh <<'CHROOT_EOF'
#!/usr/bin/env bash
set -euo pipefail
source /root/vars.sh

ln -sf "/usr/share/zoneinfo/$TZ" /etc/localtime
hwclock --systohc || true
sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen
echo 'LANG=en_US.UTF-8' > /etc/locale.conf
echo "$HOST" > /etc/hostname

# pacman + makepkg
sed -i 's/^#Color/Color/; s/^#\?ParallelDownloads.*/ParallelDownloads = 10/' /etc/pacman.conf
sed -i '/^#\[multilib\]/,/^#Include/ s/^#//' /etc/pacman.conf
sed -i 's/^#\?MAKEFLAGS=.*/MAKEFLAGS="-j2"/' /etc/makepkg.conf
pacman -Syu --noconfirm

# lean desktop, audio, graphics
pacman -S --needed --noconfirm \
  xorg-server xf86-input-libinput xfce4 xfce4-pulseaudio-plugin xfce4-screenshooter \
  xfce4-taskmanager thunar-archive-plugin file-roller gvfs \
  lightdm lightdm-gtk-greeter \
  pipewire pipewire-alsa pipewire-pulse wireplumber pavucontrol \
  mesa vulkan-radeon lib32-mesa lib32-vulkan-radeon vulkan-tools mesa-utils \
  bluez bluez-utils blueman network-manager-applet \
  cpupower zram-generator reflector pacman-contrib \
  firefox xdg-user-dirs ttf-dejavu ttf-liberation noto-fonts-emoji

# gaming (non-fatal so the install always finishes)
pacman -S --needed --noconfirm steam gamemode lib32-gamemode mangohud lib32-mangohud \
  || echo "WARNING: gaming packages failed; after boot run: sudo pacman -S steam gamemode lib32-gamemode mangohud lib32-mangohud"

# users
useradd -m -G wheel,audio,video,input -s /bin/bash "$USERNAME"
if getent group gamemode >/dev/null; then usermod -aG gamemode "$USERNAME"; fi
echo "$USERNAME:$PASS" | chpasswd
echo "root:$PASS" | chpasswd
echo '%wheel ALL=(ALL:ALL) ALL' > /etc/sudoers.d/10-wheel
chmod 440 /etc/sudoers.d/10-wheel

# lightdm greeter
sed -i 's/^#greeter-session=.*/greeter-session=lightdm-gtk-greeter/' /etc/lightdm/lightdm.conf

# initramfs: amdgpu loaded early, lz4, no fallback images (LTS kernel is the fallback)
mkdir -p /etc/mkinitcpio.conf.d
cat > /etc/mkinitcpio.conf.d/10-gaming.conf <<'EOF'
MODULES=(amdgpu)
COMPRESSION="lz4"
EOF
for f in /etc/mkinitcpio.d/linux-zen.preset /etc/mkinitcpio.d/linux-lts.preset; do
  sed -i "s/^PRESETS=.*/PRESETS=('default')/" "$f"
done
rm -f /boot/initramfs-*-fallback.img
mkinitcpio -P

# memory + disk behaviour
cat > /etc/systemd/zram-generator.conf <<'EOF'
[zram0]
zram-size = ram / 2
compression-algorithm = zstd
EOF
cat > /etc/sysctl.d/99-gaming.conf <<'EOF'
vm.swappiness = 100
vm.page-cluster = 0
vm.vfs_cache_pressure = 50
vm.dirty_bytes = 268435456
vm.dirty_background_bytes = 67108864
vm.max_map_count = 2147483642
EOF
cat > /etc/udev/rules.d/60-ioscheduler.rules <<'EOF'
ACTION=="add|change", KERNEL=="sd[a-z]", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="none"
EOF
echo 'MESA_SHADER_CACHE_MAX_SIZE=4G' >> /etc/environment
sed -i "s/^#\?governor=.*/governor='performance'/" /etc/default/cpupower

# mirrors refresh automatically
cat > /etc/xdg/reflector/reflector.conf <<'EOF'
--save /etc/pacman.d/mirrorlist
--protocol https
--country SG,JP,TW,HK
--latest 10
--sort rate
EOF

# GameMode: compositor off while a game runs, on again after
install -d -o "$USERNAME" -g "$USERNAME" "/home/$USERNAME/.config"
cat > "/home/$USERNAME/.config/gamemode.ini" <<'EOF'
[custom]
start=xfconf-query -c xfwm4 -p /general/use_compositing -s false
end=xfconf-query -c xfwm4 -p /general/use_compositing -s true
EOF
chown "$USERNAME:$USERNAME" "/home/$USERNAME/.config/gamemode.ini"

# kernel command line
GCMD="quiet loglevel=3 nowatchdog amdgpu.cik_support=1 radeon.cik_support=0"
if [[ $MIT == [yY]* ]]; then GCMD+=" mitigations=off"; fi

if [[ $BOOT == uefi ]]; then
  bootctl install
  cat > /boot/loader/loader.conf <<EOF
default arch-zen.conf
timeout 2
console-mode max
editor no
EOF
  cat > /boot/loader/entries/arch-zen.conf <<EOF
title   Arch Linux (zen)
linux   /vmlinuz-linux-zen
initrd  /amd-ucode.img
initrd  /initramfs-linux-zen.img
options root=UUID=$ROOT_UUID rw $GCMD
EOF
  cat > /boot/loader/entries/arch-lts.conf <<EOF
title   Arch Linux (LTS backup kernel)
linux   /vmlinuz-linux-lts
initrd  /amd-ucode.img
initrd  /initramfs-linux-lts.img
options root=UUID=$ROOT_UUID rw $GCMD
EOF
  systemctl enable systemd-boot-update.service
else
  grub-install --target=i386-pc "$DISK"
  sed -i "s|^GRUB_CMDLINE_LINUX_DEFAULT=.*|GRUB_CMDLINE_LINUX_DEFAULT=\"$GCMD\"|; s|^GRUB_TIMEOUT=.*|GRUB_TIMEOUT=2|" /etc/default/grub
  grub-mkconfig -o /boot/grub/grub.cfg
fi

systemctl enable NetworkManager lightdm bluetooth cpupower fstrim.timer \
  reflector.timer paccache.timer systemd-timesyncd
systemctl disable NetworkManager-wait-online.service || true
CHROOT_EOF

chmod +x /mnt/root/chroot.sh
arch-chroot /mnt /root/chroot.sh
rm -f /mnt/root/vars.sh /mnt/root/chroot.sh

umount -R /mnt
echo
echo "DONE. Remove the USB, then type: reboot"
