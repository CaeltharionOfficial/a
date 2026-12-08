#!/usr/bin/env bash
set -euo pipefail
sudo pacman -Syu --noconfirm
xdg-user-dirs-update

cd /tmp && rm -rf yay-bin
git clone https://aur.archlinux.org/yay-bin.git
cd yay-bin && makepkg -si --noconfirm

yay -S --noconfirm proton-ge-custom-bin || echo "Proton-GE skipped; install it later with ProtonUp-Qt"
echo "Done. Reboot once."
