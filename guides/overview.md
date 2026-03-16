# Dram - PostgreSQL-Backed Job Queue for Erlang

Dram is a PostgreSQL-backed job queue for Erlang/OTP applications, inspired by [Oban](https://github.com/oban-bg/oban). It provides reliable job processing with queues, retries, deadlines, hooks, and dead letter queue handling.

## What is Dram?

Dram helps you:

- **Process background jobs** - Send emails, generate reports, process uploads
- **Handle async work** - Offload slow operations from request/response cycles
- **Schedule tasks** - Run jobs at specific times or intervals
- **Retry failures** - Automatic exponential backoff for failed jobs
- **Scale horizontally** - Add more nodes without coordination
- **Monitor progress** - Track job states, errors, and execution times

## Key Features

### 🚀 Core Features

- **PostgreSQL-backed** - ACID guarantees, no separate message broker needed
- **Multiple queues** - Organize jobs by priority, type, or resource requirements
- **Concurrency control** - Limit concurrent jobs per queue
- **Priority scheduling** - Process high-priority jobs first
- **Distributed** - Run multiple nodes without coordination (uses DB locking)
- **Fault tolerant** - Jobs survive crashes, automatic retries with backoff
- **Observability** - OpenTelemetry integration with production-ready Grafana dashboard

### ⚡ Advanced Features

- **Execution deadlines** - Timeout jobs that run too long
- **Dead letter queue** - Handle jobs that fail permanently
- **Lifecycle hooks** - Customize behavior at each stage (before, after, error, timeout, discard)
- **Scheduled jobs** - Run jobs at specific times
- **Job cancellation** - Cancel individual jobs or entire workers
- **Automatic pruning** - Clean up old completed/discarded jobs

## Quick Example

### 1. Define a Worker

```erlang
-module(email_worker).
-behaviour(dram_worker).

-export([perform/1]).

perform(Job) ->
    #{args := #{to := To, subject := Subject, body := Body}} = Job,

    case send_email(To, Subject, Body) of
        ok ->
            {ok, #{sent_at => calendar:universal_time()}};
        {error, Reason} ->
            {error, Reason}
    end.

send_email(To, Subject, Body) ->
    % Your email logic here
    smtp_client:send(To, Subject, Body).
```

### 2. Insert Jobs

```erlang
% Simple job
{ok, JobId} = dram:insert(email_worker, #{
    to => "user@example.com",
    subject => "Welcome!",
    body => "Thanks for signing up."
}).

% Job with options
{ok, JobId} = dram:insert(email_worker, #{
    to => "admin@example.com",
    subject => "Alert",
    body => "System issue detected"
}, #{
    queue => <<"high_priority">>,
    priority => 1,
    max_attempts => 3,
    deadline => 30  % Must complete within 30 seconds
}).
```

### 3. Monitor Jobs

```erlang
% Get job status
{ok, Job} = dram:get_job(JobId),
State = maps:get(state, Job).
% States: scheduled, available, executing, completed, retryable, cancelled, discarded

% Cancel a job
ok = dram:cancel_job(JobId).
```

## Architecture Overview

```
┌─────────────────────────────────────────────────────────┐
│                  Your Application                        │
│  ┌──────────────┐  ┌──────────────┐  ┌──────────────┐  │
│  │ email_worker │  │ image_worker │  │ report_worker│  │
│  └──────────────┘  └──────────────┘  └──────────────┘  │
└─────────────────────────────────────────────────────────┘
                         │
                         ▼
┌─────────────────────────────────────────────────────────┐
│                    Dram System                           │
│  ┌──────────┐   ┌───────────┐   ┌──────────┐          │
│  │  Stager  │──▶│   Queue   │   │  Pruner  │          │
│  │(Polling) │   │ Executors │   │(Cleanup) │          │
│  └──────────┘   └───────────┘   └──────────┘          │
└─────────────────────────────────────────────────────────┘
                         │
                         ▼
                ┌─────────────────┐
                │   PostgreSQL    │
                │   dram_jobs     │
                └─────────────────┘
```

**How it works:**

1. **Stager** polls database for scheduled jobs (every 1s by default)
2. **Queue executors** fetch available jobs using `FOR UPDATE SKIP LOCKED`
3. **Job processes** execute worker's `perform/1` function
4. **Results** update database (completed, retryable, or discarded)
5. **Pruner** cleans up old jobs (every 60s by default)

See [Architecture Guide](architecture.md) for detailed explanation.

## Installation

### 1. Add Dependency

Add to `rebar.config`:

```erlang
{deps, [
    {dram, {git, "https://github.com/yourusername/dram.git", {branch, "main"}}}
]}.
```

### 2. Configure

Create `config/sys.config`:

```erlang
[
    {dram, [
        {pool, #{
            host => "localhost",
            port => 5432,
            database => "myapp_dev",
            user => "postgres",
            password => "postgres",
            pool_size => 10
        }},
        {queues, [
            {default, #{concurrency => 10}}
        ]},
        {stager, #{interval => 1000, limit => 100}},
        {pruner, #{interval => 60000, max_age => 3600}}
    ]}
].
```

### 3. Run Migrations

```bash
make setup
# Or manually:
rebar3 shell
> dram_migrations:up(dram).
```

### 4. Start Dram

Add to your supervision tree:

```erlang
-module(myapp_sup).
-behaviour(supervisor).

init([]) ->
    Children = [
        #{
            id => dram_sup,
            start => {dram_sup, start_link, []},
            type => supervisor
        }
    ],
    {ok, {{one_for_one, 10, 5}, Children}}.
```

See [Getting Started](getting_started.md) for detailed setup.

## Core Concepts

### Workers

Workers implement the `dram_worker` behavior and define job logic:

```erlang
-module(my_worker).
-behaviour(dram_worker).

-export([perform/1]).

perform(Job) ->
    #{args := Args} = Job,
    % Do work
    ok.
```

**Return values:**

- `ok` or `{ok, Result}` - Success
- `{error, Reason}` - Failure, will retry with backoff
- `{cancel, Reason}` - Cancel, won't retry

See [Workers Guide](workers.md) for details.

### Queues

Queues organize and limit concurrency:

```erlang
{queues, [
    {default, #{concurrency => 10}},      % General purpose
    {mailers, #{concurrency => 5}},       % Email sending
    {heavy, #{concurrency => 2}}          % CPU-intensive work
]}
```

Jobs in different queues run independently.

### Job States

Jobs flow through these states:

```
scheduled → available → executing → completed
                │           │
                │           ├─→ retryable → scheduled (retry)
                │           │
                │           └─→ discarded (max attempts)
                │
                └─→ cancelled
```

### Retries and Backoff

Failed jobs retry automatically with exponential backoff:

**Formula:** `attempt^4 + 15 + random(1-10)` seconds

**Example delays:**
- Attempt 1: ~16-26 seconds
- Attempt 2: ~31-41 seconds
- Attempt 3: ~96-106 seconds
- Attempt 4: ~271-281 seconds

Configure via `max_attempts`:

```erlang
dram:insert(worker, Args, #{max_attempts => 5}).
```

## Advanced Features

### Execution Deadlines

Timeout jobs that run too long:

```erlang
% Job must complete within 30 seconds
dram:insert(slow_worker, Args, #{deadline => 30}).
```

Implement `on_timeout/1` hook to handle timeouts:

```erlang
-module(slow_worker).
-export([perform/1, on_timeout/1]).

perform(Job) ->
    % Potentially slow work
    ok.

on_timeout(Job) ->
    % Cleanup, logging, alerting
    logger:warning("Job ~p timed out", [maps:get(id, Job)]),
    ok.
```

See [Execution Deadlines](execution_deadlines.md) for details.

### Dead Letter Queue

Handle jobs that fail permanently:

```erlang
% Enable DLQ in config
{dlq, #{
    enabled => true,
    queue => <<"dead_letter">>,
    reinsert => true
}}
```

Implement `on_discard/2` hook:

```erlang
-module(critical_worker).
-export([perform/1, on_discard/2]).

perform(Job) ->
    {error, <<"Always fails">>}.

on_discard(Job, Errors) ->
    % Alert, archive, send to external system
    alerting:send_alert(#{
        job_id => maps:get(id, Job),
        errors => Errors
    }),
    ok.
```

Manage DLQ jobs:

```erlang
% List DLQ jobs
{ok, Jobs} = dram:list_dead_letter_jobs().

% Retry a DLQ job
ok = dram:retry_dead_letter_job(JobId).

% Delete DLQ job
ok = dram:delete_dead_letter_job(JobId).
```

See [Dead Letter Queue](dead_letter_queue.md) for details.

### Lifecycle Hooks

Customize behavior at each stage:

```erlang
-module(advanced_worker).
-behaviour(dram_worker).

-export([
    perform/1,
    before_process/1,
    after_process/2,
    on_error/2,
    on_timeout/1,
    on_discard/2
]).

before_process(Job) ->
    % Setup: acquire resources, log start
    ok.

perform(Job) ->
    % Main work
    ok.

after_process(Job, Result) ->
    % Cleanup: release resources, log success
    ok.

on_error(Job, Error) ->
    % Handle failure: log, alert
    ok.

on_timeout(Job) ->
    % Handle timeout: cleanup, alert
    ok.

on_discard(Job, Errors) ->
    % Handle discard: archive, escalate
    ok.
```

See [Workers Guide](workers.md) for hook details.

### Scheduled Jobs

Run jobs at specific times:

```erlang
% Schedule for tomorrow at 9 AM
ScheduledTime = {{2026, 1, 26}, {9, 0, 0}},

dram:insert(report_worker, Args, #{
    scheduled_at => ScheduledTime
}).

% Jobs remain in 'scheduled' state until scheduled_at
```

### Priority

Control job ordering:

```erlang
% High priority (processed first)
dram:insert(urgent_worker, Args, #{priority => 0}).

% Normal priority
dram:insert(normal_worker, Args, #{priority => 5}).

% Low priority (processed last)
dram:insert(background_worker, Args, #{priority => 10}).
```

Lower number = higher priority.

### Custom Metadata

Store additional data:

```erlang
dram:insert(worker, Args, #{
    meta => #{
        user_id => 123,
        request_id => <<"abc-def">>,
        trace_id => <<"xyz-123">>
    }
}).

% Access in worker
perform(Job) ->
    #{meta := #{user_id := UserId}} = Job,
    logger:info("Processing job for user ~p", [UserId]),
    ok.
```

## Use Cases

### Background Job Processing

```erlang
% In your web handler
create_user(Name, Email) ->
    % Create user synchronously
    {ok, User} = db:insert_user(#{name => Name, email => Email}),

    % Send welcome email asynchronously
    dram:insert(email_worker, #{
        to => Email,
        template => "welcome",
        data => #{name => Name}
    }),

    {ok, User}.
```

### Scheduled Reports

```erlang
% Schedule daily report at 6 AM
schedule_daily_report() ->
    Tomorrow = add_days(calendar:universal_time(), 1),
    {{Y, M, D}, _} = Tomorrow,
    ScheduledTime = {{Y, M, D}, {6, 0, 0}},

    dram:insert(report_worker, #{
        report_type => "daily",
        date => {Y, M, D}
    }, #{
        scheduled_at => ScheduledTime,
        queue => <<"reports">>
    }).
```

### Webhook Delivery

```erlang
-module(webhook_worker).
-export([perform/1, on_error/2, on_discard/2]).

perform(Job) ->
    #{args := #{url := Url, event := Event, payload := Payload}} = Job,

    case http_client:post(Url, #{body => json:encode(Payload)}) of
        {ok, #{status := Status}} when Status >= 200, Status < 300 ->
            ok;
        {ok, #{status := Status}} when Status >= 400, Status < 500 ->
            % Client error, don't retry
            {cancel, io_lib:format("HTTP ~p", [Status])};
        {ok, #{status := Status}} when Status >= 500 ->
            % Server error, retry
            {error, io_lib:format("HTTP ~p", [Status])};
        {error, Reason} ->
            {error, Reason}
    end.

on_error(Job, Error) ->
    #{args := #{url := Url}} = Job,
    logger:warning("Webhook to ~s failed: ~p", [Url, Error]),
    ok.

on_discard(Job, Errors) ->
    #{args := #{url := Url, event := Event}} = Job,
    % Alert operations
    alerting:send_alert(#{
        title => "Webhook delivery failed",
        url => Url,
        event => Event,
        attempts => length(Errors)
    }),
    ok.
```

### Image Processing Pipeline

```erlang
% Upload handler
handle_upload(ImageFile) ->
    % Store original
    {ok, Url} = storage:upload(ImageFile),

    % Queue processing jobs
    Sizes = [thumbnail, small, medium, large],
    lists:foreach(fun(Size) ->
        dram:insert(image_processor, #{
            image_url => Url,
            size => Size
        }, #{
            queue => <<"images">>,
            deadline => 60
        })
    end, Sizes),

    {ok, Url}.
```

## Performance

### Throughput

With default settings:
- **Small jobs (< 100ms)**: 100-1000 jobs/second per node
- **Medium jobs (100ms-1s)**: 50-500 jobs/second per node
- **Large jobs (> 1s)**: Depends on concurrency

Increase throughput by:
- Adding more nodes
- Increasing queue concurrency
- Reducing stager interval
- Optimizing worker logic

### Latency

Job processing latency = stager interval + queue wait + execution time

- **Default stager interval**: 1 second
- **Queue wait**: Depends on concurrency and load
- **Execution time**: Depends on worker

For lower latency, reduce stager interval:

```erlang
{stager, #{interval => 100}}  % 100ms latency
```

### Scalability

Horizontal scaling:
- Add more nodes (no coordination needed)
- PostgreSQL handles distribution via locking
- Each node runs stager, queues, pruner independently

Vertical scaling:
- Increase queue concurrency
- Increase database connection pool
- Use more CPU cores

See [Architecture Guide](architecture.md) for performance details.

## Monitoring

### OpenTelemetry Events

Dram emits OpenTelemetry events when `opentelemetry_api` is available:

```erlang
% Events emitted by dram_telemetry module:
<<"job.insert">>        % Job inserted into database
<<"job.execute.*">>     % Job execution span (per worker)
<<"job.complete">>      % Job completed successfully
<<"job.fail">>          % Job failed
<<"job.cancel">>        % Job cancelled
<<"job.discard">>       % Job discarded
<<"job.timeout">>       % Job timed out
<<"queue.dispatch">>    % Queue fetched jobs
<<"stager.run">>        % Stager processed transitions
<<"pruner.run">>        % Pruner deleted jobs
```

The events are automatically emitted as OpenTelemetry events with attributes. You can view them in any OpenTelemetry-compatible backend (Jaeger, Honeycomb, DataDog, etc.).

Configure OpenTelemetry exporter in your application:

```erlang
% In sys.config
{opentelemetry, [
    {traces_exporter, otlp},
    {resource, [
        {service, #{name => <<"my_app">>}}
    ]}
]},

{opentelemetry_exporter, [
    {otlp_protocol, http_protobuf},
    {otlp_endpoint, "http://localhost:4318"}
]}.
```

### Database Queries

Monitor job states:

```sql
-- Queue backlog
SELECT queue, COUNT(*) FROM dram_jobs
WHERE state = 'available'
GROUP BY queue;

-- Currently executing
SELECT queue, COUNT(*) FROM dram_jobs
WHERE state = 'executing'
GROUP BY queue;

-- Recent failures
SELECT worker, COUNT(*) FROM dram_jobs
WHERE state IN ('retryable', 'discarded')
  AND attempted_at > NOW() - INTERVAL '1 hour'
GROUP BY worker;
```

### Application API

```erlang
% Get job details
{ok, Job} = dram:get_job(JobId).

% List DLQ jobs
{ok, DlqJobs} = dram:list_dead_letter_jobs().
```

## Design Philosophy

### What Dram Is

Essential job queue functionality for Erlang applications:

- **PostgreSQL-backed** - ACID guarantees, no separate message broker
- **Core features** - Queues, retries, deadlines, hooks, dead letter queue
- **Distributed-safe** - Multiple nodes without coordination (DB locking)
- **Production-ready** - Reliable processing for straightforward use cases

### What Dram Is NOT

- **Not a cron scheduler** - Use self-rescheduling pattern for recurring jobs
- **Not a workflow engine** - No job dependencies or complex workflows
- **Not an admin dashboard** - Manage via SQL and Erlang API
- **Not rate-limited** - No built-in per-queue or per-worker throttling
- **Not plugin-based** - Built-in features only, no extension system

### When to Use Dram

**Good fit:**
- Erlang applications
- Background job processing (emails, reports, uploads, webhooks)
- Async work offloading (slow operations, external APIs)
- Production systems with straightforward job queue needs

**Not a good fit:**
- Cron/scheduled recurring jobs (no built-in cron, use external cron instead)
- Workflow dependencies (no job chains)
- Web dashboard (SQL/API only)
- Rate limiting (no throttling)
- Elixir applications (use [Oban](https://github.com/oban-bg/oban))

## Documentation

- [Getting Started](getting_started.md) - Installation and setup
- [Architecture](architecture.md) - How dram works internally
- [Workers](workers.md) - Creating workers and lifecycle hooks
- [Execution Deadlines](execution_deadlines.md) - Timeout handling
- [Dead Letter Queue](dead_letter_queue.md) - Failure handling
- [External Cron](external_cron.md) - Using system cron with dram
- [Configuration](configuration.md) - All configuration options

## License

Apache 2.0

## Credits

Inspired by [Oban](https://github.com/oban-bg/oban) by Parker Selbert.
