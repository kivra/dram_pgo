# Dead Letter Queue (DLQ)

The Dead Letter Queue (DLQ) provides a way to handle jobs that have been discarded after exceeding their maximum retry attempts. It allows you to inspect failed jobs, send them to external systems, or retry them manually.

## Why Use a DLQ?

Jobs are discarded when:
- They fail and `attempt >= max_attempts`
- They timeout repeatedly and exhaust retries
- The worker returns `{cancel, Reason}` (immediate discard)

Without a DLQ, discarded jobs are:
- Marked as `state = 'discarded'` in the database
- Deleted by the pruner after `max_age` (default: 60 seconds)
- Potentially lost forever

A DLQ allows you to:
- **Inspect failures** - Debug why jobs failed
- **Manual intervention** - Fix data and retry jobs
- **External handling** - Send to monitoring, alerting, or ticketing systems
- **Archival** - Keep records of failures for compliance/auditing
- **Pattern detection** - Identify systemic issues

## The on_discard Hook

The simplest DLQ implementation is the `on_discard/2` callback:

```erlang
-module(payment_worker).
-behaviour(dram_worker).

-export([perform/1, on_discard/2]).

perform(Job) ->
    #{args := #{amount := Amount, user_id := UserId}} = Job,

    case payment_gateway:charge(UserId, Amount) of
        {ok, ChargeId} ->
            {ok, #{charge_id => ChargeId}};
        {error, Reason} ->
            {error, Reason}
    end.

%% Called when job is discarded after max_attempts
on_discard(Job, Errors) ->
    #{
        id := JobId,
        args := #{amount := Amount, user_id := UserId}
    } = Job,

    logger:error("Payment job ~p discarded after ~p attempts",
                 [JobId, length(Errors)]),

    % Send to external DLQ system
    dlq_service:send(#{
        service => "payment_worker",
        job_id => JobId,
        user_id => UserId,
        amount => Amount,
        errors => Errors,
        timestamp => calendar:universal_time()
    }),

    % Alert operations team
    alerting:send_alert(#{
        title => "Payment job discarded",
        user_id => UserId,
        amount => Amount,
        job_id => JobId
    }),

    ok.
```

## Built-in DLQ Queue

Dram includes an optional built-in DLQ that automatically re-inserts discarded jobs into a special queue.

### Enable DLQ

Add to `config/sys.config`:

```erlang
{dram, [
    % ... other config ...

    % Dead Letter Queue configuration
    {dlq, #{
        enabled => true,              % Enable DLQ feature
        queue => <<"dead_letter">>,   % Queue name for discarded jobs
        reinsert => true              % Auto-reinsert discarded jobs
    }},

    % Add DLQ queue to queues list
    {queues, [
        {default, #{concurrency => 10}},
        {dead_letter, #{concurrency => 1}}  % Low concurrency for DLQ
    ]}
]}.
```

### How It Works

When a job is discarded and DLQ is enabled:

1. **on_discard hook called** - Worker's callback invoked (if implemented)
2. **Job re-inserted** - New job created in `dead_letter` queue
3. **Original data preserved** - Job includes original args + error history
4. **Low priority** - DLQ jobs have priority 9 (lowest)
5. **No retries** - DLQ jobs have `max_attempts => 1` (won't retry again)

### DLQ Job Structure

Discarded jobs re-inserted into DLQ include metadata:

```erlang
% Original job:
#{
    id => 123,
    worker => <<"payment_worker">>,
    queue => <<"default">>,
    args => #{amount => 1000, user_id => 456},
    state => <<"discarded">>,
    errors => [
        #{attempt => 1, error => <<"Connection refused">>},
        #{attempt => 2, error => <<"Timeout">>},
        #{attempt => 3, error => <<"Service unavailable">>}
    ]
}

% DLQ job:
#{
    id => 124,  % New ID
    worker => <<"payment_worker">>,  % Same worker
    queue => <<"dead_letter">>,      % DLQ queue
    args => #{
        % Original args
        amount => 1000,
        user_id => 456,

        % DLQ metadata
        <<"_dlq_original_id">> => 123,
        <<"_dlq_errors">> => [
            #{attempt => 1, error => <<"Connection refused">>},
            #{attempt => 2, error => <<"Timeout">>},
            #{attempt => 3, error => <<"Service unavailable">>}
        ],
        <<"_dlq_timestamp">> => <<"2026-01-25T18:00:00Z">>
    },
    meta => #{
        dlq_source => <<"discarded">>
    }
}
```

## DLQ API

Dram provides functions to manage the DLQ:

### List DLQ Jobs

```erlang
% List all jobs in default DLQ queue
{ok, Jobs} = dram:list_dead_letter_jobs().

% List jobs in specific DLQ queue
{ok, Jobs} = dram:list_dead_letter_jobs(<<"my_dlq">>).

% Example:
% [{ok, Jobs}] = dram:list_dead_letter_jobs(),
% Jobs = [
%     #{id => 124, worker => <<"payment_worker">>, ...},
%     #{id => 125, worker => <<"email_worker">>, ...}
% ]
```

### Retry DLQ Job

```erlang
% Retry a DLQ job (re-inserts into original queue)
ok = dram:retry_dead_letter_job(124).

% This:
% 1. Cancels the DLQ job (id 124)
% 2. Extracts original args (removes _dlq_* fields)
% 3. Inserts new job into original queue
```

### Delete DLQ Job

```erlang
% Permanently delete a DLQ job
ok = dram:delete_dead_letter_job(124).

% Job is cancelled (won't be retried)
```

## Real-World Examples

### Example 1: DLQ Worker for Manual Review

Create a dedicated worker that processes DLQ jobs and requires manual approval:

```erlang
-module(dlq_reviewer).
-behaviour(dram_worker).

-export([perform/1]).

perform(Job) ->
    #{
        args := Args,
        worker := OriginalWorker
    } = Job,

    % Extract DLQ metadata
    OriginalJobId = maps:get(<<"_dlq_original_id">>, Args),
    Errors = maps:get(<<"_dlq_errors">>, Args),
    CleanArgs = maps:without([
        <<"_dlq_original_id">>,
        <<"_dlq_errors">>,
        <<"_dlq_timestamp">>
    ], Args),

    % Store in review database
    ok = dlq_db:insert_for_review(#{
        original_job_id => OriginalJobId,
        worker => OriginalWorker,
        args => CleanArgs,
        errors => Errors,
        status => pending_review,
        created_at => calendar:universal_time()
    }),

    % Send notification to ops team
    notify_ops_team(#{
        worker => OriginalWorker,
        original_job_id => OriginalJobId,
        error_count => length(Errors)
    }),

    ok.

notify_ops_team(Data) ->
    % Send to Slack, PagerDuty, etc.
    slack:send_message("#ops-alerts", format_review_message(Data)).
```

**Usage:**

```erlang
% Configure DLQ to use reviewer worker
{dram, [
    {dlq, #{
        enabled => true,
        queue => <<"manual_review">>,
        reinsert => true
    }},
    {queues, [
        {default, #{concurrency => 10}},
        {manual_review, #{concurrency => 1}}  % Process one at a time
    ]}
]}.
```

### Example 2: Per-Worker DLQ Handling

Different workers send to different external systems:

```erlang
-module(payment_worker).
-behaviour(dram_worker).

-export([perform/1, on_discard/2]).

perform(Job) ->
    % Payment processing logic
    {error, <<"Payment failed">>}.

on_discard(Job, Errors) ->
    #{args := Args} = Job,

    % Send to payment-specific DLQ (Kafka, SQS, etc.)
    payment_dlq:send(#{
        type => payment_failure,
        args => Args,
        errors => Errors,
        requires_refund => should_refund(Errors)
    }),
    ok.

should_refund(Errors) ->
    % Logic to determine if refund needed
    lists:any(fun(#{error := Err}) ->
        binary:match(Err, <<"charged_but_failed">>) =/= nomatch
    end, Errors).
```

```erlang
-module(email_worker).
-behaviour(dram_worker).

-export([perform/1, on_discard/2]).

perform(Job) ->
    % Email sending logic
    {error, <<"Send failed">>}.

on_discard(Job, Errors) ->
    #{args := #{to := Email}} = Job,

    % Send to email-specific DLQ
    email_dlq:send(#{
        type => email_delivery_failure,
        recipient => Email,
        errors => Errors,
        should_retry_later => is_transient_error(Errors)
    }),
    ok.

is_transient_error(Errors) ->
    LastError = lists:last(Errors),
    case LastError of
        #{error := <<"Rate limit", _/binary>>} -> true;
        #{error := <<"Temporarily unavailable", _/binary>>} -> true;
        _ -> false
    end.
```

## DLQ Best Practices

### 1. Choose Appropriate DLQ Strategy

```erlang
% For critical jobs: Custom on_discard hook
-module(critical_worker).
on_discard(Job, Errors) ->
    % Immediate alerting
    pagerduty:create_incident(...),
    % Send to external DLQ
    kafka:send(...).

% For regular jobs: Built-in DLQ queue
{dlq, #{enabled => true, reinsert => true}}.

% For background jobs: Log and ignore
-module(background_worker).
on_discard(Job, Errors) ->
    logger:info("Background job discarded: ~p", [Job]).
```

### 2. Monitor DLQ Size

```erlang
% Query DLQ size
{ok, DlqJobs} = dram:list_dead_letter_jobs(),
DlqSize = length(DlqJobs).

% Alert if DLQ growing
case DlqSize > 100 of
    true ->
        alerting:send_alert(#{
            title => "DLQ backlog growing",
            size => DlqSize,
            severity => "warning"
        });
    false ->
        ok
end.
```

### 3. Separate DLQ Queues by Criticality

```erlang
{dram, [
    {queues, [
        {default, #{concurrency => 10}},
        {critical_dlq, #{concurrency => 1}},   % Immediate review
        {normal_dlq, #{concurrency => 1}},     % Daily review
        {background_dlq, #{concurrency => 1}}  % Weekly review
    ]}
]}.

% Route to appropriate DLQ
on_discard(Job, Errors) ->
    #{meta := #{criticality := Criticality}} = Job,
    DlqQueue = case Criticality of
        critical -> <<"critical_dlq">>;
        normal -> <<"normal_dlq">>;
        background -> <<"background_dlq">>
    end,
    reinsert_to_dlq(Job, DlqQueue, Errors).
```

### 4. Add Context to DLQ Jobs

```erlang
% Include diagnostic info in job metadata
{ok, JobId} = dram:insert(payment_worker, Args, #{
    meta => #{
        user_id => UserId,
        session_id => SessionId,
        request_id => RequestId,
        environment => prod,
        version => <<"1.2.3">>
    }
}).

% Access in on_discard
on_discard(Job, Errors) ->
    #{meta := Meta} = Job,
    logger:error("Payment failed", #{
        job => Job,
        errors => Errors,
        meta => Meta  % Full context available
    }).
```

### 5. Implement DLQ Cleanup

```erlang
% Periodically clean old DLQ jobs
-module(dlq_cleanup).

cleanup_old_dlq_jobs() ->
    {ok, Jobs} = dram:list_dead_letter_jobs(),

    Now = calendar:universal_time(),
    MaxAge = 30 * 24 * 3600,  % 30 days in seconds

    lists:foreach(fun(Job) ->
        #{id := JobId, args := Args} = Job,
        Timestamp = maps:get(<<"_dlq_timestamp">>, Args),
        JobTime = parse_iso8601(Timestamp),

        JobSeconds = calendar:datetime_to_gregorian_seconds(JobTime),
        NowSeconds = calendar:datetime_to_gregorian_seconds(Now),
        Age = NowSeconds - JobSeconds,

        case Age > MaxAge of
            true ->
                % Archive and delete
                archive_job(Job),
                dram:delete_dead_letter_job(JobId),
                logger:info("Deleted old DLQ job ~p (age: ~p days)",
                           [JobId, Age / 86400]);
            false ->
                ok
        end
    end, Jobs).
```

## DLQ vs. on_discard

Both mechanisms can work together:

| Feature | on_discard Hook | Built-in DLQ Queue |
|---------|-----------------|-------------------|
| **Invocation** | Always called when job discarded | Only if `dlq.reinsert => true` |
| **Code required** | Must implement callback | No code needed |
| **Flexibility** | Full control over behavior | Limited to re-insertion |
| **External systems** | Easy to integrate | Requires worker implementation |
| **Inspection** | No built-in UI | Can query via `list_dead_letter_jobs()` |
| **Retry** | Manual implementation | Built-in `retry_dead_letter_job()` |
| **Best for** | Custom logic, external DLQs | Quick setup, manual review |

**Recommended:** Use both:

```erlang
-module(my_worker).
-export([perform/1, on_discard/2]).

perform(Job) ->
    % Job logic
    {error, <<"Failed">>}.

on_discard(Job, Errors) ->
    % 1. Custom handling (alerts, metrics)
    alerting:notify(...),
    metrics:increment("my_worker.discarded"),

    % 2. Built-in DLQ handles re-insertion automatically
    ok.
```

## Querying Discarded Jobs

Even without DLQ, you can query discarded jobs directly:

```sql
-- Recent discarded jobs
SELECT id, worker, args, errors, discarded_at
FROM dram_jobs
WHERE state = 'discarded'
ORDER BY discarded_at DESC
LIMIT 100;

-- Discarded jobs by worker
SELECT worker, COUNT(*) as count
FROM dram_jobs
WHERE state = 'discarded'
  AND discarded_at > NOW() - INTERVAL '7 days'
GROUP BY worker
ORDER BY count DESC;

-- Specific job errors
SELECT id, errors
FROM dram_jobs
WHERE id = 123;
```

## Next Steps

- Review [Execution Deadlines](execution_deadlines.md) to understand timeout handling
- See [Workers Guide](workers.md) for implementing `on_discard/2`
- Read [Configuration Reference](configuration.md) for DLQ configuration options
- Explore [Architecture Guide](architecture.md) to understand job lifecycle
