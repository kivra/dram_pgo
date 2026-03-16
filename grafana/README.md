# Dram Grafana Dashboard

This directory contains a production-ready Grafana dashboard for monitoring Dram job queue metrics.

## Features

The dashboard provides Oban Pro-level observability with:

### Overview Section
- **Job Insert Rate** - Jobs being added per second
- **Job Completion Rate** - Jobs completing per second
- **Job Failure Rate** - Real-time failure monitoring

### Queue Health
- **Queue Backlog** - Jobs waiting in each queue (stacked area chart)
- **Queue Executing** - Currently running jobs per queue

### Latency & Performance
- **Job Wait Time** - p50/p95/p99 percentiles for queue latency
- **Execution Duration** - Average job execution time by worker

### Worker Breakdown
- **Jobs by Worker** - Pie chart showing distribution
- **Failures by Worker** - Error rates per worker type

### Dead Letter Queue
- **DLQ Insert Rate** - Jobs being discarded
- **DLQ Size** - Current backlog of failed jobs
- **Timeout Rate** - Jobs exceeding execution deadlines

### System Health
- **Stager Activity** - Job state transitions
- **Pruner Activity** - Cleanup operations
- **Queue Rate Limiting Events** - Rate at which queues are being throttled

## Quick Start

### 1. Set Up Prometheus Metrics Export

Dram uses the `prometheus.erl` library to export metrics. You need to set up a Prometheus exporter in your application.

**Add Prometheus HTTP exporter** to your `rebar.config`:

```erlang
{deps, [
    {dram, ...},
    {prometheus, "4.11.0"},
    {prometheus_cowboy, "0.1.8"}  % If using Cowboy web server
    % OR
    {prometheus_httpd, "2.1.11"}  % If using built-in httpd
]}.
```

**Add metrics endpoint to your application**:

Using Cowboy (recommended):
```erlang
% In your Cowboy routes
Dispatch = cowboy_router:compile([
    {'_', [
        % Your app routes
        {"/metrics", prometheus_cowboy2_handler, []},  % Metrics endpoint
        ...
    ]}
]).
```

Using built-in httpd:
```erlang
% In your sys.config
{inets, [
    {services, [
        {httpd, [
            {port, 9090},
            {server_name, "metrics"},
            {server_root, "/tmp"},
            {document_root, "/tmp"},
            {modules, [prometheus_httpd]}
        ]}
    ]}
]}.
```

**Start Prometheus** - Configure Prometheus to scrape your metrics endpoint.

Create `prometheus.yml`:

```yaml
global:
  scrape_interval: 10s

scrape_configs:
  - job_name: 'dram'
    static_configs:
      - targets: ['localhost:9090']  # Your metrics endpoint
```

Start Prometheus:
```bash
docker run -p 9090:9090 \
  -v $(pwd)/prometheus.yml:/etc/prometheus/prometheus.yml \
  prom/prometheus:latest
```

### 2. Import the Dashboard

In Grafana:
1. Navigate to **Dashboards** → **Import**
2. Upload `dram-dashboard.json` or paste its contents
3. Select your Prometheus datasource
4. Click **Import**

### 3. Optional: OpenTelemetry for Distributed Tracing

While Dram uses Prometheus for metrics, you can still use OpenTelemetry for distributed tracing. Add to your `sys.config`:

```erlang
[
  {opentelemetry_api, [...]}  % Optional, for tracing only

  {dram, [
    % ... your dram config
  ]}
].
```

Dram automatically exports both Prometheus metrics (via `dram_metrics`) and OpenTelemetry traces (via `dram_telemetry`).

## Metrics Reference

Dram exports these Prometheus metrics automatically:

### Job Lifecycle Metrics (Counters)
- `dram_job_insert_total{worker, queue, priority}` - Jobs inserted
- `dram_job_complete_total{worker, queue}` - Jobs completed successfully
- `dram_job_fail_total{worker, queue}` - Jobs failed (will retry)
- `dram_job_discard_total{worker, queue}` - Jobs discarded (max attempts exceeded)
- `dram_job_timeout_total{worker, queue}` - Jobs timed out (exceeded deadline)
- `dram_job_cancel_total{worker, queue}` - Jobs cancelled

### Queue Metrics (Gauges)
- `dram_queue_available{queue}` - Jobs waiting in queue
- `dram_queue_executing{queue}` - Jobs currently executing
- `dram_queue_dispatch_total{queue}` - Queue dispatch operations (counter)
- `dram_queue_rate_limited_total{queue}` - Times queue was rate limited (counter)

### Performance Metrics (Histograms)
- `dram_job_wait_seconds{worker, queue}` - Time from insert to execution start
- `dram_job_duration_seconds{worker, queue}` - Job execution duration

### System Metrics (Counters)
- `dram_stager_transitions_total` - Jobs transitioned by stager
- `dram_pruner_deleted_total` - Jobs deleted by pruner

## Docker Compose Example

Complete monitoring stack:

```yaml
version: '3.8'

services:
  prometheus:
    image: prom/prometheus:latest
    ports:
      - "9090:9090"
    volumes:
      - ./prometheus.yml:/etc/prometheus/prometheus.yml
    command:
      - '--config.file=/etc/prometheus/prometheus.yml'
      - '--storage.tsdb.path=/prometheus'
    network_mode: "host"  # Access your app on localhost

  grafana:
    image: grafana/grafana:latest
    ports:
      - "3000:3000"
    environment:
      - GF_SECURITY_ADMIN_PASSWORD=admin
    volumes:
      - grafana-storage:/var/lib/grafana
      - ./grafana/dram-dashboard.json:/etc/grafana/provisioning/dashboards/dram.json

volumes:
  grafana-storage:
```

**prometheus.yml** (create in same directory):
```yaml
global:
  scrape_interval: 10s

scrape_configs:
  - job_name: 'dram'
    static_configs:
      - targets: ['localhost:9090']  # Your app's metrics endpoint
```

Start the stack:
```bash
docker-compose up -d
```

Access:
- Grafana: http://localhost:3000 (admin/admin)
- Prometheus: http://localhost:9090

## Alerts

The dashboard includes threshold markers for alerting:

- **Job Failure Rate** > 10/sec → Red
- **Queue Backlog** > 100 jobs → Red
- **Job Wait Time** > 30 seconds → Red
- **DLQ Insert Rate** > 1/sec → Red

Configure Grafana alerts based on these thresholds in **Alert Rules**.

## Customization

### Change Refresh Rate

Default: 10 seconds

To change, edit the dashboard JSON:
```json
"refresh": "5s"  // Change to 5s, 30s, 1m, etc.
```

### Add Custom Panels

1. Click **Add Panel** in Grafana
2. Select metric from dropdown
3. Configure visualization
4. Save dashboard

### Filter by Environment

Add a template variable:
```json
{
  "name": "environment",
  "type": "query",
  "query": "label_values(job_insert_total, environment)"
}
```

Then filter queries: `job_insert_total{environment="$environment"}`

## Troubleshooting

### Dashboard shows "No Data"

1. **Check Prometheus targets**
   ```bash
   curl http://localhost:9090/api/v1/targets
   ```
   Ensure `dram` job is UP

2. **Verify metrics endpoint**
   ```bash
   curl http://localhost:8889/metrics
   ```
   Should show `dram_*` metrics

3. **Check OpenTelemetry**
   ```bash
   # In your Erlang app
   application:ensure_all_started(opentelemetry_api).
   ```

### Metrics not updating

1. Check scrape interval in Prometheus config
2. Verify dram is emitting telemetry (check logs)
3. Ensure OpenTelemetry collector is running

### Wrong datasource

1. Edit dashboard
2. Settings → Variables → DS_PROMETHEUS
3. Select correct Prometheus datasource

## Production Best Practices

1. **Set retention** in Prometheus:
   ```yaml
   --storage.tsdb.retention.time=30d
   ```

2. **Enable authentication** in Grafana:
   ```yaml
   GF_AUTH_ANONYMOUS_ENABLED=false
   ```

3. **Use persistent volumes**:
   ```yaml
   volumes:
     - ./prometheus-data:/prometheus
     - ./grafana-data:/var/lib/grafana
   ```

4. **Set up alerting**:
   - Configure notification channels (Slack, PagerDuty, email)
   - Create alert rules for critical metrics
   - Test alerts regularly

## Comparison with Oban Pro

This dashboard provides similar visibility to Oban Pro's monitoring:

| Feature | Oban Pro | Dram Dashboard |
|---------|----------|----------------|
| **Real-time metrics** | ✅ | ✅ |
| **Queue health** | ✅ | ✅ |
| **Worker breakdown** | ✅ | ✅ |
| **Latency percentiles** | ✅ | ✅ |
| **DLQ monitoring** | ✅ | ✅ |
| **Historical data** | ✅ | ✅ (via Prometheus) |
| **Alerting** | ✅ | ✅ (via Grafana) |
| **Custom metrics** | ✅ | ✅ |
| **Cost** | Paid | Free (OSS) |

## Contributing

Improvements welcome! To add panels:

1. Edit dashboard in Grafana UI
2. Export as JSON
3. Replace `dram-dashboard.json`
4. Submit PR

## License

Apache 2.0
