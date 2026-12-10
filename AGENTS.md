# `AGENTS.md`

## Purpose

These instructions tell coding agents how to work in this repository. [`CLAUDE.md`](CLAUDE.md) imports this
file, so this is the one place to edit — never write a second copy of a rule somewhere else.

This repository is a GitOps deployment, not an application. An Argo CD app-of-apps chart deploys an OpenTelemetry
pipeline that stores traces, logs and metrics in ClickHouse, with Cerberus translating Grafana's PromQL, LogQL
and TraceQL into ClickHouse SQL. There is no application code: every file is YAML, a shell script, or docs.
[`README.md`](README.md) is the user-facing guide and the record of design decisions; read its **Design
decisions** section before changing how components fit together.

### Repo map

```text
cluster-configs/app-of-apps/                  Helm chart: one Argo CD Application per entry in .Values.applications
cluster-configs/app-of-apps/app-of-apps-<env>.yaml   the one Application you kubectl apply per environment
cluster-configs/overrides/values-<env>.yaml   per-environment values the app-of-apps chart ingests
cluster-configs/argocd/values.yaml            Argo CD's own Helm values: footprint and the custom health checks
cluster-nodes/<app>/                          one chart per installed app, rendered entirely through common
helm-templates/common/                        the templates every object is rendered through, one file per kind (see its README)
helm-templates/common/values.yaml             every default, production-shaped; make generate copies it into templates/_defaults.tpl
tests/charts/common-fixture/                  an application chart that exercises common, with its unit tests
tests/golden/<env>/                           every node rendered as Argo CD deploys it, per environment (generated)
scripts/render.bash                           produces tests/golden, or one environment with its CRDs
scripts/split-manifests.bash                  splits one rendered environment into <namespace>/<kind>-<name>.yaml
scripts/check-structure.bash                  enforces the layout rules below
scripts/check-manifests.bash                  kubeconform and container policy over tests/golden
scripts/kind-up.sh, kind-down.sh              create and delete the local kind cluster
scripts/kind-platform.bash                    on kind, the platform team's part of the restricted and standalone profiles
scripts/e2e-restricted.bash                   those profiles' e2e checks, sourced by scripts/e2e.bash
scripts/e2e-standalone.bash                   standalone's TLS checks, sourced by scripts/e2e-restricted.bash
scripts/acceptance.bash                       make test/acceptance: the release gates, read-only, in a live namespace
scripts/port-forward.sh                       forward Grafana, Argo CD, Cerberus and OTLP to localhost
images/grafana/                               Grafana with its plugins baked in (fetch-plugins.sh, then the Dockerfile); built by the separate image repository
kind-config.yaml                              the local cluster definition
git/hooks/                                    the pre-commit hook (`make setup/hooks`)
```

### How a value reaches a pod

```text
helm-templates/common/values.yaml                every default, production-shaped (generated into _defaults.tpl)
  < cluster-nodes/<app>/values.yaml               only what makes this app different from those defaults
  < cluster-configs/app-of-apps/values.yaml        the application list (waves, namespaces, demo-load off)
  < cluster-configs/overrides/values-<env>.yaml    only what differs for this environment; prod sets nothing
```

**Each layer holds only what is particular to it.** Production is the default, so `values-prod.yaml` names
the environment and its revision and nothing else, and every other environment overrides only what it changes
(the laptop profiles carry the laptop sizes, Kubernetes Secrets instead of Vault, and no single sign-on). A node
writes a value only when it differs from `helm-templates/common/values.yaml`: no `deployment.enabled` or
`service.enabled` (on once there are containers and ports), no security context the defaults already set, no
probe timings `probes` already gives, and `resources` only when the app needs materially more than
`global.resources`. Edit `helm-templates/common/values.yaml`, never `templates/_defaults.tpl`; `check/schema`
fails when the generated file is stale.

The app-of-apps chart renders each child Application with `helm.valuesObject` set to `global` merged with
`applications.<app>.values`, so an environment changes an app by writing the keys it wants under
`applications.<app>.values` and nothing else. Maps deep-merge and lists replace whole. **Never write `null` in an
environment file:** the API server drops nulls from the Application's `valuesObject`, so the chart never sees one
and the default stays (the golden renders would still show it deleted). Turn a default off with the key that
owns it instead (an env or secretEnv entry takes `if:`, templated, so it follows its feature), and
`check/structure` fails on a null.

## Working in this repository

### Use Makefile targets (always)

Use the existing targets rather than crafting your own shell commands. If an action needs to be repeatable,
add a target. `make help` lists everything.

| Target                      | What it does                                                                 |
| --------------------------- | ---------------------------------------------------------------------------- |
| `make setup`                | installs every check tool (Go, Python 3 and Node required) and the git hooks    |
| `make setup/tools/cluster`  | kind and kubectl at pinned versions, for `cluster/...`, `dev/...` and `test/e2e` |
| `make check`                | the whole gate CI runs: `check/lint`, `check/golden`, `check/manifests`, `check/restricted` |
| `make check/lint`           | yamllint, shellcheck, `check/structure`, actionlint, cspell                   |
| `make check/structure`      | the cluster-configs and cluster-nodes layout rules below                      |
| `make check/schema`         | fails when a `values.schema.json` is stale, or when the schema accepts `deployment.replica` |
| `make check/golden`         | fails when `tests/golden` differs from a fresh render                         |
| `make check/manifests`      | kubeconform over `tests/golden`, plus memory limits, pinned images, and CPU and memory requests and limits where `global.quota.requireLimits` |
| `make check/restricted`     | fails when the `restricted` or `paas` profile's golden render has anything cluster-scoped, a Gateway, `CreateNamespace`, another namespace's Service or a `clickhouse-operator` Application, or, with an external ClickHouse, a ClickHouseInstallation |
| `make check/credentials`    | fails when `tests/golden` renders a Secret value or a literal password or token |
| `make generate`             | regenerates every `values.schema.json` and re-renders `tests/golden`; run it after any chart, values or schema change |
| `make render ENV=<env>`     | one environment, CRDs included, as one file per object in `dist/manifests/<env>/` (gitignored) |
| `make test`                 | every offline test: `test/unit`, `test/credentials`, `test/kind-profiles`, `test/live`, `test/quota`, `test/restricted`, `test/preflight` and `test/acceptance-stub` |
| `make test/e2e`             | needs Docker: kind at `REVISION`, wait for Argo CD, query the running stack; `MESH=istio` runs it in Istio, `ENV=restricted` the restricted profile |
| `make test/acceptance ENV=<env>` | needs a cluster: the release gates in the environment's namespace, read-only apart from one synthetic trace, log and metric; a report in `dist/acceptance/` |
| `make test/unit`            | rebuilds `file://` dependencies, then runs every helm-unittest suite          |
| `make test/traceql-latency` | needs Docker: times TraceQL through Cerberus over `DAYS` of synthetic traces at `RATE`; by hand, not CI |
| `make env/new NAME=<env>`   | writes a commented `values-<env>.yaml` and `app-of-apps-<env>.yaml`; `FORCE=1` overwrites |
| `make helm/install ENV=<env>` | without Argo CD: preflight, the operator and its CRDs, then the `stack` umbrella release |
| `make helm/uninstall ENV=<env>` | removes both Helm releases; CRDs, namespaces, Secrets and volumes stay   |
| `make cluster/bootstrap ENV=<env>` | any cluster: preflight, Argo CD if missing, the AppProject and app-of-apps; `REVISION=<ref>` as for `cluster/up` |
| `make cluster/up`           | kind, Argo CD, the local app-of-apps; `REVISION=<ref>` deploys a branch       |
| `make cluster/restart APP=<app>` | rolls one app's pods, for a secret rotated outside the cluster (Vault)  |
| `make cluster/port-forward` | Grafana `:3000`, Argo CD `:8080`, Cerberus `:8081`, OTLP `:4317`/`:4318`       |
| `make cluster/down`         | deletes the kind cluster                                                      |
| `make dev/up`               | kind and every app but demo-load, helm-installed from the working tree; no Argo CD |
| `make dev/apply APP=<app>`  | redeploys one app from the working tree into the `dev/up` cluster              |
| `make dev/load`, `dev/load/stop` | starts or stops the demo load in the `dev/up` cluster                    |
| `make dev/dashboards`       | saves every dashboard in the `dev/up` Grafana to `cluster-nodes/grafana/dashboards/` |
| `make dev/slack SLACK_CHANNEL=<channel>` | with `SLACK_APP_TOKEN` set: the `alertmanager-slack` Secret, then Alertmanager with Slack threads on |
| `make dev/garmr-slack SLACK_CHANNEL=<ID>` | with `SLACK_BOT_TOKEN_FILE` and `SLACK_APP_TOKEN_FILE` set: the `garmr-slack` Secret, then garmr with Slack on and Alertmanager's off |
| `make dev/port-forward`, `dev/down` | the `cluster/...` equivalents for the `dev/up` cluster                |

GNU make is required. On macOS use `gmake`, which is what `git/hooks/pre-commit` does.

New targets follow the existing families: `setup/...`, `check/...`, `generate`, `test/...`, `cluster/...`,
`dev/...`.

`cluster/...` is the GitOps path: Argo CD deploys a pushed revision, and it is what `test/e2e` runs.
`dev/...` is for iterating: `scripts/dev.bash` installs each node with `helm` in sync-wave order, with the
release, namespace and values the `local` Application would get (both read them through
`scripts/apps.bash`), and leaves the demo load to `make dev/load`. It refuses a cluster that runs Argo CD.
A change tried with `dev/...` still needs the e2e run before it is done.

### What the checks enforce

`.github/workflows/check.yml` runs `make check` on every pull request and every push to `main`, and
`make setup/hooks` installs a pre-commit hook that runs `make check/lint`, so nothing here is advisory.

- **YAML** — `yamllint --strict` against `.yamllint.yaml`. Line length is off (dashboard JSON and long
  comments), but indentation, trailing spaces, brace spacing and truthy values are enforced.
- **Shell** — shellcheck on everything in `scripts/` and `git/hooks/`.
- **Layout** — `scripts/check-structure.bash`; see Cluster configs and Cluster nodes below.
- **Golden renders** — `tests/golden/<env>/` holds every node rendered exactly as Argo CD would for that
  environment: `scripts/render.bash` renders the app-of-apps chart with `values-<env>.yaml`, then renders
  each generated Application's chart with its `valuesObject`, release name and namespace, against Kubernetes
  `1.34.0`. `make check/golden` re-renders and diffs, so every PR shows its exact effect on each cluster —
  including the `checksum/config` change that means pods will roll. Never edit `tests/golden` by hand; run
  `make generate` and commit it. CRDs from `crds/` are not rendered into it.
- **Schemas** — kubeconform in strict mode over `tests/golden` and the bootstrap Applications. The Kubernetes
  schemas and the [datreeio CRDs catalog](https://github.com/datreeio/CRDs-catalog) are pinned to commit SHAs
  in `scripts/check-manifests.bash`, so the result never changes under you. A resource with no schema is an
  error, not a skip.
- **Container policy** — every container in a Deployment or ClickHouseInstallation has a memory limit and an
  image with a pinned tag other than `latest`.
- **Restricted profile** — `scripts/check-restricted.bash` holds `tests/golden/restricted` (and any environment
  with `clusterScoped: false`) to namespaced kinds only: no Gateway, Namespace, CRD or cluster RBAC, no
  `CreateNamespace` or `managedNamespaceMetadata`, an AppProject that allows no cluster-scoped kind, and no
  object or `<svc>.<ns>.svc` address outside the app's namespace, and no `clickhouse-operator` Application (a stale
  one is removed by hand: `docs/runbook.md`). With `global.clickhouse.external` (`paas`) it also fails on a
  ClickHouseInstallation or a selector for the operator's pods. A kind it does not know fails until it is added to the script's namespaced list.
- **Workflows** — actionlint on `.github/workflows/`.
- **Spelling** — `make check/spelling` runs cspell over every tracked file against `cspell.json`. American and
  British spellings are both accepted. A new proper noun (a chart, a vendor, a tool, a metric name) fails the
  build until it is added to `words` in `cspell.json`, kept sorted; this is the most common way a docs-only
  change goes red.

Nothing in `make check` or `make test` touches a cluster or a chart registry: every chart is local, and the
only network calls are git clones in `make setup` and kubeconform's pinned schema downloads. The same commit
gives the same result on a laptop and in CI.

`make check` proves the manifests are well-formed. It does not prove the stack works: ordering, health,
ClickHouse schema compatibility and Grafana queries are only exercised by deploying. That is
`.github/workflows/e2e.yml`, which runs `make test/e2e` on every pull request (with `E2E_INCIDENT=0`: pull requests skip the demo load's injected incident and the alerts it drives, which take about 25 minutes of its schedule; pushes to `main`, the nightly run, a manual run and pull requests labelled `slow` run everything below): a kind cluster on a
digest-pinned Kubernetes `1.37.0` node, Argo CD, and the `local` app-of-apps at the PR's commit. It then waits
for every Application to be Synced and Healthy, and queries the running stack through Cerberus: span metrics
for both demo services, a payments error ratio near 25%, a checkout server error ratio under 5%, service-graph metrics, node
CPU and memory and per-pod memory from `kubeletstats`, the demo load's available replicas, container restarts and node readiness from `k8s_cluster` (and the replica holding its Lease), the demo load's pod Scheduled and Started as Kubernetes event logs, checkout logs, failing payments traces, a log's `trace_id`
opening its trace, a trace's ID finding its logs, healthy Grafana datasources, the provisioned dashboards (Span metrics, Alert hygiene, SLOs, Stack health, Kubernetes and Year over year), the service dashboard's heatmap, error-log and service-graph queries, its Resources row and its Kubernetes events annotation, trace_id exemplars on the span metrics, the calls the Logs, Traces and Metrics Drilldown apps make on first load (log volume, patterns, detected fields and labels, TraceQL metrics, tag and label names), an alert posted to Alertmanager (listed through Grafana's Alertmanager datasource, and kept as a log by the history receiver: firing, then resolved with its duration, and opening a garmr incident that its resolution closes into `garmr.incidents`), otel_analyst reading traces and the otel_features tables, and writing a score Cerberus serves as an ml: series, but refused a write to otel, a query over its memory cap and a raised limit, every vmalert rule evaluating through garmr sql-adapter, the Watchdog reaching the heartbeat receiver, Alertmanager's notification counters scraped into ClickHouse, and the collector's own telemetry, ClickHouse's and Cerberus's metrics scraped the same way, CollectorRefusingData's query counting two refused-items samples written an hour back, the anomaly baseline views refreshing into a series Cerberus serves, each demo service's SLIs and error budget read as otel_reader (payments burning its budget at 95%, checkout not, also as `slo:*` series through Cerberus), the 13-month rollups holding both demo services and the curated node metrics (read as otel_reader and otel_analyst), Grafana's error-ratio rule reaching Alertmanager, and the demo load's injected payments incident: no anomaly alert before it, ErrorRatioAnomaly firing during it (printing its baseline, and agreeing with the PromQL reference rule), and resolving after, and the SLO alerts: no page before the incident, the 6× availability page and the 1× ticket for payments during it with nothing for checkout. Argo CD pulls the
commit from GitHub, so e2e runs on pushed commits only.

`scripts/e2e.bash` also runs against a cluster without Argo CD (`make helm/install`, `make dev/up`): it then waits
for the ClickHouse installation to complete and every Deployment to roll out instead of for Applications.

`.github/workflows/e2e-mesh.yml` runs `make test/e2e MESH=istio` on pull requests labelled `mesh` and on demand: the
same checks with Istio installed and `mesh: istio`, plus sidecars, the gateway routes, Grafana's OAuth redirect to a placeholder provider, and `STRICT` mTLS. Label a
PR `mesh` when it changes anything the mesh renders (Gateways, DestinationRules, injection, NetworkPolicies).

`.github/workflows/e2e-restricted.yml` runs `make test/e2e ENV=restricted`, `ENV=standalone`, `ENV=tenant-vault` and `ENV=paas` on pull
requests labelled `restricted` and on demand: kind with Istio, `scripts/kind-platform.bash` as the platform team (the
labelled namespace, the shared Gateway, and the shared operator for `restricted`, or for `standalone` a throwaway CA
and ClickHouse's certificate generated at runtime; for `tenant-vault` the same in ambient mode, with Vault in dev mode
and its Agent Injector holding every credential and the certificate in one record; for `paas` a service owner's
ClickHouse in its own namespace, reached through a CoreDNS rewrite), then the environment through Argo CD and
`scripts/e2e-restricted.bash`. With no demo load, it sends its own trace, log and metric and reads them back through
Cerberus and Grafana, reaches Grafana through the Gateway, and fails when Argo CD manages anything cluster-scoped or
outside the namespace, or a Secret value shows up in the pods' logs or the live objects. For `standalone` it also
fails when ClickHouse listens on a plaintext client port, a native query in `system.query_log` arrived without TLS, the
schema Job hasn't completed, the schema Job's client config accepts the server with another CA or by another name, or `scripts/acceptance.bash` (`make test/acceptance`) fails. For `tenant-vault` it also fails when a pod that asks for the Vault agent wasn't injected, a pod reads a ClickHouse password through a `secretKeyRef`, or the namespace holds a `clickhouse-<user>` Secret. Label a PR `restricted` when it changes what any of these profiles renders, how the shared operator is
used, how ClickHouse's TLS is served or verified, or how a credential reaches a pod through Vault.

### Cluster nodes

`cluster-nodes/<app>/` is one Helm chart per app: `clickhouse-operator`, `clickhouse`, `cerberus`,
`otel-collector`, `grafana`, `alertmanager`, `vmalert`, `garmr-sql-adapter`, `garmr` and `demo-load`. Each has the same shape:

```text
Chart.yaml               no dependencies; appVersion is the app's version
values.yaml              the whole workload, in the schema helm-templates/common/README.md documents
values.schema.extra.yaml the node's own top-level keys; make generate builds values.schema.json from it
templates                a symlink to ../../helm-templates/common/templates, nothing else
tests/*_test.yaml        helm-unittest suites
```

- **Never add a template to a node.** Its `templates/` is the common templates (`check/structure` requires the
  link). If a node needs something `common` can't express, add it to `common` with a fixture test, or use
  `objects` for a one-off manifest such as a custom resource. A helm-unittest suite names no template, or the
  common template it means (`templates/deployment.yaml`); `hasDocuments` counts per template.
- **A node's `values.yaml` is production-shaped and holds only its differences.** It says what makes the app
  itself (image, ports, config, probes' paths, a size when it needs more than `global.resources`) and nothing
  the common defaults already say. Credentials are never in a node: a Secret there is `create: false`, and an
  environment pre-creates it, or Vault holds it.
- **Content with literal `{{` goes in a file, not in values**: Grafana dashboards live in
  `cluster-nodes/grafana/dashboards/*.json`, vmalert's rules in `cluster-nodes/vmalert/files/rules/`, and the
  operator's ClickHouse config in `cluster-nodes/clickhouse-operator/files/`. All three are loaded with a `files` glob.
- **Dashboards are the JSON files, not Grafana's database**, which is an emptyDir. Edit in the `dev/up`
  Grafana, save, then `make dev/dashboards` writes them back to the repo for review and commit.
- **Vendored upstream files are copied verbatim at the pinned version**: the operator's CRDs in
  `cluster-nodes/clickhouse-operator/crds/` and its config files. yamllint and cspell skip them. Bumping the
  operator means replacing them from the new release.
- **Node tests pin the contracts between apps**: the Secret each app reads (`clickhouse-writer` for the
  collector, `clickhouse-reader` for Cerberus, garmr sql-adapter and Grafana's rollups datasource, `clickhouse-admin` for the schema Job and backups,
  `clickhouse-analyst` for notebooks, `clickhouse-garmr` for garmr), the users and
  their grants (`otel_writer` INSERT, `otel_reader` SELECT, both on `otel.*`; `otel_analyst` SELECT, INSERT only on `otel_ml.*`; `otel_garmr` writes only `garmr.*`), the Service names and ports they
  dial (`clickhouse:9000`, `cerberus:8080`, `otel-collector:4317`, `alertmanager:9093`, `garmr-sql-adapter:8080`, `garmr:8080`), and the schema ownership rule
  (`create_schema: false`, `CERBERUS_AUTO_CREATE_SCHEMA: "false"`). Keep them when you change a node.

### Tests

- **A change to `helm-templates/common` needs a helm-unittest case** in
  `tests/charts/common-fixture/tests/`. Turn the feature on in the fixture's `values.yaml` and assert on the
  rendered object.
- **Always run tests through `make test/unit`.** The nodes render the common templates from the source tree,
  but the umbrella chart's suite renders the packaged nodes in `cluster-configs/stack/charts/`, which only
  `make deps` refreshes. The tarballs are gitignored; that chart's `Chart.lock` is committed.
- **Check that a new test can fail.** Break the template it covers, watch it go red, and put the template back.

### Cluster configs

- **Environments are files, not branches.** `cluster-configs/overrides/values-<env>.yaml` and
  `cluster-configs/app-of-apps/app-of-apps-<env>.yaml` come in pairs; the bootstrap Application loads
  `../overrides/values-<env>.yaml`, and its `repoURL` and `targetRevision` match that file's.
- **The application list lives in `cluster-configs/app-of-apps/values.yaml`**, one entry per
  `cluster-nodes/<app>` with an integer `syncWave` and, when not `observability`, a `namespace`. It is the
  supported set, and `nodes` there lists the charts under `cluster-nodes/` (`check/structure` keeps it exact).
  `local`, `prod`, `dev`, `restricted` and `paas` only disable an app with `enabled: false` or change one under `values:`. A site's
  environment file may also add an application; it needs a `syncWave`, and a `path`, `chart` or `repoURL`
  unless it reuses a node, and the render fails on a name that is neither.
- **Child Applications are generated.** Their finalizer, automated prune and self-heal, `CreateNamespace` and
  `ServerSideApply` come from `templates/application.yaml`; change them there, with a test in
  `cluster-configs/app-of-apps/tests/`.
- `local` is the kind cluster and the only environment that is actually deployed and tested; it overrides the
  production defaults down to the laptop profile and turns the demo load on. `prod` is the defaults themselves:
  its file overrides nothing. `restricted` is the supported profile for a tenant namespace with nothing cluster-scoped
  (`clusterScoped: false`, a shared operator, a namespace-scoped collector); keep it passing `check/restricted`.
  `paas` is the same tenant profile consuming a service owner's ClickHouse (`global.clickhouse.external`): no
  operator and no ClickHouseInstallation, every client over verified TLS with the platform's CA bundle, and never
  an option to skip verification. It is rendered and checked, not deployed: kind has no external ClickHouse.
  `tenant-vault` is `standalone` with every credential and certificate from the Vault Agent Injector, ambient mode,
  network policies and a quota; rendered and checked (`check/restricted`, the quota check), not deployed.

Argo CD deploys from `main` on GitHub, never from your working tree, so a change is not live on a cluster until
it is merged (or until you point `targetRevision` at your branch in a throwaway cluster — never commit that).

### Sync waves and health

The waves are: operator `0`, ClickHouse `1`, Cerberus and garmr sql-adapter `2`, collector, Grafana, Alertmanager and vmalert `3`, demo load `4`. A new
component takes the wave after everything it needs. Waves only mean something because
`cluster-configs/argocd/values.yaml` adds two Lua health checks — a child `Application` is healthy only once it
is Synced and Healthy, and a `ClickHouseInstallation` only once the operator reports `Completed`. If you add a
custom resource that later waves depend on, add a health check for it there too.

### Adding or changing a component

1. **Node** — `cluster-nodes/<app>/`: copy the closest existing one (`cerberus` for a plain service,
   `clickhouse` for a custom resource), rename it in `Chart.yaml`, write `values.yaml`, run `make deps`, and
   add a `tests/<app>_test.yaml` that pins whatever other apps depend on.
2. **Application** — add `<app>: {syncWave: N}` to `cluster-configs/app-of-apps/values.yaml`.
3. **Environments** — production is the node's own values; add to each other `values-<env>.yaml` only what it
   changes (the laptop sizes in `local` and `restricted`). No credential in any of them.
4. **Resources** — every container gets `global.resources` (10m and 32Mi requested, a 128Mi memory limit) unless
   the node sets more; `make check` enforces a memory limit. The local stack has to fit a laptop (about 2.4 GB
   measured); say what the new component costs, in production and in `values-local.yaml`.
5. **README** — update the Components table, the sync-wave table, the sizing table, and the layout or
   troubleshooting sections if they change.
6. `make generate`, `make check`, `make test`, then deploy to kind (below).

A version bump is the same shape: change the image tag and `appVersion` in the node, the README Components
table, and `tests/golden` in the same commit. Bump one component per PR unless two must move together.

### Coupled versions

- **The clickhouse node owns the ClickHouse tables.** They are `cluster-nodes/clickhouse/files/schema.sql.tpl`,
  applied as `otel_admin` by the `clickhouse-schema-<hash>` Job: the exporter's v0.152 layout plus what
  Cerberus adds. Neither Cerberus (`CERBERUS_AUTO_CREATE_SCHEMA: "false"`) nor the collector
  (`create_schema: false`) creates tables, and neither user can. Every statement stays idempotent; a change to an
  existing table is an `ALTER ... IF [NOT] EXISTS` next to its edited `CREATE`. `make test/e2e` fails when the
  file differs from the pinned Cerberus image's `cerberus migrate schema`, TTLs aside. Bumping either the collector image or Cerberus can break inserts or queries without
  any manifest changing, so a bump to either one needs a kind deploy and a query in Grafana, not just
  `make check`.
- **The Altinity operator** changes its CRD surface between minor versions (0.27.4 removed
  `user/k8s_secret_password`). Read its release notes before bumping.
- **The operator's CRDs and config files are vendored** into `cluster-nodes/clickhouse-operator/crds/` and
  `files/`. Bumping the operator image means replacing them from the same release.
- **The demo load** in `cluster-nodes/demo-load` is
  [correlated-telemetrygen](https://github.com/brandonapol/correlated-telemetrygen), run from the benhastings
  fork's image and released from the fork by pushing a `v*` tag. Its incident window (`--incident-*`) is what
  `scripts/e2e.bash` waits for, so changing those args changes how long e2e runs. Bump its image tag and the node's `appVersion` together. The Grafana log/trace links
  depend on its `trace_id` log attribute.
- **Grafana's plugins** (the Drilldown apps and the ClickHouse datasource) are baked into the Grafana image, pinned
  in `images/grafana/fetch-plugins.sh` (Grafana itself in the Dockerfile); nothing downloads them at runtime. Bumping Grafana or a
  plugin means checking each plugin's `grafanaDependency` on grafana.com, then moving the node's image tag once the
  image repository has published it. The chart sets no plugin path or preinstall list: those are the image's.

### Secrets

No credential is committed anywhere: not in a node, not in `values-<env>.yaml`, not in `tests/golden`. Nodes
never create a Secret by default (`create: false`). On kind, `scripts/local-secrets.bash` (run by both
`make cluster/up` and `make dev/up`) creates every Secret the stack reads with a random password before
anything reads it, and `scripts/e2e.bash` reads them back from the cluster. `prod` expects every Secret to be
pre-created, or uses Vault.

A container declares a secret under `secretEnv` (`secret`, `key`), never as a hand-written `secretKeyRef`.
The exceptions are the optional secrets an environment adds itself (Grafana's OAuth client secret and the
collector's OTLP bearer token), which are still plain `env` entries and Kubernetes-only.
`vault.enabled: false` renders it as a `secretKeyRef`; `vault.enabled: true` renders Vault Agent Injector
annotations and the app reads a file instead (`vault.env`, `vault.file`, `vault.yamlKey`; see
[`helm-templates/common/README.md`](helm-templates/common/README.md)). A new secret needs both paths to work,
and a node test for each. Never commit a credential, token or key, even a throwaway one: GitGuardian
scans this repository.

### Verification before claiming done

- Run `make check` before every push.
- For anything that changes what runs — values, templates, versions, waves, health checks — make sure the
  End to end workflow passed on the PR's head commit, or run it yourself after pushing:
  `make test/e2e REVISION=<your branch>`. For anything the e2e queries don't cover, `make cluster/up
  REVISION=<your branch>`, then `make cluster/port-forward` and check it in Grafana. The README's **What you should see** section
  lists the expected demo-load numbers.
- Report exactly what was run. Never write "tested on kind" or "verified in Grafana" in a PR or commit unless
  that happened in this session. `make check` alone is `make check`, and say so.
- If a symptom persists after a fix, check the environment before re-diagnosing: which revision Argo CD
  synced, whether the Application was refreshed, whether an old kind cluster is still running.

### Scope discipline

- **Advice is not a request for edits.** When asked to review, explain or advise, answer in chat and touch no
  files.
- **Build what was asked.** No new components, config knobs or abstractions nobody requested.
- **Ask before a large change** — a new component, a new chart source, or edits across more than ~10 files
  get two or three options with tradeoffs first.
- **Never fork or vendor an upstream chart without approval.** Prefer values, a pinned version, or an
  upstream issue.
- **Keep the laptop profile working.** Production hardening (HA ClickHouse, collector load balancing, real secrets) is
  listed in the README's **Before using this beyond a laptop**; don't fold it into unrelated changes.

### Say it once

YAML invites copy-paste. Write a Kubernetes object's shape once, in `helm-templates/common`; a node says only
what is particular to its app; an environment says only what differs for that environment. If two nodes
need the same new field, it goes in `common`, not in both.

### Pull request and commit conventions

- **PR titles use conventional commits:** `type: description`, lowercase and imperative —
  `feat: add tempo-compatible trace retention`, `fix: raise cerberus memory limit`,
  `chore: bump otel collector to 0.162.0`, `docs:`, `refactor:`.
- Branch names reflect the change: `feat/<short-description>`, `chore/bump-<component>-<version>`.
- Fill in [the PR template](.github/pull_request_template.md), including which surfaces the change touches and
  whether it was deployed to kind.
- One focused commit per PR.
