#!/bin/bash
set -e
# Always run from the repo root, wherever the script is called from
cd "$(dirname "$(readlink -f "$0")")"

# 1. Cleanup old builds
echo "Cleaning up old builds..."
rm -rf dist
rm -rf deploy_staging
rm -f xgmobile-manager.zip

# 2. Build the Frontend (React)
echo "Building React frontend..."
# In CI, install exactly what the lockfile pins so release builds are reproducible
if [ -n "$CI" ]; then
  pnpm install --frozen-lockfile
else
  pnpm install
fi
pnpm run build

# 3. Create a temporary staging directory. Everything goes in one top-level folder, named like the
# installed plugin folder: Decky's "Install Plugin from ZIP" only accepts a zip whose plugin.json is
# exactly one folder deep (<folder>/plugin.json), and extracts it into ~/homebrew/plugins as is.
# bin/install.sh accepts this layout and the old one (files at the zip's root, up to 0.3.0).
echo "Staging files for release..."
STAGE=deploy_staging/xgmobile-manager
mkdir -p "$STAGE/dist" "$STAGE/bin" "$STAGE/assets/services"

# 4. Copy the essential files
# We exclude things like node_modules, .git, and src to keep the zip small
cp -r dist "$STAGE/"
cp -r bin "$STAGE/"
cp -r assets/services/ "$STAGE/assets/"
cp decky.pyi "$STAGE/"
cp main.py "$STAGE/"
cp plugin.json "$STAGE/"
cp package.json "$STAGE/"

# 5. FIX PERMISSIONS
# This is the most important part for the Ally!
echo "Setting executable permissions for scripts..."
chmod +x "$STAGE"/bin/*

# 6. Create the Zip
echo "Packaging into xgmobile-manager.zip..."
cd deploy_staging
zip -r ../xgmobile-manager.zip xgmobile-manager
cd ..

# 7. Cleanup staging
rm -rf deploy_staging

echo "----------------------------------------"
echo "Build Complete: xgmobile-manager.zip"
echo "----------------------------------------"
