-module(dram_telemetry).

%% OpenTelemetry integration for Dram
%% This module provides optional telemetry support. If opentelemetry_api is available,
%% it will emit spans and metrics. If not, it gracefully degrades to no-op.

-export([
    job_insert/2,
    job_execute_start/1,
    job_execute_stop/2,
    job_complete/1,
    job_fail/2,
    job_cancel/1,
    job_discard/1,
    job_timeout/1,
    queue_dispatch/2,
    queue_backlog/3,
    queue_rate_limited/3,
    stager_run/1,
    pruner_run/1
]).

-define(TRACER_ID, dram_tracer).

%% Check if OpenTelemetry is available
-spec is_otel_available() -> boolean().
is_otel_available() ->
    case application:get_application(opentelemetry_api) of
        {ok, _} ->
            true;
        undefined ->
            false
    end.

%% Job inserted into database
-spec job_insert(map(), integer()) -> ok.
job_insert(Job, JobId) ->
    case is_otel_available() of
        true ->
            Attributes =
                #{
                    'job.id' => JobId,
                    'job.worker' => maps:get(worker, Job, <<>>),
                    'job.queue' => maps:get(queue, Job, <<"default">>),
                    'job.priority' => maps:get(priority, Job, 0),
                    'job.max_attempts' => maps:get(max_attempts, Job, 20)
                },
            otel_ctx:set_value('dram.event', 'job.insert'),
            otel_span:add_event(<<"job.insert">>, Attributes),
            ok;
        false ->
            ok
    end.

%% Job execution started
-spec job_execute_start(map()) -> ok.
job_execute_start(Job) ->
    case is_otel_available() of
        true ->
            % Calculate wait time (inserted_at to now)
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

            Attributes =
                #{
                    'job.id' => maps:get(id, Job),
                    'job.worker' => maps:get(worker, Job),
                    'job.queue' => maps:get(queue, Job),
                    'job.attempt' => maps:get(attempt, Job, 0),
                    'job.wait_seconds' => WaitSeconds
                },
            SpanName = iolist_to_binary([<<"job.execute.">>, maps:get(worker, Job)]),
            otel_tracer:start_span(?TRACER_ID, SpanName, #{attributes => Attributes}),
            ok;
        false ->
            ok
    end.

%% Job execution stopped
-spec job_execute_stop(map(), ok | {error, term()} | {cancel, term()}) -> ok.
job_execute_stop(Job, Result) ->
    case is_otel_available() of
        true ->
            Status =
                case Result of
                    ok ->
                        ok;
                    {error, _} ->
                        error;
                    {cancel, _} ->
                        cancelled
                end,
            Attributes = #{'job.id' => maps:get(id, Job), 'job.result' => Status},
            otel_span:add_event(<<"job.execute.stop">>, Attributes),
            otel_span:end_span(),
            ok;
        false ->
            ok
    end.

%% Job completed successfully
-spec job_complete(integer()) -> ok.
job_complete(JobId) ->
    case is_otel_available() of
        true ->
            Attributes = #{'job.id' => JobId, 'job.state' => completed},
            otel_span:add_event(<<"job.complete">>, Attributes),
            ok;
        false ->
            ok
    end.

%% Job failed
-spec job_fail(integer(), binary()) -> ok.
job_fail(JobId, Error) ->
    case is_otel_available() of
        true ->
            Attributes =
                #{
                    'job.id' => JobId,
                    'job.state' => retryable,
                    'job.error' => Error
                },
            otel_span:add_event(<<"job.fail">>, Attributes),
            ok;
        false ->
            ok
    end.

%% Job cancelled
-spec job_cancel(integer()) -> ok.
job_cancel(JobId) ->
    case is_otel_available() of
        true ->
            Attributes = #{'job.id' => JobId, 'job.state' => cancelled},
            otel_span:add_event(<<"job.cancel">>, Attributes),
            ok;
        false ->
            ok
    end.

%% Job discarded (max attempts exceeded)
-spec job_discard(integer()) -> ok.
job_discard(JobId) ->
    case is_otel_available() of
        true ->
            Attributes = #{'job.id' => JobId, 'job.state' => discarded},
            otel_span:add_event(<<"job.discard">>, Attributes),
            ok;
        false ->
            ok
    end.

%% Job timed out (exceeded deadline)
-spec job_timeout(integer()) -> ok.
job_timeout(JobId) ->
    case is_otel_available() of
        true ->
            Attributes = #{'job.id' => JobId, 'job.state' => timeout},
            otel_span:add_event(<<"job.timeout">>, Attributes),
            ok;
        false ->
            ok
    end.

%% Queue dispatch operation
-spec queue_dispatch(binary(), integer()) -> ok.
queue_dispatch(Queue, JobCount) ->
    case is_otel_available() of
        true ->
            Attributes = #{'queue.name' => Queue, 'queue.jobs_fetched' => JobCount},
            otel_span:add_event(<<"queue.dispatch">>, Attributes),
            ok;
        false ->
            ok
    end.

%% Queue backlog (available and executing job counts)
-spec queue_backlog(binary(), integer(), integer()) -> ok.
queue_backlog(Queue, AvailableCount, ExecutingCount) ->
    case is_otel_available() of
        true ->
            Attributes =
                #{
                    'queue.name' => Queue,
                    'queue.available' => AvailableCount,
                    'queue.executing' => ExecutingCount,
                    'queue.total' => AvailableCount + ExecutingCount
                },
            otel_span:add_event(<<"queue.backlog">>, Attributes),
            ok;
        false ->
            ok
    end.

%% Stager run
-spec stager_run(integer()) -> ok.
stager_run(TransitionCount) ->
    case is_otel_available() of
        true ->
            Attributes = #{'stager.transitions' => TransitionCount},
            otel_span:add_event(<<"stager.run">>, Attributes),
            ok;
        false ->
            ok
    end.

%% Pruner run
-spec pruner_run(integer()) -> ok.
pruner_run(DeletedCount) ->
    case is_otel_available() of
        true ->
            Attributes = #{'pruner.deleted' => DeletedCount},
            otel_span:add_event(<<"pruner.run">>, Attributes),
            ok;
        false ->
            ok
    end.

%% Queue rate limited
-spec queue_rate_limited(binary(), integer(), integer()) -> ok.
queue_rate_limited(Queue, Allowed, Period) ->
    case is_otel_available() of
        true ->
            Attributes =
                #{
                    'queue.name' => Queue,
                    'rate_limit.allowed' => Allowed,
                    'rate_limit.period_seconds' => Period
                },
            otel_span:add_event(<<"queue.rate_limited">>, Attributes),
            ok;
        false ->
            ok
    end.
