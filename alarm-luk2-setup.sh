#!/usr/bin/env bash
  # alarm‑luk2‑setup.sh
  # Interactive LUKS2 + Btrfs installation for Asahi ALARM
  # ----------------------------------------------------
  # 1   Verify we are running as root
  # 2   Choose the target block device (e.g. /dev/mmcblk0)
  # 3   Wipe existing partitions (destructive!)
  # 4   Create EFI + root partitions (GPT)
  # 5   Set up LUKS2 on the root partition
  # 6   Build Btrfs subvolumes inside the LUKS container
  # 7   Mount everything and install the base system
  # 8   Write fstab, crypttab and boot entry
  # 9   Finish and reboot

  set -euo pipefail

  # ---------- Helper functions ----------
  msg()   { echo -e "\n=== $* ===\n"; }
  die()   { echo "ERROR: $*" >&2; exit 1; }

  # Prompt for a yes/no answer (defaults to no)
  ask_yes_no() {
      read -rp "$1 [y/N]: " ans
      [[ "$ans" =~ ^[Yy]$ ]]
  }

  # Prompt for a password twice and verify they match
  read_passphrase() {
      while true; do
          read -rsp "Enter LUKS passphrase: " p1; echo
          read -rsp "Retype LUKS passphrase: " p2; echo
          [[ "$p1" == "$p2" ]] && { echo "$p1"; return; }
          echo "Passphrases differ – try again."
      done
  }

  # ---------- 1   Root check ----------
  [[ "$(id -u)" -eq 0 ]] || die "Run this script as root (or with sudo)."

  # ---------- 2   Choose target device ----------
  msg "Detecting block devices"
  lsblk -d -o NAME,SIZE,MODEL | grep -v loop
  read -rp "Enter the full device path to encrypt (e.g. /dev/mmcblk0): " DEV
  [[ -b "$DEV" ]] || die "Device $DEV does not exist."

  # Double‑check that the device is **not** the current boot device
  if mount | grep -q "^$DEV"; then
      die "$DEV appears to be currently mounted – choose a different drive."
  fi

  msg "All data on $DEV will be ERASED."
  ask_yes_no "Are you absolutely sure you want to continue?" || die "Aborted by user."

  # ---------- 3   Wipe existing partition table ----------
  msg "Wiping existing GPT/MBR data on $DEV"
  sgdisk -Z "$DEV"

  # ---------- 4   Create EFI + root partitions ----------
  msg "Creating new GPT layout"
  sgdisk -a 2048 -o "$DEV"                               # new GPT, 2 MiB alignment
  sgdisk -n 1:2048:+512M -t 1:EF00 "$DEV"                # EFI (512 MiB)
  sgdisk -n 2:0:0        -t 2:8300 "$DEV"                # Linux root (rest)

  # Names for convenience
  EFI_PART="${DEV}p1"
  ROOT_PART="${DEV}p2"

  msg "Partitions created:"
  lsblk -o NAME,SIZE,TYPE,FSTYPE "$DEV"

  # ---------- 5   LUKS2 on the root partition ----------
  msg "Setting up LUKS2 on $ROOT_PART"
  PASSPHRASE=$(read_passphrase)
  # –– Use LUKS2 (default) and enable discard for SSD trim
  echo -n "$PASSPHRASE" | cryptsetup luksFormat "$ROOT_PART" -q -
  echo -n "$PASSPHRASE" | cryptsetup open "$ROOT_PART" cryptroot -q

  # ---------- 6   Btrfs subvolumes ----------
  msg "Creating Btrfs filesystem inside the LUKS container"
  mkfs.btrfs -f /dev/mapper/cryptroot

  msg "Creating Btrfs subvolumes (@, @home, @snapshots)"
  mount /dev/mapper/cryptroot /mnt
  btrfs subvolume create /mnt/@
  btrfs subvolume create /mnt/@home
  btrfs subvolume create /mnt/@snapshots
  umount /mnt

  # ---------- 7   Mount points for installation ----------
  msg "Mounting subvolumes for pacstrap"
  mount -o noatime,compress=zstd,subvol=@ /dev/mapper/cryptroot /mnt
  mkdir -p /mnt/home
  mount -o noatime,compress=zstd,subvol=@home /dev/mapper/cryptroot /mnt/home

  msg "Mounting EFI partition"
  mkdir -p /mnt/boot/efi
  mount "$EFI_PART" /mnt/boot/efi

  # ---------- 8   Install base ALARM system ----------
  msg "Installing base Arch/ALARM packages (may take a few minutes)"
  pacstrap /mnt base base-devel linux linux-firmware \
      btrfs-progs dhcpcd networkmanager efibootmgr nano vim

  msg "Generating fstab"
  genfstab -U /mnt >> /mnt/etc/fstab

  msg "Creating crypttab"
  cat > /mnt/etc/crypttab <<EOF
  cryptroot   ${ROOT_PART}   none   luks,discard
  EOF

  # ---------- 9   Chroot for further configuration ----------
  msg "Entering chroot to finish system setup"
  arch-chroot /mnt bash -c "$(cat <<'CHROOT_EOF'
  # Timezone – edit as needed
  ln -sf /usr/share/zoneinfo/UTC /etc/localtime
  hwclock --systohc

  # Locale
  echo "en_US.UTF-8 UTF-8" > /etc/locale.gen
  locale-gen
  echo "LANG=en_US.UTF-8" > /etc/locale.conf

  # Hostname (feel free to edit later)
  echo "alarm-host" > /etc/hostname

  # Root password (you can create a normal user afterwards)
  passwd

  # Enable dm-crypt early in the initramfs
  sed -i 's/^HOOKS=.*/HOOKS=(base udev autodetect modconf block encrypt filesystems
  keyboard fsck)/' /etc/mkinitcpio.conf
  mkinitcpio -P

  # Enable essential services
  systemctl enable NetworkManager
  systemctl enable dhcpcd
  systemctl enable systemd-boot.service
  CHROOT_EOF
  )"

  # ---------- 10   Install systemd‑boot entry ----------
  msg "Creating systemd‑boot entry"
  BOOTLOADER_DIR="/mnt/boot/loader/entries"
  mkdir -p "$BOOTLOADER_DIR"

  ROOT_UUID=$(blkid -s UUID -o value "$ROOT_PART")
  cat > "$BOOTLOADER_DIR/arch.conf" <<EOF
  title   Asahi ALARM (Encrypted)
  linux   /vmlinuz-linux
  initrd  /initramfs-linux.img
  options cryptdevice=UUID=$ROOT_UUID:cryptroot root=/dev/mapper/cryptroot rw quiet splash
  EOF

  bootctl --path=/mnt/boot/efi install

  # ---------- 11   Cleanup ----------
  msg "Unmounting everything"
  umount -R /mnt
  cryptsetup close cryptroot

  msg "Installation complete!"
  echo "When you reboot, you will see a systemd‑boot menu."
  echo "Select the entry above and type the LUKS passphrase you set earlier."
  echo "Enjoy your encrypted Asahi ALARM system."
