# Grafana with its plugins baked in, so it never downloads any at start. Self-contained: docker build .
# Grafana checks each plugin's signature when it loads it. Plugins here extend Grafana's built-in ones.
ARG GRAFANA_VERSION=13.3.2

# Unzips the plugins; nothing from this stage but /plugins reaches the image.
FROM busybox:1.37 AS plugins
ARG TARGETOS
ARG TARGETARCH
ARG CLICKHOUSE_VERSION=4.25.0
ARG METRICS_DRILLDOWN_VERSION=2.5.1
ARG LOGS_DRILLDOWN_VERSION=2.6.0
ARG TRACES_DRILLDOWN_VERSION=2.2.1
# The ClickHouse datasource ships a backend binary per platform.
ADD "https://grafana.com/api/plugins/grafana-clickhouse-datasource/versions/${CLICKHOUSE_VERSION}/download?os=${TARGETOS}&arch=${TARGETARCH}" /tmp/clickhouse.zip
ADD "https://grafana.com/api/plugins/grafana-metricsdrilldown-app/versions/${METRICS_DRILLDOWN_VERSION}/download" /tmp/metrics.zip
ADD "https://grafana.com/api/plugins/grafana-lokiexplore-app/versions/${LOGS_DRILLDOWN_VERSION}/download" /tmp/logs.zip
ADD "https://grafana.com/api/plugins/grafana-exploretraces-app/versions/${TRACES_DRILLDOWN_VERSION}/download" /tmp/traces.zip
RUN mkdir /plugins && for zip in /tmp/*.zip; do unzip -q "$zip" -d /plugins; done

FROM grafana/grafana:${GRAFANA_VERSION}-distroless
# Outside /var/lib/grafana, which deployments usually mount a volume over, and owned by root, so read-only to Grafana.
COPY --from=plugins /plugins /opt/grafana/plugins
ENV GF_PATHS_PLUGINS=/opt/grafana/plugins \
    GF_PLUGINS_PREINSTALL_DISABLED=true \
    GF_ANALYTICS_CHECK_FOR_PLUGIN_UPDATES=false
