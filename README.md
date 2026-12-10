# ClickHouse observability stack (Argo CD app-of-apps)

<!-- cspell:words daemonset -->

A GitOps deployment of an OpenTelemetry pipeline that stores **traces, logs and metrics in ClickHouse** and lets **Grafana query them with PromQL, LogQL and TraceQL**. Grafana doesn't talk to ClickHouse directly: Cerberus sits in between and speaks the Prometheus, Loki and Tempo APIs on ClickHouse's behalf.

One Argo CD app-of-apps chart deploys everything else, per environment. Every workload is its own small chart under `cluster-nodes/`, and all of them render their Kubernetes objects through one shared set of templates, `helm-templates/common`. Its defaults are production-shaped, every environment file holds only what differs from them, and the `local` environment shrinks the stack to fit a laptop, where it is verified end to end on kind.

**New here?** [docs/getting-started.md](docs/getting-started.md) walks through installing it on a real cluster
step by step, with the Kubernetes and observability terms explained as they come up, and
[docs/runbook.md](docs/runbook.md) covers checking it, smoke-testing it, what each alert means, and fixes by
symptom. Putting it in a tenant namespace? Read the
[tenant acceptance contract](docs/tenant-acceptance.md) (which signals, dashboards and alerts a namespace-scoped
collector loses) and copy the [go/no-go checklist](docs/go-no-go.md) (the six release gates, each with an owner,
evidence and rollback revision) into your environment's repository.

```mermaid
flowchart LR
    APP[Apps / demo-load] -- OTLP --> COL[OTel Collector<br/>contrib]
    COL -- traces --> SM[spanmetrics +<br/>servicegraph connectors]
    SM -- metrics --> COL
    COL -- traces, logs, metrics --> CH[(ClickHouse<br/>Altinity operator)]
    CER[Cerberus] -- SQL --> CH
    GF[Grafana] -- PromQL / LogQL / TraceQL --> CER
    VMA[vmalert<br/>rules in git] -- SQL rules --> GSA[garmr<br/>sql-adapter]
    GSA -- SQL, read-only --> CH
    VMA -- firing alerts --> AM[Alertmanager]
    GF -- Grafana rules --> AM
    AM -- every notification, as a log --> COL
    AM -- notifications --> GRM[garmr<br/>serve]
    GRM -- incidents, history,<br/>enrichment queries --> CH
    GRM -. one thread per incident .-> SL[Slack]
    CH -- refreshable views:<br/>hour-of-week baselines --> CH
```

## Components

| App | Image | What it does |
|---|---|---|
| `clickhouse-operator` | `altinity/clickhouse-operator:0.27.4` | Runs ClickHouse from a `ClickHouseInstallation` resource. CRDs and config vendored from [the operator's chart](https://github.com/Altinity/clickhouse-operator) 0.27.4. |
| `clickhouse` | `clickhouse/clickhouse-server:26.9.27.3` | Single-node ClickHouse, tuned for low memory. |
| `cerberus` | `ghcr.io/tsouza/cerberus:1.22.0` | [Cerberus](https://github.com/tsouza/cerberus): Prometheus, Loki and Tempo HTTP APIs over ClickHouse. It only reads: the `clickhouse` app's schema Job creates the tables. |
| `otel-collector` | `otel/opentelemetry-collector-contrib:0.161.0` | Receives OTLP and Alertmanager's notifications, derives span metrics and service-graph metrics, scrapes node, pod and container CPU, memory, filesystem and network from the kubelet, reads cluster state (pod phase, restarts, replicas, node conditions, requests and limits) and Kubernetes events from the API server, scrapes its own telemetry, ClickHouse and Cerberus, adds Kubernetes attributes (namespace, pod, deployment, node) to every signal, and writes to ClickHouse. |
| `grafana` | `grafana/grafana:13.2.2-distroless` | Three datasources that point at Cerberus, a read-only one for Alertmanager and a ClickHouse one for the 13-month rollups, the provisioned dashboards, and the Metrics, Logs and Traces Drilldown apps (pinned plugins; `local` keeps them on a 1 Gi volume, and `offline: true` runs them [baked into an image](#a-cluster-without-internet-access) instead). |
| `alertmanager` | `quay.io/prometheus/alertmanager:v0.34.1` | [Alertmanager](https://github.com/prometheus/alertmanager): groups, silences and sends the alerts rule evaluators raise. One replica with no gossip cluster. It sends nothing until an environment adds a receiver. |
| `garmr-sql-adapter` | `ghcr.io/benhastings/garmr:v0.3.0` | [garmr](https://github.com/benhastings/garmr)'s SQL adapter: serves the Prometheus query API to vmalert and answers each query by running it as ClickHouse SQL, read-only, as `otel_reader`. |
| `garmr` | `ghcr.io/benhastings/garmr:v0.3.0` | [garmr](https://github.com/benhastings/garmr) serve: takes every Alertmanager notification and keeps one incident per alert group in ClickHouse's `garmr` database, with the failing service's new error logs, a failing trace and its baseline attached, and, with `slack.enabled`, one Slack thread each, with acknowledge, silence and resolve buttons. |
| `vmalert` | `victoriametrics/vmalert:v1.153.0` | [vmalert](https://docs.victoriametrics.com/vmalert/): evaluates the alerting rules in `cluster-nodes/vmalert/files/rules/` through garmr sql-adapter and sends what fires to Alertmanager. |
| `demo-load` | `ghcr.io/benhastings/correlated-telemetrygen:v0.2.0` | Optional synthetic load from [correlated-telemetrygen](https://github.com/brandonapol/correlated-telemetrygen) (the benhastings fork, which adds scheduled incidents): a browser front end, a `checkout` service calling `payments`, with traces and logs that carry each other's trace and span IDs and the wide-event attributes. Every hour, starting 12 minutes in, payments fails 90% of charges for 8 minutes. |

Each app is a chart in `cluster-nodes/<app>/`. No third-party Helm chart is pulled at deploy time.

Argo CD itself is installed by `scripts/bootstrap.bash`, which `make cluster/up` and `make cluster/bootstrap` run (chart `argo/argo-cd` 10.9.2, Argo CD v3.5.3).

## What it covers

What the stack is for, what delivers each part, and where to see it. Where a part isn't done, its epic says what's left.

| Goal | Delivered by | See it | Left |
|---|---|---|---|
| One store for metrics, events, logs and traces | OTLP into the collector, everything into ClickHouse's `otel` database; Alertmanager's notifications become logs too | [Querying ClickHouse directly](#troubleshooting) | |
| About three weeks of traces, queried on demand | TraceQL through Cerberus; `global.retention` (7 days on kind) | Explore → Tempo (Cerberus) | [#162](https://github.com/benhastings/clickhouse-observability-stack/issues/162) |
| System metrics from nodes and Kubernetes | the collector's `kubeletstats` receiver: CPU, memory, filesystem, network for node, pod, container and volume | Explore → Prometheus (Cerberus), `k8s_node_*` | [#163](https://github.com/benhastings/clickhouse-observability-stack/issues/163): host metrics, cluster state, Kubernetes attributes on every signal |
| RED metrics derived from spans, with bounded cardinality | the `spanmetrics` and `servicegraph` connectors, with a fixed set of dimensions | [Span metrics](#span-metrics-the-collectors-spanmetrics-connector-not-a-clickhouse-materialized-view) | [#176](https://github.com/benhastings/clickhouse-observability-stack/issues/176): a cardinality cap |
| Wide-event logs | log attributes kept as a map column; the demo's one event per request carries `duration_ms`, `user.id`, `outcome` and more | `{service_name="checkout"} \| main="true"` | |
| Moving between metrics, logs and traces in Grafana | exemplars, the logs' `trace_id` link, trace to logs and to metrics, the service graph | [What you should see](#what-you-should-see) | [#177](https://github.com/benhastings/clickhouse-observability-stack/issues/177): the same links from the dashboards |
| Default alerts on latency and availability | vmalert's anomaly rules over ClickHouse baselines, Grafana's starter rules, and the alerting pipeline watching itself | [Anomaly rules](#anomaly-rules-alert-on-a-change-from-normal) | [#165](https://github.com/benhastings/clickhouse-observability-stack/issues/165): SLOs with burn-rate alerts |
| Default service dashboards | **Span metrics (RED)** with the request-rate baseline, **SLOs**, **Stack health**, **Kubernetes**, and **Alert hygiene** | Dashboards → Cerberus | [#164](https://github.com/benhastings/clickhouse-observability-stack/issues/164): latency heatmap, service graph, resources, cluster and stack health |
| Grafana's Drilldown apps | Metrics, Logs and Traces Drilldown, preinstalled at pinned versions | Grafana → Drilldown | [#166](https://github.com/benhastings/clickhouse-observability-stack/issues/166): proven against Cerberus |
| A path for ML and AI over traces and logs | the baselines show the pattern: ClickHouse computes, writes series back, everything reads them | [Anomaly baselines](#anomaly-baselines-computed-by-clickhouse-read-as-series) | [#167](https://github.com/benhastings/clickhouse-observability-stack/issues/167): an analyst user, feature tables, docs |

## Quick start (local kind cluster)

**Requirements:**
- Docker, with your user able to use it
- `kind`, `kubectl` and `helm`, for example `mise use -g kind kubectl helm`
- About 3 GB of free RAM. The whole cluster used about 2.4 GB in testing.

```bash
make cluster/up                            # cluster + Secrets + Argo CD + the local app-of-apps (~10 min on first run)
kubectl -n argocd get applications -w      # wait for all 9 apps: Synced / Healthy
make cluster/port-forward                  # prints URLs and logins
```

| URL | What |
|---|---|
| http://localhost:3000 | Grafana (`admin` / the password printed by the script). Open **Dashboards → Cerberus → Span metrics (RED)**. |
| http://localhost:8080 | Argo CD (`admin` / the password printed by the script) |
| http://localhost:8081 | Cerberus APIs, for curl |
| `localhost:4317` / `http://localhost:4318` | OTLP gRPC / HTTP into the collector |

Tear down with `make cluster/down`.

For any cluster other than this kind one, see [Install](#install).

### What you should see

With the default demo load:

| service | requests/s | error rate | p95 latency |
|---|---|---|---|
| `checkout` | 2 | ~2% | ~950 ms (it waits on payments) |
| `payments` | 2 | ~25% (~90% during an incident) | ~900 ms |

A quarter of charges time out at the payment gateway. Payments fails those requests, and checkout accepts the order with payment pending, so checkout's only errors are its own database failures, about 2% of orders. Twelve minutes after the demo load starts, and then every hour, an incident raises payments' failures to 90% for eight minutes: something for the anomaly rules to find and then see recover. The dashboard's request, error and latency panels count server spans only. The operations table also lists the cache, database and outbound-call client spans.

Below those, the dashboard has a latency heatmap of payments' and checkout's server spans. Next to it is a service graph with the `checkout → payments` edge, red where calls fail. Under them is an error logs panel with payments' gateway timeouts. Click a series on the request, error or latency chart for its failing traces, its traces slower than the point you clicked, its error logs, or the service in Traces and Logs Drilldown. The charts show no exemplar dots: Cerberus v1.22.0 answers exemplar queries only for a bare selector, and every panel aggregates ([tsouza/cerberus#3787](https://github.com/tsouza/cerberus/issues/3787)). The exemplars are stored, so a Cerberus fix needs only `exemplar: true` back on the panels.

At the bottom, **Resources** shows the pods that serve the selected services: CPU against requests, memory working set against requests and limits, and each container's restarts and last termination reason (`OOMKilled` when it hit its limit). It finds them by the `k8s.pod.name` the collector adds to their spans. On kind both payments and checkout come from the one `demo-load` pod, so both show it.

The same pods' Kubernetes events are annotations on every chart: **Kubernetes warnings** in orange (probe failures, OOM kills, failed pulls) and **Kubernetes events** in blue (scheduling, pulls, starts, kills), titled by reason and object. A spike that starts as a pod restarts shows it, next to the red and green **Alerts firing** and **Alerts resolved** marks. Turn a layer off from the toggles at the top of the dashboard.

A tour from a failing metric to its cause and back, on kind:

1. On **Span metrics (RED)**, click payments' line on **Error rate**, then **Traces Drilldown: errors of payments**.
   Traces Drilldown opens on payments' error rate over the dashboard's time range, broken down by attribute.
2. Open the **Traces** tab and pick a trace. Its spans show where it failed.
3. On the failing span, **Logs for this span** opens the logs that carry its `trace_id`, here payments'
   gateway timeouts. Back on a log line in Explore, **View trace** opens the trace again.
4. A span's links also include **Request rate** and **p95 latency (ms)**, which open payments' span metrics in
   Explore: the series the dashboard draws.

The same panel's **Failing traces of payments** and **Error logs of payments** go straight to Explore instead,
and **Logs Drilldown: payments** opens the service in Logs Drilldown. A new dashboard links the same way; the
parameters these links use:

| app | path | parameters |
|---|---|---|
| Traces Drilldown | `/a/grafana-exploretraces-app/explore` | `var-ds=cerberus-tempo`; `var-filters=resource.service.name\|=\|<service>` (URL-encoded, one per filter); `var-metric=rate`, `errors` or `duration`; `var-primarySignal=true` for all spans (the default, root spans only, finds nothing for a service that isn't a trace's root); `actionView=breakdown`, `traces` and so on; `from`, `to` |
| Logs Drilldown | `/a/grafana-lokiexplore-app/explore/service/<service>/logs` | `var-ds=cerberus-loki`; `from`, `to` |
| Explore | `/explore` | `panes`: URL-encoded JSON with the datasource uid and the query (`cerberus-tempo` with TraceQL, `cerberus-loki` with LogQL) |

In a panel link, `${__field.labels.service_name:percentencode}` fills in the clicked series' service and
`${__from}`/`${__to}` the time range.

- **Explore → Tempo (Cerberus):** TraceQL such as `{resource.service.name="payments" && status=error}` finds the failing traces. The Service Graph tab uses the servicegraph metrics. In a trace, **Logs for this span** opens the logs written in that trace.
- **Explore → Loki (Cerberus):** `{service_name="checkout"}` shows the demo log lines. Expand one and **View trace** opens its trace. `{service_name="checkout"} | main="true"` shows only the wide events, one per request, with `duration_ms`, `user.id`, `user.team.id`, `db.query_count`, `cache.hit`, `outcome` and more.
- **Explore → Prometheus (Cerberus):** system metrics from the collector's `kubeletstats` receiver, every 30 s: `k8s_node_cpu_usage` and `k8s_node_memory_working_set` for the node, and the same names under `k8s_pod_` and `container_` per pod and container, plus `*_filesystem_usage` and `*_network_io`.
- **Cluster state:** the collector's `k8s_cluster` receiver reads the API server every 30 s, the half of the picture kube-state-metrics usually gives. It reports:
  - pods: `k8s_pod_phase`
  - containers: `k8s_container_restarts`, `k8s_container_ready`, and requests and limits (`k8s_container_cpu_request`, `k8s_container_memory_limit` and the rest), with the last terminated reason as `k8s_container_status_last_terminated_reason`
  - workloads: `k8s_deployment_desired` and `k8s_deployment_available`, with the same pairs for StatefulSets, DaemonSets and ReplicaSets
  - nodes: `k8s_node_condition_ready` (and memory, disk and PID pressure) and `k8s_node_allocatable_*`

  Only the gateway replica holding the `otel-collector-k8s-cluster` Lease runs it, so `prod`'s two replicas don't report the cluster twice.
- **Kubernetes events:** the collector watches every event (`k8sobjects`, on the replica holding the same Lease as `k8s_cluster`) and writes each as a log of service `kubernetes-events`: the note as the body, `WARN` for Warning events, and `k8s_object_kind`, `k8s_object_name`, `k8s_object_namespace`, `k8s_event_reason`, `k8s_event_type` and `k8s_event_controller` as attributes. Scheduling, image pulls, probe failures, OOMKills and rollouts sit next to the services' own logs: `{service_name="kubernetes-events"} | k8s_object_name=~"demo-load-.*"`, or `| detected_level="warn"` for the Warning ones. They're log attributes, not stream labels, so filter on them after the selector.
- **Kubernetes attributes:** the collector's `k8sattributes` processor labels every span, log and metric with `k8s_namespace_name`, `k8s_pod_name`, `k8s_deployment_name` (or `_statefulset_`, `_daemonset_`) and `k8s_node_name`, so a service's span metrics and its pods' `k8s_pod_memory_working_set` join on `k8s_deployment_name`. Attributes a sender sets itself win: the demo load reports made-up ones for its services (`k8s_namespace_name="shop"`), so its spans don't join to its real pod. It finds a sender by the `k8s.pod.uid` or `k8s.pod.ip` resource attribute it reports, else by its connection's source IP. An Istio sidecar hides that IP, so in the mesh a sender sets `k8s.pod.uid` from the downward API, as the demo load does.
- **Dashboards → Cerberus → Kubernetes:** those series together, with node and namespace variables. Nodes: CPU and memory against allocatable, filesystem use, network, and conditions. Namespaces: CPU and memory used against requests and limits. Pods: the top memory and CPU consumers, pods per phase, containers that restarted with their last termination reason (`OOMKilled` in red), and pods that are Pending, Failed or Unknown. There's no load average: that needs the `hostmetrics` receiver in the collector agent, which is off.

### Sending your own telemetry

With `make cluster/port-forward` (or `make dev/port-forward`) running, point any OTLP exporter at
`http://localhost:4318`, over HTTP. For example:

```bash
OTEL_EXPORTER_OTLP_ENDPOINT=http://localhost:4318 OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf \
  OTEL_SERVICE_NAME=my-app ./my-app
```

The port-forward also carries OTLP gRPC on `localhost:4317`. Inside the cluster, use
`http://otel-collector.observability:4318` (HTTP) or `otel-collector.observability:4317` (gRPC).

A port-forward stays attached to the pod it started with. When the collector rolls, for example after a
config change, senders get `EOF` or `connection refused` until you restart `make cluster/port-forward`.

**One trace across the cluster boundary.** Spans from a service outside the cluster join the same trace as
the services inside it only when the trace context crosses the call: the outside service sends the W3C
`traceparent` header on its requests into the cluster, which the OpenTelemetry SDKs do by default, and the
service it calls continues that trace. Otherwise its spans form a trace of their own. `make test/e2e` checks
this by sending a root span from the host and its child from a pod in the cluster, then finding both in one
trace.

**Authentication.** When an environment sets `collector.auth.enabled: true` on the `otel-collector` app, the
collector only accepts OTLP that carries the token from the Secret `otel-collector-auth` (key `token`):

```bash
OTEL_EXPORTER_OTLP_HEADERS="Authorization=Bearer <token>"
```

**From outside the cluster on a site.** Give the collector a hostname in the environment file, and turn on
auth: the render fails if the collector is exposed without it, unless
`collector.auth.allowUnauthenticatedExposure` says only a private network can reach it.

```yaml
global:
  exposure:
    enabled: true
    hosts:
      otlp: otlp.example.com
    tls:
      credentialName: observability-tls  # a TLS Secret you create, for example with cert-manager
applications:
  otel-collector:
    values:
      collector:
        auth:
          enabled: true
```

With `global.mesh: istio` (the default) that renders a Gateway on 443 and a VirtualService; Istio reads the
TLS Secret from the ingress gateway's namespace. With `mesh: kubernetes` it renders an Ingress, and
`global.exposure.ingressClassName` picks the controller. Only OTLP over HTTP is exposed. Senders then use
`OTEL_EXPORTER_OTLP_ENDPOINT=https://otlp.example.com` with `OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf`
and the bearer token above. The defaults (`global.exposure` in `helm-templates/common/values.yaml`) do exactly this on placeholder `example.com` hosts, so an environment sets only its own hosts and TLS Secret.

To stop the demo load, set `applications.demo-load.enabled: false` in `cluster-configs/overrides/values-local.yaml` and push. The app-of-apps prunes it. In a `make dev/up` cluster, run `make dev/load/stop` instead.

## Local development (no Argo CD)

The quick start above deploys the way a real cluster does: Argo CD pulls a pushed revision from GitHub. To
iterate on dashboards, collector config or any other value, `make dev/up` skips Argo CD and installs each
chart with `helm`, straight from your working tree. It uses the same releases, namespaces and values as the
`local` environment, in sync-wave order, and it leaves out the demo load so you choose what data arrives.

Needs `kind`, `kubectl`, `helm` and `yq` (for example `mise use -g kind kubectl helm yq`).

```bash
make dev/up                      # kind + every app except demo-load
make dev/port-forward            # Grafana :3000, Cerberus :8081, OTLP :4317 / :4318 (leave running)
make dev/load                    # start the demo load; make dev/load/stop stops it
make dev/apply APP=grafana       # redeploy one app after editing cluster-nodes/<app> or values-local.yaml
make dev/down                    # delete the cluster
```

`make dev/up` refuses a cluster that already runs Argo CD, because Argo CD would revert whatever helm
installs. Run `make cluster/down` first.

**Editing dashboards:** the files in `cluster-nodes/grafana/dashboards/` are the dashboards; Grafana's
database is thrown away when its pod restarts. In `local`, Grafana lets you save provisioned dashboards from
the UI, so the loop is:

1. Edit and save in Grafana. New dashboards work too.
2. `make dev/dashboards` writes every dashboard in Grafana to `cluster-nodes/grafana/dashboards/`: over the
   file with the same `uid`, or to `<uid>.json` for a new one. Keys are sorted, so a diff shows only what
   changed.
3. Review `git diff`, then `make generate` and commit.

Export before the pod restarts (`make dev/apply APP=grafana` restarts it), or the UI changes are gone.

## Install

The kind quick start above is for a laptop. For a first install on a shared cluster, follow
[docs/getting-started.md](docs/getting-started.md), which takes the Helm path below one step at a time. On any other cluster, pick one of three paths. All of them deploy
the same environment file, `cluster-configs/overrides/values-<env>.yaml` (`make env/new NAME=<env>` writes one).

| Path | You have | You run |
|---|---|---|
| Argo CD | a cluster and this git repository (or a fork) | `make cluster/bootstrap ENV=<env>` |
| Helm | a cluster, no Argo CD | `make helm/install ENV=<env>` |
| Rendered manifests | no Helm at apply time | track the `dev` branch, or `kubectl apply` a `make render` tree |

### Before any install

- **Secrets.** No path creates passwords. Create `clickhouse-admin`, `clickhouse-writer`, `clickhouse-reader`, `clickhouse-analyst`, `clickhouse-garmr`,
  `grafana-admin` and `clickhouse-operator-credentials` (plus `otel-collector-auth` when collector auth is on), or let the
  [External Secrets operator](#credentials) create them. With
  [a shared ClickHouse operator](#a-shared-clickhouse-operator), `clickhouse-operator-credentials` is the platform's.
- **The mesh.** `global.mesh` defaults to `istio`; set `kubernetes` on a cluster without Istio. See
  [Service mesh](#service-mesh-istio-or-plain-kubernetes).
- **Cluster-scoped objects.** By default the stack creates its namespaces, the operator's CRDs and two
  ClusterRoles. In a namespace that allows none of that, use [a restricted namespace](#a-restricted-namespace).
- **ClickHouse.** By default the stack runs its own. On a platform that offers ClickHouse as a service, consume
  that one instead: see [an external ClickHouse](#an-external-clickhouse) for the identities and the CA bundle the
  service owner provides. Those Secrets are then the service owner's, and `clickhouse-operator-credentials` is not
  needed.
- **Preflight.** `make cluster/preflight ENV=<env>` checks the context for all of it and installs nothing. The
  Argo CD and Helm paths run it first and stop on a failure. It also stops on any Helm error in the environment's
  app-of-apps render, and on a revision Argo CD would follow that is not a commit SHA or a tag (the bootstrap
  Application's, `values-<env>.yaml`'s or a child's own): with a branch, children keep moving while a parent that
  fails to render can't change them ([the runbook](docs/runbook.md#recovering-a-parent-that-fails-to-render)).
  `ALLOW_MUTABLE_REVISION=1` accepts a branch for a throwaway cluster; `make cluster/up` and the Helm path set it.

### Argo CD

`make cluster/bootstrap ENV=<env>` runs preflight, installs Argo CD with this repo's health checks unless one is
already running, then applies the environment's AppProject and `app-of-apps-<env>.yaml`. Argo CD then deploys
from git, in sync-wave order, and keeps the cluster in step with the branch the environment names.
`make cluster/up` is the same bootstrap after creating the kind cluster and its Secrets.

### Helm

On a cluster without Argo CD, the same environment file installs with Helm, as two releases:

```bash
make helm/install ENV=<env>     # the current kube context
make helm/uninstall ENV=<env>   # removes both releases
```

`helm/install` runs `make cluster/preflight` first and stops if a Secret or anything else is missing; it never
creates passwords. It then installs `clickhouse-operator` (with its CRDs) into its namespace, waits until the
`ClickHouseInstallation` CRD is Established, and installs `stack`, the umbrella chart in `cluster-configs/stack`,
with ClickHouse, Cerberus, the collector, Grafana and the demo load when the environment enables it. Helm has
no sync waves, so this order is what the waves do on the Argo CD path; Cerberus and the collector retry until
ClickHouse is up. `make helm/template ENV=<env>` writes both renders to `dist/helm/<env>/` without installing.

`helm/uninstall` leaves the CRDs and the namespaces, and with them the Secrets and the ClickHouse volume.

Helm installs a chart's CRDs on the first install only and never upgrades them. After an operator bump, apply
the new CRDs yourself before upgrading: `kubectl apply --server-side -f cluster-nodes/clickhouse-operator/crds/`.

### Rendered manifests

Every push to `main` renders the `dev` environment to plain manifests and publishes them to the `dev`
branch (`.github/workflows/render-dev.yml`). The branch holds one file per object under
`clickhouse-operator/` and `observability/`, the operator's CRDs and both Namespaces, and a README naming the
`main` commit it came from. It has no Secrets and no Argo CD Applications, and the workflow fails before
pushing if a render carries a credential. `make render ENV=<env>` produces the same tree locally, under
`dist/manifests/<env>/`.

There are two ways to deploy `dev`. Pick one per cluster, not both, or two sets of Applications fight over
the same objects:

- **Helm on `main`**: apply `cluster-configs/app-of-apps/app-of-apps-dev.yaml`, like any other environment.
- **The rendered branch**: apply `cluster-configs/argocd/dev-rendered-application.yaml`, a single directory
  Application on `targetRevision: dev`, or run `kubectl apply -R -f .` in a checkout of the branch (twice on a
  new cluster, so the ClickHouseInstallation applies once its CRD exists). This tracks generated manifests,
  which move whenever `main` moves.

Either way, create the Secrets first; `make cluster/preflight ENV=dev` lists them.

### What the paths share

The environment file, the Secrets, `global.mesh` and every other value mean the same thing on all three. What
differs is ordering: sync waves exist only on the Argo CD path. The Helm path installs the operator, waits for
its CRD, then installs everything else. A rendered tree applies in one pass once the CRDs exist, so apply it
twice on a new cluster. Sign-in with Keycloak is described in [Grafana sign-in with Keycloak](#grafana-sign-in-with-keycloak).

### A shared ClickHouse operator

By default the stack installs the Altinity operator itself: the `clickhouse-operator` application, with its
CRDs, a ClusterRole and a ClusterRoleBinding. On a cluster where a platform team owns cluster-scoped resources
and already runs the operator, one switch in the environment file uses theirs instead:

```yaml
global:
  clickhouseOperator:
    shared: true
    # Where the platform's operator runs, for the ClickHouse NetworkPolicy and preflight. Altinity's Helm
    # chart labels its pods app.kubernetes.io/name: altinity-clickhouse-operator.
    podLabels:
      app.kubernetes.io/name: altinity-clickhouse-operator
  networkPolicy:
    namespaces:
      operator: <the operator's namespace>
```

With `shared: true` the app-of-apps renders no `clickhouse-operator` Application (setting it `enabled: true`
as well fails the render), the AppProject no longer allows a CustomResourceDefinition, and the `clickhouse`
application renders only namespaced objects: the `ClickHouseInstallation`, its schema Job and ConfigMap. The
`clickhouse-operator-credentials` Secret is the platform's business, not this environment's. `make helm/install`
skips the operator release, and `make helm/uninstall` leaves the platform's operator alone. The default,
`shared: false`, is unchanged, and it is what `local` runs.

The platform's operator has to do what this stack's own would: serve `ClickHouseInstallation` at
`clickhouse.altinity.com/v1` at a version that accepts this stack's installation (it is tested with 0.27.4), watch
the stack's namespace, and be able to reach ClickHouse on 8123 and 9000. Its default ClickHouse config
(`chi/config.d`, `chi/users.d`) is its own; this stack's copies in `cluster-nodes/clickhouse-operator/files/`
are the upstream defaults, so a stock operator matches them.

`make cluster/preflight` (which `cluster/bootstrap` and `helm/install` run first) fails, saying what to fix,
when the API does not serve `ClickHouseInstallation`, when the context cannot create one in the stack's
namespace, or when no operator pod matching `podLabels` is Ready in the operator's namespace. A tenant that may
not list pods there gets a warning instead. Whether the operator watches the stack's namespace is in its own
config, which a tenant usually cannot read, so that one is for the platform team to confirm.

Preflight checks the cluster rather than the render: Argo CD renders charts without cluster access, so a
`lookup` in a template sees nothing there and could not tell a missing CRD from a working one. On the Argo CD
path two things report a missing operator after preflight. A sync without the CRD fails with Argo CD's own
error naming `ClickHouseInstallation`, and an installation no operator picks up stays `Progressing` with a
message saying so, from the health check in `cluster-configs/argocd/values.yaml`, which holds back every later
wave. A platform's own Argo CD needs that health check (and the child-Application one, see
[Sync order](#sync-order)) for the waves to mean anything.

### A restricted namespace

Some platforms give a team one namespace and nothing outside it: no CRDs, no ClusterRoles, no Namespaces, and
no say over the namespace's labels. The `restricted` environment
([`values-restricted.yaml`](cluster-configs/overrides/values-restricted.yaml)) is the supported profile for that.
Copy it for a site of your own (`make env/new NAME=<env>`, then its keys). It turns on three switches, and the
render fails if the first is set without the other two:

```yaml
clusterScoped: false            # no CreateNamespace or managedNamespaceMetadata; an AppProject with no cluster-scoped kind
global:
  clickhouseOperator:
    shared: true                # the platform's operator, CRDs and cluster RBAC
applications:
  otel-collector:
    values:
      rbac:
        scope: namespace        # a Role, not a ClusterRole; no kubeletstats
```

What it renders, all in the stack's namespace: the ClickHouseInstallation with its schema Job and ConfigMaps,
the Deployments, Services, ServiceAccounts and ConfigMaps of Cerberus, garmr sql-adapter, garmr, the collector,
Grafana, Alertmanager and vmalert, an Istio DestinationRule for each Service, the collector's Role and RoleBinding,
and one VirtualService that binds Grafana to a Gateway the platform already runs (`global.exposure.gateway`).
In `argocd` it renders the child Applications, without `CreateNamespace=true` or `managedNamespaceMetadata`, and
an AppProject whose `clusterResourceWhitelist` is empty, so Argo CD refuses any cluster-scoped object outright.
Every address between the apps is a Service in the same namespace. The demo load is off, as in `prod`.

What it gives up:

- **The operator is the platform's.** Everything in [A shared ClickHouse operator](#a-shared-clickhouse-operator)
  applies: it has to watch this namespace and accept this stack's installation.
- **The collector sees only its own namespace.** No `kubeletstats`, so no CPU, memory, filesystem or network usage
  from the kubelet, no node conditions, and Kubernetes state, events and pod attributes for this namespace only.
  The table under [Collector RBAC](#collector-rbac-cluster-wide-or-one-namespace) lists each signal and panel.
  The collector agent DaemonSet can't run, since it exists only for `kubeletstats`.
- **The platform owns the namespace.** It creates it before the first sync and, under Istio, labels it
  `istio-injection: enabled`; nothing in the stack does either.
- **The platform owns the way in.** The Gateway, its TLS certificate and DNS for the Grafana host are the
  platform's. The profile names a placeholder Gateway (`istio-ingress/shared-gateway`) and host; set yours.
  OTLP stays inside the cluster. Exposing it too takes a `hosts.otlp` entry and collector auth, as in `prod`.
  Grafana's OAuth settings from `prod` ([Grafana sign-in with Keycloak](#grafana-sign-in-with-keycloak)) work
  the same here.

To install it, the platform team creates the namespace (labelled for Istio injection), runs the operator, and
creates the AppProject from the environment's render (or gives the project the same destinations and no
cluster-scoped kinds, with `projectCreate: false`). The team then creates the Secrets listed in
[Before any install](#before-any-install), except `clickhouse-operator-credentials`, and either applies
`app-of-apps-<env>.yaml` or runs `make helm/install ENV=<env>` as the tenant. On the Helm path nothing creates or
labels a namespace. `make cluster/preflight ENV=<env>` works with only the tenant's Role. It fails when the
namespace is missing, or is readable and lacks the injection label. Where a tenant can't read the namespace, the
operator's pods or StorageClasses, it warns and leaves that check to the platform team.

To try it on kind, run `make cluster/up ENV=restricted` or `make test/e2e ENV=restricted` (with `REVISION=<branch>`
for a pushed branch). It installs Istio, then does the platform team's part with `scripts/kind-platform.bash`: the
`observability` namespace labelled for injection, this repository's operator in `clickhouse-operator`, outside
the mesh, and the `istio-ingress/shared-gateway` Gateway for `grafana.restricted.example` over plain HTTP. It then
bootstraps `restricted` through Argo CD unchanged. With no demo load to read, the e2e run checks that the AppProject
allows no cluster-scoped kind and that every object Argo CD manages is in `observability` or `argocd`, that the
shared operator completed the installation and the stack runs no operator or DaemonSet of its own, that Cerberus
is ready, then sends a trace, a log and a metric from a pod in the namespace and reads each back through Cerberus
and through each Grafana datasource. It also checks that the collector's clickhouse exporter has sent spans, log
records and metric points, that the datasources are healthy, that Grafana answers by its host through the
Gateway, and that no Secret value the stack reads appears in its pods' logs, its ConfigMaps, workloads or
installation, or the Applications. CI runs it on pull requests labelled `restricted` and on demand
(`.github/workflows/e2e-restricted.yml`).

`make check/restricted` (part of `make check`) holds the profile to this. It fails when the `restricted`
golden render, or any environment with `clusterScoped: false`, contains a kind not known to be namespaced (so any
cluster-scoped one), a Gateway, `CreateNamespace=true` or `managedNamespaceMetadata`, an AppProject that allows a
cluster-scoped kind, an object or RoleBinding subject outside its Application's namespace, a
`<service>.<namespace>.svc` address in another namespace, or a `clickhouse-operator` Application. One left
behind by an earlier render stays `OutOfSync`; remove it by hand, without pruning what it manages
([runbook: a stale child Application](docs/runbook.md#a-stale-child-application-stays-outofsync)).

### A standalone ClickHouse

Some platforms install no CRDs or cluster RBAC and run no ClickHouse operator a tenant can share. With
`global.clickhouse.standalone: true` the `clickhouse` application runs ClickHouse itself, without the operator:
one server as an ordinary Deployment, on a PersistentVolumeClaim, behind the same `clickhouse` Service. The
`standalone` environment ([`values-standalone.yaml`](cluster-configs/overrides/values-standalone.yaml)) is the
supported profile for that: [a restricted namespace](#a-restricted-namespace) with a standalone ClickHouse in place
of the shared operator, sized like the laptop profile. Copy it for a site of your own (`make env/new NAME=<env>`,
then its keys):

```yaml
clusterScoped: false
global:
  clickhouse:
    standalone: true
    tls:
      serverName: clickhouse
      caConfigMap: platform-ca-bundle
      serverSecret: clickhouse-tls
  services:
    clickhouse: clickhouse:9440
applications:
  otel-collector:
    values:
      rbac:
        scope: namespace
```

With `standalone: true`:

- The app-of-apps renders no `clickhouse-operator` Application, and the AppProject allows no CRD. Setting
  `applications.clickhouse-operator.enabled: true` as well fails the render, and so does `global.clickhouse.external`.
- The `clickhouse` application renders, from `files/standalone/`, a Deployment of one replica with the `Recreate`
  strategy (the volume is `ReadWriteOnce`), startup and readiness probes on `/ping` over HTTPS, the `clickhouse-data`
  PersistentVolumeClaim, the `clickhouse-server` ConfigMap and the `clickhouse` Service on `9440` and `8443`. More
  than one shard or replica fails the render.
- The server speaks only TLS: the native protocol on `9440` and HTTPS on `8443`. The image's plaintext native
  (`9000`), HTTP (`8123`), MySQL, PostgreSQL and interserver ports are removed. The one plaintext port left is the
  unauthenticated Prometheus endpoint on `9363`, and only the collector may reach it. The certificate and key are
  `global.clickhouse.tls.serverSecret`, a `kubernetes.io/tls` Secret (`tls.crt`, `tls.key`) the platform puts in
  the namespace; the stack never issues a certificate, and the server asks no client for one.
- Every client (the collector, Cerberus, garmr, garmr sql-adapter, the schema Job and backups) dials over TLS and
  verifies the server exactly as for [an external ClickHouse](#an-external-clickhouse): against the CA bundle in
  the ConfigMap `global.clickhouse.tls.caConfigMap` (key `caKey`) and the name `global.clickhouse.tls.serverName`,
  with no option to skip verification. The render fails without `serverName`, `caConfigMap` or `serverSecret`, or
  when `global.services.clickhouse` is not `<host>:9440`. The certificate must carry `serverName`; the Service's
  short name `clickhouse` holds in any namespace. Backups dial that name, since clickhouse-backup can't override
  the name it verifies.
- Cerberus dials HTTPS on `8443` instead of the native protocol on `9440`, verified the same way
  (`CERBERUS_CH_PROTOCOL: http`, at the host of `global.services.clickhouse`). This is a stopgap: Cerberus v1.22
  always installs its own dialer, which clickhouse-go uses in place of its TLS dial, so Cerberus can't speak
  native TLS. Its HTTP transport keeps TLS on that dialer. It goes back to `9440` once Cerberus dials native TLS.
- The Service's and container's TLS ports are named `tcp-*`, so under Istio the server's TLS rides inside the
  mesh's mTLS as opaque TCP.
- The server's configuration is `files/server.yaml.tpl`, the same file the ClickHouseInstallation is rendered from:
  the Prometheus endpoint, the embedded Keeper, the laptop tuning, and the users, profiles, quotas and grants. Each
  user is defined in the server's `users.d`, with its password read from an environment variable that the pod
  sets from the user's Secret (`clickhouse-<user>`, key `password`). Nothing creates a user with SQL. The image's
  `default` user, which has no password, answers only on localhost.
- The data volume outlives the application: it carries `argocd.argoproj.io/sync-options: Prune=false,Delete=false`
  and `helm.sh/resource-policy: keep`, so neither pruning, deleting the Application nor `helm uninstall` removes
  it. Delete it by hand to drop the data.
- The schema Job applies `files/schema.sql.tpl` through the `clickhouse` Service, and `clickhouse.backup` works as
  it does with the operator: both reach the server on `9440` over TLS as `otel_admin`.
- NetworkPolicies select the server's pods by `app.kubernetes.io/name: clickhouse` instead of the operator's
  `clickhouse.altinity.com/chi` label, and drop the operator's and the interserver rules. The server admits clients
  only on `9440`, Cerberus alone on `8443`, and the collector on `9363`, which it scrapes the same way.
- With `vault.enabled` on `clickhouse` (and its clients, which must agree), the server reads its users' passwords
  from Vault instead: the pod gets the Vault Agent Injector's annotations for every `clickhouse-<user>` password
  (pre-populate only, so a rotation is a restart), and the container starts through a shell that exports each file
  as the variable `users.d` reads, then runs the server. A missing file or an empty field stops it before it starts,
  rather than leave a user without a password.
- With `global.clickhouse.tls.vault: true` as well, the TLS material comes from Vault too, and nothing TLS-related
  is a Kubernetes object: `caConfigMap` and `serverSecret` keep their names but name Vault records, in the same
  shape as a Secret's (the CA is key `caKey` of record `caConfigMap`; the certificate and key are keys `tls.crt` and
  `tls.key` of record `serverSecret`; with `vault.secret`, the fields `<caConfigMap>-<caKey>`,
  `<serverSecret>-tls.crt` and `<serverSecret>-tls.key`). The server's agent writes its certificate and key, and the
  agent of every client (and of the schema Job and backups) writes the CA bundle, which the client verifies
  against exactly as before. Every one of them must be on Vault; one that isn't fails the render. Rotation is a
  restart ([the runbook](docs/runbook.md#rotating-credentials-and-the-certificate)).

Running it (first install, restart, upgrade, rollback, credential and certificate rotation, pausing a failing
Application, sizing and backup) is
[the runbook's Operating a standalone ClickHouse](docs/runbook.md#operating-a-standalone-clickhouse). Bringing it into an existing tenant
namespace, in order and with the checks only the site can make, is
[the runbook's Tenant rollout checklist](docs/runbook.md#tenant-rollout-checklist).

#### On Vault

A platform that delivers secrets only through the Vault Agent Injector runs the standalone profile with no
Kubernetes Secret, ExternalSecret or certificate Secret at all. The `tenant-vault` environment
([`values-tenant-vault.yaml`](cluster-configs/overrides/values-tenant-vault.yaml)) is that profile, and the file
to copy for such a site:

- `global.vault` on for every app, reading one record (`secret: OBS_SECRET`) with a Kubernetes auth `role`, and
  the agent's resource annotations, which a namespace with a quota needs on every injected pod.
- `global.externalSecrets.enabled: false`, stated: the render refuses an app with both mechanisms.
- `global.clickhouse.tls.vault: true`: the server's certificate and key and the clients' CA bundle are Vault fields.
- `global.networkPolicy.vault`: where the agents reach Vault, since the policies deny other egress.
- `global.istio.dataplaneMode: ambient` and `global.quota.requireLimits: true`, with a CPU limit on every container.

`make cluster/preflight ENV=<env>` lists every Vault field it needs. It is held to the same checks as `standalone`
and to the quota check, and `make test/e2e ENV=tenant-vault` deploys it on kind (CI on PRs labelled `restricted`):
`scripts/kind-platform.bash` installs Istio in ambient mode, Vault in dev mode and its Agent Injector (outside the
mesh, at pinned versions), enables Kubernetes auth with the `observability` role bound to the namespace's
ServiceAccounts and allowed to read only `OBS_SECRET`, and writes that record with a field for every entry
`scripts/secret-records.bash` lists: random passwords, and the throwaway certificate, key and CA. No Kubernetes
Secret is created. The run makes the `standalone` checks, reading every credential from Vault, and fails when a pod
that asks for the agent wasn't injected, a pod reads a ClickHouse password through a `secretKeyRef`, or the
namespace holds a `clickhouse-<user>` Secret. The quota itself isn't stood up on kind.

`make check/restricted` holds `standalone` to everything [a restricted namespace](#a-restricted-namespace) is held
to, and, as for an external ClickHouse, fails on a ClickHouseInstallation, a `clickhouse-operator` Application, or
anything that selects the operator's pods.

To try it on kind, run `make cluster/up ENV=standalone` or `make test/e2e ENV=standalone` (with
`REVISION=<branch>` for a pushed branch). As for `restricted`, it installs Istio and `scripts/kind-platform.bash`
plays the platform team, but installs no operator: it generates a throwaway CA and a certificate for `clickhouse`
with openssl, never written to the repository, and creates the `clickhouse-tls` Secret and the `platform-ca-bundle`
ConfigMap from them. The e2e run makes the same checks as for `restricted`, with the server's private key among the
Secret values it looks for, and also checks that there is no operator or ClickHouseInstallation CRD, that the
schema Job completed, that the server listens on no plaintext client port (`9000`, `8123`, `9004`, `9005`, `9009`),
and that every native query in `system.query_log` arrived over TLS, including the collector's, the readers' and
the schema Job's (Cerberus's arrive over HTTPS, there is no plaintext HTTP port, and the server's own flushes of
async inserts are left out). From a pod in the namespace, the schema Job's own client config accepts the server by `clickhouse` with the
platform's CA, and refuses it with another CA and by the name `clickhouse.observability.svc.cluster.local` the
certificate does not carry. CI runs it alongside `restricted`.

### An external ClickHouse

On a platform that runs ClickHouse as a service, the stack is a tenant: it consumes the service's ClickHouse and
runs no ClickHouse of its own, so it needs no operator, no CRD, no ClickHouseInstallation and no volume. The
`paas` environment ([`values-paas.yaml`](cluster-configs/overrides/values-paas.yaml)) is the supported profile for
that: [a restricted namespace](#a-restricted-namespace) with an external ClickHouse in place of the shared operator.
Copy it for a site of your own (`make env/new NAME=<env>`, then its keys):

```yaml
clusterScoped: false
global:
  clickhouse:
    external: true
    networkPolicyPeers: []                 # optional: the NetworkPolicy peers the endpoint resolves to
    tls:
      serverName: clickhouse.paas.example  # the name the server's certificate carries
      caConfigMap: platform-ca-bundle      # the platform's CA bundle, in this namespace
      caKey: ca.crt
  services:
    clickhouse: clickhouse.paas.example:9440
applications:
  otel-collector:
    values:
      rbac:
        scope: namespace
```

With `external: true`:

- The app-of-apps renders no `clickhouse-operator` Application, and the AppProject allows no CRD. Setting
  `applications.clickhouse-operator.enabled: true` as well fails the render.
- The `clickhouse` application renders only its schema Job and the ConfigMap with its SQL (see
  [Who applies the schema](#who-applies-the-schema)). `clickhouse.backup` fails the render, because backups are
  the service owner's.
- The collector, garmr sql-adapter, garmr and the schema Job all dial `global.services.clickhouse`, and Cerberus
  the same host's HTTPS port, `8443`, as for [a standalone ClickHouse](#a-standalone-clickhouse). Each
  connects over TLS and verifies the server's certificate against `tls.serverName` and the bundle in
  `tls.caConfigMap`. The render fails without either of them. There is no setting that skips verification, and
  no client presents a certificate of its own.
- NetworkPolicies allow that address's port, and `8443` for Cerberus, to `networkPolicyPeers` or, when it is empty, to any destination.
  They no longer allow the operator's pods. The collector no longer scrapes ClickHouse.
- `make helm/install` installs no operator, and `make cluster/preflight` checks the service contract below
  instead of a StorageClass and an operator.

`make check/restricted` holds `paas` to everything [a restricted namespace](#a-restricted-namespace) is held to.
For an external ClickHouse it also fails on a ClickHouseInstallation, a `clickhouse-operator` Application, or
anything that still selects the operator's pods (`clickhouse.altinity.com/chi`).

To try it on kind, run `make test/e2e ENV=paas` (with `REVISION=<branch>` for a pushed branch; CI runs it on PRs
labelled `restricted`). `scripts/kind-platform.bash` plays the service owner: it runs this repository's `clickhouse`
node in standalone mode in a `clickhouse-paas` namespace outside the mesh, with a certificate for
`clickhouse.paas.example` from a throwaway CA and the users the stack's Secrets name, and adds a CoreDNS rewrite so
that host resolves to it. The tenant namespace gets only the CA ConfigMap. The e2e run makes the `restricted`
checks, checks there's no ClickHouse and no ClickHouseInstallation CRD in the tenant and that its schema Job
completed against the external server, and runs `scripts/acceptance.bash`.

#### The ClickHouse service contract

The tenant supplies connection references and application configuration. Everything else is the service owner's.

**What the service owner provides:**

| What | Where the stack reads it | Notes |
| --- | --- | --- |
| A native-protocol TLS endpoint, `host:port` | `global.services.clickhouse` | Usually port `9440`. Plaintext is not supported. |
| The certificate's name | `global.clickhouse.tls.serverName` | Every client checks it against the certificate, and sends it as SNI. |
| The CA bundle that signed the certificate | a ConfigMap in the stack's namespace, named by `global.clickhouse.tls.caConfigMap`, key `caKey` | The platform puts it there. A CA certificate is public, so a ConfigMap is enough. The tenant never creates or holds a certificate. |
| Network reach from the namespace to the endpoint | `global.clickhouse.networkPolicyPeers`, optional | Under Istio with `outboundTrafficPolicy: REGISTRY_ONLY`, the platform also needs a ServiceEntry for the host. The stack's own NetworkPolicies only allow the traffic. |
| ClickHouse `26.9` | | The version the schema and every client are tested against. |
| An embedded or external Keeper, with `keeper_map_path_prefix` set | | For garmr's KeeperMap table. |
| Retention, backup and restore, upgrades, capacity, and incident response for the server | | The tenant's TTLs (`global.retention`) apply only to its own tables. |

**One identity per workload.** The service owner creates each user with these grants and gives the tenant its
password as a Secret in the stack's namespace, key `password`. The usernames are fixed: the clients and the schema
name them.

| Secret | User | Grants | Read by |
| --- | --- | --- | --- |
| `clickhouse-writer` | `otel_writer` | `INSERT ON otel.*` | the collector |
| `clickhouse-reader` | `otel_reader` | `SELECT ON otel.*`, `otel_baseline.*`, `otel_slo.*`, `otel_rollup.*`, `system.view_refreshes`, `system.disks` | Cerberus, garmr sql-adapter, Grafana's rollups datasource |
| `clickhouse-garmr` | `otel_garmr` | `SELECT, INSERT, ALTER UPDATE, ALTER DELETE ON garmr.*`, `SELECT ON otel.*`, `otel_features.*`, `otel_baseline.*` | garmr serve |
| `clickhouse-analyst` | `otel_analyst` | `SELECT ON otel.*`, `otel_baseline.*`, `otel_features.*`, `otel_slo.*`, `otel_rollup.*`, `INSERT ON otel_ml.*`, under limits of the service owner's choosing | notebooks and jobs, not a workload |
| `clickhouse-admin` | `otel_admin` | only if the service owner delegates migrations: create and alter tables, views and databases in `otel`, `otel_features`, `otel_ml`, `otel_baseline`, `otel_slo`, `otel_rollup` and `garmr`, and be the definer of their views | the schema Job |

`files/server.yaml.tpl` in the `clickhouse` node is the reference for these grants: it is what the
in-cluster ClickHouse creates, with the operator or standalone. The database names are fixed too. Ask for them on a ClickHouse service the tenant
does not share, or one where the tenant owns those seven databases.

#### Who applies the schema

By default the schema Job applies `files/schema.sql.tpl` to the service as `otel_admin`, over the same verified
TLS, whenever the rendered SQL changes. That requires the service owner to delegate the migration identity
above. Every statement is idempotent, so the Job can run again at any time.

When the service owner applies the schema instead, set `applications.clickhouse.enabled: false`. The Job and its
ConfigMap are then not rendered, and preflight stops asking for `clickhouse-admin`. Hand the service owner the
SQL from `make render ENV=<env>` (the `clickhouse-schema` ConfigMap in `dist/manifests/<env>/`) for every change
to it. Nothing in the stack creates a table: the collector (`create_schema: false`) and Cerberus
(`CERBERUS_AUTO_CREATE_SCHEMA: "false"`) never do.

#### Preflight

`make cluster/preflight ENV=<env>` checks the contract from the tenant's side and reads no Secret's data:

- the CA ConfigMap exists, with a PEM certificate under `caKey`;
- `clickhouse-writer`, `clickhouse-reader` and `clickhouse-garmr` exist when the apps that read them are enabled;
- `clickhouse-admin` exists when the schema Job is enabled.

It does not connect to ClickHouse: the machine running it may not be able to reach the endpoint.

#### What a tenant gives up

- **The collector sees only its namespace,** as in [a restricted namespace](#a-restricted-namespace): no
  `kubeletstats`, no node metrics, and Kubernetes state and events for this namespace only. The table under
  [Collector RBAC](#collector-rbac-cluster-wide-or-one-namespace) lists each signal. Node and kubelet metrics
  reach the stack only if the platform sends them in over OTLP.
- **ClickHouse's own metrics are the service owner's.** The collector scrapes no external server, so the Stack
  health dashboard's ClickHouse panels are empty, and vmalert's `ClickHouseInsertsFailing`,
  `ClickHouseMemoryLimitRejects` and `ClickHouseTooManyParts` never fire. The collector's export failures
  (`CollectorExportFailing`) still show a ClickHouse the tenant can't write to.
- **No backups or restores** from the stack. Ask the service owner.

#### garmr and TLS

garmr serve and garmr sql-adapter read `CLICKHOUSE_TLS_ENABLED`, `CLICKHOUSE_TLS_CA_FILE` and
`CLICKHOUSE_TLS_SERVER_NAME`, which the stack sets as for the other clients, from garmr `v0.3.0`
([benhastings/garmr#8](https://github.com/benhastings/garmr/pull/8)). Don't pin either node to an older release
in `paas`: those ignore the variables and dial in plaintext, and the native protocol's Hello carries the password,
so it crosses the wire before the connection fails.

### A cluster without internet access

Of the running stack, only Grafana reaches the internet: by default it downloads its plugins, the Drilldown apps
and the ClickHouse datasource, from grafana.com each time it starts, and checks grafana.com for updates. Where it
can't, build an image with the plugins in it and run Grafana `offline`.

`images/grafana/Dockerfile` downloads each plugin's zip from grafana.com, unzips it, and copies it into the
distroless Grafana image at `/opt/grafana/plugins`. It reads nothing from this repository, so build it wherever
you can reach Docker Hub and grafana.com and push it to a registry your cluster can reach:

```bash
docker build -t registry.example/observability/grafana:13.2.2 images/grafana
docker push registry.example/observability/grafana:13.2.2
```

The versions are build arguments (`GRAFANA_VERSION`, `CLICKHOUSE_VERSION`, `METRICS_DRILLDOWN_VERSION`,
`LOGS_DRILLDOWN_VERSION`, `TRACES_DRILLDOWN_VERSION`), defaulting to the ones the chart runs. For arm64 nodes, build
with `--platform linux/arm64`: the ClickHouse datasource's backend is a binary per platform. Grafana checks every
plugin's signature when it loads it. Then point the environment at the image:

```yaml
applications:
  grafana:
    values:
      offline: true
      deployment:
        containers:
          grafana:
            image:
              repository: registry.example/observability/grafana
              tag: 13.2.2
```

`offline` points Grafana at the plugins in its image, installs nothing, and turns off the update checks, usage
reporting and news feed, so Grafana opens no connection to the internet; with `global.networkPolicy.enabled` its
only egress on 443 is then the OAuth provider. The render fails on `offline` with the upstream image, which has no
plugins, or with `pluginsClaim`, which only caches downloads.

Grafana is the first part of an isolated install, not all of it. Argo CD still pulls this repository
(`repoURL`) and the bootstrap pulls its chart from `argoproj.github.io`; on a cluster without GitHub, mirror both
and point `values-<env>.yaml` and `app-of-apps-<env>.yaml` at the mirror.

## Design decisions

### Span metrics: the collector's `spanmetrics` connector, not a ClickHouse materialized view

Both were considered. The connector was chosen because:

- **It counts before sampling.** The connector sees every span as it passes through the collector. A materialized view only sees spans that were actually stored, so any trace sampling would make request and error counts wrong.
- **Its output works in Grafana as-is.** It produces standard counter and histogram series, with trace-ID exemplars. Those are exactly what PromQL `rate()` and `histogram_quantile()`, and therefore Grafana's RED dashboards, expect through Cerberus.
- **A view is a poor fit here.** A ClickHouse view fires once per insert batch, so it would produce fragmented delta rows rather than proper time series. It would also have to reproduce the exporter's histogram layout exactly, and that layout has changed between exporter versions.

**The trade-off:** the connector keeps counters in memory. With more than one collector replica, each replica produces its own series (distinguished by a `collector_instance_id` label), and a restart starts the counters over. PromQL `rate()` handles both. If you scale out, route spans to collectors by trace ID with the `loadbalancing` exporter.

**Cardinality.** Every distinct combination of a series' labels is its own series, and a histogram multiplies
that by its 13 buckets, so the dimensions are fixed: `service_name`, `span_name`, `span_kind`, `status_code`, and
`http.request.method`, `http.response.status_code` and `http.route`. Never `url.full`, `http.target` or
anything with an ID in it. A span name or route that carries an ID still slips through, so the connector tracks at
most `collector.spanMetrics.cardinalityLimit` combinations (5,000) and counts the rest in one series with
`otel_metric_overflow="true"`; vmalert's `SpanMetricsCardinalityLimitHit` names the service. Fix it in the
instrumentation, or with a `transform` processor that applies `set_semconv_span_name()` before the connector.

The `servicegraph` connector was also added, because Grafana's Tempo "Service Graph" view expects its metrics.

Resulting metric names, as queried through Cerberus:

- `traces_span_metrics_calls` — counter, labelled `service_name`, `span_name`, `span_kind`, `status_code`, plus `http_*` dimensions
- `traces_span_metrics_duration_bucket` / `_sum` / `_count` — histogram in milliseconds
- `traces_service_graph_request_total`, `traces_service_graph_request_failed_total`, and related metrics

### The schema and the ClickHouse users

The tables are written down in this repository, in
[`cluster-nodes/clickhouse/files/schema.sql.tpl`](cluster-nodes/clickhouse/files/schema.sql.tpl): the ClickHouse
exporter's **v0.152** layout, which Cerberus is validated against, plus the projections, indexes, materialized
columns and trace-ID view Cerberus adds. The latest exporter (v0.161) changed some column types (metrics
`TimeUnix` went from `DateTime64(9)` to `DateTime`), so neither the collector nor Cerberus creates tables:
the collector runs with `create_schema: false`, and Cerberus with `CERBERUS_AUTO_CREATE_SCHEMA=false`.

A Job in the `clickhouse` app, `clickhouse-schema-<hash>`, applies the file. It is named for the SQL it runs,
so it runs again only when the file or the retention changes, and every statement is idempotent. It runs in
Argo CD's wave after the installation is `Completed`, and the `clickhouse` Application is not Healthy until it
succeeds, so Cerberus and the collector start against tables that exist.

Each ClickHouse user does one job, with its own Secret (keys `username` and `password`):

| user | Secret | privileges | used by |
|---|---|---|---|
| `otel_admin` | `clickhouse-admin` | all | the schema Job and the backup CronJob |
| `otel_writer` | `clickhouse-writer` | `INSERT` on `otel.*` | the collector |
| `otel_reader` | `clickhouse-reader` | `SELECT` on `otel.*`, `otel_baseline.*`, `otel_slo.*`, `otel_rollup.*`, `system.view_refreshes` and `system.disks` | Cerberus, garmr sql-adapter, Grafana's rollups datasource |
| `otel_analyst` | `clickhouse-analyst` | `SELECT` on `otel.*`, `otel_baseline.*`, `otel_features.*`, `otel_slo.*` and `otel_rollup.*`; `INSERT` on `otel_ml.*` | notebooks, ML jobs, ad hoc SQL |
| `otel_garmr` | `clickhouse-garmr` | `SELECT`, `INSERT`, `ALTER UPDATE` and `ALTER DELETE` on `garmr.*`; `SELECT` on `otel.*`, `otel_features.*` and `otel_baseline.*` | garmr serve |

A leaked collector password can't read telemetry, and a leaked Cerberus password can't write or change it.
The trace-ID materialized view runs as `otel_admin` (`SQL SECURITY DEFINER`), so an insert into `otel_traces`
needs no `SELECT`. `make test/e2e` checks each user is refused the others' work, and compares the deployed
tables with what the pinned Cerberus image prints for `cerberus migrate schema`.

`otel_analyst` is the user for anything that isn't the stack itself. It runs under its own settings profile and
hourly quota, both set by `clickhouse.analyst`. Each limit is also a constraint, so a session may lower it but
never raise it, and its `priority` of 10 puts its queries behind the collector's, Cerberus's and vmalert's.

| | `local` | `prod` |
|---|---|---|
| `max_memory_usage` per query | 256 MiB | 2 GiB |
| `max_execution_time` | 60 s | 300 s |
| `max_rows_to_read` per query | 200 million | 10 billion |
| `max_concurrent_queries_for_user` | 2 | 2 |
| quota per hour | 600 queries, 2 billion rows read, 30 min of execution | 600 queries, 100 billion rows, 2 h |

It writes only to `otel_ml`, for scores and predictions, which it can't create; `otel_admin` creates those tables.
A model writes its scores to `otel_ml.scores`, and each becomes a gauge series `ml:<model>:<signal>` that Grafana and vmalert read like the baselines. [docs/analysis.md](docs/analysis.md) has the data dictionary and a Python walkthrough: connecting, recipes, Parquet export and writing scores back. From a laptop, run
`kubectl -n observability port-forward svc/clickhouse 8123 9000`, then connect any ClickHouse client as
`otel_analyst` with the password from the `clickhouse-analyst` Secret.

`otel_features` holds tables shaped for models and notebooks, built by refreshable views every minute and kept
as long as the signal they come from:

| table | a row is | columns |
|---|---|---|
| `trace_summary` | one trace, written five minutes after its root span starts so the trace can finish | `TraceId`, `Start`, `DurationMs`, `RootService`, `RootOperation`, `RootRoute` (the root's `http.route`), `Spans`, `Errors`, `Services` |
| `log_templates` | one service's messages of one template in one minute | `Minute`, `ServiceName`, `SeverityText`, `Template` (numbers, UUIDs, IPs and hex IDs replaced by `<num>`, `<uuid>`, `<ip>`, `<hex>`), `TemplateHash`, `Count`, `Example` |

`otel_baseline.signal_1m` is the per-service-minute table: requests, error ratio, p95 latency and error logs.
For example, the share of failing traces per root operation over the last hour:

```sql
SELECT RootService, RootOperation, count() AS traces, round(avg(Errors > 0), 3) AS failing
FROM otel_features.trace_summary WHERE Start > now() - INTERVAL 1 HOUR GROUP BY ALL ORDER BY traces DESC
```

On kind each refresh reads about a minute's spans or logs: `trace_summary` 41,000 rows in 26 ms with 7 MiB,
`log_templates` 8,500 rows in 10 ms with 6 MiB. A trace whose root span is missing, or lasts longer than five
minutes, gets no row or a partial one, and the summary has no tree depth yet.

An AI agent reaches the telemetry the same way, through ClickHouse's MCP server
([`mcp-clickhouse`](https://github.com/ClickHouse/mcp-clickhouse), Apache-2.0) running next to the agent as
`otel_analyst`. The stack doesn't ship it ([#191](https://github.com/benhastings/clickhouse-observability-stack/issues/191)):
the analyst user and its limits are the stack's part. With the port-forward above, point the server at ClickHouse's
HTTP port:

```sh
export CLICKHOUSE_HOST=localhost CLICKHOUSE_PORT=8123 CLICKHOUSE_SECURE=false CLICKHOUSE_USER=otel_analyst
export CLICKHOUSE_PASSWORD="$(kubectl -n observability get secret clickhouse-analyst -o jsonpath='{.data.password}' | base64 -d)"
uv run --with mcp-clickhouse --python 3.12 mcp-clickhouse
```

An MCP client starts that command itself; give it the same environment, and keep the password out of any file
you commit. The agent gets three tools: `list_databases` (`otel` and `otel_baseline`), `list_tables`, which
returns each table's `CREATE` statement, so the schema is its context, and `run_query`. Queries run with
`readonly=1`; leave `CLICKHOUSE_ALLOW_WRITE_ACCESS` unset unless the agent should write scores into `otel_ml`.
The analyst profile still applies (memory, rows, execution time, two concurrent queries, the hourly quota), and
the server gives up waiting on a query after 30 seconds (`CLICKHOUSE_MCP_QUERY_TIMEOUT`). Outside a laptop,
reach ClickHouse over TLS (`CLICKHOUSE_SECURE=true`) rather than exposing its HTTP port. Tried on kind with
`mcp-clickhouse` 0.7.0 installed with pip (the `uv run` line is the project's own): it listed both databases and
the `otel` tables, answered a per-service error-ratio query, and gave up on a cross join after 30 seconds.

Retention is `global.retention` (`traces`, `logs`, `metrics`, in days), one setting for the whole stack. The
defaults keep traces 21 days, logs 14 and metrics 90; `dev` keeps 15 days of traces and 45 of metrics, and the
laptop profiles 7 days of each, for their 2 Gi volume. Two things read it, so they can't disagree: ClickHouse's
TTLs (the clickhouse node's schema), and Cerberus's `CERBERUS_PROM_METADATA_LOOKBACK`, which is how far
Grafana's metric and label pickers look back when they send no time range. Without that alignment the pickers
either miss metrics ClickHouse still has or scan days it has dropped. Set retention there, never on either app.
Keeping a subset of metrics, such as aggregated SLIs, longer than the raw samples is #274. A change rewrites each table's TTL without rewriting its parts:
data written before the change expires on the old TTL.

To change a table, edit its `CREATE` in the schema file and add an `ALTER ... IF [NOT] EXISTS` below it, so
installs whose table already exists get the change too.

Exporter v0.161 inserting into the v0.152 layout was tested: no insert errors, and Cerberus answers PromQL,
LogQL and TraceQL correctly over the result.

### Alert rules: vmalert, with ClickHouse SQL through garmr

vmalert evaluates the stack's alerting rules and sends what fires to Alertmanager. The rules are files in git,
`cluster-nodes/vmalert/files/rules/*.yaml`, in Prometheus rule format, except that each `expr` is **ClickHouse
SQL**. vmalert only speaks the Prometheus query API, so it queries
[garmr](https://github.com/benhastings/garmr)'s `sql-adapter`, which serves that API and answers each query by
running it in ClickHouse (vmalert runs with `-rule.validateExpressions=false` so it passes the SQL through).
vmalert still owns `for:`, labels, annotation templates, alert state and sending.

Why not the alternatives (#146):

- **Cerberus as the datasource** would limit rules to what PromQL can express, and make alerting depend on the
  query layer Grafana uses. Querying ClickHouse directly lets a rule use quantiles over any column, ClickHouse's
  time-series functions, and precomputed baselines.
- **ClickHouse's own Prometheus endpoints** need its `TimeSeries` table layout, not the exporter's
  `otel_metrics_*` tables.

A rule returns one row per alert: the column named `value` is the sample, and every other column is a label, so
group by every label column. `{time:DateTime64(3, 'UTC')}` is the evaluation time, bound as a query parameter.
The adapter runs every query with `readonly=2`, as `otel_reader`, cancelled after 30 seconds. A rule whose SQL
fails is `health: err` in vmalert's `/api/v1/rules`, with ClickHouse's message.

vmalert has no remote write here, so there are no recording rules and alert state lives in memory: a restart
waits out each rule's `for:` again. Precomputed series belong in ClickHouse views instead.

### Alert routing: one Alertmanager for every evaluator

Both rule evaluators send to the stack's Alertmanager, which is the one place alerts are grouped, silenced and
routed to receivers: vmalert through `-notifier.url`, and Grafana's starter rules (`alerts.enabled` on the
`grafana` app) through a contact point named `stack-alertmanager`. `alerts.contactPoint` replaces that contact
point with another Grafana integration. Grafana also has a read-only **Alertmanager** datasource, so its
alerting pages list every alert and silence in Alertmanager, vmalert's included.

Every rule, whichever evaluator runs it, carries the labels Alertmanager groups and routes on:

| label | values | meaning |
|---|---|---|
| `severity` | `critical`, `warning` | how urgently a person needs to look |
| `service_name` | the OpenTelemetry `service.name` | the service the alert is about; absent on stack-wide alerts |

Grafana's alerts also carry `grafana_folder` (`Observability stack`). `local` turns on Grafana's starter rules, which
are fixed thresholds (an error ratio above 5%); `prod` leaves them off, so vmalert's anomaly rules are the only ones.

### Anomaly baselines: computed by ClickHouse, read as series

Anomaly rules compare what is happening now with what is normal for this time of the week. Computing that inside
a rule would rescan weeks of samples on every evaluation, so ClickHouse computes it once, in refreshable
materialized views in the `otel_baseline` database (`cluster-nodes/clickhouse/files/schema.sql.tpl`, applied by
the schema Job and running as `otel_admin`):

| view | refresh | writes |
|---|---|---|
| `signal_1m_mv` | every minute | `otel_baseline.signal_1m`: each service's signals for the minute before last |
| `baseline_mv` | every hour | `otel_baseline.baseline`: per signal, service and hour of the week, the median and MAD (median absolute deviation) over the last `weeks` |
| `baseline_series_mv` | after `baseline_mv` | `otel.otel_metrics_gauge`: this hour's baseline, one sample a minute, as `baseline:<signal>:median`, `:mad` and `:samples` |

The signals, per service, are `requests_per_minute`, `error_ratio` and `latency_p95_ms` from its server spans,
and `error_logs_per_minute` from its logs at `ERROR` or above. `clickhouse.baselines.signals` on the `clickhouse`
app is the allowlist, `weeks` the history (4), and `enabled: false` creates none of it. Median and MAD are robust:
last Tuesday's outage doesn't become this Tuesday's normal.

Because the baseline is written back as series, Cerberus, dashboards and PromQL rules all see it with no new
datasource, for example `abs(x - baseline:error_ratio:median) / baseline:error_ratio:mad`, and SQL rules can read
`otel_baseline.baseline` directly (`otel_reader` may `SELECT` from it). The span-metrics dashboard draws request
rate against its baseline. A view's state is in `system.view_refreshes`; vmalert's `BaselineRefreshFailing` fires
when one fails, or hasn't succeeded for 10 minutes (signals) or 2 hours (baselines).

The views live outside `otel`, so the e2e schema comparison with Cerberus still covers exactly Cerberus's tables.
A view's query changes only with `ALTER TABLE ... MODIFY QUERY`: `CREATE ... IF NOT EXISTS` leaves an existing
one as it was. A minute the signal view misses (ClickHouse down) is simply missing from the baseline.

Cost, measured on a local `clickhouse-server:26.9.5.2` from `system.query_log` (kind's low-memory profile turns
the query log off), for 20 services and four signals:

| view | rows read | time | peak memory | rows written |
|---|---|---|---|---|
| `signal_1m_mv`, a minute of 200,000 server spans | 200,000 | 32 ms | 6 MiB | 60 |
| `baseline_mv`, four full weeks of `signal_1m` | 3.2 million | 183 ms | 135 MiB | 13,440 |
| `baseline_series_mv` | 13,500 | 22 ms | 28 MiB | 14,400 |

For the demo load (two services) `signal_1m` grows by 8 rows a minute, and the series view writes
2 × 4 × 3 × 60 = 1,440 gauge rows an hour.

### Service level objectives: computed by ClickHouse from server spans

Every service with server spans gets an availability SLO (the share of its server spans not in error) and a
latency SLO (the share no slower than a threshold), set on the `clickhouse` app:

```yaml
clickhouse:
  slo:
    windowDays: 28
    default: {availability: 0.95, latency: {thresholdMs: 1000, objective: 0.95}}
    services:
      checkout: {availability: 0.999, latency: {thresholdMs: 300}}   # any key, merged over default
```

A long window can't rescan raw spans on every evaluation: on kind, six hours of them took 1.25 s and a day ran
into ClickHouse's memory limit. So, like the baselines, ClickHouse rolls them up once, in the `otel_slo` database:

| object | what it is |
|---|---|
| `objectives` | `clickhouse.slo` as a view, one row per service under `services` and `''` for the default |
| `sli_1m_mv` → `sli_1m` | every minute, each service's requests, errors and spans slower than its threshold, for the minute before last; kept `windowDays` plus 7 days |
| `sli(at, minutes)` | each service's availability and latency over a window ending two minutes before `at` (the rollup's lag), with its objectives and burn rates |
| `budget(at)` | the error budget left over the last `windowDays`: 1 untouched, 0 spent, below 0 overspent |
| `series_mv` | every minute, after `sli_1m_mv`: `sli` and `budget` appended to `otel.otel_metrics_gauge` as `slo:*` series |

A burn rate of 1 spends exactly the budget over the window, and 14.4 spends 2% of a 28-day budget in an hour. Rules
read `sli` and `budget`, and `otel_reader` may `SELECT` from them:

```sql
SELECT service_name, availability, availability_burn_rate FROM otel_slo.sli(at = now64(3), minutes = 60)
```

Dashboards read the series `series_mv` writes from the same views, so they agree with the rules, and Cerberus serves
them with no new datasource: `slo:availability` and `slo:latency` (the SLI) and their `:burn_rate` with a `window`
label (`5m`, `1h`, `6h`, `3d` and `28d`), and `slo:availability:objective`, `:budget_remaining` and their latency
equivalents. The **SLOs** dashboard (Dashboards → Cerberus) shows each service's SLI, objective, budget left and
burn rates, budget and burn rate over time against the alert thresholds, and links to its span metrics.

A threshold change counts from the next minute the rollup writes; minutes already written keep the threshold they
were counted against. `enabled: false` creates none of it.

On `local` the default 95% availability is deliberately strict for payments, which fails 25% of requests by
design and about 87% during the demo load's 10-minute incident each hour, a 5× to 17× burn. checkout stays under
1×. The demo's server spans never pass 1 s, so neither service spends latency budget.

Cost, measured on a local `clickhouse-server:26.9.5.2` with 28 days of `sli_1m` for 20 services (806,400 rows,
1.1 MiB compressed): `budget` read every row in 28 ms with 9 MiB peak memory, a 3-day `sli` in 14 ms. The rollup
reads one minute of server spans, like `signal_1m_mv`. `series_mv` runs five `sli` windows a minute (144 ms on
kind with two services and a few hours of `sli_1m`) and writes 24 gauge rows per service, 2,880 an hour for the
demo load.

### Curated rollups: 13 months of SLIs and selected metrics

Raw metric samples keep `global.retention.metrics` (90 days). To compare a month with the same month last year
without keeping every sample that long, the `clickhouse` app rolls a curated set up into the `otel_rollup`
database, which keeps it for `global.retention.curatedMetrics` (400 days):

```yaml
clickhouse:
  rollups:
    fineDays: 35        # how long the 5-minute rollups stay; the hourly ones keep curatedMetrics
    metrics:            # metric names as stored, from the gauge and sum tables; every series of each is kept
      - k8s.node.cpu.usage
      - k8s.node.memory.working_set
```

| object | what it is |
|---|---|
| `service_5m`, `service_1h` | each service's server spans per bucket: requests, errors, spans slower than its SLO latency threshold, and a t-digest of their duration |
| `metric_5m`, `metric_1h` | each series of a metric in `curated_metrics` per bucket: min, max, sum, count and last value |
| `curated_metrics` | `clickhouse.rollups.metrics` as a view |
| `services_5m`, `services_1h` | the service rollups with their states merged: `requests`, `errors`, `slow`, `availability`, `latency` and `p50_ms` to `p99_ms` |
| `metrics_5m`, `metrics_1h` | the metric rollups merged: `min`, `max`, `sum`, `count`, `avg` and `last` |

The tables are `AggregatingMergeTree`s fed on insert by materialized views that run as `otel_admin`, not by
refreshes, so a late span lands in its own bucket and nothing is counted twice. The hourly tables are written from
the 5-minute ones and drop a month's partition at a time, so a month stays until its last hour is 400 days old.
Error ratios and SLIs are kept as counts, so any window's ratio is exact: sum the counts, then divide. For a
cumulative counter, `last` is its value at the end of the bucket; for a delta counter, `sum` is the bucket's increase.
The rollups start when the schema Job first creates them, so history already in the raw tables is not rolled up.
`latency` and `slow` need `clickhouse.slo` (without it, `slow` is 0). Adding a metric takes effect on the next
insert, and `enabled: false` creates none of it. `otel_reader` and `otel_analyst` may `SELECT` from them:

```sql
SELECT toStartOfMonth(bucket) AS month, service_name, sum(errors) / sum(requests) AS error_ratio
FROM otel_rollup.services_1h
WHERE bucket >= toStartOfMonth(now() - INTERVAL 12 MONTH)
GROUP BY month, service_name ORDER BY month, service_name
```

Cerberus serves only the `otel` tables, whose daily partitions expire at `global.retention.metrics`, so the 13-month
series can't be written back as `slo:*` and `baseline:*` are. Grafana reads them with SQL instead, through the
**ClickHouse (rollups)** datasource (uid `clickhouse-rollup`, the pinned
[ClickHouse plugin](https://grafana.com/grafana/plugins/grafana-clickhouse-datasource/)). It connects as
`otel_reader` with `otel_rollup` as its default database, to the native port, or to 9440 over TLS against
`global.clickhouse.tls`'s CA. The plugin verifies the certificate only under the host it dials, so with TLS the render
fails unless `tls.serverName` is the host of `global.services.clickhouse`. Its password is `clickhouse-reader`'s
(`password`): `$__env{CLICKHOUSE_READER_PASSWORD}` with Vault off, the agent's file through `$__file{}` with it on. Grafana expands environment
variables in provisioning values after reading the file, so a password containing `$` won't survive. The **Year over
year** dashboard draws requests per second, the error ratio, p95 latency and node CPU against the same window 52
weeks earlier, plus each service per month for the last 13 months. Its year-earlier lines stay empty until the
rollups are a year old.

Cost, measured on a local `clickhouse-server:26.9.5.2` with synthetic rollups (100 services and 1,000 series over
400 days of hours and 35 days of 5-minute buckets, after merges): a service bucket is 92 bytes with its t-digest
of 3,000 spans, and a metric series bucket 32 bytes. That is about **1.8 MB per service** (0.9 MB for each
resolution) and **0.63 MB per curated series** for the whole period, so 100 services and 1,000 node series take
about 0.8 GB. Each insert into `otel_traces`, `otel_metrics_gauge` and `otel_metrics_sum` also runs one small
`GROUP BY` over that insert.

### Slack: one thread per alert group

With `slack.enabled` on the `alertmanager` app, every alert but the Watchdog also goes to a Slack channel, one
thread per alert group (`alertname` and `service_name`). The first notification posts a message; later ones (more
alerts firing, or resolved) reply in its thread, and the first message is kept current (`post_updates_to_thread`
and `update_message`). The message prints each alert's summary and description, which for the anomaly rules
include the observed value and its baseline:

```text
[FIRING:1] ErrorRatioAnomaly · payments
🟠 payments: error ratio is 17.8 deviations above normal
payments errors on 91.17% of server spans; normally 25%.
```

It needs:

- **A Slack app** with a bot token (`xoxb-...`) that has the `chat:write` scope and is invited to the channel.
  Incoming webhooks can't thread.
- **The token** in the Secret `alertmanager-slack`, key `app-token`. Nothing in git creates it.
- **The channel** in `slack.channel`.
- **An Alertmanager with `post_updates_to_thread`**, merged upstream after v0.34.1 and not yet released.
  `make dev/slack` runs Alertmanager's moving `main` image for this. No environment pins it by digest,
  because quay.io deletes a `main` manifest once the tag moves on. Every environment stays on v0.34.1 and
  can't enable Slack until a release has it.

To try it on kind without committing anything, use the `dev/up` cluster:

```bash
make dev/up && make dev/load
SLACK_APP_TOKEN=xoxb-... make dev/slack SLACK_CHANNEL='#alerts-test'
```

The demo load's hourly payments incident (12 minutes after it starts) then opens an `ErrorRatioAnomaly` thread,
which gets a reply when it resolves. `make dev/apply APP=alertmanager` turns Slack off again. On an Argo CD
cluster, create the Secret yourself and set `slack: {enabled: true, channel: ...}` under
`applications.alertmanager.values` in the environment file, with the image tag `main` under
`deployment.containers.alertmanager.image` until a release has threads.

Alertmanager's `AlertmanagerNotificationsFailing` for Slack (a revoked token, a channel the app isn't in) is routed
to `route.receiver`, not back to Slack.

### garmr: one incident per alert group, with a Slack thread each

Alertmanager also sends every alert but the Watchdog to [garmr](https://github.com/benhastings/garmr) serve,
grouped by `alertname` and `service_name`, every minute while something changes. garmr keeps each group as an
incident from its first firing alert until none fire, all in ClickHouse:

- `garmr.open_incidents` holds the open incidents. It's a KeeperMap table, so ClickHouse runs an embedded Keeper
  (`clickhouse.keeper.embedded`), and opening an incident claims its group.
- `garmr.alert_events`, `incident_events`, `incidents` (one row per resolved incident), `notifications` and
  `enrichments` are the history, so time to acknowledge or resolve and which alerts nobody acknowledged are
  queries:

  ```sql
  SELECT service_name, count() AS incidents,
         quantile(0.5)(dateDiff('minute', opened_at, resolved_at)) AS p50_minutes_to_resolve,
         countIf(acknowledged_at IS NULL) AS never_acknowledged
  FROM garmr.incidents WHERE opened_at > now() - INTERVAL 7 DAY
  GROUP BY service_name
  ```

The schema Job creates the tables from `cluster-nodes/clickhouse/files/garmr.sql`, which is a verbatim copy of
garmr's `schema/garmr.sql` at the version the node runs (`clickhouse.garmr.enabled`). `garmr.enabled: false` on
the `alertmanager` app stops sending to it.

With `slack.enabled` on the `garmr` app, each incident is also one Slack thread:

- The first message shows the incident as it is now (status, alerts, who acknowledged it), and garmr edits it on
  every change.
- Replies in the thread record each change. The first reply is what the telemetry says about the service: new
  error-log templates, a failing trace, and its signals against their baseline.
- **Acknowledge**, **Silence 1h** (an Alertmanager silence on the group's labels) and **Resolve** arrive over Slack's
  Socket Mode, so nothing reaches into the cluster from Slack.

It needs a Slack app with Socket Mode and Interactivity on, a bot token (`xoxb-...`, `chat:write`, invited to
the channel) and an app-level token (`xapp-...`, `connections:write`). garmr's README has a manifest that creates
one. To try it on kind, keep each token in a file and run:

```bash
make dev/up && make dev/load
SLACK_BOT_TOKEN_FILE=~/.config/garmr/slack-bot-token SLACK_APP_TOKEN_FILE=~/.config/garmr/slack-app-token \
  make dev/garmr-slack SLACK_CHANNEL=C0123456789
```

That creates the Secret `garmr-slack`, turns on garmr's Slack and turns off Alertmanager's own Slack threads (one
thread per incident is enough). The demo load's hourly payments incident then opens a thread with its
enrichment, which resolves on its own 10 minutes later. On an Argo CD cluster, create `garmr-slack` yourself and
set `slack: {enabled: true, channel: <ID>}` under `applications.garmr.values`.

### The alerting pipeline watches itself

- **Watchdog:** a vmalert rule that always fires. Alertmanager sends it every minute to the `heartbeat`
  receiver, which has no integrations until a site points it at a dead man's switch service (a `webhook_configs`
  entry). If vmalert stops evaluating, or loses ClickHouse or Alertmanager, the heartbeats stop and that service
  raises the alarm.
- **Notifier health:** the collector scrapes Alertmanager's `alertmanager_notifications_total` and
  `alertmanager_notifications_failed_total` (per `integration`) into ClickHouse, and vmalert's
  `AlertmanagerNotificationsFailing` fires when any integration failed to deliver in the last 10 minutes. It
  carries the failing `integration` as a label, so a site with two receivers routes it to the one that isn't
  failing.
- **ClickHouse disk:** `ClickHouseDiskFilling` (above 80% for 15 minutes, warning) and `ClickHouseDiskFull`
  (above 90% for 5 minutes, critical) read `system.disks`, so they work on any volume, including kind's hostPath
  one, and run in `prod`, where Grafana's starter rules are off. A full disk stops inserts, and the collector
  drops telemetry once its queue fills.
- **The telemetry pipeline:** over the series [Stack health](#stack-health-the-pipeline-watching-itself)
  scrapes, each threshold relative to the component's own limit, so `local` and `prod` need no values:

  | rule | fires when | severity |
  |---|---|---|
  | `CollectorRefusingData` | a receiver refused items in 10 minutes, for 5 | warning |
  | `CollectorMemoryLimiterRefusing` | `memory_limiter` refused items (the Go heap is past its soft limit, 55% of the container), for 5 minutes | warning |
  | `CollectorMemoryNearLimit` | a collector's working set is above 80% of its container limit for 10 minutes | warning |
  | `CollectorExportFailing` | an exporter dropped items after its retries, or couldn't queue them, for 5 minutes | critical |
  | `CollectorExportQueueFull` | an export queue is more than 80% full for 5 minutes | warning |
  | `ClickHouseInsertsFailing` | more than 1% of a replica's inserts failed over 10 minutes, for 10 | warning |
  | `ClickHouseMemoryLimitRejects` | a replica refused more than 10 queries or inserts with `MEMORY_LIMIT_EXCEEDED` in 10 minutes, for 10 | warning |
  | `ClickHouseTooManyParts` | a partition has more than 1000 active parts (inserts slow down; at 3000 they fail) for 10 minutes | warning |

  Each description says where to look next. A malformed OTLP batch is rejected with a 400 before the collector
  counts it, so `refused` means data the collector read and turned away, usually from `memory_limiter`.

### Anomaly rules: alert on a change from normal

vmalert's default rules, `cluster-nodes/vmalert/files/rules/anomaly.yaml`, alert when a service is behaving
unlike itself, not when it crosses a number someone picked. Each reads the parameterized view
`otel_baseline.anomaly(at)`: per service and signal, the observed value over the last 5 minutes (from the raw
spans and logs, so no refresh lag), the expected median and MAD, and the robust z-score
`(observed − median) / (1.4826 × MAD)`. The expected value is the hour-of-week baseline once it has two weeks of
samples for that hour, and until then the hour before the last 5 minutes, so a new install or a new service is
covered within minutes.

| rule | fires when, for 5 minutes | guard |
|---|---|---|
| `RequestRateAnomaly` | \|z\| > 3, either way: a drop is often an outage upstream | normally at least 10 requests a minute |
| `ErrorRatioAnomaly` | z > 3 | at least 50 requests in 5 minutes, and the ratio above 5% |
| `LatencyAnomaly` | p95 latency z > 3 | at least 50 requests in 5 minutes |
| `ErrorLogAnomaly` | error logs a minute z > 3 | at least 5 a minute |
| `TelemetryAbsent` | a service that sent spans in the last hour sent none for 5 minutes | normally at least 1 request a minute |

Every rule also needs 8 baseline samples, and the denominator is floored (2 points of error ratio, 10% of the
median otherwise), so a perfectly steady signal doesn't make every wobble infinite. Each notification prints the
observed value and the baseline, which the annotations query from the same view through garmr.

`files/reference/anomaly.yaml` has the same rules in PromQL over the span metrics, as the classic
mean-and-standard-deviation rule against the last hour or the same hour last week. vmalert doesn't load it; it
says what the SQL means, and `make test/e2e` checks the error-ratio one agrees with ErrorRatioAnomaly on the
injected incident. The e2e waits for the demo load's first incident (12 minutes in), checks no anomaly fired
before it, then that ErrorRatioAnomaly fires for payments, prints both numbers, agrees with the PromQL (evaluated
5 minutes into the incident, before incident minutes enter the reference's hour of mean and deviation), and
resolves once the incident is over. That makes it the longest part of `make test/e2e`, about 30 minutes.

### SLO alerts: page on error budget burn

`cluster-nodes/vmalert/files/rules/slo.yaml` alerts on each service's SLOs (see **Service level objectives**),
with the SRE workbook's multi-window, multi-burn-rate rules over `otel_slo.sli`. A rule fires when both its long
and its short window burn faster than its rate: the long window says enough budget went, the short one that it's
still going, so a page stops soon after the burn does.

| severity | burn | windows | of a 28-day budget | for |
|---|---|---|---|---|
| `critical` | 14.4× | 1 h and 5 m | 2% in an hour | 2 m |
| `critical` | 6× | 6 h and 30 m | 5% in six hours | 2 m |
| `warning` | 1× | 3 d and 6 h | 10% in three days | 15 m |

There is one set for availability (`AvailabilityBudgetBurn`) and one for latency (`LatencyBudgetBurn`), labelled
`slo`, `severity`, `window` and `service_name`. A short window needs 10 requests. Each notification prints the
SLI over the long window, the objective, and the budget left. They run in every environment, `prod` included.

**Anomaly or SLO.** Anomaly rules ask "is this service unlike itself right now", which catches a change within
minutes, including one that spends no budget, such as a traffic drop. They are silent about a service that has
always been bad. SLO rules ask "are users getting what we promised", and page only when enough budget is going
that it matters. Page on SLO burn; treat anomalies as warnings that explain it, or that catch what the
objectives don't cover.

**On `local`, payments pages every hour by design.** At the 95% default its steady 25% errors are a 5× burn, so
the 1× ticket is always open. The demo load's 10-minute incident each hour pushes the last 30 minutes and 6 hours
past 6×, so the 6× page fires a few minutes into each incident and resolves about half an hour after it ends.
The 14.4× page doesn't fire: the hour stays near 7×. checkout raises nothing. `make test/e2e` checks all of this
on the first incident, which adds about 15 minutes after ErrorRatioAnomaly resolves.

### Alert history: every notification is a log in ClickHouse

Alertmanager's first route sends every alert to a `history` receiver (`continue: true`, so it then carries on to
the real receivers). History groups by every label, so each notification is one alert, and posts it to the
collector's `webhook_event` receiver on `otel-collector:8088/alertmanager` (`global.services.alertHistory`). The
collector's `logs/alertmanager` pipeline turns it into a log of service `alertmanager` in `otel_logs`, with the
alert's `alertname`, `severity`, `alert_service_name`, `status` (`firing` or `resolved`), `fingerprint`,
`starts_at`, and for a resolved alert `ends_at` and `duration_seconds`, as attributes. No new code and no new table:
what paged and how often is a LogQL query through Cerberus:

```text
sum by (alertname) (count_over_time({service_name="alertmanager"} | status="firing" [30d]))
```

The **Alert hygiene** dashboard counts notifications per rule, the median time to resolve, and the rules that
resolved more than three times (flapping), as input for tuning thresholds. The span-metrics dashboard marks
firing and resolved alerts as annotations. An environment that replaces Alertmanager's `route` or `receivers`
keeps the history route first and the `history` receiver, or the history stops.

### Stack health: the pipeline watching itself

The collector's `prometheus/stack` receiver scrapes the stack's own telemetry every 30 seconds into the same
tables, each job with a keep-list of the series a panel or rule reads:

| job | target | kept |
|---|---|---|
| `otel-collector` | its own `:8888` | items accepted, refused and failed per receiver; sent and failed per exporter; queue size and capacity; `memory_limiter` refusals; process RSS and Go heap |
| `clickhouse` | every ClickHouse pod's `:9363` (`config.d/prometheus.xml`), found through the Kubernetes API, labelled `k8s_pod_name` | inserts, inserted rows, failed inserts and selects, `MemoryTracking`, resident and cgroup memory, the most parts in one partition, running queries and merges, `MEMORY_LIMIT_EXCEEDED` and `TOO_MANY_PARTS` errors |
| `cerberus` | `global.services.cerberus` | request latency per route (`http_server_request_duration_seconds`) and `cerberus_queries_total` |

The **Stack health** dashboard (Dashboards → Cerberus) leads with the collector's memory: working set and RSS from
`kubeletstats` and its Go heap, against the container limit. `memory_limiter` (`limit_percentage: 80`,
`spike_limit_percentage: 25`) checks the Go heap: above its soft limit, 55% of the container limit, it refuses
data, and above its hard limit, 80%, it also forces garbage collection. On kind the heap peaked at 110 MiB in
an hour against a soft limit of 141 MiB. Below are items accepted, refused and failed per signal, and the export queue's fill. Then come
ClickHouse's memory against its container (tracked, resident and cgroup), inserts, insert and query errors, and
parts per partition, and Cerberus's latency per route and its requests by status.
On kind with the demo load the three jobs add about 210 rows a minute (12,600 an hour): Cerberus 94, the
collector 74 and ClickHouse 40, each counting its job's `up` and `scrape_*` series.

### Drilldown apps: stock Grafana, current versions

Cerberus's own Grafana image runs Grafana 12.2 with Metrics Drilldown 2.5.1 patched (it waits for a group-by
selection before building a label-value query), Traces 2.1.0 and Logs 2.5.0. The stack runs stock Grafana 13.2.2
with unpatched Metrics 2.5.1, Logs 2.6.0 and Traces 2.2.1 instead: no unsigned plugin, and a newer Grafana. The
e2e test makes the calls each app makes on first load, and Metrics Drilldown's group-by was checked by hand in a
browser, so the patch isn't needed for what the stack serves ([#185](https://github.com/benhastings/clickhouse-observability-stack/issues/185)).
Bumping an app or Grafana is a version bump like any other (see **Coupled versions** in `AGENTS.md`); if the
group-by breaks, Cerberus's pinned versions are the fallback.

### Sync order

Child apps carry sync waves:

| wave | app |
|---|---|
| 0 | operator (none with [a shared operator](#a-shared-clickhouse-operator)) |
| 1 | ClickHouse |
| 2 | Cerberus, garmr sql-adapter, garmr |
| 3 | collector, Grafana, Alertmanager, vmalert |
| 4 | demo-load |

The waves are set in `cluster-configs/app-of-apps/values.yaml`. Argo CD doesn't track child-app health by default, so `cluster-configs/argocd/values.yaml` adds two health checks:
- one that treats a child Application as healthy only when it's synced *and* healthy
- one that treats the ClickHouse installation as healthy only once the operator reports it `Completed`

On the very first install, expect a few minutes of retry noise from the schema Job, which logs `waiting for ClickHouse` until the server accepts `otel_admin`. Waves keep Cerberus and the collector behind it.

### Credentials

No password is committed to this repository. Each Deployment and DaemonSet declares the secrets it needs
once, under `secretEnv` (Secret name and key). Each environment picks **one mechanism** that produces them:

- **Kubernetes Secrets** (the default): each one becomes an env var read from a Kubernetes Secret with
  `secretKeyRef`. On kind, `make cluster/up` and `make dev/up` create those Secrets with random passwords
  before anything reads them. Elsewhere, you create them.
- **Vault** (`vault.enabled: true`): the pod gets [Vault Agent Injector](https://developer.hashicorp.com/vault/docs/platform/k8s/injector)
  annotations, and the agent writes each secret to a file. The app reads the file instead of an env var: Grafana
  uses `$__file{...}` in `grafana.ini` and its provisioning (not `GF_*__FILE`, which only the image's shell entrypoint
  reads, and the distroless image has none), the collector uses `${file:...}` in its config, and Cerberus reads
  `/etc/cerberus/cerberus.yaml`. The pod authenticates with its ServiceAccount, so `vault.role` (default: the app's
  name) must be a Vault Kubernetes auth role bound to it. The injector has to run in the cluster. With
  `global.networkPolicy.enabled`, set `global.networkPolicy.vault` too (`namespace` and `podLabels` for a Vault in
  the cluster, `cidrs` for one outside it, `port`, default `8200`), or the agent can't reach Vault and the pod waits
  in `vault-agent-init`; leave it empty only when a policy of the platform's already allows that egress.
- **External Secrets** (`global.externalSecrets.enabled: true`): the chart renders an `ExternalSecret` with the
  same name in place of each Secret a node declares under `secrets.<name>.external.keys`, so the pods read the
  same Secrets as with Kubernetes Secrets. The [External Secrets operator](https://external-secrets.io) and the
  store you name have to exist; the chart installs neither.

Mixing them is how credentials go missing: an app on Vault reads a record nobody wrote, while the Secret its
peer waits for never appears. So the render refuses it, and `make generate` and Argo CD's sync fail with a
message naming the app:

- **One app, one mechanism**: an app with both `vault.enabled` and `global.externalSecrets.enabled` fails. Grafana
  turns Vault on in its node, so an environment on External Secrets sets
  `applications.grafana.values.vault.enabled: false`.
- **ClickHouse and its clients agree**: `clickhouse` (the server and the schema Job), `cerberus`, `otel-collector`,
  `garmr` and `garmr-sql-adapter` must use the same mechanism. The app-of-apps render lists each one's mechanism
  when they don't.
- **The operator's ClickHouse is not on Vault**: the operator reads its users' passwords only from Kubernetes
  Secrets, so `vault.enabled` on `clickhouse` fails while the operator runs the server.
  [A standalone ClickHouse](#a-standalone-clickhouse) reads them from the Vault agent's files, and against
  [an external ClickHouse](#an-external-clickhouse) the node renders only the schema Job, which reads
  `otel_admin`'s password the same way, so with either `clickhouse` and its clients can all be on Vault.

The mechanism is the environment's secret owner's choice, made in its `values-<env>.yaml`:

```yaml
global:
  vault:
    enabled: true
    role: observability
    secret: OBS_SECRET            # optional: one parent record for every app, see below
```

```yaml
global:
  externalSecrets:
    enabled: true
    secretStoreRef:
      name: vault-backend         # kind defaults to ClusterSecretStore
    remotePath: observability     # each Secret is read from <remotePath>/<Secret name>
```

`make cluster/preflight ENV=<env>` renders the environment, names the mechanism each app uses, and lists every
record it needs before the first sync: the Secret names and keys, the Vault paths and fields, or the External
Secrets remote keys and properties. It prints names only, never a value.

#### The credential contract

Every record the stack reads, by mechanism. Vault reads `<vault.path>/<Secret name>` (default `secret/data`, KV
v2), one field per key; with `vault.secret` set, every app reads the one record `<vault.path>/<vault.secret>`
instead, and each key is the field `<Secret name>-<key>`. External Secrets reads
`<remotePath>/<Secret name>`, one property per key. A dash means the mechanism can't deliver it, so that record
stays a Kubernetes Secret.

| Secret | Keys | Read by | Vault field (`vault.secret: OBS_SECRET`) | External Secrets |
| --- | --- | --- | --- | --- |
| `clickhouse-admin` | `username`, `password` | ClickHouse; the schema Job and the backup CronJob (`password`) | `clickhouse-admin-password` | `observability/clickhouse-admin` |
| `clickhouse-writer` | `username`, `password` | ClickHouse; `otel-collector` (`password`) | `clickhouse-writer-password` | `observability/clickhouse-writer` |
| `clickhouse-reader` | `username`, `password` | ClickHouse; `cerberus`, `garmr-sql-adapter`, `grafana` (`password`) | `clickhouse-reader-password` | `observability/clickhouse-reader` |
| `clickhouse-analyst` | `username`, `password` | ClickHouse; notebooks and jobs | `clickhouse-analyst-password` (standalone server) | `observability/clickhouse-analyst` |
| `clickhouse-garmr` | `username`, `password` | ClickHouse; `garmr` (`password`) | `clickhouse-garmr-password` | `observability/clickhouse-garmr` |
| `clickhouse-backup` | `access_key`, `secret_key` | the backup CronJob, with `clickhouse.backup` | `clickhouse-backup-access_key`, `clickhouse-backup-secret_key` | - |
| `clickhouse-tls` (`tls.serverSecret`) | `tls.crt`, `tls.key` | the standalone ClickHouse server | `clickhouse-tls-tls.crt`, `clickhouse-tls-tls.key`, with `global.clickhouse.tls.vault` | - |
| `platform-ca-bundle` (`tls.caConfigMap`, a ConfigMap) | `ca.crt` (`tls.caKey`) | every ClickHouse client, with TLS | `platform-ca-bundle-ca.crt`, with `global.clickhouse.tls.vault` | - |
| `clickhouse-operator-credentials` | `username`, `password` | the ClickHouse operator | - | `observability/clickhouse-operator-credentials` |
| `grafana-admin` | `admin-user`, `admin-password` | `grafana` | `grafana-admin-admin-user`, `grafana-admin-admin-password` | `observability/grafana-admin` |
| `grafana-oauth` | `client-secret` | `grafana`, with `auth.genericOauth` | `grafana-oauth-client-secret` | - |
| `otel-collector-auth` | `token` | `otel-collector`, with `collector.auth` | - | - |

Without `vault.secret`, the Vault column is the record `<vault.path>/<Secret>` with the keys as fields. An entry
can name its own field with `vault.field` (`helm-templates/common/README.md`).

Changing a secret doesn't restart the pods that read it, because the chart never sees its value. For a
Kubernetes Secret, set `deployment.reloader: true` on the app and run
[Stakater Reloader](https://github.com/stakater/Reloader) in the cluster; the stack doesn't install it. For a
secret rotated in Vault, roll the app with `make cluster/restart APP=<app>`.

### Service mesh: Istio or plain Kubernetes

`global.mesh` picks how the stack runs in the cluster. It defaults to `istio`; `local` sets `kubernetes`,
because kind runs no mesh. Under Istio, `global.istio.dataplaneMode` picks how pods join it: `sidecar` (the
default) or `ambient`.

- **`istio`, sidecar mode**: every destination namespace is labelled `istio-injection: enabled` (the generated Applications
  set it through Argo CD's `managedNamespaceMetadata`; `make helm/install` labels the namespaces itself; in
  [a restricted namespace](#a-restricted-namespace) the platform team does), the
  operator-created ClickHouse pods ask for a sidecar too, and each app's Service gets a DestinationRule with
  `ISTIO_MUTUAL`. PeerAuthentication stays at the mesh default, so plaintext is still accepted; the stack also
  works with `STRICT`, which the Istio profile below checks. One connection stays outside the mesh: the operator
  reaches ClickHouse's HTTP port 8123 directly, because its ClickHouse user only accepts the operator pod's own
  IP and a sidecar would present `127.0.0.6`. With `global.exposure`, each app also gets a Gateway and a
  VirtualService.
- **`istio`, ambient mode** (`global.istio.dataplaneMode: ambient`): no pod has a sidecar. The node's ztunnel
  carries every connection over HBONE (port 15008) with mTLS. The namespaces are labelled
  `istio.io/dataplane-mode: ambient` instead, by Argo CD, `make helm/install`, or in a restricted namespace by
  the platform team. No DestinationRules are rendered, since ztunnel uses mTLS regardless, and the ClickHouse
  pods and the schema Job ask for nothing. The operator's connection to 8123 stays in the mesh: ztunnel keeps the
  operator pod's own address as the source. With `global.networkPolicy.enabled`, every rule that allows pods or
  namespaces gets an HBONE copy between the same peers, and kubelet's probes are let in from ztunnel's
  `169.254.7.127`. `global.istio.waypoint.name` (and `.namespace`) points every Service at a waypoint the
  platform runs, for L7 policy (`istio.io/use-waypoint`). The stack never renders a waypoint, because that
  needs the Gateway API CRDs. Exposure still uses the ingress gateway's Gateway and VirtualService. What the
  platform provides: istio-cni and ztunnel on every node, the namespace label in a restricted namespace, and any
  waypoint.
- **`kubernetes`**: none of that, and exposure renders an Ingress.

`global.exposure.api` picks how exposure is rendered, apart from the mesh: `istio` (an Istio Gateway and
VirtualService per app, the default under Istio), `ingress` (the default without it) or `gateway-api`. With
`gateway-api`, each exposed app gets an HTTPRoute for its host, attached to the Gateway API Gateway the platform
runs, which is how a platform in ambient mode usually offers ingress. `global.exposure.gateway.name` and
`.namespace` name that Gateway, and `.sectionName` picks one of its listeners. The stack never renders the Gateway:
it, its TLS certificate and DNS for the hosts are the platform's, and its `allowedRoutes` has to admit the stack's
namespace. `tls.credentialName` isn't used then, so set `global.exposure.scheme: https` when the Gateway terminates
TLS, for Grafana's root URL. `MESH=ambient` on kind exposes Grafana and OTLP this way, through a shared
`platform-gateway`.

`make cluster/preflight` fails when the mesh is `istio` and Istio's CRDs are missing.

To try the mesh on kind, add `MESH=istio` to `make cluster/up` or `make test/e2e`. It installs Istio 1.30.5 (istiod
and an ingress gateway) first, then deploys `local` with `tests/mesh/local-istio.values.yaml` merged over its
values: `mesh: istio`, and Grafana and OTLP exposed through the gateway at `grafana.127.0.0.1.sslip.io` and
`otlp.127.0.0.1.sslip.io` over plain HTTP, with Grafana's generic OAuth on and pointed at a placeholder provider.
The e2e run then checks that the apps have sidecars, reaches Grafana, follows a signed-out visitor through the
gateway to the provider's sign-in URL, sends a span through the gateway, and repeats that with
`PeerAuthentication` `STRICT`. The kind node needs
about 3.2 GiB this way, against 2.4 GiB without the mesh. `MESH=ambient` does the same with Istio in ambient mode
(istio-cni and ztunnel too) and `tests/mesh/local-ambient.values.yaml`, which also turns network policies on: it
checks that no pod has a sidecar and that ztunnel redirects every pod, so every query crosses the policies over
HBONE. CI runs both, side by side, on pull requests labelled `mesh` and on demand (`.github/workflows/e2e-mesh.yml`).

### Collector RBAC: cluster-wide or one namespace

The collector reads Kubernetes for four things: `k8sattributes` (the pod, workload and node on every span, log
and metric), `k8s_cluster` (pod phase, restarts, replicas, node conditions), `k8sobjects` (events as logs) and
`kubeletstats` (CPU, memory, filesystem, network and volumes from the kubelet). By default it does all four
cluster-wide, through a ClusterRole and ClusterRoleBinding, and every environment here, `local` included, keeps
that.

A namespace that forbids cluster-scoped RBAC sets one key on the `otel-collector` app:

```yaml
applications:
  otel-collector:
    values:
      rbac:
        scope: namespace
```

`rbac.scope` is a `common` key, so the RBAC and the collector's config follow the same switch:

- **RBAC:** no ClusterRole or ClusterRoleBinding is rendered. The Role in the release namespace grants the
  k8s_cluster Lease plus `rbac.namespaceRules`, the namespaced half of the cluster rules: pods, services,
  replication controllers, resource quotas, the `apps`, `batch` and `autoscaling` workloads, and events.
- **`k8sattributes`** sets `filter.namespace` to the release namespace, so it watches only that namespace's pods.
- **`k8s_cluster`** sets `namespaces` to the release namespace, and stops reporting node conditions and
  allocatable.
- **`k8sobjects`** watches only the release namespace's events.
- **`kubeletstats`** is off: the kubelet's `nodes/stats` is cluster-scoped, and no Role can grant it. The agent
  DaemonSet runs only `kubeletstats`, so the render fails if `collector.agent.enabled` is set too.

OTLP ingest, the span-metrics and service-graph connectors, the export to ClickHouse, Alertmanager's history,
and the scrape of the collector, ClickHouse, Cerberus, garmr and Alertmanager all work as before. What is lost:

| Signal or metadata | Cluster-wide | `scope: namespace` |
| --- | --- | --- |
| `k8s_node_*`, `k8s_pod_*`, `container_*` CPU, memory, filesystem and network, and pod volume usage (`kubeletstats`) | every node the gateway or agent reaches | none |
| Kubernetes dashboard: the Nodes row, Top memory, Top CPU, memory by namespace, and the usage half of usage against requests | yes | empty |
| The service dashboard's Resources row: CPU and memory usage | yes | empty; requests, limits and restarts remain for the release namespace's pods |
| vmalert's `CollectorMemoryNearLimit` (reads the collector's working set from `kubeletstats`) | fires | never fires |
| Node conditions and allocatable (`k8s_node_condition_*`, `k8s_node_allocatable_*`) | yes | none |
| Pod phase, container restarts, requests and limits, workload replicas, HPAs, jobs, quotas (`k8s_cluster`) | every namespace | the release namespace |
| Namespace phase (`k8s_namespace_phase`) | yes | none |
| Kubernetes events as logs of `kubernetes-events`, and the service dashboard's events annotation | every namespace | the release namespace |
| `k8s.pod.name`, `k8s.deployment.name` and the other pod attributes `k8sattributes` adds to OTLP | senders in any namespace | senders in the release namespace; others keep only what they set themselves |

A sender outside the release namespace can still set its own `k8s.*` resource attributes, for example with the
OpenTelemetry SDK's `OTEL_RESOURCE_ATTRIBUTES` and the downward API. `rbac.scope: namespace` changes only the
collector; the ClickHouse operator's ClusterRole and CRDs are separate.

### A namespace with a resource quota

A namespace whose `ResourceQuota` covers CPU and memory rejects any pod with a container that lacks a CPU or memory
request or limit, init containers, Jobs and Vault agents included. Set `global.quota.requireLimits: true` in the
environment's file (`restricted` and `paas` do), and `make check/manifests` (`scripts/check-quota.bash`) fails the
render of that environment on a container missing any of the four, and on a Vault-injected pod without
`vault.hashicorp.com/agent-requests-cpu`, `-requests-mem`, `-limits-cpu` and `-limits-mem` (set them under
`global.vault.annotations`). The production default has no CPU limit, so such an environment sets
`global.resources.limits.cpu` and, for ClickHouse's own containers, `clickhouse.resources.limits.cpu` and
`clickhouse.schema.resources.limits.cpu`, as `values-restricted.yaml` does. The check does not see what the mesh
injects: an Istio sidecar's resources come from the `sidecar.istio.io/proxy*` annotations or the mesh's defaults.

The `restricted` profile's budget, summed from `tests/golden/restricted` without sidecars:

| | CPU requests | CPU limits | Memory requests | Memory limits |
| --- | --- | --- | --- | --- |
| Steady state: 7 Deployments, one replica each, plus ClickHouse | 215m | 4.5 | 608Mi | 3840Mi |
| Schema Job, while it runs | +50m | +500m | +64Mi | +256Mi |
| Rollout surge: one extra pod per Deployment being rolled (the default `maxSurge` of 25% rounds up to one) | + that Deployment's own row | | | |

Size the quota for the steady state plus the largest single Deployment (Grafana: 25m, 500m, 96Mi, 1Gi) plus the
schema Job. Rolling several apps at once needs each of theirs on top, so sync them one wave at a time. Resize with
`global.resources`; the `paas` profile, with its larger Cerberus and collector, is the sum of its own file.

### Disk sizing

Compressed bytes per row on disk, indexes and projections included, measured on kind (ClickHouse 26.9.5.2)
after three days of the demo load (6 million spans, 4 million log records, 12 million metric samples):

| signal | tables | bytes per row |
|---|---|---|
| span | `otel_traces`, plus `otel_traces_trace_id_ts` for trace lookups | 88 |
| log record | `otel_logs` | 89 |
| metric sample | `otel_metrics_gauge` 11, `otel_metrics_sum` 51, `otel_metrics_histogram` 128 | 39 for the demo's mix |

```text
disk ≈ (spans/s × 88 × days_traces + logs/s × 89 × days_logs + samples/s × 39 × days_metrics) × 86400 × 1.5
       + (services × 1.8 MB + curated series × 0.63 MB) × 1.5
```

The second line is the 13-month rollups (**Curated rollups**), at the default `fineDays` and `curatedMetrics`: a few
hundred megabytes even for 100 services, so it rarely changes the volume's size.

The 1.5 is headroom: parts not yet merged compress less, merges need room for both old and new parts, and
`ClickHouseDiskFilling` warns at 80%. The default 320 Gi, at 21/14/90 days, covers about 400 spans/s, 300 log
records/s and 400 metric samples/s (about 304 GiB by the formula). **The formula is measured on the demo load
only:** #273 tests it on real telemetry, so treat it as a starting point. The demo's spans carry about 27 resource and 12 span attributes, and its
logs 26 resource and 15 log attributes, so a site whose telemetry carries more (or less) should re-measure with
the same query:

```sql
SELECT table, sum(rows) AS row_count, round(sum(bytes_on_disk) / sum(rows), 1) AS bytes_per_row
FROM system.parts WHERE active AND database = 'otel' GROUP BY table ORDER BY sum(bytes_on_disk) DESC
```

and the rates from the last hour, for example `SELECT count() / 3600 FROM otel.otel_traces WHERE Timestamp >
now() - INTERVAL 1 HOUR`.

`make measure/disk` runs both and the headroom check in one go, read-only, against the running ClickHouse
(`NAMESPACE`, `CLICKHOUSE_POD` and `WINDOW_HOURS`, 72 by default, adjust it). It prints bytes per row per table,
the span, log and metric-sample rates over the window, the blended bytes per metric sample, and the peak
`DiskUsed_default` from `system.asynchronous_metric_log` against the bytes the active parts hold. That ratio is
the real value of the 1.5. Run it on an environment that has ingested a real workload for at least a few days,
then replace the table above and the formula's figures with its output, name the workload next to them, and set
`clickhouse.storage` from the formula. **No real-workload measurement has been recorded yet**; the figures
above are still the demo load's.

### TraceQL latency over three weeks

`make test/traceql-latency` (run by hand, not in CI) starts a throwaway ClickHouse and Cerberus in Docker at the
versions this stack pins, applies the clickhouse node's schema, seeds `DAYS` (21) of synthetic three-span traces
(web → checkout → payments, 20 routes, 5% failing) at `RATE` (50) spans/s, and times each request three times
through Cerberus, with the rows ClickHouse read from `system.query_log`. On a 4-core, 16 GB laptop with
ClickHouse 26.9.5.2 and Cerberus 1.22.0 at their default settings (no container limits), 90.7 million spans,
3.5 GiB on disk:

| request | median | rows read |
|---|---|---|
| trace by ID, 10 days old | 0.06 s | 98 thousand |
| `{span.http.route="/checkout" && status=error}` over 1 h, limit 20 | 0.10 s | 1.6 million |
| the same over 24 h | 0.11 s | 1.7 million |
| the same over 21 d | 0.29 s | 4.1 million |
| `{span.http.route="/no-such-route"}` over 21 d, no match | 0.95 s | 30.2 million |
| `{} \| rate() by (resource.service.name)` over 24 h | 1.13 s | 14.0 million |

A search stops once it has its limit of traces, so a common match is fast at any range. A rare one reads what
the attribute indexes can't rule out: the bloom filters on the map columns skip about two thirds of three weeks
for a value that never occurs, under a second here. The trace-ID lookup table keeps trace by ID flat with age.
TraceQL metrics read every span in range. At `prod`'s 21-day retention none of this calls for a materialized
attribute column yet; re-run it at your own rate before deciding.

### Low-memory sizing

The defaults are production's. The laptop profiles (`local`, and `restricted` for its kind e2e) override the
five larger apps down to light local testing; every other container gets `global.resources` (32 Mi requested,
a 128 Mi cap) in both:

| component | production: memory request | production: cap | laptop: request | laptop: cap |
|---|---|---|---|---|
| ClickHouse | 8 Gi | 8 Gi | 256 Mi | 1.625 Gi (128 Mi of it for the embedded Keeper) |
| Grafana | 256 Mi | 1 Gi | 96 Mi | 1 Gi (peaks near 700 Mi with the Drilldown apps in use) |
| Cerberus (2 replicas in production) | 512 Mi | 2 Gi | 64 Mi | 384 Mi |
| Collector | 512 Mi | 2 Gi | 64 Mi | 256 Mi |
| Operator | 128 Mi | 512 Mi | 48 Mi | 192 Mi |
| Alertmanager, vmalert, garmr, garmr sql-adapter, demo load | 32 Mi | 128 Mi | 32 Mi | 128 Mi |
| Collector agent (off; per node when on) | 32 Mi | 128 Mi | 32 Mi | 128 Mi |

The collector agent is a DaemonSet that is off in every environment, so it is not in the 2.4 GB measured on kind. Turning it on adds one pod per node at the sizes above.

With `clickhouse.lowMemory: true`, which the laptop profiles set, ClickHouse also gets a `config.d/low_memory.xml` (from `cluster-nodes/clickhouse/files/server.yaml.tpl`) with:
- a fixed memory cap at 90% of the container (`max_server_memory_usage_to_ram_ratio`,
  `memory_worker_dynamic_hard_limit: false`)
- small caches
- fewer background threads
- its internal system log tables (query log, metric log, trace log and so on) turned off

The cap is checked against ClickHouse's resident memory, which includes about 460 MiB of the server binary's
code and whatever jemalloc keeps resident, so it grows with uptime while the memory tracker and the cgroup
stay flat. At ClickHouse's default 75%, recomputed as the page cache grows, a 1 GiB container left about
300 MiB for work, and 1–11% of inserts failed with `MEMORY_LIMIT_EXCEEDED`
([#206](https://github.com/benhastings/clickhouse-observability-stack/issues/206)). A fixed 90% of 1 GiB held
for the first two hours, then resident memory reached the cap with only 258 MiB tracked and the cgroup at
464 MiB. So the limit is 1.5 Gi: a cap of about 1.35 GiB, some 900 MiB above the binary.

`background_pool_size` is left at its default on purpose: ClickHouse refuses to create tables if it's lower than its merge and mutation thresholds.

## Repository layout

```
cluster-configs/
  app-of-apps/
    Chart.yaml, values.yaml    Chart that renders one Argo CD Application per app, with sync waves
    templates/application.yaml
    app-of-apps-local.yaml     The one Application you apply per environment
    app-of-apps-prod.yaml
  overrides/
    values-local.yaml          Per-environment values the app-of-apps chart ingests
    values-prod.yaml
  argocd/values.yaml           Argo CD's own Helm values: small footprint, health checks for waves
cluster-nodes/<app>/
  Chart.yaml                   No dependencies
  values.yaml                  The whole app, environment-neutral
  templates -> ../../helm-templates/common/templates
  tests/                       helm-unittest suites
helm-templates/common/         The templates: Deployment, Service, RBAC, ConfigMaps, Secrets, custom resources
tests/
  charts/common-fixture/       Exercises the templates in unit tests
  golden/<env>/                Every node rendered as Argo CD deploys it (generated, checked in CI)
scripts/                       kind-up / dev / port-forward / kind-down, render, and the check scripts
git/hooks/                     pre-commit hook that runs `make check/lint`
kind-config.yaml               Local cluster definition
images/grafana/Dockerfile      Grafana with its plugins baked in, for offline: true
Makefile                       setup, generate, checks, tests and local-cluster targets (`make help`)
AGENTS.md                      conventions for contributors and coding agents
```

### Environments and overrides

A value reaches a pod through four layers, each overriding the one before, and each holding only what is
particular to it:

1. `helm-templates/common/values.yaml`: every default, production-shaped, including each container's default
   size (`global.resources`) and the placeholder `example.com` hosts
2. `cluster-nodes/<app>/values.yaml`: only what makes that app different
3. `cluster-configs/app-of-apps/values.yaml`: the application list and sync waves
4. `cluster-configs/overrides/values-<env>.yaml`: only what differs for that environment, under `global` and
   `applications.<app>.values`

So an installation is one environment file: production with nothing in it, or a site's own copy with its hosts,
its sizes and its secret source. For example, to give Cerberus more memory in an environment:

```yaml
applications:
  cerberus:
    values:
      deployment:
        containers:
          cerberus:
            resources:
              limits:
                memory: 2Gi
```

Containers, ports, env vars and volumes are maps keyed by name, so this changes one field and leaves the rest
of the container alone. `helm-templates/common/README.md` documents every key.

`local` is what `scripts/kind-up.sh` deploys: the defaults overridden down to the laptop profile, with
Kubernetes Secrets in place of Vault, no single sign-on, no exposure and the demo load on. `prod` is the
defaults themselves, so its file overrides nothing: no demo load, production sizes, Secrets you create yourself
(`clickhouse-admin`, `clickhouse-writer`, `clickhouse-reader`, `clickhouse-operator-credentials` and the
collector's `otel-collector-auth`), and Grafana signing in through OAuth with its secrets in Vault (see
[Grafana sign-in with Keycloak](#grafana-sign-in-with-keycloak)). `restricted` is the profile for a tenant
namespace with nothing cluster-scoped (see [A restricted namespace](#a-restricted-namespace)), and `paas` the same
profile consuming a platform's ClickHouse service (see [An external ClickHouse](#an-external-clickhouse)), and
`standalone` the same profile running ClickHouse without the operator (see
[A standalone ClickHouse](#a-standalone-clickhouse)), and `tenant-vault` that one with every credential and
certificate from Vault, in ambient mode, under network policies and a quota (see [On Vault](#on-vault)). To add an environment, run `make env/new NAME=<env>`. It writes a short, commented
`values-<env>.yaml` and the matching `app-of-apps-<env>.yaml`, and refuses to overwrite either unless you pass
`FORCE=1`. An environment with nothing in it deploys as production does; add only what differs.

The applications in `cluster-configs/app-of-apps/values.yaml` are the supported set. An environment file can
turn one off with `enabled: false`, and it can add its own next to them. An added application needs a
`syncWave`; one that reuses a node, say a second collector, also names its path and a `nameOverride`:

```yaml
applications:
  otel-collector-edge:
    syncWave: 3
    path: cluster-nodes/otel-collector
    values:
      nameOverride: otel-collector-edge
```

An application from elsewhere sets `repoURL` and `path`, or `chart`. Any other name fails the render with
"is not a chart under cluster-nodes/", so a typo can't quietly create an Application for a chart that doesn't
exist.

### Checking a live cluster for drift

An installation copied into another repo can pin the chart revision and the values revision separately, so a
commit nobody consumes looks deployed. `make check/live ENV=<env>` reads the Applications Argo CD runs
(`kubectl -n argocd get applications`, nothing else) and compares them with a fresh render of
`values-<env>.yaml`. For the parent `app-of-apps-<env>` and every child it prints the repo, path (or chart) and
revision, then reports as `DRIFT`:

- a different `repoURL`, `targetRevision`, path or chart, release name or destination namespace
- a live `valuesObject` that differs from the render, as a diff
- an Application the render expects and the cluster lacks, or the reverse

It exits 1 on any drift and changes nothing. `make test/live` proves it offline against a fixture: the render
itself, as the Application list a cluster would return, with one thing changed at a time.

A release record carries three revisions, because each can move on its own: the **chart revision** (the
`targetRevision` of each child, from `values-<env>.yaml`, or the child's own pin), the **values revision** (the
commit of the repo that holds `values-<env>.yaml`, which the parent `app-of-apps-<env>` loads) and the **parent
revision** (the `targetRevision` in `app-of-apps-<env>.yaml`). Record all three, and run `make check/live` after
a sync to confirm the cluster runs them.

### Proving an environment in place

kind can't stand in for a real platform's secret store, quota, mesh policy or identity, so the release gates
([go/no-go checklist](docs/go-no-go.md)) are proved in the environment itself. `make test/acceptance ENV=<env>`
runs against the current kube context and the environment's namespace. It creates no cluster or object, installs
nothing and never reads a Secret's data; the only thing it writes is one synthetic trace, log and metric, sent to
the collector. Each check prints `PASS`, `FAIL` or `SKIP`:

- every Argo CD Application of the environment is Synced and Healthy (skipped when the context can't read them),
  every Deployment and StatefulSet in the namespace is ready, and no Job there has failed
- ClickHouse is ready, its Service has ready endpoints and serves no plaintext port, and the schema Job completed
  (with an external ClickHouse, only the schema Job)
- no pod waits on a missing Secret, and no pod creation is refused by the quota or admission
- the synthetic trace, log and metric are read back through Cerberus and through Grafana's Tempo, Loki and
  Prometheus datasources, and so is the span metrics counter the collector derives from the trace, which the service
  dashboard and Metrics Drilldown read

Grafana needs a login, which the operator supplies because the test reads no Secret: `GRAFANA_TOKEN` (a service
account token) or `GRAFANA_AUTH=user:password`. The endpoints default to port-forwards to the Services;
`OTLP_ENDPOINT` (with `OTLP_TOKEN`), `CERBERUS_URL` and `GRAFANA_URL` point at others. It exits 1 on any failure
and writes a report to `dist/acceptance/<env>-<time>.md`: the context, namespace, timestamps, each outcome, every
Application's target and synced revision and every workload's images, for the go/no-go record. `make test/e2e
ENV=standalone` runs it on kind, and `make test/acceptance-stub` proves offline which checks a broken namespace
fails ([tenant acceptance contract](docs/tenant-acceptance.md#proving-it-in-the-environment)).

### Stable names

The apps find each other by hard-coded name, port and Secret, not by discovery. Every object is named after
its Argo CD release, which is the key under `applications:` in `cluster-configs/app-of-apps/values.yaml`
(`nameOverride` in a node's values replaces it as the base name of every object, see
`helm-templates/common/README.md`). Nothing sets `nameOverride` today, so the app name is the Service name.
Namespaces and waves come from the same file: `clickhouse-operator` lives in its own namespace, everything
else in `observability`.

| app | name | namespace | Service ports | Secrets it reads (keys) | wave |
|---|---|---|---|---|---|
| operator | `clickhouse-operator` | `clickhouse-operator` | none; the pod exposes `9999` (metrics) | `clickhouse-operator-credentials` (`username`, `password`) | 0 |
| ClickHouse | installation `otel`; Service `clickhouse`; Job `clickhouse-schema-<hash>` | `observability` | `8123` http, `9000` tcp | `clickhouse-admin`, `clickhouse-writer`, `clickhouse-reader`, `clickhouse-analyst`, `clickhouse-garmr` (`password`; `username` is set to `otel_admin`, `otel_writer`, `otel_reader`, `otel_analyst`, `otel_garmr` when the Secret is created) | 1 |
| Cerberus | `cerberus` | `observability` | `8080` http | `clickhouse-reader` (`password`) | 2 |
| collector | `otel-collector` | `observability` | `4317` OTLP gRPC, `4318` OTLP http, `8088` Alertmanager history | `clickhouse-writer` (`password`); `otel-collector-auth` (`token`) only with `collector.auth.enabled` | 3 |
| Grafana | `grafana` | `observability` | `80` http (pod port `3000`) | `grafana-admin` (`admin-user`, `admin-password`); `clickhouse-reader` (`password`) for the rollups datasource | 3 |
| garmr sql-adapter | `garmr-sql-adapter` | `observability` | `8080` http | `clickhouse-reader` (`password`) | 2 |
| garmr | `garmr` | `observability` | `8080` http | `clickhouse-garmr` (`password`); `garmr-slack` (`bot-token`, `app-token`) only with `slack.enabled` | 2 |
| Alertmanager | `alertmanager` | `observability` | `9093` http | none | 3 |
| vmalert | `vmalert` | `observability` | `8880` http | none | 3 |
| demo load | `demo-load` | `observability` | none; it only sends | none | 4 |

The ClickHouse pod is `chi-otel-main-0-0-0`. The operator owns the Service `clickhouse` (from
`generateName`) and the installation `otel`, so `nameOverride` on the `clickhouse` node does not rename
either of them. It does rename the Secrets: the installation reads `<name>-admin`, `<name>-writer` and
`<name>-reader`, which are `clickhouse-...` only while the release is called `clickhouse`. Likewise the
operator's Secret is `<name>-credentials` and Grafana's is `<name>-admin`. Cerberus names `clickhouse-reader`
and the collector `clickhouse-writer` literally, so renaming the ClickHouse Secrets means changing both.

`nameOverride` (or renaming the app key) changes the Service name and the Secret names built from it. These
have to move together. The addresses are `global.services` keys, so an environment changes each one
once, for example to the DNS form a split namespace needs (`clickhouse.observability.svc.cluster.local:9000`):

- **ClickHouse address**: `global.services.clickhouse` (default `clickhouse:9000`), which the collector's
  exporter and Cerberus's `CERBERUS_CH_ADDR` both read. Both dial the Service the operator generates.
- **Cerberus URL**: `global.services.cerberus` (default `http://cerberus:8080`), which the three datasource
  `url` fields in Grafana's `datasources.yaml` read.
- **Collector endpoint**: `global.services.otlpGrpc` (default `otel-collector:4317`), which the demo load's
  `OTEL_EXPORTER_OTLP_ENDPOINT` reads, the
  `svc/otel-collector` port-forwards in `scripts/port-forward.sh` and `scripts/e2e.bash`, and anything you
  send telemetry from.
- **Alertmanager URL**: `global.services.alertmanager` (default `http://alertmanager:9093`), which vmalert's
  `-notifier.url`, Grafana's `stack-alertmanager` contact point and its Alertmanager datasource read.
- **SQL adapter URL**: `global.services.sqlAdapter` (default `http://garmr-sql-adapter:8080`), which vmalert's
  `-datasource.url` reads. The adapter itself reads `global.services.clickhouse`.
- **garmr URL**: `global.services.garmr` (default `http://garmr:8080`), where Alertmanager's `garmr` receiver posts
  and the collector scrapes garmr's metrics. garmr reads `global.services.clickhouse` and `global.services.alertmanager`.
- **ClickHouse Secrets**: the `secretKeyRef`s in the installation, the schema Job, Cerberus and the collector,
  plus the Secrets every environment pre-creates.
- **Namespace**: the operator's `watch.namespaces.include` must list `observability`, where the installation
  lives, and its ClusterRoleBinding subject must name the operator's own namespace.

The node tests fail when one of these moves:

- `cluster-nodes/clickhouse/tests/clickhouse_test.yaml`: the installation name `otel`, its namespace, the
  `clickhouse` Service template, the four users, their grants and Secrets, the analyst's profile and quota, and the schema Job running as
  `otel_admin`.
- `cluster-nodes/cerberus/tests/cerberus_test.yaml`: Service `cerberus` on `8080`, the `clickhouse-reader`
  Secret, `otel_reader`, schema creation off, and `CERBERUS_CH_ADDR`.
- `cluster-nodes/otel-collector/tests/otel_collector_test.yaml`: Service `otel-collector` on `4317` and
  `4318`, OTLP listening on every interface in the pod (which `kubectl port-forward` needs), the
  `clickhouse-writer` Secret, `otel_writer` in the gateway and the agent, and the exporter's `create_schema: false`.
- `cluster-nodes/grafana/tests/grafana_test.yaml`: every datasource pointing at Cerberus, the `grafana-admin`
  Secret, and the Service on `80`.
- `cluster-nodes/clickhouse-operator/tests/clickhouse_operator_test.yaml`: the watched namespace, the
  `clickhouse-operator-credentials` Secret and the ClusterRoleBinding namespace.
- `cluster-nodes/demo-load/tests/demo_load_test.yaml`: the collector endpoint it sends to.

If you change one on purpose, change its pair in the same commit and update the test that pins it.

## Upgrades

Bump one component per PR unless two must move together. These are the sets that must. Each tag lives in the
node's own `values.yaml` (the nodes are environment-neutral; no `values-<env>.yaml` sets an image tag), and
`appVersion` in the node's `Chart.yaml` moves with it.

| Moves together | Where | Why |
|---|---|---|
| Cerberus, the collector image and the schema | `cluster-nodes/cerberus/values.yaml` (`tag`, today `1.22.0`), `cluster-nodes/otel-collector/values.yaml` (`tag`, today `0.161.0`), each `Chart.yaml` `appVersion`, and `cluster-nodes/clickhouse/files/schema.sql.tpl` | The schema file is what Cerberus queries and the collector inserts into. A bump to either can break inserts or queries without any manifest changing. For a Cerberus bump, diff `docker run --rm -e CERBERUS_CH_DATABASE=otel -e CERBERUS_CH_OPTIMIZATIONS=auto -e CERBERUS_AUTO_CREATE_SCHEMA=true ghcr.io/tsouza/cerberus:<tag> migrate schema` against the schema file and carry the differences over, with an `ALTER` for existing tables; `make test/e2e` fails until they match. |
| The operator image, its CRDs and its config files | `cluster-nodes/clickhouse-operator/values.yaml` (`tag`, today `0.27.4`), `cluster-nodes/clickhouse-operator/crds/` and `cluster-nodes/clickhouse-operator/files/` (`chi-config.d`, `chi-users.d`, `chk-keeper_config.d`) | The CRDs and config files are copied verbatim from one operator release. Replace them from the release you bump to, and read its notes first: the CRD surface changes between minor versions (0.27.4 removed `user/k8s_secret_password`). Argo CD applies the new CRDs on sync; a Helm install does not, so apply them by hand there (see [Helm](#helm) under Install). |
| The demo load image and `appVersion` | `cluster-nodes/demo-load/values.yaml` (`tag`, today `v0.2.0`) and `cluster-nodes/demo-load/Chart.yaml` | The Grafana log and trace links depend on the `trace_id` log attribute the load generator emits. |
| Grafana, its plugins and the offline image | `cluster-nodes/grafana/values.yaml` (`tag`, today `13.2.2-distroless`, and `preinstall` in `grafana.ini`) and the `ARG` defaults in `images/grafana/Dockerfile` | Each plugin's `grafanaDependency` on grafana.com has to accept the Grafana version, and the image should run what the chart preinstalls. An `offline` environment rebuilds the image and moves to its tag. |

For every bump, also update the Components table above, then run `make generate` to re-render `tests/golden`
and commit the result with the change.

### What the checks prove

A golden diff is expected on a bump: it is the exact image and `checksum/config` change that makes pods roll.
It shows what will change in the cluster, not that the pipeline still works.

`make check` proves the manifests are well-formed and the images are pinned. It does **not** prove a Cerberus or
collector bump. Neither a changed table layout nor a column type mismatch shows up in a manifest, so the check
for that pair is a deploy to kind and the queries:

```bash
make test/e2e REVISION=my-branch   # needs Docker, and a pushed branch
```

The e2e run queries span metrics, logs and traces through Cerberus. For anything it does not cover, run
`make cluster/up REVISION=my-branch` and `make cluster/port-forward`, and compare Grafana with
[What you should see](#what-you-should-see).

## Contributing

```bash
make setup      # check tools (needs Go, Python 3 and Node) and the pre-commit hook
make test       # helm-unittest suites for the library, every node and the app-of-apps chart
make generate   # re-render tests/golden after changing any chart or values
make check      # what CI runs: yamllint, shellcheck, layout rules, actionlint, cspell,
                # tests/golden up to date, and kubeconform plus container policy over it
make test/e2e REVISION=my-branch   # needs Docker: deploy a pushed branch to kind and query it
```

### How the tests stay predictable

| Layer | What it catches | Where it runs |
|---|---|---|
| helm-unittest | a template or value that renders the wrong object; the contracts between apps (Secret names, Service ports, schema ownership) | `make test`, offline |
| Golden renders | any change to what lands in a cluster, per environment, shown as a diff in the PR | `make check`, offline |
| kubeconform + policy | invalid objects, missing memory limits, unpinned images; anything cluster-scoped or in another namespace in the `restricted` and `paas` profiles, and a ClickHouseInstallation or operator in `paas` | `make check`, pinned schemas |
| kind e2e | ordering, health, and whether data actually flows from OTLP to Grafana | CI on every PR, or locally with Docker |
| kind e2e, restricted | the `restricted` profile deployed against a shared operator and Gateway: nothing cluster-scoped, a trace, log and metric through to Grafana, no Secret value in logs | CI on PRs labelled `restricted`, or `make test/e2e ENV=restricted` |
| kind e2e, standalone | the `standalone` profile with no operator and a certificate the stand-in platform issues: the `restricted` checks, plus TLS only, every client's queries over TLS, and a wrong CA or server name refused | CI on PRs labelled `restricted`, or `make test/e2e ENV=standalone` |
| kind e2e, paas | the `paas` profile consuming a stand-in service owner's ClickHouse in another namespace: the `restricted` checks over verified TLS, no ClickHouse in the tenant, and the schema Job applied to the external server | CI on PRs labelled `restricted`, or `make test/e2e ENV=paas` |
| kind e2e, tenant-vault | the `tenant-vault` profile in ambient mode with every credential and the certificate in a dev Vault: the `standalone` checks, plus every pod that asks for the agent injected, and no ClickHouse password as a Secret or `secretKeyRef` | CI on PRs labelled `restricted`, or `make test/e2e ENV=tenant-vault` |

Everything that could drift is pinned: tool versions in the `Makefile`, Kubernetes `1.37.0` for rendering,
schemas and the kind node image (by digest), and the schema sources by commit. No chart is fetched from a
registry. So the first three layers give the same answer on any machine, and the e2e job only differs where
the network does: image pulls and the Argo CD chart.

[`AGENTS.md`](AGENTS.md) has the conventions and what to update when adding or bumping a component.

## Troubleshooting

[docs/runbook.md](docs/runbook.md) is the operator's view: daily checks, a smoke test, every alert, and fixes by
symptom. The problems below all came up while building this, and the fixes are already in the repo.

Before the first sync of a new cluster, `make cluster/preflight ENV=<env>` checks the current context and prints what is missing; it installs nothing. It checks that the cluster is at least the Kubernetes version the manifests are rendered against, that each destination namespace exists or can be created, that the Secrets the environment doesn't create exist, that there is a StorageClass for the ClickHouse volume, that Istio's CRDs are installed when `global.mesh` is `istio` (the default), and that the Vault Agent Injector is installed when `vault.enabled` is true.

- **`kind create cluster` fails at "Starting control-plane" (API server connection refused):**
  - Hosts with a **btrfs root on an encrypted (`/dev/mapper`) volume** need `/dev/mapper` mounted into the kind node, or the kubelet never starts the control plane.
  - Slow container creation on such hosts also needs longer kubeadm timeouts.
  - `kind-config.yaml` handles both.
- **ClickHouse pod never appears:**
  - The Altinity operator only watches its own namespace by default. `cluster-nodes/clickhouse-operator/values.yaml` sets `watch.namespaces.include: [observability]` in its `config.yaml`.
  - Check `kubectl -n observability get chi otel -o jsonpath='{.status.status} {.status.errors}'`.
- **Installation `Aborted` with `RemovedSecretRefSyntax`:** operator 0.27.4 removed `user/k8s_secret_password`. Use `user/password: {valueFrom: {secretKeyRef: ...}}` instead, as this repo does.
- **Grafana restarts when you open a Drilldown app (`OOMKilled`):** the apps send their queries through Grafana's server, and Metrics Drilldown sends one per metric at once. Grafana peaked near 700 Mi in testing; its limit is 1 Gi. If you add many more metrics or dashboards, check `kubectl -n observability get pod -l app.kubernetes.io/name=grafana -o jsonpath='{.items[0].status.containerStatuses[0].lastState}'` and raise it.
- **A Drilldown app shows an error or no data:** `make test/e2e` makes the calls each app makes on first load through Grafana's datasource proxy (Loki `index/volume`, `patterns`, `detected_fields`, `detected_labels`; Tempo `/api/metrics/query_range` and `/api/v2/search/tags`; Prometheus label names), so the failing step names the endpoint Cerberus doesn't answer.
- **Grafana is slow to become Ready, or Drilldown pages are empty:** Grafana installs the three Drilldown apps from grafana.com, in the background, when it starts; other default plugins are switched off in `grafana.ini` (`disable_plugins`). If grafana.com is unreachable, Grafana still starts, without Drilldown; check `kubectl -n observability logs deploy/grafana | grep -i plugin`. In `local` only (`values-local.yaml`), the plugins are kept on a `grafana-plugins` volume so they download once, Grafana's database lives in memory so its startup migrations don't crawl on a laptop disk, and a startup probe allows a slow start up to 10 minutes. Other environments keep plugins and the database in emptyDirs, so each restart downloads the plugins again. An environment that can't reach grafana.com runs Grafana [`offline`](#a-cluster-without-internet-access), with the plugins in its image.
- **Cerberus stays `0/1 Ready`, or the `clickhouse` app stays Progressing:** Cerberus reports not-ready until the tables exist, and the schema Job creates them. Check `kubectl -n observability logs job -l app.kubernetes.io/name=clickhouse-schema` and `kubectl -n observability logs deploy/cerberus`.
- **The collector logs `ACCESS_DENIED` or `Not enough privileges`:** it inserts as `otel_writer`, which has only `INSERT` on `otel.*`. A table outside `otel`, or an exporter setting that reads before writing, needs a grant in `cluster-nodes/clickhouse/files/server.yaml.tpl`.
- **An external ClickHouse refuses the stack (`paas`, or `global.clickhouse.external`):** these are service-contract questions for the service owner, not cluster administration. See [the ClickHouse service contract](#the-clickhouse-service-contract).
  - Run `make cluster/preflight ENV=<env>` first. It names a missing Secret or CA ConfigMap.
  - Then check which client fails and what it logs:
    ```bash
    kubectl -n observability logs job -l app.kubernetes.io/name=clickhouse-schema
    kubectl -n observability logs deploy/otel-collector | grep -i clickhouse
    kubectl -n observability logs deploy/cerberus
    ```
  - A timeout or `connection refused` is network reach: the platform's egress, `networkPolicyPeers`, or a ServiceEntry under Istio's `REGISTRY_ONLY`.
  - A certificate error (`unknown authority`, `certificate is valid for ...`) means the CA bundle in `tls.caConfigMap` or the name in `tls.serverName` doesn't match what the service presents. Ask the platform for the right ones. Skipping verification is not an option.
  - `AUTHENTICATION_FAILED` is a password that doesn't match the user the service owner created.
  - `ACCESS_DENIED` or `Not enough privileges` is a grant the contract lists but the service owner hasn't given.
  - garmr failing to connect while the others work is an image older than `v0.3.0`: see [garmr and TLS](#garmr-and-tls).
- **A Loki API call returns `missing or invalid 'end' parameter`:** Cerberus requires both `start` and `end` on `query_range`. Grafana always sends both; this only affects hand-written curl calls.
- **Querying ClickHouse directly:**
  ```bash
  # clickhouse-reader for queries; clickhouse-admin only to change something
  password="$(kubectl -n observability get secret clickhouse-reader -o go-template='{{.data.password | base64decode}}')"
  kubectl -n observability exec -it chi-otel-main-0-0-0 -c clickhouse -- \
    clickhouse-client --user otel_reader --password "$password"
  ```

## Grafana sign-in with Keycloak

Grafana can sign users in through Keycloak using generic OAuth. It is on by default, against a placeholder realm at `sso.example.com`; the laptop profile turns it off (`auth.genericOauth.enabled: false` in `values-local.yaml`), so `make cluster/up` still logs in with the generated admin password that `make cluster/port-forward` prints. An environment points it at its own provider by setting `auth.genericOauth` under `applications.grafana.values`; this section is the Keycloak side of that.

Create a client in the realm with these settings:

| Setting | Value |
|---|---|
| Client authentication | On (a confidential client) |
| Standard flow | On |
| Direct access grants | Off |
| Valid redirect URIs | `https://<grafana host>/login/generic_oauth` |
| Web origins | Grafana's root URL, `https://<grafana host>` |

The client ID goes in `auth.genericOauth.clientId`. Grafana's `root_url` must be the same `https://<grafana host>` the redirect URI uses. When `global.exposure` gives Grafana a host, as `prod` does, it is taken from there (`https` with `exposure.tls.credentialName`, `http` without), and the same host gets Grafana's Gateway and VirtualService. Otherwise set `auth.genericOauth.rootUrl`; the render fails without one. Set `authUrl`, `tokenUrl` and `apiUrl` to the realm's OpenID Connect endpoints; the commented Keycloak URLs in `cluster-nodes/grafana/values.yaml` show each one.

The rest is optional:

| Value | Default | Effect |
|---|---|---|
| `auth.genericOauth.autoLogin` | `false` | a signed-out user goes straight to Keycloak instead of Grafana's login page |
| `auth.genericOauth.useRefreshToken` | `true` | Grafana renews the access token with the refresh token, so a session outlives one access token |
| `auth.genericOauth.emailAttributePath` | `""` | a JMESPath to the user's email; empty reads the `email` claim |
| `auth.genericOauth.groupsAttributePath` | `""` | a JMESPath to the user's groups, for example `groups` with Keycloak's group membership mapper |
| `auth.loginMaximumLifetimeDuration` | `""` | how long a session lasts before signing in again, for example `7d`; empty keeps Grafana's 30 days |

Create three realm roles and give them to users or groups:

| Realm role | Grafana role |
|---|---|
| `grafana-admin` | Admin |
| `grafana-editor` | Editor |
| `grafana-viewer` | Viewer |

The default `auth.genericOauth.roleAttributePath` reads `realm_access.roles`: `grafana-admin` wins, then `grafana-editor`, and anyone else is a Viewer. `grafana-viewer` therefore grants the same access as no role at all; it exists so a user's role is visible in Keycloak. If you change the role names, change the expression to match.

The client secret never goes in git. Create the Secret `grafana-oauth` with the key `client-secret` in the cluster before the first sync, from the client's Credentials tab:

```bash
kubectl -n observability create secret generic grafana-oauth \
  --from-literal=client-secret='<client secret>'
```

The chart does not create it. The environment declares it once, under the Grafana container's `secretEnv`:

```yaml
applications:
  grafana:
    values:
      deployment:
        containers:
          grafana:
            secretEnv:
              GF_AUTH_GENERIC_OAUTH_CLIENT_SECRET:
                secret: grafana-oauth
                key: client-secret
```

With Vault off, the pod reads it from the Secret and `grafana.ini` uses `$__env{...}`. With `vault.enabled`, store it
in Vault at `<vault.path>/grafana-oauth` instead; the agent writes it to a file and `grafana.ini` uses `$__file{...}`.

If Keycloak's certificate comes from a private CA, put the CA in a ConfigMap in the observability namespace and
name it in `auth.genericOauth.tlsCaConfigMap` (the key defaults to `ca.crt`, set by `tlsCaKey`). Grafana mounts it
and sets `tls_client_ca`. Certificate verification stays on; there is no option to skip it. A CA certificate is
public, so a ConfigMap is enough; the client secret is the only credential.

The defaults in `cluster-nodes/grafana/values.yaml` put this together: OAuth on with placeholder `sso.example.com`
endpoints, auto login, groups read from the `groups` claim, sessions of at most seven days, the root URL
`https://grafana.example.com/` from the default exposure, and Grafana's secrets (`grafana-admin` and
`grafana-oauth`) from Vault through the role `grafana`. A site sets its provider's URLs, client ID and host in
its own environment file.

### What is tested, and what only the site can check

`make test/unit` renders Grafana with Vault, OAuth, a private CA and a VirtualService on a shared Gateway together,
and checks the root URL, the `$__file` client secret, the Vault annotation and that no Secret is rendered.
`tests/golden/prod/grafana.yaml` is the same for `prod`. `make test/e2e MESH=istio` turns OAuth on against a
provider nobody runs and checks, through the Istio gateway, that a signed-out visitor goes to `/login`, then
straight to `/login/generic_oauth`, then to the provider with `client_id` and a `redirect_uri` on the exposed
host. Nothing here runs an identity provider, so a real sign-in, the role mapping and the approved URL are checked
on the target cluster after the first sync, in this order:

1. `make cluster/preflight ENV=<env>` passes, and Argo CD shows `grafana` Synced and Healthy. The pod has a
   `vault-agent` container, and `kubectl -n observability logs deploy/grafana -c grafana | grep -i secret` shows
   no client secret.
2. `curl -sI https://<grafana host>/login/generic_oauth` answers `302` with a `Location` on the provider's
   `authUrl` whose `redirect_uri` is `https://<grafana host>/login/generic_oauth`. A certificate error here means
   the gateway's TLS Secret, not Grafana.
3. In a private browser window, open `https://<grafana host>/`. With `autoLogin` you land on the provider's sign-in
   page, without it on Grafana's, with a **Sign in with Keycloak** button.
4. Sign in as a user with `grafana-admin`, one with `grafana-editor` and one with neither. Each comes back to
   Grafana signed in, and **Administration > Users** lists them as Admin, Editor and Viewer.
5. If sign-in fails after the provider, `kubectl -n observability logs deploy/grafana -c grafana | grep -i oauth`
   names the cause: `x509: certificate signed by unknown authority` needs `tlsCaConfigMap`, `invalid_client` a
   wrong client secret in Vault (roll Grafana after fixing it, `make cluster/restart APP=grafana`), and a role of
   Viewer for everyone a `roleAttributePath` that doesn't match the token's claims.

## Before using this beyond a laptop

- **Network policies:** `global.networkPolicy.enabled: true` gives every app a policy that allows only its
  own traffic. Grafana is reachable from `global.networkPolicy.exposureNamespaces` (the ingress gateway or
  controller), queries only Cerberus and Alertmanager, and reaches out on 443 for the OAuth provider and, unless `offline`, its plugins. Cerberus
  answers Grafana, and the collector's scrape. The collector accepts OTLP from any namespace and reaches ClickHouse (and its metrics port, 9363), Cerberus and Alertmanager for their metrics, the kubelets, and the API server (443 and 6443) for `k8sattributes` and `k8s_cluster`.
  vmalert reaches only garmr sql-adapter and Alertmanager; the adapter answers only vmalert and reaches only
  ClickHouse. Alertmanager accepts Grafana, vmalert and garmr, and reaches the collector's history endpoint and garmr.
  garmr answers Alertmanager and the collector's scrape, and reaches ClickHouse, Alertmanager and, with `slack.enabled`,
  Slack on 443. ClickHouse accepts the collector (also on 9363), Cerberus, garmr sql-adapter, garmr, the schema Job, the backup job and the operator. The operator reaches the
  Kubernetes API and ClickHouse. An app on Vault also reaches `global.networkPolicy.vault`, for its Vault agent. Off
  by default, so `local` and `prod` render none; it needs a network plugin that enforces NetworkPolicy.

- **Credentials:** no environment commits a password. The defaults (`prod`) expect `clickhouse-admin`, `clickhouse-writer`, `clickhouse-reader`, `clickhouse-analyst`, `clickhouse-garmr`, `clickhouse-operator-credentials` and `otel-collector-auth` to exist, and Grafana's `grafana-admin` and `grafana-oauth` in Vault, created by a secret manager (for example External Secrets or Sealed Secrets), or turn on `vault.enabled` for the Deployments as described under **Secrets: Kubernetes or Vault**.
- **ClickHouse sizing:** the defaults are one 8 Gi server with a 200 Gi volume; size yours from **Disk sizing** and your own ingest. The laptop's `lowMemory` tuning is for 2 GiB servers and below.
- **Collector scaling:** use trace-ID-aware load balancing so span metrics stay consistent across replicas. The gateway's `k8sattributes` watches every pod in the cluster, so its memory grows with the pod count; the agent watches only its own node's pods.
- **A namespace without cluster-scoped RBAC:** set `rbac.scope: namespace` on the `otel-collector` app. The
  collector then gets only a Role, watches only its own namespace and drops `kubeletstats`; see **Collector RBAC:
  cluster-wide or one namespace** for what that loses. For a namespace with nothing cluster-scoped at all, start
  from the `restricted` environment (**A restricted namespace**), or from `paas` (**An external ClickHouse**) where
  the platform offers ClickHouse as a service.
- **System metrics on more than one node:** by default the collector is a single Deployment, so `kubeletstats` only reads the kubelet on the node it runs on. Set `collector.agent.enabled: true` and `daemonset.enabled: true` on the `otel-collector` app to run a `kubeletstats`-only agent on every node. The gateway Deployment then stops scraping the kubelet. The kubelet's serving certificate is verified everywhere except `local`, which sets `collector.agent.kubelet.insecureSkipVerify: true` for kind's self-signed certificate.
- **Retention:** set `global.retention` (traces 21 days, logs 14 and metrics 90 by default; 7 each in the laptop profiles). ClickHouse's TTLs and Cerberus's metadata lookback both follow it.
- **More than one ClickHouse shard or replica:** the schema is plain `MergeTree`, and the schema Job connects through the `clickhouse` Service, so it creates the tables on one server. Replication needs `ReplicatedMergeTree`, `ON CLUSTER` and a Keeper; that is a change to the schema file, not a value.
- **Cerberus maturity:** it's a young project (1.x, moving fast). Pin versions and test upgrades.

## Roadmap

What's left, by epic. The issues are the source of truth; this table was last updated on 2026-10-14.

| Epic | What's left |
| ---- | ----------- |
| [#16](https://github.com/benhastings/clickhouse-observability-stack/issues/16) Site config | every child is done; sync a fresh clone with a new environment file to a cluster that isn't kind |
| [#148](https://github.com/benhastings/clickhouse-observability-stack/issues/148) Anomaly-first alerting | email with a mail sink on kind ([#141](https://github.com/benhastings/clickhouse-observability-stack/issues/141)); the rest is in review |
| [#149](https://github.com/benhastings/clickhouse-observability-stack/issues/149) A ClickHouse-native successor to Alertmanager | an investigation |
| [#162](https://github.com/benhastings/clickhouse-observability-stack/issues/162) Three weeks of traces | `prod` retention, disk sizing, a disk alert in every environment, TraceQL latency over three weeks |
| [#163](https://github.com/benhastings/clickhouse-observability-stack/issues/163) System and Kubernetes metrics | Kubernetes attributes, cluster state, host metrics, events as logs, a span-metrics cardinality cap |
| [#164](https://github.com/benhastings/clickhouse-observability-stack/issues/164) Service dashboards | latency heatmap, service graph, pod resources, a Kubernetes dashboard, a stack health dashboard |
| [#165](https://github.com/benhastings/clickhouse-observability-stack/issues/165) SLO alerting | per-service SLOs, burn-rate alerts, an SLO dashboard, pipeline alerts |
| [#166](https://github.com/benhastings/clickhouse-observability-stack/issues/166) Drilldown apps | versions Cerberus supports, e2e checks of their API calls, links from the dashboards |
| [#167](https://github.com/benhastings/clickhouse-observability-stack/issues/167) ML and AI | an analyst user, feature tables, a data dictionary, a decision on MCP |
