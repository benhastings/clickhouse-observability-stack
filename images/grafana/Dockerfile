# Grafana with its plugins baked in, so it never downloads any at start. Run ./fetch-plugins.sh first, then build
# this directory. Only COPY: nothing runs during the build, so rootless builders need no extra privileges. Grafana
# checks each plugin's signature when it loads it; plugins here extend Grafana's built-in ones.
ARG GRAFANA_VERSION=13.3.2
FROM grafana/grafana:${GRAFANA_VERSION}-distroless
# Outside /var/lib/grafana, which deployments usually mount a volume over, and owned by root, so read-only to Grafana.
COPY plugins/ /opt/grafana/plugins/
ENV GF_PATHS_PLUGINS=/opt/grafana/plugins \
    GF_PLUGINS_PREINSTALL_DISABLED=true \
    GF_ANALYTICS_CHECK_FOR_PLUGIN_UPDATES=false
