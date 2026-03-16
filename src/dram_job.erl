-module(dram_job).

-export([new/2, new/3, to_map/1, from_map/1, get_backoff_seconds/1]).

%% Job states
-define(STATE_SCHEDULED, <<"scheduled">>).
-define(STATE_AVAILABLE, <<"available">>).
-define(STATE_EXECUTING, <<"executing">>).
-define(STATE_COMPLETED, <<"completed">>).
-define(STATE_RETRYABLE, <<"retryable">>).
-define(STATE_CANCELLED, <<"cancelled">>).
-define(STATE_DISCARDED, <<"discarded">>).

%% Create a new job with defaults
new(Worker, Args) ->
    new(Worker, Args, #{}).

new(Worker, Args, Opts) when is_atom(Worker), is_map(Args) ->
    WorkerBin = atom_to_binary(Worker, utf8),
    Queue = maps:get(queue, Opts, <<"default">>),
    Priority = maps:get(priority, Opts, 0),
    MaxAttempts = maps:get(max_attempts, Opts, 20),
    ScheduledAt = maps:get(scheduled_at, Opts, calendar:universal_time()),
    Meta = maps:get(meta, Opts, #{}),

    % Extract deadline option and convert to absolute timestamp if needed
    Deadline =
        case maps:get(deadline, Opts, undefined) of
            undefined ->
                undefined;
            Seconds when is_integer(Seconds) ->
                % Convert relative seconds to absolute timestamp
                Now = calendar:universal_time(),
                NowSecs = calendar:datetime_to_gregorian_seconds(Now),
                calendar:gregorian_seconds_to_datetime(NowSecs + Seconds);
            Timestamp when is_tuple(Timestamp) ->
                % Absolute timestamp
                Timestamp
        end,

    % Store deadline in meta as ISO8601 string (for JSON encoding)
    MetaWithDeadline =
        case Deadline of
            undefined ->
                Meta;
            DeadlineTimestamp ->
                DeadlineStr = dram_db:format_datetime_iso8601(DeadlineTimestamp),
                maps:put(deadline, DeadlineStr, Meta)
        end,

    #{
        worker => WorkerBin,
        queue => Queue,
        args => Args,
        state => ?STATE_AVAILABLE,
        priority => Priority,
        attempt => 0,
        max_attempts => MaxAttempts,
        errors => [],
        scheduled_at => ScheduledAt,
        meta => MetaWithDeadline
    }.

%% Convert job record to map (for database storage)
to_map(Job) when is_map(Job) ->
    Job.

%% Convert database row to job map
from_map(Row) when is_map(Row) ->
    Row.

%% Calculate backoff delay in seconds for retry
%% Formula: attempt^4 + 15 + random(1-10)
get_backoff_seconds(Attempt) when is_integer(Attempt), Attempt > 0 ->
    Base = math:pow(Attempt, 4),
    Floor = 15,
    Jitter = rand:uniform(10),
    round(Base + Floor + Jitter).
