# Dram - Agent Guide

This guide helps AI assistants understand the dram codebase architecture, patterns, and conventions.

## What is Dram?

Dram is a PostgreSQL-backed job queue for Erlang/OTP, inspired by Oban (Elixir). It provides:
- Reliable job processing with automatic retries
- Multiple configurable queues with concurrency limits
- Job scheduling and retry backoff
- Prometheus metrics and OpenTelemetry integration
- Worker lifecycle hooks

## Architecture Overview

### Core Components

**dram_queue** - Queue supervisor that manages job execution
- Per-queue gen_server that fetches and executes jobs
- Enforces concurrency limits (`limit` config)
- Monitors running job processes
- Handles job lifecycle: dispatch → execute → complete/retry/discard

**dram_db** - Database interaction layer
- All PostgreSQL operations (insert, fetch, update jobs)
- Uses `pgo` library for connection pooling
- Handles job state transitions
- Job pruning (cleanup of old completed jobs)

**dram_stager** - Scheduled job promoter
- Moves `scheduled` jobs to `available` when ready
- Moves `retryable` jobs to `available` after backoff delay
- Runs periodically (default: 50ms interval)

**dram_pruner** - Job cleanup service
- Deletes old completed/discarded jobs
- Configurable interval and max_age
- Runs in batches to avoid locks

**dram_worker** - Behavior for job workers
- Defines `perform/1` callback (required)
- Optional lifecycle hooks: `before_process/1`, `after_process/2`, `on_error/2`, `on_timeout/1`

**dram_metrics** - Prometheus metrics
- Counters: job inserts, completions, failures, cancellations, discards
- Gauges: queue backlog (available/executing counts)
- Histograms: job wait time, execution duration
- Gracefully degrades if Prometheus not available

**dram_telemetry** - OpenTelemetry events
- Emits telemetry events for all job lifecycle operations
- Optional distributed tracing integration

**dram_config** - Configuration management
- Reads application env for queues, stager, pruner, pool settings
- Provides helpers: `get_queues/0`, `get_pool_name/0`, etc.

## Job State Machine

```
        insert
           ↓
    ┌─→ scheduled ──(scheduled_at reached)──→ available ─┐
    │                                                      │
    │                                         ┌────────────┘
    │                                         ↓
    │                                    executing
    │                                         │
    │                          ┌──────────────┼──────────────┬────────────┐
    │                          ↓              ↓              ↓            ↓
    │                      completed      cancelled      discarded    retryable
    │                                                                      │
    └──────────────────────────────────────────────────────────────────────┘
                                (after backoff delay)
```

### State Definitions

- **scheduled**: Job waiting for `scheduled_at` timestamp
- **available**: Job ready to be picked up by queue
- **executing**: Job currently running in worker process
- **completed**: Job finished successfully
- **retryable**: Job failed but has retry attempts remaining
- **cancelled**: Job manually cancelled
- **discarded**: Job exceeded `max_attempts`, permanently failed

## Key Files and Responsibilities

### Application Layer
- `src/dram.erl` - Public API (`insert/3`, `cancel/1`, `get_job/1`, etc.)
- `src/dram_app.erl` - OTP application startup, runs migrations
- `src/dram_sup.erl` - Main supervisor

### Job Processing
- `src/dram_job.erl` - Job record creation, validation, backoff calculation
- `src/dram_queue.erl` - Queue gen_server, job execution orchestration
- `src/dram_queue_sup.erl` - Supervisor for all queue processes

### Database
- `src/dram_db.erl` - PostgreSQL operations (300+ lines)
- `priv/migrations/*.sql` - Database schema migrations

### Background Services
- `src/dram_stager.erl` - Promotes scheduled/retryable jobs
- `src/dram_pruner.erl` - Cleanup old jobs

### Observability
- `src/dram_metrics.erl` - Prometheus metrics (optional)
- `src/dram_telemetry.erl` - OpenTelemetry events (optional)

### Testing
- `test/dram_tests.erl` - Unit and integration tests
- `test/support/` - Test workers and helpers

## Common Patterns

### Queue Limit vs Pool Size

**Queue Limit (`limit`)**: Maximum concurrent jobs per queue
- Configured per queue: `{default, #{limit => 30}}`
- Controls Erlang process concurrency
- Sum of all queue limits = total concurrent jobs

**Pool Size (`pool_size`)**: PostgreSQL connection pool
- Configured once: `{pool, #{pool_size => 20}}`
- Shared by ALL jobs across ALL queues
- Rule of thumb: 30-50% of total concurrent jobs
- Jobs only use DB connections briefly (fetch/update)

Example:
```erlang
{dram, [
    {pool, #{pool_size => 20}},  % 20 DB connections
    {queues, [
        {default, #{limit => 30}},     % 30 concurrent jobs
        {background, #{limit => 10}}   % 10 concurrent jobs
    ]}
    % Total: 40 concurrent jobs sharing 20 DB connections
]}
```

### Retry Backoff Formula

Formula: `attempt^4 + 15 + random(1-10)` seconds

Implementation: [dram_job.erl:74-78](src/dram_job.erl#L74-L78)

Examples:
- Attempt 1: 16-26 seconds
- Attempt 2: 31-41 seconds
- Attempt 3: 96-106 seconds
- Attempt 4: 271-281 seconds

### Worker Lifecycle Hooks

```erlang
-module(my_worker).
-behaviour(dram_worker).

-export([perform/1, before_process/1, after_process/2, on_error/2]).

perform(Job) ->
    #{args := #{user_id := UserId}} = Job,
    % Do work
    {ok, #{result => "success"}}.

before_process(Job) ->
    % Setup: acquire locks, open connections
    ok.

after_process(Job, Result) ->
    % Cleanup: release locks, close connections
    ok.

on_error(Job, Error) ->
    % Error handling: log, alert, cleanup
    ok.
```

### Metrics Emission Pattern

Every operation emits both telemetry and metrics:

```erlang
% Job completion
dram_telemetry:job_complete(JobId),
dram_metrics:job_complete(Job),
```

Metrics module uses graceful degradation:
```erlang
case is_prometheus_available() of
    true -> prometheus_counter:inc(...);
    false -> ok  % No-op if Prometheus not loaded
end
```

## Configuration Reference

### Minimal Config
```erlang
{dram, [
    {pool, #{
        pool_name => dram,
        pool_size => 10,
        host => "localhost",
        database => "mydb",
        user => "postgres",
        password => "postgres"
    }},
    {queues, [
        {default, 10}  % Just limit, uses default dispatch_cooldown
    ]}
]}
```

### Full Config
```erlang
{dram, [
    {pool, #{
        pool_name => dram,
        pool_size => 20,
        host => "localhost",
        port => 5432,
        database => "mydb",
        user => "postgres",
        password => "postgres"
    }},

    {queues, [
        {default, #{
            limit => 30,              % Max concurrent jobs
            dispatch_cooldown => 1    % Poll every 1ms when idle
        }},
        {background, #{
            limit => 10,
            dispatch_cooldown => 100  % Less aggressive polling
        }}
    ]},

    {stager, #{
        interval => 50  % Check for scheduled/retryable jobs every 50ms
    }},

    {pruner, #{
        enabled => true,
        interval => 60000,  % Run every minute
        max_age => 3600     % Delete jobs older than 1 hour
    }}
]}
```

## Testing

### Running Tests
```bash
make test        # All tests with coverage
make test-quick  # Fast tests without coverage
make check       # Dialyzer, xref, format check
```

### Test Structure
- 61 total tests
- Unit tests: Job creation, backoff calculation, config parsing
- Integration tests: Full job lifecycle, retries, cancellation
- Concurrent tests: Multiple queues, race conditions

### Test Workers

**Available in `test/support/`:**
- `echo_worker` - Returns args unchanged
- `failing_worker` - Always fails with error
- `slow_worker` - Sleeps for configurable time
- `cancel_worker` - Cancels itself
- `hook_worker` - Tests lifecycle hooks

## Common Operations

### Insert a Job
```erlang
% Simple
dram:insert(my_worker, #{data => "value"}).

% With options
dram:insert(my_worker, #{data => "value"}, #{
    queue => <<"priority">>,
    priority => 1,
    max_attempts => 10,
    scheduled_at => {{2026, 1, 30}, {12, 0, 0}}
}).
```

### Cancel a Job
```erlang
dram:cancel(JobId).
```

### Get Job Status
```erlang
{ok, Job} = dram:get_job(JobId),
State = maps:get(state, Job),
Errors = maps:get(errors, Job).
```

### Manual Pruning
```erlang
dram_pruner:prune_now().
```

## Database Schema

### Main Table: `dram_jobs`

Key columns:
- `id` - Primary key (bigserial)
- `state` - Job state (text, indexed)
- `queue` - Queue name (text, indexed)
- `worker` - Worker module (text)
- `args` - Job arguments (jsonb)
- `priority` - Job priority (integer, default 0)
- `attempt` - Current attempt (integer)
- `max_attempts` - Maximum attempts (integer)
- `errors` - Error history (jsonb[])
- `scheduled_at` - When job should run (timestamp)
- `inserted_at` - Job creation time (timestamp)
- `attempted_at` - Last attempt time (timestamp)
- `completed_at` - Completion time (timestamp)
- `discarded_at` - Discard time (timestamp)
- `meta` - Additional metadata (jsonb)

### Key Indexes
- `idx_dram_jobs_state_queue_priority` - Fetch available jobs efficiently
- `idx_dram_jobs_state_scheduled_at` - Stager queries
- `idx_dram_jobs_state_discarded_at` - Pruner queries

## Prometheus Metrics

All metrics prefixed with `dram_`:

### Counters
- `dram_job_insert_total{worker, queue, priority}` - Jobs inserted
- `dram_job_complete_total{worker, queue}` - Jobs completed
- `dram_job_fail_total{worker, queue}` - Jobs failed
- `dram_job_cancel_total{worker, queue}` - Jobs cancelled
- `dram_job_discard_total{worker, queue}` - Jobs discarded
- `dram_queue_dispatch_total{queue}` - Dispatch operations
- `dram_stager_transitions_total` - Stager job transitions
- `dram_pruner_deleted_total` - Pruner deletions

### Gauges
- `dram_queue_available{queue}` - Available jobs per queue
- `dram_queue_executing{queue}` - Executing jobs per queue

### Histograms
- `dram_job_wait_seconds{worker, queue}` - Time from insert to execution start
  - Buckets: 0.1, 0.5, 1, 5, 10, 30, 60, 300, 600, 1800
- `dram_job_duration_seconds{worker, queue}` - Job execution time
  - Buckets: 0.01, 0.05, 0.1, 0.5, 1, 5, 10, 30, 60, 300

## Troubleshooting

### Jobs Not Processing

1. Check queue is configured: `dram_config:get_queues()`
2. Check queue supervisor started: `supervisor:which_children(dram_queue_sup)`
3. Check DB connectivity: `pgo:query("SELECT 1")`
4. Check for available jobs: `SELECT COUNT(*) FROM dram_jobs WHERE state = 'available'`

### Too Many DB Connections

Increase `pool_size` or reduce total queue `limit` values.

### Jobs Stuck in Executing

Check for worker crashes or infinite loops. Jobs remain in `executing` state if worker process dies unexpectedly.

### Metrics Not Appearing

1. Check Prometheus loaded: `code:is_loaded(prometheus_counter)`
2. Check metrics endpoint: `http://localhost:9090/metrics`
3. Verify `dram_metrics:setup()` called on startup

## Future Enhancements

See `/home/danwid/.claude/plans/moonlit-mapping-penguin.md` for planned features:
- Execution deadlines (job timeouts)
- Dead letter queue (DLQ)
- `on_discard` worker hook

## Quick Reference

```erlang
% Insert job
dram:insert(worker, #{args}).

% Insert with options
dram:insert(worker, #{args}, #{queue => <<"name">>, priority => 1}).

% Cancel job
dram:cancel(JobId).

% Get job
{ok, Job} = dram:get_job(JobId).

% Prune now
dram_pruner:prune_now().

% Get config
Queues = dram_config:get_queues().
Pool = dram_config:get_pool_config().
```

## Key Conventions

1. **Binary strings**: Queue names, worker names stored as binaries in DB
2. **Atom workers**: Worker modules referenced as atoms in code
3. **ISO8601 timestamps**: All datetime formatting uses `dram_db:format_datetime_iso8601/1`
4. **Error history**: Errors appended to `errors` array, never replace
5. **Telemetry + Metrics**: Always emit both when operation occurs
6. **Graceful degradation**: Metrics/telemetry failures never crash job processing
7. **Test isolation**: Each test creates unique queue names to avoid conflicts

## Directory Structure

```
dram/
├── src/
│   ├── dram.erl              # Public API
│   ├── dram_app.erl          # OTP application
│   ├── dram_sup.erl          # Main supervisor
│   ├── dram_queue.erl        # Queue gen_server (job execution)
│   ├── dram_queue_sup.erl    # Queue supervisor
│   ├── dram_db.erl           # Database operations
│   ├── dram_job.erl          # Job creation and utilities
│   ├── dram_worker.erl       # Worker behavior
│   ├── dram_stager.erl       # Scheduled job promoter
│   ├── dram_pruner.erl       # Job cleanup service
│   ├── dram_metrics.erl      # Prometheus metrics
│   ├── dram_telemetry.erl    # OpenTelemetry events
│   └── dram_config.erl       # Configuration helpers
├── test/
│   ├── dram_tests.erl        # Main test suite
│   └── support/              # Test workers and helpers
├── priv/
│   └── migrations/           # SQL migration files
├── config/
│   └── sys.config            # Test configuration
├── grafana/
│   ├── dashboard.json        # Grafana dashboard
│   └── README.md            # Grafana setup guide
├── rebar.config             # Build configuration
└── agent.md                 # This file
```

## Development Workflow

### Making Changes

1. **Make your changes** to source files
2. **Format code**: `make fmt` (uses erlfmt)
3. **Run tests**: `make test-quick` (fast) or `make test` (with coverage)
4. **Check quality**: `make check` (runs dialyzer and xref)
5. **Commit** when all checks pass

### Creating a New Worker

```erlang
-module(my_new_worker).
-behaviour(dram_worker).

-export([perform/1]).

perform(Job) ->
    #{args := Args} = Job,
    % Do work here
    {ok, result}.
```

Then insert jobs:
```erlang
dram:insert(my_new_worker, #{key => "value"}).
```

### Adding a Migration

1. Create file in `priv/migrations/`: `NNN_description.sql` (increment number)
2. Write SQL with transaction:
   ```sql
   BEGIN;

   -- Your changes here
   ALTER TABLE dram_jobs ADD COLUMN new_field TEXT;

   COMMIT;
   ```
3. Run: `dram:run_migrations()` from shell or it runs automatically on app start

### Testing a Change

```erlang
% Start shell with test config
rebar3 shell

% Insert a test job
dram:insert(echo_worker, #{data => "test"}).

% Check job status
{ok, Job} = dram:get_job(1).
maps:get(state, Job).

% Check metrics (if Prometheus loaded)
prometheus_text_format:format().
```

## Common Pitfalls

### 1. Forgetting to Add Queue Configuration

**Symptom**: Jobs stay in `available` state forever
**Fix**: Add queue to config:
```erlang
{queues, [{my_queue, 10}]}
```

### 2. Pool Size Too Small

**Symptom**: Jobs timeout or "no available connections" errors
**Fix**: Increase `pool_size` to 30-50% of total concurrent jobs

### 3. Binary vs Atom Confusion

**Symptom**: Pattern match failures, function_clause errors
**Fix**:
- Queue names in DB: **binary** (`<<"default">>`)
- Worker modules in code: **atom** (`my_worker`)
- Use `atom_to_binary/2` and `binary_to_existing_atom/2` for conversion

### 4. Modifying Job Args in Worker

**Symptom**: Changes to args not persisted
**Reason**: Job args are read-only during execution
**Fix**: Return result in `{ok, Result}` - don't mutate args

### 5. Blocking Operations in Hooks

**Symptom**: Queue throughput drops
**Fix**: Keep `before_process/1`, `after_process/2`, `on_error/2` fast
- Don't do heavy I/O in hooks
- Hooks run synchronously in queue process

### 6. Not Handling Worker Crashes

**Symptom**: Jobs stuck in `executing` state
**Fix**: Ensure worker doesn't crash - use try/catch:
```erlang
perform(Job) ->
    try
        do_work(Job)
    catch
        Class:Reason:Stack ->
            {error, #{class => Class, reason => Reason, stack => Stack}}
    end.
```

### 7. Prometheus Metrics in Tests

**Symptom**: Tests fail with `badarg` in ETS operations
**Fix**: Already handled! `dram_metrics` gracefully degrades if Prometheus not available
- No action needed - tests work without Prometheus

## Performance Tuning

### When Queue is Backlogged

**Symptoms**:
- `dram_queue_available` gauge growing
- Long `dram_job_wait_seconds` times

**Solutions**:
1. Increase queue `limit` (more concurrent jobs)
2. Decrease `dispatch_cooldown` (poll more frequently)
3. Add more queue workers (if multi-node)
4. Optimize worker `perform/1` function

### When Database is Bottleneck

**Symptoms**:
- High `pgo` connection pool waits
- Database CPU/IO high
- Jobs fail with connection errors

**Solutions**:
1. Increase `pool_size`
2. Add database indexes (already optimal in dram)
3. Reduce total concurrent jobs (lower queue limits)
4. Use connection pooler (pgBouncer)

### When Stager is Slow

**Symptoms**:
- Scheduled jobs delayed beyond `scheduled_at`
- `retryable` jobs not retried promptly

**Solutions**:
1. Decrease stager `interval` (default 50ms is usually fine)
2. Check for large number of scheduled jobs (index issue)

### When Pruner Causes Lock Contention

**Symptoms**:
- Job insertions slow during pruner runs
- Database lock waits

**Solutions**:
1. Increase pruner `interval` (run less often)
2. Decrease `BATCH_SIZE` in `dram_pruner.erl` (currently 10000)
3. Decrease `max_age` (fewer jobs to delete)
4. Run pruner during low-traffic periods

## Decision Trees

### Choosing Queue Configuration

**How many concurrent jobs?**
- Light workload (< 10 jobs/sec): `limit => 10`
- Medium workload (10-100 jobs/sec): `limit => 30-50`
- Heavy workload (> 100 jobs/sec): `limit => 100+`

**How fast to poll when idle?**
- Real-time (< 10ms latency): `dispatch_cooldown => 1` (poll every 1ms)
- Near real-time (< 100ms latency): `dispatch_cooldown => 10`
- Background (> 1s latency okay): `dispatch_cooldown => 100-1000`

**How many queues?**
- One queue: Simple, all jobs same priority
- Multiple queues: Isolate workloads, different concurrency limits
  - By priority: `urgent` (limit 50), `default` (limit 30), `low` (limit 10)
  - By resource: `cpu_heavy` (limit 5), `io_heavy` (limit 50)
  - By business domain: `emails` (limit 20), `reports` (limit 10)

### Choosing Pool Size

**Formula**: `pool_size = 0.3 to 0.5 * sum(all queue limits)`

**Example**:
- Queue 1: limit 30
- Queue 2: limit 20
- Total: 50 concurrent jobs
- Pool size: 15-25 connections

**Why not 1:1?**
- Jobs only use DB connections briefly (fetch job, update state)
- Most time spent in worker `perform/1` (no DB connection held)
- Overprovisioning connections wastes database resources

## Version Compatibility

- **Erlang/OTP**: 24+ (uses new logger, calendar functions)
- **PostgreSQL**: 12+ (uses generated columns, jsonb operations)
- **pgo**: 0.20.0
- **prometheus**: 4.11.0 (optional)

## Dependencies

- **pgo**: PostgreSQL client (0.20.0)
- **prometheus**: Metrics library (4.11.0) - optional
- **opentelemetry**: Tracing - optional (configured separately)
