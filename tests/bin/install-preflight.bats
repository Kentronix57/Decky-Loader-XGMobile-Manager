#!/usr/bin/env bats
# Pre-flight checks of bin/install-nvidia.sh and bin/uninstall.sh: everything before they unlock
# the filesystem. steamos-readonly runs in fatal mode here, so a test that wrongly gets past the
# pre-flight is killed before the installer does anything else.

setup_file() {
  load helpers/sandbox
  xgm_setup_file
}

setup() {
  load helpers/sandbox
  make_root
  touch "$SHIM_STATE/steamos_readonly_fatal"
  echo "6.11.11-valve12-1-neptune-611-gb3afa9aa9ae7" > "$SHIM_STATE/uname"
}

teardown() {
  # Tests that expect the pre-flight to pass create expect_unlock; the fatal shim still stops them.
  [ -e "$SHIM_STATE/expect_unlock" ] || refute_called "steamos-readonly"
}

# steamos_kernel <uname -r> <package version>: the running kernel, owned by linux-neptune-<NN> at
# that version.
steamos_kernel() {
  local short
  short=$(echo "$1" | cut -d'.' -f1,2 | tr -d '.')
  echo "$1" > "$SHIM_STATE/uname"
  pacman_owner "$1" "linux-neptune-$short" "$2"
}

@test "install: driver already loadable, exit 10" {
  nvidia_driver installed
  run_script install-nvidia.sh "$LOG_DIR" "$DATA_DIR"
  assert_failure 10
  assert_output --partial "ALREADY_INSTALLED NVIDIA Driver 610.43.02"
  refute_called "pacman"
}

@test "install: not SteamOS, exit 2" {
  local os
  for os in cachyos bazzite bazzite-nvidia; do
    set_os "$os"
    run_script install-nvidia.sh "$LOG_DIR" "$DATA_DIR"
    assert_failure 2
  done
}

MIRROR="https://steamdeck-packages.steamos.cloud/archlinux-mirror/jupiter-3.9/os/x86_64"

@test "install: headers for the running kernel missing from the mirror, exit 3" {
  steamos_kernel 6.11.11-valve12-1-neptune-611-gb3afa9aa9ae7 6.11.11.valve12-1
  echo "$MIRROR/linux-neptune-611-headers-6.11.11.valve12-1-x86_64.pkg.tar.zst" > "$SHIM_STATE/curl_missing"
  run_script install-nvidia.sh "$LOG_DIR" "$DATA_DIR"
  assert_failure 3
  assert_output --partial "Could not find linux-neptune-611-headers 6.11.11.valve12-1 on the SteamOS package mirror."
}

@test "install: no jupiter repo in pacman.conf, exit 3" {
  steamos_kernel 6.11.11-valve12-1-neptune-611-gb3afa9aa9ae7 6.11.11.valve12-1
  touch "$SHIM_STATE/pacman_conf_norepo"
  run_script install-nvidia.sh "$LOG_DIR" "$DATA_DIR"
  assert_failure 3
  assert_output --partial "Repository: none (no server)"
  refute_called "curl"
}

@test "install: kernel updated without a reboot (no package owns the running kernel), exit 4" {
  run_script install-nvidia.sh "$LOG_DIR" "$DATA_DIR"
  assert_failure 4
  assert_output --partial "No installed kernel package owns the running kernel (6.11.11-valve12-1-neptune-611-gb3afa9aa9ae7)"
  assert_output --partial "Please reboot"
  assert_called "pacman -Qo $ROOT/usr/lib/modules/6.11.11-valve12-1-neptune-611-gb3afa9aa9ae7"
  refute_called "curl"
}

@test "install: kernel check passes on the old uname layout (6.11.11-valve12-1)" {
  touch "$SHIM_STATE/expect_unlock"
  steamos_kernel 6.11.11-valve12-1-neptune-611-gb3afa9aa9ae7 6.11.11.valve12-1
  run_script install-nvidia.sh "$LOG_DIR" "$DATA_DIR"
  assert_output --partial "Kernel check passed: headers 6.11.11.valve12-1 found on the mirror."
  refute_output --partial "ERROR"
  assert_called "curl -fsIL --retry 2 -o /dev/null $MIRROR/linux-neptune-611-headers-6.11.11.valve12-1-x86_64.pkg.tar.zst"
  assert_called "steamos-readonly disable"
}

# SteamOS 3.9.8 (BUILD_ID 20261208.2): uname has an extra "-nofrl" field that the package version
# folds into "valve1nofrl", and jupiter-3.9 already lists newer headers (valve1nofrl2) than the
# running kernel. The old pre-flight parsed uname to 7.2.15.valve1 (false mismatch), and the old
# step 3 asked pacman -S for headers the database no longer listed. The exact headers are still on
# the mirror, so the pre-flight must look for them there, by the running kernel's package version.
@test "install: SteamOS 3.9.8 kernel (7.2.15-valve1-nofrl-1) uses its exact headers from the mirror" {
  touch "$SHIM_STATE/expect_unlock"
  steamos_kernel 7.2.15-valve1-nofrl-1-neptune-72-g904927b2f2ed 7.2.15.valve1nofrl-1
  echo "7.2.15.valve1nofrl2-1" > "$SHIM_STATE/pacman_version"
  run_script install-nvidia.sh "$LOG_DIR" "$DATA_DIR"
  assert_output --partial "Running kernel: 7.2.15-valve1-nofrl-1-neptune-72-g904927b2f2ed (package 7.2.15.valve1nofrl-1)"
  assert_output --partial "Kernel check passed: headers 7.2.15.valve1nofrl-1 found on the mirror."
  assert_called "curl -fsIL --retry 2 -o /dev/null $MIRROR/linux-neptune-72-headers-7.2.15.valve1nofrl-1-x86_64.pkg.tar.zst"
  # The sync database is stale before the unlock; the pre-flight must not depend on it.
  refute_called "pacman -Sy"
  refute_called "pacman -Si"
  assert_called "steamos-readonly disable"
}

# Step 3 installs the headers by URL (pacman checks the .sig) and no longer asks -S for them.
@test "install: step 3 installs the exact headers by URL, not from the sync database" {
  run grep -nE 'pacman -Sy .*HEADER_PKG' "$XGM_REPO/bin/install-nvidia.sh"
  assert_failure
  run grep -c 'pacman -U --needed .*"\$HEADER_URL"' "$XGM_REPO/bin/install-nvidia.sh"
  assert_output 1
}

@test "uninstall: bazzite, exit 1" {
  set_os bazzite-nvidia
  run_script uninstall.sh "$LOG_DIR" "$DATA_DIR"
  assert_failure 1
  assert_output --partial "BazziteOS detected"
}

@test "uninstall: cachyos, exit 1" {
  set_os cachyos
  run_script uninstall.sh "$LOG_DIR" "$DATA_DIR"
  assert_failure 1
  assert_output --partial "CachyOS detected"
  assert_output --partial "Remove them with pacman"
  refute_output --partial "supergfxctl"
}

# installer_exit_code is the EXIT trap's mapping: only the installer's own exits after the unlock
# (EXPLICIT_EXIT) keep their code; anything else becomes 1. Only that pure function is loaded
# here, so nothing after the unlock runs.
load_installer_exit_code() {
  eval "$(sed -n '/^installer_exit_code() {$/,/^}$/p' "$XGM_REPO/bin/install-nvidia.sh")"
  declare -F installer_exit_code >/dev/null
}

@test "install: the rollback keeps only explicit exit codes, everything else is 1" {
  load_installer_exit_code
  assert_equal "$(installer_exit_code 0 "")" 0
  assert_equal "$(installer_exit_code 5 5)" 5
  assert_equal "$(installer_exit_code 6 6)" 6
  assert_equal "$(installer_exit_code 11 11)" 11
  # dkms returns 10 when a build fails; 10 is "already installed" to the plugin.
  assert_equal "$(installer_exit_code 10 "")" 1
  assert_equal "$(installer_exit_code 1 "")" 1
  assert_equal "$(installer_exit_code 22 "")" 1
  assert_equal "$(installer_exit_code 143 "")" 1
  assert_equal "$(installer_exit_code 6 5)" 1
}
