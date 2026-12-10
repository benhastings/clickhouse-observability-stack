# Grafana with this stack's plugins baked in, for clusters that can't reach grafana.com; run it with offline: true
# on the grafana app. Nothing here reads the repository:
#   docker build -t registry.example/observability/grafana:13.2.2 images/grafana
# The plugin versions match the preinstall list in cluster-nodes/grafana/values.yaml. Grafana checks each
# plugin's signature (its MANIFEST.txt) when it loads it.
# The Drilldown apps are on Grafana's default preinstall list, but that list is downloaded from grafana.com at
# start: the stock image has none of them, so they are baked in here too.
ARG GRAFANA_VERSION=13.2.2

FROM docker.io/library/busybox:1.37 AS plugins
ARG TARGETOS=linux
ARG TARGETARCH=amd64
ARG CLICKHOUSE_VERSION=4.25.0
ARG METRICS_DRILLDOWN_VERSION=2.5.1
ARG LOGS_DRILLDOWN_VERSION=2.6.0
ARG TRACES_DRILLDOWN_VERSION=2.2.1
# The ClickHouse datasource has a backend binary, so it is downloaded for the platform being built.
ADD "https://grafana.com/api/plugins/grafana-clickhouse-datasource/versions/${CLICKHOUSE_VERSION}/download?os=${TARGETOS}&arch=${TARGETARCH}" /tmp/clickhouse.zip
ADD "https://grafana.com/api/plugins/grafana-metricsdrilldown-app/versions/${METRICS_DRILLDOWN_VERSION}/download" /tmp/metrics.zip
ADD "https://grafana.com/api/plugins/grafana-lokiexplore-app/versions/${LOGS_DRILLDOWN_VERSION}/download" /tmp/logs.zip
ADD "https://grafana.com/api/plugins/grafana-exploretraces-app/versions/${TRACES_DRILLDOWN_VERSION}/download" /tmp/traces.zip
RUN mkdir /plugins && for zip in /tmp/*.zip; do unzip -q "$zip" -d /plugins; done

# Outside /var/lib/grafana, where the chart mounts volumes, and owned by root: Grafana (user 472) reads the
# plugins but can't change them.
FROM docker.io/grafana/grafana:${GRAFANA_VERSION}-distroless
COPY --from=plugins /plugins /opt/grafana/plugins
ENV GF_PATHS_PLUGINS=/opt/grafana/plugins
