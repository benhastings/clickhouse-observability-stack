#!/usr/bin/env bash
# Downloads and unzips the plugins the Dockerfile copies in, into plugins/, for linux/amd64 (the ClickHouse
# datasource ships a backend binary per platform). Run it before the build:
#   ./fetch-plugins.sh && podman build -t grafana:13.3.2 .
set -euo pipefail
cd "$(dirname "$0")"

plugins=(
  grafana-clickhouse-datasource@4.25.0
  grafana-metricsdrilldown-app@2.5.1
  grafana-lokiexplore-app@2.6.0
  grafana-exploretraces-app@2.2.1
)

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
rm -rf plugins
mkdir plugins
for plugin in "${plugins[@]}"; do
  id="${plugin%@*}"
  curl -fsSL -o "$tmp/$id.zip" \
    "https://grafana.com/api/plugins/$id/versions/${plugin#*@}/download?os=linux&arch=amd64"
  unzip -q "$tmp/$id.zip" -d plugins
  echo "fetched $plugin"
done
# Readable by Grafana's user whatever the umask; the backend binary keeps its execute bit from the zip.
chmod -R a+rX plugins
