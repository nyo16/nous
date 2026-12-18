#!/usr/bin/env bash
# Compile the actual Hex contents, with independent builds for each driver set.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
work=$(cd "$tmp" && pwd -P)
unset MIX_BUILD_PATH MIX_DEPS_PATH
export MIX_ENV=prod
cd "$root"
mix hex.build --output "$work/nous.tar" > "$work/hex.log" || { cat "$work/hex.log"; exit 1; }
cd "$work"
mkdir nous legacy
tar -xOf nous.tar metadata.config > metadata.config
tar -xOf nous.tar contents.tar.gz | tar -xz -C nous
elixir "$root/integration/consumer/metadata.exs"
cp "$root/integration/consumer/mix.exs" legacy/

cd legacy
export NOUS_DRIVERS=legacy
mix deps.get
mix run "$root/integration/compat/migration.exs" seed "$work/data"

export MIX_DEPS_PATH="$work/deps"
for drivers in none sqlite duckdb both; do
  echo "Checking optional drivers: $drivers"
  mkdir "$work/$drivers"
  cd "$work/$drivers"
  cp "$root/integration/consumer/mix.exs" .
  export NOUS_DRIVERS="$drivers"
  mix deps.get
  mix run "$root/integration/compat/smoke.exs" "$drivers"
done
mix run "$root/integration/compat/migration.exs" upgrade "$work/data"
mix run "$root/integration/consumer/docs.exs" "$root"
cd ../legacy
unset MIX_DEPS_PATH
NOUS_DRIVERS=legacy mix run "$root/integration/compat/migration.exs" rollback "$work/data"
