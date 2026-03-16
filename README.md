# Dram

An Erlang job queue using PostgreSQL, inspired by [Oban](https://github.com/oban-bg/oban).

## Features

- **PostgreSQL-backed** - Jobs stored reliably in PostgreSQL
- **Distributed-safe** - Uses `SELECT FOR UPDATE SKIP LOCKED` for safe job claiming across multiple nodes
- **Multiple queues** - Isolated queues with independent concurrency limits
- **Priority support** - Jobs can have priorities 0-9 (lower = higher priority)
- **Scheduled jobs** - Execute jobs at specific times in the future
- **Automatic retries** - Failed jobs retry with exponential backoff
- **Execution deadlines** - Jobs can timeout if they exceed a maximum execution time
- **Dead letter queue** - Handle discarded jobs with hooks and optional re-queuing
- **Lifecycle hooks** - Customize behavior with `before_process`, `after_process`, `on_error`, `on_timeout`, `on_discard` callbacks
- **Push-based dispatch** - Uses PostgreSQL LISTEN/NOTIFY for immediate job processing
- **Job lifecycle** - 7-state machine (scheduled → available → executing → completed/retryable/cancelled/discarded)
- **Automatic cleanup** - Old completed jobs are automatically pruned
- **OpenTelemetry integration** - Optional observability support

## About the Name

A **dram** is a small measure of whisky, particularly in Scotland. Just as a dram is a focused pour of the good stuff, this library is a focused implementation of job queue functionality - providing the essential features without the complexity of enterprise add-ons.

The naming also pays homage to [Oban](https://github.com/oban-bg/oban), a picturesque whisky distillery town on the west coast of Scotland. Both names celebrate the Scottish tradition of quality craftsmanship, whether in whisky or in software.

**Why Dram?**
- **Native Erlang** - Built for Erlang/OTP, not a port from Elixir
- **Essential features** - Queues, retries, deadlines, hooks, DLQ
- **Direct PostgreSQL** - Uses pgo, no Ecto dependency
- **Simple and focused** - No plugins, no enterprise bloat

Sláinte! 🥃

## Documentation

Comprehensive guides are available in the `guides/` directory:

- **[Overview](guides/overview.md)** - Introduction to dram and key concepts
- **[Getting Started](guides/getting_started.md)** - Installation, setup, and your first job
- **[Using from Elixir](guides/elixir.md)** - Complete guide for Elixir applications
- **[Architecture](guides/architecture.md)** - How dram works internally
- **[Workers](guides/workers.md)** - Creating workers and using lifecycle hooks
- **[Execution Deadlines](guides/execution_deadlines.md)** - Timeout handling for jobs
- **[Dead Letter Queue](guides/dead_letter_queue.md)** - Handling failed jobs
- **[Configuration](guides/configuration.md)** - Complete configuration reference

## Installation

Add dram to your `rebar.config` dependencies:

```erlang
{deps, [
    {dram, {git, "https://github.com/yourusername/dram.git", {branch, "main"}}}
]}.
```

## Quick Start

### 1. Configure Dram

Create `config/sys.config`:

```erlang
[
  {dram, [
    % PostgreSQL connection pool
    {pool, #{
      pool_name => dram,
      pool_size => 10,
      host => "localhost",
      port => 5432,
      database => "dram_dev",
      user => "postgres",
      password => "postgres"
    }},

    % Job queues
    {queues, [
      {default, #{limit => 10}}
    ]}
  ]}
].
```

Dram is a proper OTP application that manages pgo as a dependency. You only need to configure dram!

### 2. Create Database

```bash
createdb dram_dev
```

### 3. Start Dram

That's it! Just start dram and it will automatically run migrations if needed:

```erlang
dram:start().
```

On first startup, dram will:
1. Start the pgo connection pool
2. Check if migrations have been run
3. **Automatically run migrations** if the database tables don't exist
4. Start all queue processes

You can also run migrations manually if you prefer:

```erlang
dram:run_migrations().
dram:start().
```

### 4. Create a Worker

```erlang
-module(my_worker).
-behaviour(dram_worker).

-export([perform/1]).

perform(Job) ->
    #{args := Args} = Job,
    io:format("Processing job: ~p~n", [Args]),
    % Do work here
    ok.  % Return ok, {error, Reason}, or {cancel, Reason}
```

### 5. Insert and Process Jobs

```erlang
% Insert a job
{ok, JobId} = dram:insert(my_worker, #{task => <<"Send email">>}).

% Insert with options
dram:insert(my_worker, #{task => <<"Process data">>}, #{
    queue => <<"mailers">>,
    priority => 1,
    max_attempts => 10
}).

% Schedule for later
FutureTime = calendar:universal_time(),  % Add time offset as needed
dram:insert(my_worker, #{task => <<"Scheduled task">>}, #{
    scheduled_at => FutureTime
}).

% Unique jobs - prevent duplicates
dram:insert(email_worker, #{to => "user@example.com"}, #{
    unique => true  % Only one job with same worker+args+queue
}).

% Unique within time period (e.g., 60 seconds)
dram:insert(cache_refresh_worker, #{key => <<"users">>}, #{
    unique => 3600  % Only one job per hour
}).

% Unique with custom states
dram:insert(export_worker, #{user_id => 123}, #{
    unique => #{
        period => 300,  % 5 minutes
        states => [available, scheduled, executing]  % Check these states only
    }
}).
```

### Unique Jobs

Dram supports unique jobs to prevent duplicate jobs from being queued. When you insert a job with the `unique` option, dram checks if a matching job already exists.

**Uniqueness is determined by:**
- Worker module
- Arguments (exact match)
- Queue name

**Options:**

```erlang
% Simple uniqueness - checks all non-terminal states
{unique => true}

% Time-based uniqueness - only check jobs inserted within period (seconds)
{unique => 60}  % Only one job per 60 seconds

% Custom configuration
{unique => #{
    period => 3600,  % Check jobs from last hour
    states => [available, scheduled]  % Only check these states
}}
```

**Return values:**

When a duplicate is found, dram returns `{ok, {duplicate, ExistingJobId}}` instead of inserting a new job.

**Example use cases:**

```erlang
% Prevent duplicate email sends
case dram:insert(email_worker, #{to => Email, body => Body}, #{unique => true}) of
    {ok, JobId} when is_integer(JobId) ->
        io:format("Job queued: ~p~n", [JobId]);
    {ok, {duplicate, ExistingId}} ->
        io:format("Job already queued: ~p~n", [ExistingId])
end.

% Rate-limited cache refresh (max once per hour)
dram:insert(cache_worker, #{key => <<"popular_items">>}, #{
    unique => 3600
}).

% User-specific exports (only one export per user at a time)
dram:insert(export_worker, #{user_id => UserId, format => csv}, #{
    unique => true,
    queue => <<"exports">>
}).
```

## Configuration

### Application Configuration

Dram is a complete OTP application that manages pgo internally. All configuration is done in the `dram` section of `sys.config`:

```erlang
{dram, [
  % PostgreSQL connection pool
  {pool, #{
    pool_name => dram,
    pool_size => 10,
    host => "localhost",
    port => 5432,
    database => "dram_dev",
    user => "postgres",
    password => "postgres"
  }},

  % Queues, pruner, stager config...
]}
```

### Queue Configuration

Queues can be configured with:
- `limit` - Maximum concurrent jobs (default: 10)
- `dispatch_cooldown` - Milliseconds between job fetch attempts (default: 5)

```erlang
{dram, [
  {queues, [
    {default, #{limit => 10}},
    {mailers, #{limit => 20, dispatch_cooldown => 100}},
    {events, #{limit => 50}}
  ]}
]}
```

### Pruner Configuration

```erlang
{pruner, #{
    enabled => true,      % Enable/disable pruner
    interval => 30000,    % Run every 30 seconds
    max_age => 60        % Delete jobs older than 60 seconds
}}
```

### Stager Configuration

```erlang
{stager, #{
    interval => 1000  % Check for scheduled/retryable jobs every second
}}
```

### OpenTelemetry Integration

Dram supports optional OpenTelemetry integration for observability. When OpenTelemetry is configured, dram automatically emits spans and events for:

- **Job lifecycle events**: insert, execute start/stop, complete, fail, cancel, discard
- **Queue operations**: job dispatch and fetching
- **Background processes**: stager transitions, pruner cleanup

To enable OpenTelemetry support:

1. Add `opentelemetry_api` and related packages to your dependencies:

```erlang
{deps, [
    {dram, {git, "https://github.com/yourusername/dram.git", {branch, "main"}}},
    {opentelemetry_api, "~> 1.3"},
    {opentelemetry, "~> 1.4"},
    {opentelemetry_exporter, "~> 1.7"}
]}.
```

2. Configure OpenTelemetry in your `sys.config`:

```erlang
[
  {opentelemetry, [
    {traces_exporter, otlp},
    {resource, [
      {service, #{name => <<"my_app">>}},
      {deployment, #{environment => <<"production">>}}
    ]}
  ]},

  {opentelemetry_exporter, [
    {otlp_protocol, http_protobuf},
    {otlp_endpoint, "http://localhost:4318"}
  ]},

  {dram, [
    % ... dram configuration
  ]}
].
```

3. Start the applications:

```erlang
application:ensure_all_started(opentelemetry_exporter),
application:ensure_all_started(dram).
```

**Telemetry Events Emitted:**

- `job.insert` - When a job is inserted with attributes: job.id, job.worker, job.queue, job.priority
- `job.execute.{worker}` - Span for job execution with attributes: job.id, job.worker, job.queue, job.attempt
- `job.complete` - When a job completes successfully
- `job.fail` - When a job fails and will retry
- `job.cancel` - When a job is cancelled
- `job.discard` - When a job exceeds max attempts
- `queue.dispatch` - Queue fetching jobs with attributes: queue.name, queue.jobs_fetched
- `stager.run` - Stager processing with attribute: stager.transitions
- `pruner.run` - Pruner cleanup with attribute: pruner.deleted

If OpenTelemetry is not configured, dram gracefully degrades and runs without telemetry (no performance impact).

### Grafana Dashboard

A production-ready Grafana dashboard is available in the [grafana/](grafana/) directory. Import it to get Oban Pro-level observability:

- **Overview** - Job insert rate, completion rate, failure rate
- **Queue Health** - Backlog and executing jobs per queue
- **Latency & Performance** - Wait time percentiles (p50/p95/p99), execution duration by worker
- **Worker Breakdown** - Job distribution and error rates per worker
- **Dead Letter Queue** - DLQ insert rate, size, and timeout monitoring
- **System Health** - Stager transitions and pruner activity

See [grafana/README.md](grafana/README.md) for setup instructions with Prometheus and OpenTelemetry Collector.

## Job States

Jobs flow through these states:

1. **scheduled** - Job waiting for `scheduled_at` time
2. **available** - Ready for execution
3. **executing** - Currently running
4. **completed** - Successfully finished
5. **retryable** - Failed but will retry
6. **cancelled** - Manually cancelled
7. **discarded** - Exhausted all retry attempts

## Worker Return Values

Workers should implement `perform/1` and return:

- `ok` - Job completed successfully
- `{error, Reason}` - Job failed, will retry (up to max_attempts)
- `{cancel, Reason}` - Job cancelled permanently

## API Reference

### Job Management

```erlang
% Insert job
dram:insert(Worker, Args) -> {ok, JobId} | {error, Reason}.
dram:insert(Worker, Args, Opts) -> {ok, JobId} | {error, Reason}.

% Cancel job
dram:cancel_job(JobId) -> ok | {error, Reason}.
```

### Queue Management

```erlang
% Start/stop queues dynamically
dram:start_queue(QueueName) -> ok.
dram:stop_queue(QueueName) -> ok.

% Pause/resume queues
dram:pause_queue(QueueName) -> ok.
dram:resume_queue(QueueName) -> ok.
```

### Database

```erlang
% Run migrations
dram:run_migrations() -> ok.
```

## Examples

### Basic Worker

```erlang
-module(email_worker).
-behaviour(dram_worker).
-export([perform/1]).

perform(Job) ->
    #{args := #{to := Email, subject := Subject, body := Body}} = Job,
    case send_email(Email, Subject, Body) of
        ok -> ok;
        {error, Reason} -> {error, Reason}
    end.
```

### Worker with Retry Logic

```erlang
-module(api_worker).
-behaviour(dram_worker).
-export([perform/1]).

perform(Job) ->
    #{args := #{url := Url}, attempt := Attempt} = Job,
    case httpc:request(get, {Url, []}, [], []) of
        {ok, {{_, 200, _}, _, Body}} ->
            process_response(Body),
            ok;
        {ok, {{_, Code, _}, _, _}} when Code >= 500 ->
            % Temporary error, retry
            {error, {http_error, Code}};
        {ok, {{_, Code, _}, _, _}} ->
            % Permanent error, cancel
            {cancel, {http_error, Code}};
        {error, Reason} ->
            {error, Reason}
    end.
```

### Recurring Jobs

Dram does not include built-in cron scheduling. Instead, use:

**Option 1: External cron** (recommended)
```bash
# System crontab triggers dram job insertion
0 2 * * * /usr/local/bin/trigger-daily-report.sh
```

See [External Cron Guide](guides/external_cron.md) for details on using system cron, systemd timers, or Kubernetes CronJobs.

**Option 2: Self-rescheduling pattern**
```erlang
-module(recurring_worker).
-behaviour(dram_worker).
-export([perform/1]).

perform(Job) ->
    % Do recurring work
    perform_cleanup(),

    % Reschedule for next run (1 hour from now)
    NextRun = calendar:datetime_to_gregorian_seconds(calendar:universal_time()) + 3600,
    NextTime = calendar:gregorian_seconds_to_datetime(NextRun),

    dram:insert(?MODULE, #{}, #{scheduled_at => NextTime}),
    ok.
```

### Example Application

For a complete working example with realistic traffic simulation, check out [exampleapp](https://github.com/kivra/exampleapp).

This example application demonstrates:
- **Complete OTP application setup** with dram integration
- **Multiple worker types** handling different job patterns
- **Traffic simulation** that generates various types of jobs (emails, notifications, reports)
- **Realistic workloads** with different priorities and scheduling patterns
- **Error handling** showing how jobs fail and retry
- **Monitoring** of queue depths and job throughput

The exampleapp is useful for:
- Learning how to integrate dram into a real application
- Testing dram under realistic load patterns
- Understanding worker design patterns
- Experimenting with queue configuration and tuning

## Architecture

Dram uses:

- **pgo** - PostgreSQL client for Erlang
- **Erlang/OTP json module** - Built-in JSON encoding/decoding (OTP 27+)
- **SELECT FOR UPDATE SKIP LOCKED** - Distributed-safe job claiming
- **LISTEN/NOTIFY** - Push-based job dispatch
- **OTP Supervision Trees** - Fault tolerance
- **gen_server** - Queue and plugin processes

### Components

- `dram` - Public API
- `dram_queue` - Queue process managing job dispatch
- `dram_stager` - Transitions jobs between states
- `dram_pruner` - Cleans up old jobs
- `dram_notifier` - Handles PostgreSQL LISTEN/NOTIFY
- `dram_db` - Database operations
- `dram_worker` - Worker behavior
- `dram_telemetry` - Optional OpenTelemetry integration

## Testing

```erlang
% Compile with examples
rebar3 compile

% Start shell with config
rebar3 shell

% In the shell:
dram:run_migrations().

% Insert test job
dram:insert(dram_example_worker, #{message => <<"Hello, Dram!">>}).

% Insert failing job to test retries
dram:insert(failing_worker, #{test => true}).
```

## What Dram Is (and Isn't)

Dram is built for Erlang developers who need reliable job processing:

### Core Philosophy
- **PostgreSQL-backed** - ACID guarantees, simple operations, no separate message broker
- **Native Erlang/OTP** - No Elixir or Ecto required, direct PostgreSQL via pgo
- **Essential features built-in** - Queues, retries, deadlines, hooks, DLQ
- **Direct and simple** - No plugin system, no enterprise complexity

### What You Get
- **Reliable job processing** - Automatic retries with exponential backoff
- **Multiple queues** - Independent concurrency control per queue
- **Execution control** - Timeouts via deadlines, dead letter queue for failures
- **Lifecycle hooks** - Customize behavior at each stage (before, after, error, timeout, discard)
- **Distributed-safe** - Run multiple nodes without coordination (uses DB locking)
- **Production-ready** - For core job queue use cases

### What Dram Is NOT
- **Not a cron scheduler** - Use external cron or self-rescheduling pattern
- **Not a workflow engine** - Single jobs, not complex dependencies
- **Not an admin dashboard** - Manage via SQL queries and Erlang API
- **Not rate-limited** - No built-in per-queue or per-worker rate limits

### Perfect For
- Erlang applications needing background job processing
- Production systems with straightforward job queue needs
- Projects that value simplicity and reliability over feature bloat

## Contributing

Contributions welcome! Please submit issues and pull requests on GitHub.

## License

Apache 2.0

## Credits

Inspired by [Oban](https://github.com/oban-bg/oban) by Parker Selbert.
