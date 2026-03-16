# Architecture

This guide explains the internal architecture of dram and how the different components work together to provide reliable job processing.

## System Overview

Dram is built on top of PostgreSQL and uses a polling-based architecture. The core components are:

```
┌─────────────────────────────────────────────────────────┐
│                     Application                         │
│                                                          │
│  ┌──────────────┐  ┌──────────────┐  ┌──────────────┐ │
│  │   Worker 1   │  │   Worker 2   │  │   Worker N   │ │
│  └──────────────┘  └──────────────┘  └──────────────┘ │
└─────────────────────────────────────────────────────────┘
                            │
                            ▼
┌─────────────────────────────────────────────────────────┐
│                      Dram System                         │
│                                                          │
│  ┌──────────┐   ┌──────────┐   ┌──────────┐           │
│  │  Stager  │   │  Queue   │   │  Pruner  │           │
│  │ (Polling)│──▶│ Executors│   │(Cleanup) │           │
│  └──────────┘   └──────────┘   └──────────┘           │
│                      │    ▲                             │
│                      │    │                             │
│                      ▼    │                             │
│                  ┌──────────────┐                       │
│                  │  dram_db.erl │                       │
│                  │  (Database)  │                       │
│                  └──────────────┘                       │
└─────────────────────────────────────────────────────────┘
                            │
                            ▼
                   ┌─────────────────┐
                   │   PostgreSQL    │
                   │   dram_jobs     │
                   └─────────────────┘
```

## Core Components

### 1. Supervisor Tree

The supervision tree ensures fault tolerance:

```
dram_sup (one_for_one)
  │
  ├─ dram_stager (gen_server)
  │    └─ Polls database for available jobs
  │
  ├─ dram_queue_sup (simple_one_for_one)
  │    └─ dram_queue (gen_server) - one per configured queue
  │         └─ Spawns job processes
  │
  └─ dram_pruner (gen_server)
       └─ Cleans up old completed/discarded jobs
```

### 2. Job Lifecycle

```
 INSERT           POLL           DISPATCH        EXECUTE         COMPLETE
   │                │                │              │               │
   ▼                ▼                ▼              ▼               ▼
┌─────┐         ┌─────┐         ┌─────┐       ┌─────┐         ┌─────┐
│sched│────────▶│avail│────────▶│exec │──────▶│ ... │────────▶│comp │
│uled │         │able │         │uting│       │     │         │leted│
└─────┘         └─────┘         └─────┘       └─────┘         └─────┘
                                    │                              ▲
                                    │ FAILURE                      │
                                    ▼                              │
                                ┌─────┐         ┌─────┐           │
                                │retry│────────▶│sched│───────────┘
                                │able │ +backoff│uled │  RETRY
                                └─────┘         └─────┘
                                    │
                                    │ MAX_ATTEMPTS
                                    ▼
                                ┌─────┐
                                │disc │
                                │arded│
                                └─────┘
```

### 3. Database Schema

The `dram_jobs` table stores all job data:

```sql
CREATE TABLE dram_jobs (
    id BIGSERIAL PRIMARY KEY,
    worker TEXT NOT NULL,
    queue TEXT NOT NULL DEFAULT 'default',
    args JSONB NOT NULL DEFAULT '{}'::jsonb,
    state TEXT NOT NULL,
    priority INTEGER NOT NULL DEFAULT 0,
    attempt INTEGER NOT NULL DEFAULT 0,
    max_attempts INTEGER NOT NULL DEFAULT 20,
    errors JSONB[] NOT NULL DEFAULT ARRAY[]::jsonb[],
    scheduled_at TIMESTAMP NOT NULL DEFAULT NOW(),
    attempted_at TIMESTAMP,
    completed_at TIMESTAMP,
    discarded_at TIMESTAMP,
    inserted_at TIMESTAMP NOT NULL DEFAULT NOW(),
    meta JSONB NOT NULL DEFAULT '{}'::jsonb
);

-- Critical indices for performance
CREATE INDEX idx_dram_jobs_state_queue_priority
    ON dram_jobs (state, queue, priority DESC, scheduled_at);

CREATE INDEX idx_dram_jobs_state_completed
    ON dram_jobs (state, completed_at);

CREATE INDEX idx_dram_jobs_state_discarded
    ON dram_jobs (state, discarded_at);
```

**Key Fields:**
- `worker` - Module name (atom converted to binary)
- `queue` - Queue name for routing and concurrency control
- `args` - Job arguments (stored as JSONB)
- `state` - Current job state
- `priority` - Lower number = higher priority (0 is highest)
- `attempt` - Current attempt number (starts at 0)
- `max_attempts` - Maximum retry attempts
- `errors` - Array of error objects with timestamps
- `meta` - Additional metadata (deadlines, tags, etc.)

## How It Works

### Job Insertion

1. Application calls `dram:insert/2` or `dram:insert/3`
2. `dram.erl` validates arguments and creates job map
3. `dram_job:new/2` or `dram_job:new/3` builds job structure with defaults
4. `dram_db:insert_job/1` inserts into PostgreSQL
5. Job starts in `scheduled` or `available` state

### Job Polling (Stager)

The stager runs on a timer interval (default: 1 second):

```erlang
% Pseudo-code of stager logic
handle_info(poll, State) ->
    % 1. Update scheduled -> available jobs
    dram_db:stage_jobs(),

    % 2. Notify queues that jobs are available
    [gen_server:cast(QPid, dispatch) || {_QName, QPid} <- State#state.queues],

    % 3. Schedule next poll
    schedule_poll(State#state.interval),
    {noreply, State}.
```

The `stage_jobs/0` function updates jobs in a single atomic query:

```sql
UPDATE dram_jobs
SET state = 'available'
WHERE state = 'scheduled'
  AND scheduled_at <= NOW()
RETURNING id;
```

### Job Dispatching

Each queue maintains a pool of job slots (concurrency limit):

```erlang
% Simplified queue dispatch logic
handle_cast(dispatch, State) ->
    Available = State#state.concurrency - map_size(State#state.running_jobs),

    case Available > 0 of
        true ->
            % Fetch jobs from database
            Jobs = dram_db:fetch_jobs(State#state.queue_name, Available),

            % Spawn job processes
            NewRunning = lists:foldl(fun(Job, Acc) ->
                Pid = spawn_job_process(Job),
                MonitorRef = erlang:monitor(process, Pid),
                maps:put(Pid, {Job, MonitorRef}, Acc)
            end, State#state.running_jobs, Jobs),

            {noreply, State#state{running_jobs = NewRunning}};
        false ->
            {noreply, State}
    end.
```

The `fetch_jobs/2` query uses pessimistic locking:

```sql
UPDATE dram_jobs
SET state = 'executing', attempted_at = NOW()
WHERE id IN (
    SELECT id FROM dram_jobs
    WHERE state = 'available'
      AND queue = $1
    ORDER BY priority ASC, scheduled_at ASC
    LIMIT $2
    FOR UPDATE SKIP LOCKED
)
RETURNING *;
```

**Key Features:**
- `FOR UPDATE` - Row-level locks
- `SKIP LOCKED` - Skip rows locked by other workers (prevents contention)
- Atomic state transition ensures exactly-once processing

### Job Execution

Each job runs in a separate process:

```erlang
spawn_job_process(Job) ->
    ParentPid = self(),
    JobPid = spawn_link(fun() ->
        execute_job(Job)
    end),

    % Monitor for completion/crashes
    erlang:monitor(process, JobPid),

    % Optional: Start timeout timer
    maybe_start_timeout_timer(Job, JobPid),

    JobPid.

execute_job(Job) ->
    #{worker := WorkerBin, args := Args} = Job,
    Worker = binary_to_existing_atom(WorkerBin, utf8),

    % Call optional before_process hook
    call_if_exported(Worker, before_process, [Job]),

    % Execute the job
    Result = try
        Worker:perform(Job)
    catch
        Class:Reason:Stacktrace ->
            {error, {Class, Reason, Stacktrace}}
    end,

    % Call optional after_process hook
    call_if_exported(Worker, after_process, [Job, Result]),

    % Report result back to parent
    ParentPid ! {job_complete, self(), Result}.
```

### Job Completion

The queue process handles job results:

```erlang
handle_info({'DOWN', _MonitorRef, process, Pid, Reason}, State) ->
    case maps:get(Pid, State#state.running_jobs, undefined) of
        {Job, _} ->
            case Reason of
                normal ->
                    % Job completed successfully
                    dram_db:complete_job(maps:get(id, Job));
                killed ->
                    % Job was killed (timeout)
                    dram_db:timeout_job(maps:get(id, Job));
                {error, Error} ->
                    % Job failed
                    dram_db:fail_job(maps:get(id, Job), Error)
            end,

            NewState = handle_job_completion(Pid, Reason, State),
            self() ! dispatch,  % Try to fill the slot
            {noreply, NewState};
        undefined ->
            {noreply, State}
    end.
```

### Job Retry Logic

When a job fails, `dram_db:fail_job/2` handles the retry logic:

```erlang
fail_job(JobId, Error, PoolName) ->
    % Get current attempt count
    {ok, Job} = get_job(JobId, PoolName),
    #{attempt := Attempt, max_attempts := MaxAttempts} = Job,

    % Store error
    ErrorJson = encode_error(Error, Attempt),
    append_error(JobId, ErrorJson, PoolName),

    if
        Attempt >= MaxAttempts ->
            % No retries left, discard
            discard_job(JobId, ErrorJson, PoolName);
        true ->
            % Schedule retry with backoff
            NextAttempt = Attempt + 1,
            BackoffSeconds = dram_job:get_backoff_seconds(NextAttempt),
            reschedule_job(JobId, BackoffSeconds, PoolName)
    end.
```

### Cleanup (Pruner)

The pruner runs periodically to delete old jobs:

```erlang
handle_info(prune, State) ->
    MaxAge = State#state.max_age,  % seconds

    % Delete completed jobs older than max_age
    dram_db:prune_completed_jobs(MaxAge),

    % Delete discarded jobs older than max_age
    dram_db:prune_discarded_jobs(MaxAge),

    schedule_prune(State#state.interval),
    {noreply, State}.
```

```sql
DELETE FROM dram_jobs
WHERE state = 'completed'
  AND completed_at < NOW() - INTERVAL '$1 seconds';

DELETE FROM dram_jobs
WHERE state = 'discarded'
  AND discarded_at < NOW() - INTERVAL '$1 seconds';
```

## Concurrency Model

### Queue-Level Concurrency

Each queue has its own concurrency limit:

```erlang
{queues, [
    {default, #{concurrency => 10}},   % Max 10 concurrent jobs
    {mailers, #{concurrency => 5}},    % Max 5 concurrent emails
    {analytics, #{concurrency => 2}}   % Max 2 concurrent analytics
]}
```

This allows you to:
- Protect external services from overload (e.g., email API rate limits)
- Prioritize critical jobs (e.g., user-facing vs. background)
- Isolate resource-intensive jobs (e.g., CPU/memory heavy tasks)

### Distributed Concurrency

When running multiple nodes:

1. Each node runs its own stager, queues, and pruner
2. PostgreSQL's `FOR UPDATE SKIP LOCKED` prevents job duplication
3. Jobs are distributed naturally via database locking
4. No coordination required between nodes

```
Node 1                Node 2                Node 3
  │                     │                     │
  ├─ Stager            ├─ Stager            ├─ Stager
  ├─ Queue (default)   ├─ Queue (default)   ├─ Queue (mailers)
  └─ Pruner            └─ Pruner            └─ Pruner
  │                     │                     │
  └─────────────────────┴─────────────────────┘
                        │
                   PostgreSQL
                  (Single source of truth)
```

**Advantages:**
- Horizontal scalability - add more nodes as needed
- Fault tolerance - jobs continue if nodes crash
- No split-brain issues - database provides consistency

**Trade-offs:**
- Polling overhead - regular database queries
- Not real-time - jobs processed within stager interval
- Database dependency - PostgreSQL must be available

## Performance Characteristics

### Throughput

Dram is designed for reliable, persistent job processing rather than maximum throughput:

- **Jobs/second**: 100-1000s per second (depends on job complexity and database)
- **Latency**: Stager interval (default 1s) + job execution time
- **Concurrency**: Limited by configured queue concurrency

For higher throughput, consider:
- Increasing stager poll rate (lower interval)
- Increasing queue concurrency
- Adding more nodes
- Using connection pooling (already enabled via pgo)

### Database Load

Dram generates the following database queries:

**Per stager interval (every 1s)**:
- 1 UPDATE query to stage scheduled jobs
- N SELECT queries to fetch jobs (one per queue)

**Per job**:
- 1 UPDATE query to mark as executing (fetch_jobs)
- 1 UPDATE query to mark as completed/failed/discarded

**Per pruner interval (every 60s)**:
- 2 DELETE queries to prune old jobs

With default settings (3 queues, 1s stager, 60s pruner):
- ~5 queries/second at idle
- ~5 + (2 × jobs/second) queries under load

### Bottlenecks

Potential bottlenecks:

1. **Database queries** - Use indices, connection pooling, read replicas
2. **Stager interval** - Lower interval for lower latency (increases DB load)
3. **Queue concurrency** - Increase for higher throughput (more resources)
4. **Worker performance** - Optimize worker logic, use async operations

## Reliability Guarantees

### At-Least-Once Delivery

Dram guarantees each job executes **at least once**:

- Jobs are persisted to PostgreSQL before processing
- Process crashes trigger automatic retry
- Node crashes don't lose jobs (stored in database)
- Database transactions ensure state consistency

**Not guaranteed:** Exactly-once execution
- Job may execute multiple times on crash/timeout
- Workers should be idempotent when possible

### Atomicity

Job state transitions are atomic:

```sql
-- Atomic fetch: available -> executing
UPDATE dram_jobs SET state = 'executing' WHERE id = $1 AND state = 'available';

-- Atomic complete: executing -> completed
UPDATE dram_jobs SET state = 'completed' WHERE id = $1 AND state = 'executing';
```

This prevents:
- Double execution (two workers process same job)
- Lost updates (concurrent state changes)
- State inconsistency

### Durability

Jobs are durable:

- Stored in PostgreSQL (ACID guarantees)
- Survive application crashes
- Survive node crashes
- Survive PostgreSQL restarts (if properly configured)

**Note:** In-flight jobs (executing state) will retry after crash.

## Monitoring and Observability

### OpenTelemetry Integration

Dram emits OpenTelemetry events for monitoring when `opentelemetry_api` is available:

```erlang
% Job lifecycle events
dram_telemetry:job_insert(Job, JobId),
dram_telemetry:job_execute_start(Job),
dram_telemetry:job_execute_stop(Job, Result),
dram_telemetry:job_complete(JobId),
dram_telemetry:job_fail(JobId, Error),
dram_telemetry:job_cancel(JobId),
dram_telemetry:job_discard(JobId),
dram_telemetry:job_timeout(JobId).

% System events
dram_telemetry:queue_dispatch(Queue, JobCount),
dram_telemetry:stager_run(TransitionCount),
dram_telemetry:pruner_run(DeletedCount).
```

These emit OpenTelemetry spans and events that can be viewed in any OTLP-compatible backend (Jaeger, Honeycomb, DataDog, etc.).

Configure OpenTelemetry in your application:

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

If OpenTelemetry is not configured, dram gracefully degrades and emits no telemetry (no performance impact).

### Database Queries

Monitor job states:

```sql
-- Queue backlog
SELECT queue, COUNT(*) as backlog
FROM dram_jobs
WHERE state = 'available'
GROUP BY queue;

-- Currently executing
SELECT queue, COUNT(*) as executing
FROM dram_jobs
WHERE state = 'executing'
GROUP BY queue;

-- Recent failures
SELECT worker, COUNT(*) as failures
FROM dram_jobs
WHERE state IN ('retryable', 'discarded')
  AND attempted_at > NOW() - INTERVAL '1 hour'
GROUP BY worker;
```

## Next Steps

- Learn about [Worker Lifecycle Hooks](workers.md)
- Configure [Execution Deadlines](execution_deadlines.md) for timeouts
- Set up [Dead Letter Queue](dead_letter_queue.md) for failure handling
- See [Configuration Reference](configuration.md) for tuning options
