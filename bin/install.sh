#!/bin/bash

# Define variables
PLUGIN_NAME="xgmobile-manager"
RELEASE_URL="https://github.com/Kentronix57/Decky-Loader-XGMobile-Manager/releases/latest/download/xgmobile-manager.zip"
PLUGIN_DIR="$HOME/homebrew/plugins"

echo "Installing XG Mobile Manager..."

# 1. Download and unpack to a temporary folder first, so a failed download leaves the installed
# plugin untouched.
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

echo "Downloading latest release..."
if ! curl -L --fail -o "$TMP_DIR/$PLUGIN_NAME.zip" "$RELEASE_URL"; then
  echo "ERROR: Download failed. Nothing was changed."
  exit 1
fi

echo "Extracting..."
if ! unzip -q "$TMP_DIR/$PLUGIN_NAME.zip" -d "$TMP_DIR/unpacked"; then
  echo "ERROR: The downloaded zip couldn't be extracted. Nothing was changed."
  exit 1
fi

# Releases from 0.3.1 on keep everything in a top-level "xgmobile-manager" folder (the layout
# Decky's "Install Plugin from ZIP" needs). Older releases have the files at the zip's root.
if [ -f "$TMP_DIR/unpacked/$PLUGIN_NAME/plugin.json" ]; then
  SRC_DIR="$TMP_DIR/unpacked/$PLUGIN_NAME"
elif [ -f "$TMP_DIR/unpacked/plugin.json" ]; then
  SRC_DIR="$TMP_DIR/unpacked"
else
  echo "ERROR: No plugin.json in the downloaded zip. Nothing was changed."
  exit 1
fi

# 2. Stop Decky to release file locks (Request password safely)
echo "Stopping Decky Plugin Loader... (You may be prompted for your sudo password)"
sudo systemctl stop plugin_loader < /dev/tty

# 3. Use sudo to obliterate old root-owned installations, then copy the new one in (root-owned,
# like Decky's own installs)
sudo mkdir -p "$PLUGIN_DIR"
sudo rm -rf "${PLUGIN_DIR:?}/$PLUGIN_NAME"
sudo cp -r "$SRC_DIR" "$PLUGIN_DIR/$PLUGIN_NAME"
# The temporary folder is mode 700 and the old layout copies it as the plugin folder itself.
sudo chmod 755 "$PLUGIN_DIR/$PLUGIN_NAME"

# 4. Start Decky back up
echo "Restarting Decky Plugin Loader..."
sudo systemctl start plugin_loader < /dev/tty

echo "Installation complete! Return to GameMode and open the Quick Access Menu to get started."
