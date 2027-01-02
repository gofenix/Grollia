#!/bin/sh
set -eu
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
cd "$SRCROOT/loki-hub"
export MIX_ENV=prod
mix deps.loadpaths >/dev/null 2>&1 || mix deps.get --only prod --check-locked
mix release --overwrite
destination="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
mkdir -p "$destination"
COPYFILE_DISABLE=1 tar -C _build/prod/rel/loki_hub -czf "$destination/loki-hub.tar.gz" .
