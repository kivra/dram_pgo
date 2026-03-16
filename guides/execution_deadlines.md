# Execution Deadlines

Execution deadlines allow you to specify a maximum execution time for jobs. When a job exceeds its deadline, it is forcefully terminated and can optionally retry with backoff.

## Why Use Deadlines?

Deadlines are useful for:

- **Preventing runaway jobs** - Stop jobs that hang or take too long
- **Resource protection** - Free up concurrency slots from stuck jobs
- **SLA enforcement** - Ensure jobs complete within acceptable time limits
- **Timeout detection** - Identify slow operations and performance issues

## Setting Deadlines

### Relative Deadline (Seconds from Now)

The most common way to set a deadline is in seconds from insertion time:

```erlang
% Job must complete within 30 seconds
{ok, JobId} = dram:insert(api_worker, #{
    endpoint => "https://api.example.com/data"
}, #{
    deadline => 30  % Seconds
}).
```

### Absolute Deadline (Specific Timestamp)

You can also specify an exact deadline timestamp:

```erlang
% Job must complete by 6 PM UTC
Deadline = {{2026, 1, 25}, {18, 0, 0}},

{ok, JobId} = dram:insert(report_worker, #{
    report_type => "daily"
}, #{
    deadline => Deadline
}).
```

## How Deadlines Work

When you insert a job with a deadline:

1. **Deadline Calculation** - Dram converts relative seconds to an absolute timestamp
2. **Storage** - The deadline is stored as an ISO8601 string in the job's `meta` field
3. **Execution** - When the job starts, a timer process is spawned
4. **Monitoring** - The timer sleeps until the deadline, then checks if the job is still running
5. **Termination** - If running, the job process is killed with `exit(Pid, kill)`
6. **Hook Invocation** - The worker's `on_timeout/1` callback is called (if implemented)
7. **Retry Logic** - Job is retried with backoff (if attempts < max_attempts) or discarded

### Timeline Example

```
T=0s    Job inserted with deadline => 10
        Deadline calculated: T=10s

T=1s    Job becomes available

T=2s    Job starts executing
        Timer process spawned (sleeps for 8 seconds)

T=10s   Timer wakes up
        Job still running?
        YES -> kill process, call on_timeout, retry/discard
        NO  -> nothing (job already finished)

T=11s   Job retried (if attempts < max_attempts)
```

## The on_timeout Hook

Workers can implement the optional `on_timeout/1` callback to handle timeout events:

```erlang
-module(http_fetcher).
-behaviour(dram_worker).

-export([perform/1, on_timeout/1]).

perform(Job) ->
    #{args := #{url := Url}} = Job,

    % This might take longer than deadline
    {ok, Response} = http_client:get(Url, [{timeout, 60000}]),

    {ok, #{body => Response}}.

%% Called when job exceeds deadline
on_timeout(Job) ->
    #{id := JobId, args := #{url := Url}} = Job,

    % Log timeout
    logger:warning("HTTP fetch job ~p timed out for URL: ~s", [JobId, Url]),

    % Track metrics
    metrics:increment("http_fetcher.timeouts"),

    % Alert if URL consistently times out
    case timeout_tracker:increment(Url) of
        Count when Count > 5 ->
            alerting:send_alert(#{
                title => "Repeated timeouts",
                url => Url,
                count => Count
            });
        _ ->
            ok
    end.
```

## Retry Behavior with Timeouts

When a job times out:

1. **Attempt incremented** - `attempt` counter increases
2. **Error recorded** - Timeout error added to `errors` array
3. **on_timeout called** - Worker's hook invoked (if exists)
4. **Retry decision**:
   - If `attempt < max_attempts`: Job retried with backoff
   - If `attempt >= max_attempts`: Job discarded, `on_discard` called

The backoff formula is the same as regular failures: `attempt^4 + 15 + random(1-10)` seconds.

### Example Retry Sequence

```erlang
% Job with 10-second deadline, max 3 attempts
{ok, JobId} = dram:insert(slow_worker, #{data => "x"}, #{
    deadline => 10,
    max_attempts => 3
}).

% Timeline:
% T=0s    Attempt 1 starts
% T=10s   Timeout! attempt=1, retry in ~16 seconds
%
% T=26s   Attempt 2 starts
% T=36s   Timeout! attempt=2, retry in ~31 seconds
%
% T=67s   Attempt 3 starts
% T=77s   Timeout! attempt=3, max attempts reached
%         Job discarded, on_discard called
```

## Real-World Examples

### HTTP API Client with Timeout

```erlang
-module(api_client_worker).
-behaviour(dram_worker).

-export([perform/1, on_timeout/1, on_discard/2]).

perform(Job) ->
    #{args := #{api_name := Api, method := Method, params := Params}} = Job,

    % Call external API
    case api_client:call(Api, Method, Params) of
        {ok, Result} ->
            {ok, Result};
        {error, Reason} ->
            {error, Reason}
    end.

on_timeout(Job) ->
    #{id := JobId, args := #{api_name := Api}} = Job,
    logger:warning("API call to ~s timed out (job ~p)", [Api, JobId]),

    % Increment timeout counter for this API
    ets:update_counter(api_timeouts, Api, 1, {Api, 0}),
    ok.

on_discard(Job, Errors) ->
    #{args := #{api_name := Api, method := Method}} = Job,

    % Alert operations team
    alerting:send_alert(#{
        title => "API job discarded after timeouts",
        api => Api,
        method => Method,
        attempts => length(Errors)
    }),
    ok.
```

**Usage:**

```erlang
% Call API with 5-second deadline
dram:insert(api_client_worker, #{
    api_name => "payment_gateway",
    method => "charge",
    params => #{amount => 1000, currency => "USD"}
}, #{
    deadline => 5,
    max_attempts => 3,
    queue => <<"api_calls">>
}).
```

### Report Generation with Hard Deadline

```erlang
-module(report_generator).
-behaviour(dram_worker).

-export([perform/1, on_timeout/1]).

perform(Job) ->
    #{args := #{report_id := ReportId, format := Format}} = Job,

    % Generate report (potentially slow)
    {ok, Data} = db:fetch_report_data(ReportId),
    {ok, Content} = render_report(Format, Data),
    {ok, Url} = storage:upload(Content),

    % Mark report as ready
    db:update_report(ReportId, #{status => ready, url => Url}),

    {ok, #{url => Url}}.

on_timeout(Job) ->
    #{args := #{report_id := ReportId}} = Job,

    % Mark report as failed
    db:update_report(ReportId, #{
        status => failed,
        error => <<"Report generation timed out">>
    }),

    % Notify requester
    notify_user(ReportId, timeout),
    ok.

render_report(Format, Data) ->
    % Rendering logic...
    {ok, <<>>}.

notify_user(ReportId, Reason) ->
    % Notification logic...
    ok.
```

**Usage:**

```erlang
% Schedule report for 5 AM, must finish by 6 AM
ScheduledTime = {{2026, 1, 26}, {5, 0, 0}},
DeadlineTime = {{2026, 1, 26}, {6, 0, 0}},

dram:insert(report_generator, #{
    report_id => 12345,
    format => "pdf"
}, #{
    scheduled_at => ScheduledTime,
    deadline => DeadlineTime,
    max_attempts => 1,  % Don't retry, just fail
    queue => <<"reports">>
}).
```

## Deadline Storage

Deadlines are stored in the job's `meta` field as ISO8601 strings:

```erlang
% Job in database:
#{
    id => 123,
    worker => <<"my_worker">>,
    meta => #{
        deadline => <<"2026-01-25T18:00:00Z">>,
        custom_field => "value"
    },
    ...
}
```

This allows you to:

1. **Query jobs by deadline**:
   ```sql
   SELECT * FROM dram_jobs
   WHERE meta->>'deadline' < NOW()::text
     AND state = 'available';
   ```

2. **Inspect deadlines programmatically**:
   ```erlang
   {ok, Job} = dram:get_job(JobId),
   #{meta := #{deadline := DeadlineStr}} = Job,
   % DeadlineStr = <<"2026-01-25T18:00:00Z">>
   ```

## Best Practices

### 1. Set Realistic Deadlines

```erlang
% BAD: Deadline too short, will always timeout
dram:insert(slow_worker, Args, #{deadline => 1}).

% GOOD: Deadline based on expected execution time + buffer
ExpectedTime = 30,  % seconds
Buffer = 10,
dram:insert(slow_worker, Args, #{deadline => ExpectedTime + Buffer}).
```

### 2. Use Different Deadlines for Different Operations

```erlang
% Fast operation: short deadline
dram:insert(cache_update, Args, #{deadline => 5}).

% Slow operation: longer deadline
dram:insert(video_encoding, Args, #{deadline => 300}).

% Critical operation: very long deadline
dram:insert(data_migration, Args, #{deadline => 3600}).
```

### 3. Combine with max_attempts

```erlang
% Time-sensitive: low attempts, short deadline
dram:insert(realtime_worker, Args, #{
    deadline => 2,
    max_attempts => 1  % Don't retry, just fail fast
}).

% Background task: high attempts, long deadline
dram:insert(background_worker, Args, #{
    deadline => 60,
    max_attempts => 10  % Many retries OK
}).
```

### 4. Monitor Timeout Rates

```erlang
on_timeout(Job) ->
    #{worker := Worker} = Job,

    % Track timeout metrics
    metrics:increment(<<"dram.timeouts">>, #{worker => Worker}),

    % Alert if timeout rate too high
    TimeoutRate = metrics:get_rate(<<"dram.timeouts">>, Worker),
    case TimeoutRate > 0.1 of  % >10% timeout rate
        true ->
            alerting:send_alert(#{
                title => "High timeout rate",
                worker => Worker,
                rate => TimeoutRate
            });
        false ->
            ok
    end.
```

### 5. Log Timeout Context

```erlang
on_timeout(Job) ->
    #{
        id := JobId,
        attempt := Attempt,
        args := Args,
        meta := Meta
    } = Job,

    % Log detailed context for debugging
    logger:error("Job timeout", #{
        job_id => JobId,
        attempt => Attempt,
        args => Args,
        meta => Meta,
        deadline => maps:get(deadline, Meta, undefined)
    }),
    ok.
```

## Timeout vs. Worker Timeout

Be aware of the difference:

### Dram Deadline (Job-level)

```erlang
% Job is killed after 30 seconds
dram:insert(worker, Args, #{deadline => 30}).
```

- Enforced by dram
- Kills the entire job process
- Triggers `on_timeout/1` hook
- Counts as a failed attempt

### Worker Internal Timeout (Operation-level)

```erlang
perform(Job) ->
    % HTTP request times out after 5 seconds
    case http:get(Url, [{timeout, 5000}]) of
        {ok, Response} -> ok;
        {error, timeout} -> {error, <<"HTTP timeout">>}
    end.
```

- Enforced by worker code
- Graceful timeout handling
- Returns `{error, Reason}` normally
- Does NOT trigger `on_timeout/1`

**Best Practice:** Use both for defense in depth:

```erlang
% Worker has internal 25s timeout, dram has 30s deadline
perform(Job) ->
    http:get(Url, [{timeout, 25000}]).

% Insert with 30s deadline (5s buffer)
dram:insert(worker, #{url => Url}, #{deadline => 30}).
```

## Limitations

### 1. Forceful Termination

Deadlines use `exit(Pid, kill)` which:

- Cannot be trapped (process dies immediately)
- Doesn't allow cleanup in worker code
- May leave resources in inconsistent state

**Solution:** Use `before_process` and `after_process` for resource management:

```erlang
before_process(_Job) ->
    % Acquire resources
    ok = acquire_lock().

after_process(_Job, _Result) ->
    % Release resources (called before deadline)
    ok = release_lock().

on_timeout(_Job) ->
    % Emergency cleanup (called after killed)
    ok = force_release_lock().
```

### 2. Precision

Deadline enforcement is checked at the end of the deadline period:

- Not instant - small delay before kill
- Depends on scheduler and system load
- Typically within 100ms of deadline

**Don't rely on sub-second precision.**

### 3. Process Dictionary

State in the process dictionary is lost on timeout:

```erlang
perform(_Job) ->
    put(important_state, value),
    % If timeout happens here, important_state is lost
    timer:sleep(10000).
```

**Solution:** Store state externally (database, ETS, etc.)

## Next Steps

- Set up [Dead Letter Queue](dead_letter_queue.md) to handle timed-out jobs
- Review [Workers Guide](workers.md) for more on lifecycle hooks
- See [Configuration Reference](configuration.md) for timeout-related settings
- Read [Architecture Guide](architecture.md) to understand timeout implementation
