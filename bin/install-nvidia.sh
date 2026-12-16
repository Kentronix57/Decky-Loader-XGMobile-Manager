#!/bin/bash
LOG_DIR=$1
DATA_DIR=$2
ROOT="${XGM_ROOT:-}"
#PRIMARY_USER=$(echo "$LOG_DIR" | cut -d/ -f3)
PRIMARY_USER=$(ps -o user= -C steam | head -n 1 | xargs)
echo "Checking NVIDIA driver status..."

# Check if the kernel module is actually loadable
if modinfo nvidia >/dev/null 2>&1; then
  VERSION=$(modinfo nvidia | grep "^version:" | awk '{print $2}')
  echo "ALREADY_INSTALLED NVIDIA Driver $VERSION is matched to the current kernel."
  exit 10
fi

if ! grep -qi "steamos" $ROOT/etc/os-release; then
    echo "ERROR: Unsupported OS detected. This driver installation script is built exclusively for SteamOS (Arch)."
    echo "If you are using Bazzite, please switch to the 'bazzite-nvidia-deck' image, which has the drivers natively built-in."
    exit 2
fi

# Exit immediately on error
set -e

echo "Drivers missing or mismatched. Starting repair..."

# --- CONFIGURATION ---
# 620.70.06: 610.43.02 doesn't build on SteamOS 3.9.5's kernel 7.2 (it calls strncpy, which 7.2
# removed). NV_VERSION covers nvidia-open-dkms and nvidia-utils, NVSETTINGS_VERSION covers
# lib32-nvidia-utils and nvidia-settings; all four must be the same driver version.
NV_VERSION="620.70.06-1"
NVSETTINGS_VERSION="620.70.06-1"
EGL_VERSION="1.0.2-1"
REPO_ROOT=$(readlink -f "$(dirname "$(readlink -f "$0")")/..")
BASE_URL="https://archive.archlinux.org/packages"

DKMS_URL="$BASE_URL/n/nvidia-open-dkms/nvidia-open-dkms-$NV_VERSION-x86_64.pkg.tar.zst"
UTILS_URL="$BASE_URL/n/nvidia-utils/nvidia-utils-$NV_VERSION-x86_64.pkg.tar.zst"
LIB32_URL="$BASE_URL/l/lib32-nvidia-utils/lib32-nvidia-utils-$NVSETTINGS_VERSION-x86_64.pkg.tar.zst"
WAYLAND2_URL="$BASE_URL/e/egl-wayland2/egl-wayland2-$EGL_VERSION-x86_64.pkg.tar.zst"
SETTINGS_URL="$BASE_URL/n/nvidia-settings/nvidia-settings-$NVSETTINGS_VERSION-x86_64.pkg.tar.zst"

mkdir -p "$DATA_DIR/configs"

# Detect Kernel Info
KVER_FULL=$(uname -r)
KVER_SHORT=$(echo $KVER_FULL | cut -d'.' -f1,2 | tr -d '.')
HEADER_PKG="linux-neptune-${KVER_SHORT}-headers"

ROOT_TARGETS=("/usr/lib/nvidia" "/usr/lib32/nvidia" "/usr/src" "/usr/lib/firmware/nvidia" "/usr/share/nvidia")
VAR_TARGETS=("/var/lib/dkms" "/var/cache/pacman/pkg")
ALL_TARGETS=("${ROOT_TARGETS[@]}" "${VAR_TARGETS[@]}")

# These are STRICTLY temporary catch-basins for the compiler bloat
BIND_TARGETS=("/usr/include" "/usr/lib/gcc" "/var/tmp")

# --- PRE-FLIGHT KERNEL CHECK ---
echo "Verifying Arch repository kernel headers..."
pacman -Sy >/dev/null 2>&1 || true
KVER_BASE=$(echo "$KVER_FULL" | cut -d'-' -f1)

#REPO_RAW=$(pacman -Ss "$HEADER_PKG" | grep "^jupiter-main" | head -n 1)
#REPO_VER=$(echo "$REPO_RAW" | awk '{print $2}')
#REPO_BASE=$(echo "$REPO_VER" | cut -d'.' -f1,2,3)

#if [ "$KVER_BASE" != "$REPO_BASE" ]; then
#  echo "ERROR: Kernel mismatch detected!"
#  echo "Active Kernel: $KVER_FULL"
#  echo "Repository Headers: $REPO_VER"
#  echo "Valve has updated the kernel headers in their repository."
#  echo "Please go to SteamOS Settings -> System -> Apply Updates and reboot before installing."
#  exit 1
#fi

REPO_VER=$(pacman -Si "$HEADER_PKG" 2>/dev/null | awk '/^Version/ {print $3}')

if [ -z "$REPO_VER" ]; then
  echo "ERROR: Could not locate headers for $HEADER_PKG in any active repository."
  echo "Please go to SteamOS Settings -> System -> Apply Updates and reboot before installing."
  exit 3
fi

# Compare package versions, not a version rebuilt from `uname -r`. uname's layout changes between
# kernels: 6.11.11-valve12-1-neptune-611 is package 6.11.11.valve12-1, but 7.2.15-valve1-nofrl-1-
# neptune-72 is package 7.2.15.valve1nofrl-1. The package that owns the running kernel's modules
# directory has the running kernel's exact version. If the kernel was updated without a reboot,
# that directory is gone and no package owns it. pkgrel is dropped on both sides (headers and
# kernel are built together, so the pkgver alone identifies the build).
REPO_EXACT="${REPO_VER%-*}"
KVER_PKG_VER=$(LC_ALL=C pacman -Qo "$ROOT/usr/lib/modules/$KVER_FULL" 2>/dev/null | awk '/ is owned by /{print $NF; exit}')
KVER_EXACT="${KVER_PKG_VER%-*}"

if [ -z "$KVER_EXACT" ]; then
  echo "ERROR: No installed kernel package owns the running kernel ($KVER_FULL)."
  echo "The kernel was probably updated without a reboot."
  echo "Please go to SteamOS Settings -> System -> Apply Updates and reboot."
  exit 4
fi
if [ "$KVER_EXACT" != "$REPO_EXACT" ]; then
  echo "ERROR: Kernel revision mismatch detected!"
  echo "Active Kernel: $KVER_EXACT ($KVER_FULL)"
  echo "Repository Headers: $REPO_EXACT"
  echo "Valve has updated the kernel headers in their pacman repository."
  echo "DKMS requires an exact byte-for-byte match to compile the NVIDIA drivers."
  echo "Please go to SteamOS Settings -> System -> Apply Updates and reboot."
  exit 4
fi

HEADER_PKG="${HEADER_PKG}=${REPO_VER}"
echo "Kernel check passed: $KVER_EXACT"

echo "--- STARTING NVIDIA eGPU UPDATER/INSTALLER (Target: $NV_VERSION) ---"

# Exit codes after this point: 5 and 6 (space), 11 (the module didn't build) are set on purpose
# and recorded in EXPLICIT_EXIT. Anything else (pacman, curl, a signal, or a command that happens
# to return 10, which means "already installed" to the plugin) is reported as 1, "rolled back".
EXPLICIT_EXIT=""
installer_exit_code() {
  if [ "$1" -ne 0 ] && [ "$1" != "$2" ]; then
    echo 1
  else
    echo "$1"
  fi
}

# UNLOCK SYSTEM
echo "[1/9] Unlocking SteamOS file system and setting a trap to re-enable on exit..."
steamos-readonly disable || echo "Already unlocked."

cleanup_on_exit() {
  EXIT_CODE=$?
  # Run the whole rollback even if one step of it fails.
  set +e

  # ALWAYS UNMOUNT FIRST (Critical to protect /home data during a crash)
  echo "Ensuring all target mounts are detached..."
  for T in "${ALL_TARGETS[@]}" "${BIND_TARGETS[@]}"; do
    umount -l "$T" 2>/dev/null || true
  done

  # ONLY restore native environment if the script FAILED
  if [ $EXIT_CODE -ne 0 ]; then
    echo "INSTALL FAILED (Code: $EXIT_CODE). Rolling back to prevent boot hang..."
        
    yes | pacman -Scc 2>/dev/null || true
    rm -rf $DATA_DIR/system/var/cache/pacman/pkg/* 2>/dev/null

    # PRESERVE LOGS FIRST
    if [ -d "$DATA_DIR/system/var/lib/dkms" ]; then
      echo "Saving failed compiler logs to $LOG_DIR/dkms/..."
      mkdir -p "$LOG_DIR/dkms/"
      mv $DATA_DIR/system/var/lib/dkms/nvidia* "$LOG_DIR/dkms/" 2>/dev/null || true
    fi

    # DYNAMIC SMART RESTORE
    for T in "${ALL_TARGETS[@]}"; do
      
      # SAFEGUARD: ONLY execute the restore if the target is currently a symlink
      if [ -L "$T" ]; then
        echo "Reverting symlink for $T..."
        rm -f "$T"          # Safely remove the symlink pointer
        mkdir -p "$T"       # Recreate the empty native directory
        
        # If we have backup data, copy it back to root
        if [ -d "$DATA_DIR/system$T" ]; then
          # Sweep out half-installed NVIDIA junk so we only restore pure SteamOS files
          rm -rf "$DATA_DIR/system$T/nvidia*" 2>/dev/null || true
          cp -a "$DATA_DIR/system$T/." "$T/" 2>/dev/null
        fi
        
      elif [ -d "$T" ]; then
        # SAFEGUARD: The target is a real directory, NOT a symlink. 
        echo "Target $T is already native. Skipping to prevent data loss."
        
      else
        # EDGE CASE: The target is completely missing. Restore it from backup.
        echo "Target $T is missing! Attempting emergency restore..."
        mkdir -p "$T"
        if [ -d "$DATA_DIR/system$T" ]; then
          cp -a "$DATA_DIR/system$T/." "$T/" 2>/dev/null
        fi
      fi
      
    done
  fi

  echo "Restoring Steam recovery image..."
  if [ -f $DATA_DIR/recovery/bootstraplinux_ubuntu12_32.tar.xz ]; then
    mv $DATA_DIR/recovery/bootstraplinux_ubuntu12_32.tar.xz /usr/lib/steam/ 2>/dev/null || true
  fi

  echo "Purging temporary build tools to recover 390 MiB of Rootfs space..."
  yes | pacman -Rdd base-devel gcc make autoconf automake bison flex m4 patch pkgconf 2>/dev/null || true
  
  steamos-readonly enable

  FINAL_CODE=$(installer_exit_code "$EXIT_CODE" "$EXPLICIT_EXIT")
  if [ "$FINAL_CODE" != "$EXIT_CODE" ]; then
    echo "A step failed with exit code $EXIT_CODE; reporting it as 1 (install failed and rolled back)."
  fi
  exit "$FINAL_CODE"
}
trap cleanup_on_exit EXIT
# A signal exits through the EXIT trap, so it rolls back once and reports 1.
trap 'exit 130' INT
trap 'exit 143' TERM

# PRE-FLIGHT CHECKS
echo "[2/9] Verifying system health..."

echo "Deploying Universal Bind Mounts and preserving existing system files..."
for T in "${ALL_TARGETS[@]}" "${BIND_TARGETS[@]}"; do
  mkdir -p "$DATA_DIR/system$T"
    
  if [ -d "$T" ] && [ ! -L "$T" ]; then
    cp -a "$T/." "$DATA_DIR/system$T/" 2>/dev/null || true
  fi
    
  mkdir -p "$T" 2>/dev/null || true
  [ -L "$T" ] && rm -f "$T"
    
  mount --bind "$DATA_DIR/system$T" "$T"
done

echo "Purging SteamOS update cache to free root space..."
rm -rf /var/lib/steamos-atomupd/*
rm -rf /var/cache/pacman/pkg/*

echo "Relocating Steam recovery boot image..."
mkdir -p $DATA_DIR/recovery
[ -f /usr/lib/steam/bootstraplinux_ubuntu12_32.tar.xz ] && mv /usr/lib/steam/bootstraplinux_ubuntu12_32.tar.xz $DATA_DIR/recovery/

# Get available space on root in Kilobytes
ROOT_FREE_KIB=$(df / --output=avail | tail -1 | tr -dc '0-9')
HOME_FREE_KIB=$(df /home --output=avail | tail -1 | tr -dc '0-9')
MIN_HOME_KIB=4194304 #4GB

MIN_ROOT_KIB=512000 # 500 MiB #614400 # 600 MiB
if [ "$ROOT_FREE_KIB" -lt "$MIN_ROOT_KIB" ]; then
  echo "ERROR: Rootfs (/) is too full. You have $(($ROOT_FREE_KIB / 1024)) MiB, but require at least 500 MiB."
  EXPLICIT_EXIT=5; exit 5
fi
if [ "$HOME_FREE_KIB" -lt "$MIN_HOME_KIB" ]; then
  echo "ERROR: Not enough space on /home partition."
  echo "You have $(($HOME_FREE_KIB / 1024)) MiB, but this install requires 4096 MiB."
  EXPLICIT_EXIT=6; exit 6
fi

echo "Initial space check: $(($HOME_FREE_KIB / 1024)) MiB available on /home."
echo "Initial space check: $(($ROOT_FREE_KIB / 1024)) MiB available on /."

# INSTALL SYSTEM TOOLS & HEADERS
echo "[3/9] Signing pacman-keys and syncing system dependencies (Headers: $HEADER_PKG)..."
pacman-key --init
pacman-key --populate archlinux holo
yes | pacman -Sy --needed --overwrite "/usr/src,/usr/src/*,/var/lib/dkms,/var/lib/dkms/*" "$HEADER_PKG" base-devel dkms curl pahole

# ACQUIRE SOURCES
echo "[4/9] Downloading packages..."
PKGS_TO_INSTALL=()
TEMP_DIR=$(mktemp -d)

# Function to download if not in repo
fetch_pkg() {
  local name=$1
  local url=$2
  local dest="$TEMP_DIR/$name.pkg.tar.zst"
  echo "Downloading $name..."
  curl -L --fail "$url" -o "$dest"
  PKGS_TO_INSTALL+=("$dest")
}

# Main Driver components
fetch_pkg "lib32-utils" "$LIB32_URL"
fetch_pkg "dkms" "$DKMS_URL"
fetch_pkg "utils" "$UTILS_URL"
fetch_pkg "wayland" "$WAYLAND2_URL"
fetch_pkg "settings" "$SETTINGS_URL"

# ATOMIC INSTALL
echo "[5/9] Running atomic installation..."

# Temporarily disable the pessimistic check
sed -i 's/^CheckSpace/#CheckSpace/' /etc/pacman.conf
yes | pacman -U \
  --overwrite "/usr/lib/nvidia*,/usr/lib32/nvidia*,/usr/share/nvidia*,/usr/include/nvidia*,/usr/lib/firmware/nvidia*,/usr/src/*,/var/lib/dkms*,/var/cache/pacman/pkg*" \
  "${PKGS_TO_INSTALL[@]}"
sed -i 's/#CheckSpace/CheckSpace/' /etc/pacman.conf

# KERNEL PATCHING (Conditional)
if [[ $(echo -e "${NV_VERSION%-*}\n580.00" | sort -V | head -n1) == "${NV_VERSION%-*}" ]]; then
  echo "[6/9] Applying legacy kernel patch..."
  SOURCE_DIR="/usr/src/nvidia-${NV_VERSION%-*}"
  PATCH_FILE="$REPO_ROOT/assets/patches/egpu-kernel-fix.patch"
  if [ -d "$SOURCE_DIR" ] && [ -f "$PATCH_FILE" ]; then
    if ! grep -q "vmf_insert_pfn" "$SOURCE_DIR/kernel-open/nvidia-drm/nvidia-drm-gem-user-memory.c"; then
      patch -p1 -d "$SOURCE_DIR" < "$PATCH_FILE"
      echo "Patch applied successfully."
    else
      echo "Source already patched. Skipping."
    fi
  else
    echo "ERROR: NVIDIA source not found at $SOURCE_DIR or patch missing."
  fi
else
  echo "[6/9] Skipping patch: $NV_VERSION is modern-kernel ready."
fi

# REBUILD DRIVER
echo "[7/9] Building DKMS modules for $KVER_FULL (This will take a moment)..."

dkms remove nvidia/"${NV_VERSION%-*}" --all >/dev/null 2>&1 || true
if ! dkms install nvidia/"${NV_VERSION%-*}"; then
  echo "ERROR: The NVIDIA ${NV_VERSION%-*} kernel module didn't build for kernel $KVER_FULL."
  echo "SteamOS may have moved to a kernel this driver version doesn't support yet."
  echo "The compiler log (make.log) is saved to $LOG_DIR/dkms/."
  EXPLICIT_EXIT=11; exit 11
fi

# INJECT CONFIGURATIONS
echo "[8/9] Applying modprobe and environment configs..."
safe_append() {
  local file=$1
  local line=$2
  grep -qF "$line" "$file" || echo "$line" | tee -a "$file"
}

mkdir -p /etc/modprobe.d
safe_append "/etc/modprobe.d/nvidia.conf" "options nvidia NVreg_RegistryDwords=\"PowerMizerEnable=0x1; PerfStrategy=0x1; PowerMizerDefaultAC=0x1\""
safe_append "/etc/modprobe.d/nvidia.conf" "options nvidia NVreg_PreserveVideoMemoryAllocations=1"
safe_append "/etc/modprobe.d/nvidia.conf" "options nvidia NVreg_TemporaryFilePath=/var/tmp"

echo "Rebuilding initramfs..."
mkinitcpio -P || true

# SETUP SERVICES & SYMLINKS
echo "[9/9] Restoring services and terminal commands..."
ln -sf "$REPO_ROOT/bin/egpu-enable" /usr/local/bin/egpu-enable
ln -sf "$REPO_ROOT/bin/egpu-eject" /usr/local/bin/egpu-eject
chmod +x "$REPO_ROOT/bin/egpu-enable"
chmod +x "$REPO_ROOT/bin/egpu-eject"
install -m 644 "$REPO_ROOT/assets/services/"*.service /etc/systemd/system/ 2>/dev/null || true
systemctl daemon-reload
systemctl enable nvidia-persistenced nvidia-powerd nvidia-suspend.service nvidia-hibernate.service nvidia-resume.service|| true
systemctl daemon-reload

# DE-FANG & CLEANUP 
echo "[10/10] Securing the installation..."

echo "De-fanging NVIDIA configs to protect AMD Handheld Mode..."
mkdir -p $DATA_DIR/configs_backup
mv /usr/share/glvnd/egl_vendor.d/*nvidia* $DATA_DIR/configs_backup/ 2>/dev/null || true
mv /usr/share/vulkan/implicit_layer.d/*nvidia* $DATA_DIR/configs_backup/ 2>/dev/null || true
mv /usr/share/vulkan/explicit_layer.d/*nvidia* $DATA_DIR/configs_backup/ 2>/dev/null || true
mv /usr/share/vulkan/icd.d/*nvidia* $DATA_DIR/configs_backup/ 2>/dev/null || true
mv /usr/share/X11/xorg.conf.d/10-nvidia* $DATA_DIR/configs_backup/ 2>/dev/null || true
mv /etc/X11/xorg.conf.d/*nvidia* $DATA_DIR/configs_backup/ 2>/dev/null || true

echo "Purging temporary build tools..."
yes | pacman -Rdd base-devel gcc make autoconf automake bison flex m4 patch pkgconf 2>/dev/null || true
yes | pacman -Scc 2>/dev/null || true

echo "Converting Bind Mounts to Permanent Symlinks..."
# Unmount everything FIRST
for T in "${ALL_TARGETS[@]}" "${BIND_TARGETS[@]}"; do
  umount -l "$T" 2>/dev/null || true
done

# Lock ONLY the permanent targets to /home
for T in "${ALL_TARGETS[@]}"; do
  rm -rf "$T" 2>/dev/null # Delete the empty mount point
  ln -sf "$DATA_DIR/system$T" "$T"
done

echo "Re-locking SteamOS file system..."

# FINALIZING
echo "Repair/Install complete."
echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
echo "--- PLEASE REBOOT TO ACTIVATE NVIDIA DRIVER $NV_VERSION ---"
echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
