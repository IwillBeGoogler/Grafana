# IWillBeGoogler monitoring

Prometheus + Grafana + Alertmanager + node/postgres/redis exporters + OpenTelemetry Collector, Tempo (traces), Loki (logs). Joins the app network (`iwillbegoogler_default`), ~800M RAM total. Loki, Tempo, Alertmanager and Grafana sit on a separate monitoring network; only Prometheus and the OTel collector (and the Postgres/Redis exporters, app side only) touch the app network.

```bash
cp .env.example .env                       # set a strong GRAFANA_ADMIN_PASSWORD (required, empty fails), POSTGRES_PASSWORD, REDIS_PASSWORD
printf '<emqx api secret>' > emqx_secret
printf '0:set-me' > telegram_token         # placeholder keeps the Grafana contact point valid; put the real bot token here for alerts
docker compose up -d
```

| Service      | URL                    |
|--------------|------------------------|
| Grafana      | http://localhost:3200  |
| Prometheus   | http://localhost:9091  |
| Alertmanager | http://localhost:9093  |
| Tempo API    | http://localhost:3201  |

## OpenTelemetry

Backend already exports traces, metrics and logs over OTLP/HTTP. Point it at the collector (same docker network):

```bash
OTEL_EXPORTER_OTLP_ENDPOINT=http://otel-collector:4318
```

Tempo's metrics generator derives service-graph and span metrics from the traces and pushes them to Prometheus (`traces_service_graph_*`, `traces_spanmetrics_*`); Grafana > Explore > Tempo > Service Graph draws them.

Collector routes: traces to Tempo (on disk, kept 48h, survive restarts), logs to Loki, metrics to `otel-collector:8889` (scraped by Prometheus, job `otel`). In Grafana: Explore > Tempo / Loki; trace and log views link by trace id.

## Telegram alerts

```bash
cp alertmanager/alertmanager.yml.example alertmanager/alertmanager.yml   # set chat_id
printf '<bot token>' > telegram_token
docker compose restart alertmanager
```

## Alerts

- `iwillbegoogler-diagrams`: Yjs writes/compaction, diagram API 5xx, webhook failures.
- `infra`: target down, host memory/disk/CPU.

Config files are bind-mounted: after editing, run `docker compose restart <service>`. Prometheus has no lifecycle API (`/-/reload`, `/-/quit` are disabled), so config changes need a restart. Grafana has anonymous access and sign-up disabled.
