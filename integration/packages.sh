#!/usr/bin/env bash
# Exercise what ships, not local path dependencies or the source-tree test paths.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
work=$(cd "$tmp" && pwd -P)
unset NOUS_LOCAL MIX_BUILD_PATH MIX_DEPS_PATH
export MIX_ENV=prod
mkdir -p "$work/archives" "$work/current" "$work/legacy"
cp "$root/integration/consumer/mix.exs" "$work/current/"
cp "$root/integration/consumer/mix.exs" "$work/legacy/"
apps=(nous nous_eval nous_sqlite nous_duckdb nous_eval_sqlite nous_eval_duckdb)

for app in "${apps[@]}"; do
  src="$root/packages/$app"
  if [[ "$app" == nous ]]; then src="$root"; fi
  (cd "$src" && mix hex.build --output "$work/$app.tar" > "$work/$app.log") || {
    cat "$work/$app.log"; exit 1;
  }
  mkdir "$work/archives/$app"
  tar -xOf "$work/$app.tar" metadata.config > "$work/$app.config"
  tar -xOf "$work/$app.tar" contents.tar.gz | tar -xz -C "$work/archives/$app"
  wc -c "$work/$app.tar"
done

cd "$work"
elixir "$root/integration/consumer/metadata.exs" "${apps[@]}"
cd legacy
export NOUS_APPS=legacy
mix deps.get
mix run "$root/integration/compat/migration.exs" seed "$work/data"

cd ../current
for extra in '' 'nous_eval' 'nous_sqlite' 'nous_duckdb' 'nous_eval nous_eval_sqlite' 'nous_eval nous_eval_duckdb' "${apps[*]:1}"; do
  export NOUS_APPS="nous $extra"
  echo "Checking $NOUS_APPS"
  # The generated .app embeds the previous case's runtime dependencies.
  mix clean
  mix deps.get
  # shellcheck disable=SC2086 # The fixture takes the selected applications as argv.
  mix run "$root/integration/compat/smoke.exs" $NOUS_APPS
done
mix run "$root/integration/compat/migration.exs" upgrade "$work/data"
mix run "$root/integration/consumer/docs.exs" "$root"
cd ../legacy
NOUS_APPS=legacy mix run "$root/integration/compat/migration.exs" rollback "$work/data"
