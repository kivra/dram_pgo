# Workers and Lifecycle Hooks

Workers are modules that implement the `dram_worker` behavior. They define how jobs are processed and can hook into the job lifecycle for custom behavior.

## Basic Worker

The minimal worker implements the `perform/1` callback:

```erlang
-module(simple_worker).
-behaviour(dram_worker).

-export([perform/1]).

perform(Job) ->
    #{args := Args} = Job,
    % Do work with Args
    io:format("Processing job with args: ~p~n", [Args]),
    ok.
```

Insert jobs for this worker:

```erlang
{ok, JobId} = dram:insert(simple_worker, #{data => "hello"}).
```

## Return Values

The `perform/1` callback can return:

### Success

```erlang
% Simple success
perform(_Job) ->
    ok.

% Success with result (stored in telemetry, not persisted)
perform(_Job) ->
    {ok, #{result => "processed", count => 42}}.
```

### Failure (Retryable)

Jobs that return `{error, Reason}` will be retried with exponential backoff:

```erlang
perform(Job) ->
    #{args := #{url := Url}} = Job,
    case http_client:get(Url) of
        {ok, _Response} ->
            ok;
        {error, timeout} ->
            % Will retry with backoff
            {error, <<"HTTP timeout">>};
        {error, Reason} ->
            {error, Reason}
    end.
```

### Cancellation (Non-Retryable)

Use `{cancel, Reason}` to immediately discard a job without retrying:

```erlang
perform(Job) ->
    #{args := #{user_id := UserId}} = Job,
    case db:get_user(UserId) of
        {ok, _User} ->
            % Process user
            ok;
        {error, not_found} ->
            % User was deleted, don't retry
            {cancel, <<"User no longer exists">>};
        {error, Reason} ->
            % Database error, retry
            {error, Reason}
    end.
```

## Lifecycle Hooks

Dram provides optional callbacks for hooking into the job lifecycle:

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

%% Called before perform/1
before_process(Job) ->
    #{id := JobId} = Job,
    io:format("Starting job ~p~n", [JobId]),
    ok.

%% Called after successful perform/1
after_process(Job, Result) ->
    #{id := JobId} = Job,
    io:format("Job ~p completed with result: ~p~n", [JobId, Result]),
    ok.

%% Called when perform/1 returns {error, Reason}
on_error(Job, Error) ->
    #{id := JobId, attempt := Attempt} = Job,
    io:format("Job ~p failed on attempt ~p: ~p~n", [JobId, Attempt, Error]),
    ok.

%% Called when job exceeds execution deadline
on_timeout(Job) ->
    #{id := JobId} = Job,
    logger:warning("Job ~p timed out", [JobId]),
    % Cleanup resources, send alerts, etc.
    ok.

%% Called when job is discarded after max_attempts
on_discard(Job, Errors) ->
    #{id := JobId, worker := Worker} = Job,
    logger:error("Job ~p (~s) discarded after ~p attempts",
                 [JobId, Worker, length(Errors)]),
    % Send to external DLQ, alert on-call, etc.
    ok.

%% Required: Main job processing
perform(Job) ->
    #{args := Args} = Job,
    % Do the actual work
    process_args(Args).
```

## Hook Execution Order

### Successful Execution

```
1. before_process/1
2. perform/1 → ok or {ok, Result}
3. after_process/2
```

### Failed Execution (with retries remaining)

```
1. before_process/1
2. perform/1 → {error, Reason}
3. on_error/2
(Job rescheduled with backoff)
```

### Failed Execution (max attempts reached)

```
1. before_process/1
2. perform/1 → {error, Reason}
3. on_error/2
4. on_discard/2
(Job marked as discarded)
```

### Timeout

```
1. before_process/1
2. perform/1 starts
3. (Deadline exceeded, process killed)
4. on_timeout/1
5. on_error/2 (if retries remaining)
   OR on_discard/2 (if max attempts reached)
```

## Real-World Examples

### Email Worker with Retry Logic

```erlang
-module(email_worker).
-behaviour(dram_worker).

-export([perform/1, on_error/2, on_discard/2]).

perform(Job) ->
    #{args := #{to := To, template := Template, data := Data}} = Job,

    % Render email template
    {ok, Html} = email_templates:render(Template, Data),

    % Send via email service
    case email_service:send(#{
        to => To,
        subject => maps:get(subject, Data),
        html => Html
    }) of
        {ok, MessageId} ->
            {ok, #{message_id => MessageId}};
        {error, rate_limit_exceeded} ->
            % Retry later
            {error, <<"Rate limit exceeded">>};
        {error, invalid_email} ->
            % Don't retry
            {cancel, <<"Invalid email address">>};
        {error, Reason} ->
            {error, Reason}
    end.

on_error(Job, Error) ->
    #{args := #{to := To}, attempt := Attempt} = Job,
    logger:warning("Email to ~s failed on attempt ~p: ~p",
                   [To, Attempt, Error]),
    ok.

on_discard(Job, _Errors) ->
    #{args := #{to := To}} = Job,
    % Alert operations team
    alerting:send_alert(#{
        service => "email_worker",
        message => io_lib:format("Failed to send email to ~s after max attempts", [To]),
        severity => "warning"
    }),
    ok.
```

### Image Processing Worker with Cleanup

```erlang
-module(image_worker).
-behaviour(dram_worker).

-export([perform/1, before_process/1, after_process/2, on_timeout/1]).

before_process(Job) ->
    #{id := JobId} = Job,
    % Create temporary directory
    TempDir = io_lib:format("/tmp/job_~p", [JobId]),
    ok = file:make_dir(TempDir),
    % Store in process dictionary for cleanup
    put(temp_dir, TempDir),
    ok.

perform(Job) ->
    #{args := #{image_url := Url, operations := Operations}} = Job,
    TempDir = get(temp_dir),

    % Download image
    DownloadPath = filename:join(TempDir, "original.jpg"),
    {ok, _} = http_client:download(Url, DownloadPath),

    % Process image
    ProcessedPath = filename:join(TempDir, "processed.jpg"),
    ok = image_processor:apply_operations(DownloadPath, ProcessedPath, Operations),

    % Upload to storage
    {ok, FinalUrl} = storage:upload(ProcessedPath),

    {ok, #{processed_url => FinalUrl}}.

after_process(_Job, _Result) ->
    % Cleanup temp directory
    TempDir = get(temp_dir),
    ok = file:del_dir_r(TempDir),
    ok.

on_timeout(Job) ->
    #{id := JobId} = Job,
    logger:error("Image processing job ~p timed out", [JobId]),

    % Cleanup any partial files
    case get(temp_dir) of
        undefined ->
            ok;
        TempDir ->
            file:del_dir_r(TempDir)
    end,
    ok.
```

## Job Data Access

Inside worker callbacks, you can access:

```erlang
perform(Job) ->
    % Job metadata
    #{
        id := JobId,                    % Database ID
        worker := WorkerBin,            % Worker module (binary)
        queue := Queue,                 % Queue name
        state := State,                 % Current state
        priority := Priority,           % Priority (0 = highest)
        attempt := Attempt,             % Current attempt (starts at 0)
        max_attempts := MaxAttempts,    % Maximum attempts
        errors := Errors,               % Previous errors (list of maps)
        scheduled_at := ScheduledAt,    % When job was scheduled
        attempted_at := AttemptedAt,    % Last attempt timestamp
        inserted_at := InsertedAt,      % When job was created
        meta := Meta,                   % Custom metadata
        args := Args                    % Job arguments
    } = Job,

    % Use job data
    case Attempt of
        0 ->
            logger:info("First attempt at job ~p", [JobId]);
        N ->
            logger:warning("Retry attempt ~p of ~p for job ~p",
                          [N, MaxAttempts, JobId])
    end,

    % Access custom metadata
    case maps:get(user_id, Meta, undefined) of
        undefined ->
            ok;
        UserId ->
            logger:info("Job ~p belongs to user ~p", [JobId, UserId])
    end,

    % Process arguments
    process_args(Args).
```

## Error Handling Best Practices

### 1. Use Appropriate Return Values

```erlang
perform(Job) ->
    case do_work(Job) of
        {ok, Result} ->
            {ok, Result};

        % Transient errors - retry
        {error, timeout} ->
            {error, <<"Timeout, will retry">>};
        {error, connection_refused} ->
            {error, <<"Connection refused, will retry">>};

        % Permanent errors - don't retry
        {error, invalid_data} ->
            {cancel, <<"Invalid data format">>};
        {error, not_found} ->
            {cancel, <<"Resource not found">>};

        {error, Other} ->
            {error, Other}
    end.
```

### 2. Add Context to Errors

```erlang
perform(Job) ->
    #{args := #{user_id := UserId, action := Action}} = Job,

    case execute_action(UserId, Action) of
        ok ->
            ok;
        {error, Reason} ->
            % Include context in error
            ErrorMsg = io_lib:format(
                "Failed to execute ~s for user ~p: ~p",
                [Action, UserId, Reason]
            ),
            {error, list_to_binary(ErrorMsg)}
    end.
```

### 3. Handle Crashes Gracefully

```erlang
perform(Job) ->
    try
        unsafe_operation(Job)
    catch
        throw:Reason ->
            {error, Reason};
        error:Reason:Stacktrace ->
            logger:error("Job crashed: ~p~nStacktrace: ~p", [Reason, Stacktrace]),
            {error, <<"Unexpected error occurred">>};
        exit:Reason ->
            {error, io_lib:format("Process exited: ~p", [Reason])}
    end.
```

### 4. Use on_error Hook for Logging/Alerting

```erlang
on_error(Job, Error) ->
    #{id := JobId, attempt := Attempt, max_attempts := Max} = Job,

    % Log progressively more severe as attempts increase
    Severity = if
        Attempt < Max div 2 -> debug;
        Attempt < Max - 1 -> warning;
        true -> error
    end,

    logger:log(Severity, "Job ~p failed on attempt ~p/~p: ~p",
               [JobId, Attempt, Max, Error]),

    % Alert if approaching max attempts
    case Attempt >= Max - 2 of
        true ->
            alerting:send_alert(#{
                title => "Job approaching max attempts",
                job_id => JobId,
                attempts => Attempt,
                error => Error
            });
        false ->
            ok
    end.
```

## Testing Workers

### Unit Testing

```erlang
-module(my_worker_tests).
-include_lib("eunit/include/eunit.hrl").

perform_success_test() ->
    Job = #{
        id => 1,
        args => #{data => "test"},
        attempt => 0,
        max_attempts => 3
    },
    ?assertEqual(ok, my_worker:perform(Job)).

perform_with_error_test() ->
    Job = #{
        id => 2,
        args => #{invalid => true},
        attempt => 0,
        max_attempts => 3
    },
    ?assertMatch({error, _}, my_worker:perform(Job)).

on_discard_hook_test() ->
    Job = #{
        id => 3,
        args => #{},
        worker => <<"my_worker">>
    },
    Errors = [#{error => <<"First failure">>}, #{error => <<"Second failure">>}],

    % Should not crash
    ?assertEqual(ok, my_worker:on_discard(Job, Errors)).
```

### Integration Testing

```erlang
worker_integration_test_() ->
    {setup,
     fun setup/0,
     fun cleanup/1,
     fun(_) ->
         [
             {"Worker processes job successfully", fun test_worker_success/0},
             {"Worker retries on failure", fun test_worker_retry/0},
             {"Worker calls on_discard after max attempts", fun test_on_discard/0}
         ]
     end}.

setup() ->
    application:ensure_all_started(dram),
    dram_sup:start_link().

cleanup(_) ->
    application:stop(dram).

test_worker_success() ->
    {ok, JobId} = dram:insert(my_worker, #{data => "test"}),

    % Wait for processing
    timer:sleep(2000),

    {ok, Job} = dram:get_job(JobId),
    ?assertEqual(<<"completed">>, maps:get(state, Job)).
```

## Next Steps

- Configure [Execution Deadlines](execution_deadlines.md) to prevent runaway jobs
- Set up [Dead Letter Queue](dead_letter_queue.md) for handling discarded jobs
- See [Configuration Reference](configuration.md) for worker-specific options
- Review [Architecture Guide](architecture.md) to understand job execution flow
