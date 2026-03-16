# Configuration Reference

This guide documents all configuration options available in dram.

## Configuration Location

Dram is configured via `config/sys.config` in your Erlang application:

```erlang
[
    {dram, [
        % Configuration options go here
    ]}
].
```

For releases using `sys.config.src`, you can use environment variables:

```erlang
[
    {dram, [
        {pool, #{
            host => "${DB_HOST}",
            port => ${DB_PORT},
            database => "${DB_NAME}",
            user => "${DB_USER}",
            password => "${DB_PASSWORD}"
        }}
    ]}
].
```

## Complete Configuration Example

```erlang
[
    {dram, [
        % PostgreSQL connection pool
        {pool, #{
            host => "localhost",
            port => 5432,
            database => "myapp_prod",
            user => "postgres",
            password => "secret",
            pool_size => 10,
            queue_target => 50,
            queue_interval => 1000
        }},

        % Queue definitions
        {queues, [
            {default, #{concurrency => 10}},
            {mailers, #{concurrency => 5}},
            {analytics, #{concurrency => 2}},
            {background, #{concurrency => 20}}
        ]},

        % Job staging configuration
        {stager, #{
            interval => 1000,    % Poll every 1 second
            limit => 100         % Fetch up to 100 jobs per poll
        }},

        % Job pruning configuration
        {pruner, #{
            interval => 60000,   % Run every 60 seconds
            max_age => 3600      % Delete jobs older than 1 hour
        }},

        % Dead letter queue configuration
        {dlq, #{
            enabled => true,
            queue => <<"dead_letter">>,
            reinsert => true
        }}
    ]}
].
```

## Configuration Options

### Pool Configuration

Controls the PostgreSQL connection pool (powered by `pgo`).

```erlang
{pool, #{
    host => "localhost",           % PostgreSQL host
    port => 5432,                  % PostgreSQL port
    database => "dram_prod",       % Database name
    user => "postgres",            % Username
    password => "secret",          % Password
    pool_size => 10,               % Number of connections
    queue_target => 50,            % Connection checkout queue target (ms)
    queue_interval => 1000         % Connection checkout queue interval (ms)
}}
```

**Options:**

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `host` | string | `"localhost"` | PostgreSQL server hostname |
| `port` | integer | `5432` | PostgreSQL server port |
| `database` | string | required | Database name |
| `user` | string | `"postgres"` | Database user |
| `password` | string | `""` | Database password |
| `pool_size` | integer | `10` | Number of connections in pool |
| `queue_target` | integer | `50` | Target time (ms) for connection checkout |
| `queue_interval` | integer | `1000` | Interval (ms) for queue management |

**Pool Sizing Recommendations:**

- **Small apps (< 1000 jobs/hour):** 5-10 connections
- **Medium apps (1000-10000 jobs/hour):** 10-20 connections
- **Large apps (> 10000 jobs/hour):** 20-50 connections

Higher concurrency requires more connections:

```erlang
% Total concurrency across all queues
TotalConcurrency = 10 + 5 + 2 = 17

% Recommended pool size: 1.5x total concurrency
PoolSize = ceil(17 * 1.5) = 26
```

### Queue Configuration

Defines queues and their concurrency limits.

```erlang
{queues, [
    {queue_name, #{concurrency => N}},
    ...
]}
```

**Options:**

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `concurrency` | integer | required | Max concurrent jobs for this queue |

**Examples:**

```erlang
% Basic queues
{queues, [
    {default, #{concurrency => 10}},
    {mailers, #{concurrency => 5}}
]}.

% Queues by purpose
{queues, [
    % High-priority user-facing work
    {realtime, #{concurrency => 20}},

    % Background processing
    {background, #{concurrency => 10}},

    % Rate-limited external APIs
    {api_calls, #{concurrency => 2}},

    % Resource-intensive tasks
    {reports, #{concurrency => 1}},

    % Dead letter queue
    {dead_letter, #{concurrency => 1}}
]}.
```

**Concurrency Guidelines:**

- **CPU-bound jobs:** Set concurrency to number of CPU cores
- **I/O-bound jobs:** Can exceed CPU cores (10-20x)
- **Rate-limited APIs:** Set to API rate limit (e.g., 5 req/sec = concurrency 5)
- **Memory-intensive jobs:** Lower concurrency to avoid OOM
- **Default queue:** Start with 10, adjust based on load

### Stager Configuration

Controls how often dram polls for available jobs.

```erlang
{stager, #{
    interval => 1000,    % Poll interval in milliseconds
    limit => 100         % Max jobs to fetch per poll
}}
```

**Options:**

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `interval` | integer | `1000` | Time (ms) between polls |
| `limit` | integer | `100` | Max jobs to fetch per poll per queue |

**Tuning Guidelines:**

**Low Latency (< 1 second):**
```erlang
{stager, #{interval => 500, limit => 50}}
% Jobs processed within 500ms of becoming available
% Higher database load
```

**Balanced (1-2 seconds):**
```erlang
{stager, #{interval => 1000, limit => 100}}
% Good balance of latency and database load (default)
```

**High Throughput (batch processing):**
```erlang
{stager, #{interval => 5000, limit => 500}}
% Process jobs in larger batches
% Lower database overhead, higher latency
```

**Trade-offs:**

- **Lower interval** → Lower latency, higher DB load
- **Higher interval** → Higher latency, lower DB load
- **Higher limit** → More efficient fetching, higher memory usage
- **Lower limit** → Lower memory usage, more frequent queries

### Pruner Configuration

Controls automatic cleanup of completed and discarded jobs.

```erlang
{pruner, #{
    interval => 60000,   % Run every 60 seconds
    max_age => 3600      % Delete jobs older than 1 hour
}}
```

**Options:**

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `interval` | integer | `60000` | Time (ms) between pruning runs |
| `max_age` | integer | `3600` | Age (seconds) before job is deleted |

**Examples:**

```erlang
% Keep completed jobs for 1 hour
{pruner, #{interval => 60000, max_age => 3600}}.

% Keep completed jobs for 24 hours
{pruner, #{interval => 3600000, max_age => 86400}}.

% Keep completed jobs for 7 days
{pruner, #{interval => 3600000, max_age => 604800}}.

% Aggressive cleanup (1 minute retention)
{pruner, #{interval => 30000, max_age => 60}}.

% Disable pruning (set very high values)
{pruner, #{interval => 86400000, max_age => 31536000}}.
```

**What Gets Pruned:**

- Jobs with `state = 'completed'` older than `max_age`
- Jobs with `state = 'discarded'` older than `max_age`

**Not Pruned:**

- Jobs in `scheduled`, `available`, `executing`, `retryable`, `cancelled` states
- Jobs younger than `max_age`

**Retention Guidelines:**

| Use Case | Recommended max_age |
|----------|-------------------|
| Development | 60-300 seconds |
| Staging | 3600 seconds (1 hour) |
| Production (high volume) | 3600-7200 seconds (1-2 hours) |
| Production (compliance) | 604800+ seconds (7+ days) |
| Debugging/audit | 2592000+ seconds (30+ days) |

**Warning:** Very high retention leads to large table size and slower queries.

### Dead Letter Queue Configuration

Controls the built-in DLQ system.

```erlang
{dlq, #{
    enabled => true,              % Enable DLQ
    queue => <<"dead_letter">>,   % Queue name
    reinsert => true              % Auto-reinsert discarded jobs
}}
```

**Options:**

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `enabled` | boolean | `false` | Enable DLQ feature |
| `queue` | binary | `<<"dead_letter">>` | Queue name for DLQ jobs |
| `reinsert` | boolean | `false` | Automatically reinsert discarded jobs |

**Examples:**

```erlang
% Disabled (default)
{dlq, #{enabled => false}}.

% Enabled with default queue
{dlq, #{
    enabled => true,
    queue => <<"dead_letter">>,
    reinsert => true
}}.

% Multiple DLQ queues (custom implementation)
{dlq, #{
    enabled => true,
    critical_queue => <<"critical_dlq">>,
    normal_queue => <<"normal_dlq">>,
    background_queue => <<"background_dlq">>,
    reinsert => true
}}.
```

**Note:** When `reinsert => true`, you must add the DLQ queue to your queues configuration:

```erlang
{queues, [
    {default, #{concurrency => 10}},
    {dead_letter, #{concurrency => 1}}  % Add this
]}.
```

## Environment-Specific Configuration

### Development

```erlang
[
    {dram, [
        {pool, #{
            host => "localhost",
            port => 5432,
            database => "dram_dev",
            user => "postgres",
            password => "postgres",
            pool_size => 5
        }},
        {queues, [
            {default, #{concurrency => 2}}
        ]},
        {stager, #{interval => 1000, limit => 50}},
        {pruner, #{interval => 30000, max_age => 60}},  % Aggressive cleanup
        {dlq, #{enabled => true, reinsert => true, queue => <<"dlq">>}}
    ]}
].
```

### Test

```erlang
[
    {dram, [
        {pool, #{
            host => "localhost",
            port => 5432,
            database => "dram_test",
            user => "postgres",
            password => "postgres",
            pool_size => 5
        }},
        {queues, [
            {default, #{concurrency => 5}}
        ]},
        {stager, #{interval => 100, limit => 10}},      % Fast polling for tests
        {pruner, #{interval => 5000, max_age => 10}},   % Quick cleanup
        {dlq, #{enabled => true, reinsert => true, queue => <<"dlq">>}}
    ]}
].
```

### Staging

```erlang
[
    {dram, [
        {pool, #{
            host => "${DB_HOST}",
            port => 5432,
            database => "dram_staging",
            user => "${DB_USER}",
            password => "${DB_PASSWORD}",
            pool_size => 10
        }},
        {queues, [
            {default, #{concurrency => 10}},
            {mailers, #{concurrency => 5}},
            {background, #{concurrency => 5}}
        ]},
        {stager, #{interval => 1000, limit => 100}},
        {pruner, #{interval => 60000, max_age => 7200}},  % 2 hour retention
        {dlq, #{enabled => true, reinsert => true, queue => <<"dlq">>}}
    ]}
].
```

### Production

```erlang
[
    {dram, [
        {pool, #{
            host => "${DB_HOST}",
            port => 5432,
            database => "dram_prod",
            user => "${DB_USER}",
            password => "${DB_PASSWORD}",
            pool_size => 25,
            queue_target => 50,
            queue_interval => 1000
        }},
        {queues, [
            {default, #{concurrency => 20}},
            {realtime, #{concurrency => 10}},
            {mailers, #{concurrency => 10}},
            {api_calls, #{concurrency => 5}},
            {analytics, #{concurrency => 3}},
            {reports, #{concurrency => 2}},
            {background, #{concurrency => 15}},
            {dead_letter, #{concurrency => 1}}
        ]},
        {stager, #{interval => 1000, limit => 200}},
        {pruner, #{interval => 3600000, max_age => 86400}},  % 24 hour retention
        {dlq, #{
            enabled => true,
            reinsert => true,
            queue => <<"dead_letter">>
        }}
    ]},

    % OpenTelemetry for production monitoring
    {opentelemetry, [
        {resource, #{
            service => #{name => "dram"}
        }}
    ]}
].
```

## Runtime Configuration Access

You can access configuration at runtime using `dram_config` module:

```erlang
% Get all queues
Queues = dram_config:get_queues().
% Returns: [{default, #{concurrency => 10}}, ...]

% Get stager config
Stager = dram_config:get_stager_config().
% Returns: #{interval => 1000, limit => 100}

% Get pruner config
Pruner = dram_config:get_pruner_config().
% Returns: #{interval => 60000, max_age => 3600}

% Get pool name
Pool = dram_config:get_pool_name().
% Returns: dram

% Get pool config
PoolConfig = dram_config:get_pool_config().
% Returns: #{host => "localhost", port => 5432, ...}

% Get DLQ config
DlqConfig = dram_config:get_dlq_config().
% Returns: #{enabled => true, queue => <<"dead_letter">>, ...}
```

## Job-Level Configuration

Some options can be set per-job when inserting:

```erlang
dram:insert(Worker, Args, #{
    queue => <<"custom_queue">>,      % Queue name (default: <<"default">>)
    priority => 1,                    % Priority (default: 0)
    max_attempts => 5,                % Max retries (default: 20)
    scheduled_at => {{2026,1,26},{10,0,0}},  % Schedule time (default: now)
    deadline => 30,                   % Timeout in seconds (default: none)
    meta => #{                        % Custom metadata (default: #{})
        user_id => 123,
        request_id => <<"abc-def">>
    }
}).
```

**Job Options:**

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `queue` | binary | `<<"default">>` | Queue to insert job into |
| `priority` | integer | `0` | Priority (lower = higher priority) |
| `max_attempts` | integer | `20` | Maximum retry attempts |
| `scheduled_at` | datetime | `now()` | When job should become available |
| `deadline` | integer \| datetime | `undefined` | Execution timeout |
| `meta` | map | `#{}` | Custom metadata (stored as JSONB) |

## Performance Tuning

### High Throughput Configuration

For processing thousands of jobs per second:

```erlang
{dram, [
    {pool, #{
        pool_size => 50,              % Large pool
        queue_target => 25,           % Fast checkout
        queue_interval => 500
    }},
    {queues, [
        {default, #{concurrency => 100}}  % High concurrency
    ]},
    {stager, #{
        interval => 500,              % Fast polling
        limit => 500                  % Large batches
    }},
    {pruner, #{
        interval => 60000,
        max_age => 300                % Aggressive cleanup
    }}
]}.
```

### Low Latency Configuration

For real-time job processing (< 500ms latency):

```erlang
{dram, [
    {pool, #{pool_size => 20}},
    {queues, [
        {realtime, #{concurrency => 50}}
    ]},
    {stager, #{
        interval => 100,              % Poll every 100ms
        limit => 50
    }},
    {pruner, #{interval => 30000, max_age => 60}}
]}.
```

### Low Resource Configuration

For constrained environments (minimal CPU/memory):

```erlang
{dram, [
    {pool, #{pool_size => 3}},
    {queues, [
        {default, #{concurrency => 2}}
    ]},
    {stager, #{
        interval => 5000,             % Slow polling
        limit => 10                   % Small batches
    }},
    {pruner, #{interval => 300000, max_age => 60}}
]}.
```

## Database Configuration

### Connection String Format

If you prefer connection strings over maps:

```erlang
% Not directly supported by dram, but pgo supports it
% You would need to modify dram_sup to accept connection strings

% Example for reference:
"postgresql://user:password@localhost:5432/database?pool_size=10"
```

### SSL/TLS Configuration

To enable SSL for PostgreSQL connections:

```erlang
{pool, #{
    host => "db.example.com",
    port => 5432,
    database => "dram_prod",
    user => "dram_user",
    password => "secret",
    pool_size => 10,
    ssl => true,                      % Enable SSL
    ssl_options => [
        {verify, verify_peer},
        {cacertfile, "/path/to/ca.crt"},
        {certfile, "/path/to/client.crt"},
        {keyfile, "/path/to/client.key"}
    ]
}}
```

### Read Replicas

For read-heavy workloads, you can configure separate read replicas (requires custom implementation):

```erlang
% Example pattern (not built-in):
{pool, #{
    primary => #{
        host => "primary.db.example.com",
        port => 5432,
        pool_size => 20
    },
    replicas => [
        #{host => "replica1.db.example.com", pool_size => 10},
        #{host => "replica2.db.example.com", pool_size => 10}
    ]
}}
```

## Monitoring Configuration

### Telemetry

Dram emits telemetry events when OpenTelemetry is available:

```erlang
% Enable OpenTelemetry
{opentelemetry, [
    {resource, #{
        service => #{name => "dram"},
        attributes => #{
            environment => "production",
            version => "1.0.0"
        }
    }},
    {traces, #{
        enabled => true,
        exporter => {opentelemetry_exporter, #{
            endpoint => "http://localhost:4318"
        }}
    }}
]}.
```

No dram-specific configuration needed - telemetry is automatic when OpenTelemetry is started.

## Migration Notes

### Upgrading from v1.x to v2.x

If upgrading, note these configuration changes:

```erlang
% Old format (v1.x):
{dram, [
    {db_host, "localhost"},
    {db_port, 5432},
    {db_name, "dram"}
]}.

% New format (v2.x):
{dram, [
    {pool, #{
        host => "localhost",
        port => 5432,
        database => "dram"
    }}
]}.
```

## Troubleshooting

### Common Configuration Issues

**Issue: Jobs not being processed**

```erlang
% Check stager is configured
{stager, #{interval => 1000, limit => 100}}.

% Check queue exists
{queues, [
    {default, #{concurrency => 10}}
]}.
```

**Issue: Connection pool exhausted**

```erlang
% Increase pool size
{pool, #{pool_size => 20}}.  % Was 10

% Or reduce concurrency
{queues, [
    {default, #{concurrency => 5}}  % Was 10
]}.
```

**Issue: High database load**

```erlang
% Increase stager interval
{stager, #{interval => 5000}}.  % Was 1000

% Reduce fetch limit
{stager, #{limit => 50}}.  % Was 200
```

**Issue: DLQ not working**

```erlang
% Ensure DLQ enabled
{dlq, #{enabled => true, reinsert => true}}.

% Ensure DLQ queue exists
{queues, [
    {dead_letter, #{concurrency => 1}}
]}.
```

## Next Steps

- Review [Getting Started](getting_started.md) for setup instructions
- Learn about [Workers](workers.md) for implementing job logic
- Configure [Execution Deadlines](execution_deadlines.md) for timeouts
- Set up [Dead Letter Queue](dead_letter_queue.md) for failure handling
- Understand [Architecture](architecture.md) for system internals
