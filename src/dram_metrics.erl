-module(dram_metrics).

%% Prometheus metrics for Dram
%% This module provides optional Prometheus metrics support. If prometheus is available,
%% it will declare and update metrics. If not, it gracefully degrades to no-op.

-export([
    setup/0,
    job_insert/2,
    job_execute_start/1,
    job_execute_stop/2,
    job_complete/1,
    job_fail/1,
    job_cancel/1,
    job_discard/1,
    job_timeout/1,
    queue_dispatch/2,
    queue_backlog/3,
    queue_rate_limited/3,
    stager_run/1,
    pruner_run/1
]).

%% Check if Prometheus is available and initialized
-spec is_prometheus_available() -> boolean().
is_prometheus_available() ->
    case code:is_loaded(prometheus_counter) of
        {file, _} ->
            % Also check if the ETS tables are initialized
            is_prometheus_initialized();
        false ->
            case code:ensure_loaded(prometheus_counter) of
                {module, _} -> is_prometheus_initialized();
                {error, _} -> false
            end
    end.

%% Check if Prometheus ETS tables are initialized
is_prometheus_initialized() ->
    try
        % Check if the main registry table exists
        case ets:info(prometheus_registry_table) of
            undefined -> false;
            _ -> true
        end
    catch
        _:_ -> false
    end.

%% Setup all metrics (call this on application start)
-spec setup() -> ok.
setup() ->
    % Check if Prometheus module is loaded
    case code:ensure_loaded(prometheus_counter) of
        {module, _} ->
            % Declare metrics safely (ignore if already declared)
            % The prometheus library will auto-initialize ETS tables on first use
            declare_counter(dram_job_insert_total, "Total number of jobs inserted", [
                worker, queue, priority
            ]),
            declare_counter(
                dram_job_complete_total, "Total number of jobs completed successfully", [
                    worker, queue
                ]
            ),
            declare_counter(dram_job_fail_total, "Total number of jobs failed", [worker, queue]),
            declare_counter(dram_job_cancel_total, "Total number of jobs cancelled", [worker, queue]),
            declare_counter(
                dram_job_discard_total, "Total number of jobs discarded (max attempts exceeded)", [
                    worker, queue
                ]
            ),
            declare_counter(dram_job_timeout_total, "Total number of jobs timed out", [
                worker, queue
            ]),
            declare_counter(
                dram_queue_dispatch_total, "Total number of queue dispatch operations", [queue]
            ),
            declare_counter(
                dram_queue_rate_limited_total,
                "Total number of times queue was rate limited",
                [queue]
            ),
            declare_counter(
                dram_stager_transitions_total, "Total number of jobs transitioned by stager", []
            ),
            declare_counter(
                dram_pruner_deleted_total, "Total number of jobs deleted by pruner", []
            ),

            declare_gauge(dram_queue_available, "Number of available jobs per queue", [queue]),
            declare_gauge(dram_queue_executing, "Number of currently executing jobs per queue", [
                queue
            ]),

            declare_histogram(
                dram_job_wait_seconds,
                "Job wait time from insert to execution start",
                [worker, queue],
                [0.1, 0.5, 1, 5, 10, 30, 60, 300, 600, 1800]
            ),
            declare_histogram(
                dram_job_duration_seconds, "Job execution duration", [worker, queue], [
                    0.01, 0.05, 0.1, 0.5, 1, 5, 10, 30, 60, 300
                ]
            ),
            ok;
        {error, _} ->
            ok
    end.

%% Safe metric declaration helpers (ignore errors if already declared)
declare_counter(Name, Help, Labels) ->
    try
        prometheus_counter:declare([{name, Name}, {help, Help}, {labels, Labels}])
    catch
        % Already declared
        error:_ -> ok
    end.

declare_gauge(Name, Help, Labels) ->
    try
        prometheus_gauge:declare([{name, Name}, {help, Help}, {labels, Labels}])
    catch
        % Already declared
        error:_ -> ok
    end.

declare_histogram(Name, Help, Labels, Buckets) ->
    try
        prometheus_histogram:declare([
            {name, Name}, {help, Help}, {labels, Labels}, {buckets, Buckets}
        ])
    catch
        % Already declared
        error:_ -> ok
    end.

%% Job inserted into database
-spec job_insert(map(), integer()) -> ok.
job_insert(Job, _JobId) ->
    case is_prometheus_available() of
        true ->
            Worker = binary_to_list(maps:get(worker, Job, <<>>)),
            Queue = binary_to_list(maps:get(queue, Job, <<"default">>)),
            Priority = maps:get(priority, Job, 0),
            prometheus_counter:inc(dram_job_insert_total, [Worker, Queue, Priority]),
            ok;
        false ->
            ok
    end.

%% Job execution started
-spec job_execute_start(map()) -> ok.
job_execute_start(Job) ->
    case is_prometheus_available() of
        true ->
            Worker = binary_to_list(maps:get(worker, Job)),
            Queue = binary_to_list(maps:get(queue, Job)),

            % Calculate and record wait time
            WaitSeconds =
                case maps:get(inserted_at, Job, undefined) of
                    undefined ->
                        0;
                    InsertedAt ->
                        Now = calendar:universal_time(),
                        NowSecs = calendar:datetime_to_gregorian_seconds(Now),
                        InsertedSecs = calendar:datetime_to_gregorian_seconds(InsertedAt),
                        max(0, NowSecs - InsertedSecs)
                end,

            prometheus_histogram:observe(dram_job_wait_seconds, [Worker, Queue], WaitSeconds),
            ok;
        false ->
            ok
    end.

%% Job execution stopped (with duration in microseconds)
-spec job_execute_stop(map(), integer()) -> ok.
job_execute_stop(Job, DurationMicros) ->
    case is_prometheus_available() of
        true ->
            Worker = binary_to_list(maps:get(worker, Job)),
            Queue = binary_to_list(maps:get(queue, Job)),
            DurationSeconds = DurationMicros / 1000000.0,
            prometheus_histogram:observe(
                dram_job_duration_seconds, [Worker, Queue], DurationSeconds
            ),
            ok;
        false ->
            ok
    end.

%% Job completed successfully
-spec job_complete(map()) -> ok.
job_complete(Job) ->
    case is_prometheus_available() of
        true ->
            Worker = binary_to_list(maps:get(worker, Job)),
            Queue = binary_to_list(maps:get(queue, Job)),
            prometheus_counter:inc(dram_job_complete_total, [Worker, Queue]),
            ok;
        false ->
            ok
    end.

%% Job failed
-spec job_fail(map()) -> ok.
job_fail(Job) ->
    case is_prometheus_available() of
        true ->
            Worker = binary_to_list(maps:get(worker, Job)),
            Queue = binary_to_list(maps:get(queue, Job)),
            prometheus_counter:inc(dram_job_fail_total, [Worker, Queue]),
            ok;
        false ->
            ok
    end.

%% Job cancelled
-spec job_cancel(map()) -> ok.
job_cancel(Job) ->
    case is_prometheus_available() of
        true ->
            Worker = binary_to_list(maps:get(worker, Job)),
            Queue = binary_to_list(maps:get(queue, Job)),
            prometheus_counter:inc(dram_job_cancel_total, [Worker, Queue]),
            ok;
        false ->
            ok
    end.

%% Job discarded (max attempts exceeded)
-spec job_discard(map()) -> ok.
job_discard(Job) ->
    case is_prometheus_available() of
        true ->
            Worker = binary_to_list(maps:get(worker, Job)),
            Queue = binary_to_list(maps:get(queue, Job)),
            prometheus_counter:inc(dram_job_discard_total, [Worker, Queue]),
            ok;
        false ->
            ok
    end.

%% Job timed out (exceeded deadline)
-spec job_timeout(map()) -> ok.
job_timeout(Job) ->
    case is_prometheus_available() of
        true ->
            Worker = binary_to_list(maps:get(worker, Job)),
            Queue = binary_to_list(maps:get(queue, Job)),
            prometheus_counter:inc(dram_job_timeout_total, [Worker, Queue]),
            ok;
        false ->
            ok
    end.

%% Queue dispatch operation
-spec queue_dispatch(binary(), integer()) -> ok.
queue_dispatch(Queue, JobCount) ->
    case is_prometheus_available() of
        true ->
            QueueStr = binary_to_list(Queue),
            prometheus_counter:inc(dram_queue_dispatch_total, [QueueStr], JobCount),
            ok;
        false ->
            ok
    end.

%% Queue backlog (available and executing job counts)
-spec queue_backlog(binary(), integer(), integer()) -> ok.
queue_backlog(Queue, AvailableCount, ExecutingCount) ->
    case is_prometheus_available() of
        true ->
            QueueStr = binary_to_list(Queue),
            prometheus_gauge:set(dram_queue_available, [QueueStr], AvailableCount),
            prometheus_gauge:set(dram_queue_executing, [QueueStr], ExecutingCount),
            ok;
        false ->
            ok
    end.

%% Stager run
-spec stager_run(integer()) -> ok.
stager_run(TransitionCount) ->
    case is_prometheus_available() of
        true ->
            prometheus_counter:inc(dram_stager_transitions_total, TransitionCount),
            ok;
        false ->
            ok
    end.

%% Pruner run
-spec pruner_run(integer()) -> ok.
pruner_run(DeletedCount) ->
    case is_prometheus_available() of
        true ->
            prometheus_counter:inc(dram_pruner_deleted_total, DeletedCount),
            ok;
        false ->
            ok
    end.

%% Queue rate limited
-spec queue_rate_limited(binary(), integer(), integer()) -> ok.
queue_rate_limited(Queue, _Allowed, _Period) ->
    case is_prometheus_available() of
        true ->
            QueueStr = binary_to_list(Queue),
            prometheus_counter:inc(dram_queue_rate_limited_total, [QueueStr]),
            ok;
        false ->
            ok
    end.
