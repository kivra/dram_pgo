-module(dram_db).

-export([
    insert_job/1,
    insert_job/2,
    insert_jobs/1,
    insert_jobs/2,
    insert_unique_job/2,
    insert_unique_job/3,
    fetch_jobs/2,
    fetch_jobs/3,
    complete_job/1,
    complete_job/2,
    complete_job/3,
    fail_job/2,
    fail_job/3,
    cancel_job/1,
    cancel_job/2,
    discard_job/2,
    discard_job/3,
    timeout_job/1,
    timeout_job/2,
    get_job/1,
    get_job/2,
    list_jobs_by_queue/1,
    list_jobs_by_queue/2,
    reschedule_job/2,
    reschedule_job/3,
    transition_scheduled_to_available/1,
    transition_retryable_to_available/1,
    prune_jobs/2,
    prune_jobs/3,
    format_datetime_iso8601/1
]).

%% Insert a new job
insert_job(Job) ->
    insert_job(Job, dram_config:get_pool_name()).

insert_job(Job, PoolName) ->
    SQL =
        <<
            "\n"
            "        INSERT INTO dram_jobs\n"
            "            (worker, queue, args, state, priority, max_attempts, scheduled_at, meta)\n"
            "        VALUES ($1, $2, $3, $4, $5, $6, $7, $8)\n"
            "        RETURNING id\n"
            "    "
        >>,

    Worker = maps:get(worker, Job),
    Queue = maps:get(queue, Job, <<"default">>),
    Args =
        json:encode(
            maps:get(args, Job, #{})
        ),
    State = maps:get(state, Job, <<"available">>),
    Priority = maps:get(priority, Job, 0),
    MaxAttempts = maps:get(max_attempts, Job, 20),
    ScheduledAt = maps:get(scheduled_at, Job, calendar:universal_time()),
    Meta =
        json:encode(
            maps:get(meta, Job, #{})
        ),

    Params = [Worker, Queue, Args, State, Priority, MaxAttempts, ScheduledAt, Meta],

    case pgo:query(SQL, Params, #{pool => PoolName, decode_opts => [return_rows_as_maps]}) of
        #{rows := [#{<<"id">> := JobId}]} ->
            dram_telemetry:job_insert(Job, JobId),
            dram_metrics:job_insert(Job, JobId),
            {ok, JobId};
        {error, Reason} ->
            {error, Reason}
    end.

%% Insert a unique job - checks for duplicates before inserting
insert_unique_job(Job, UniqueOpts) ->
    insert_unique_job(Job, UniqueOpts, dram_config:get_pool_name()).

insert_unique_job(Job, UniqueOpts, PoolName) ->
    % Parse unique options
    {Period, States} = parse_unique_opts(UniqueOpts),

    % Build uniqueness check query
    Worker = maps:get(worker, Job),
    Queue = maps:get(queue, Job, <<"default">>),
    Args =
        json:encode(
            maps:get(args, Job, #{})
        ),

    % Check for existing job
    case check_unique_job(Worker, Queue, Args, Period, States, PoolName) of
        {ok, ExistingJobId} when is_integer(ExistingJobId) ->
            % Job already exists
            {ok, {duplicate, ExistingJobId}};
        {ok, not_found} ->
            % No duplicate, insert new job
            insert_job(Job, PoolName)
    end.

%% Insert multiple jobs in a single batch
%% Returns {ok, [JobId]} where JobId list matches input order
insert_jobs(Jobs) ->
    insert_jobs(Jobs, dram_config:get_pool_name()).

insert_jobs(Jobs, PoolName) when is_list(Jobs) ->
    case Jobs of
        [] ->
            {ok, []};
        _ ->
            % Build batch INSERT with VALUES for all jobs
            {ValueClauses, AllParams} = build_batch_insert_params(Jobs, 1, [], []),

            SQL =
                iolist_to_binary([
                    <<"INSERT INTO dram_jobs\n">>,
                    <<"    (worker, queue, args, state, priority, max_attempts, scheduled_at, meta)\n">>,
                    <<"VALUES ">>,
                    lists:join(<<", ">>, ValueClauses),
                    <<"\nRETURNING id">>
                ]),

            case
                pgo:query(SQL, AllParams, #{pool => PoolName, decode_opts => [return_rows_as_maps]})
            of
                #{rows := Rows} ->
                    JobIds = [maps:get(<<"id">>, Row) || Row <- Rows],
                    % Emit telemetry for each inserted job
                    lists:foreach(
                        fun({Job, JobId}) ->
                            dram_telemetry:job_insert(Job, JobId),
                            dram_metrics:job_insert(Job, JobId)
                        end,
                        lists:zip(Jobs, JobIds)
                    ),
                    {ok, JobIds};
                {error, Reason} ->
                    {error, Reason}
            end
    end.

%% Private: Build batch insert VALUE clauses and parameters
build_batch_insert_params([], _Index, ValueClauses, Params) ->
    % Concatenate all parameter lists together
    AllParams = lists:append(lists:reverse(Params)),
    {lists:reverse(ValueClauses), AllParams};
build_batch_insert_params([Job | Rest], Index, ValueClauses, Params) ->
    Worker = maps:get(worker, Job),
    Queue = maps:get(queue, Job, <<"default">>),
    Args = json:encode(maps:get(args, Job, #{})),
    State = maps:get(state, Job, <<"available">>),
    Priority = maps:get(priority, Job, 0),
    MaxAttempts = maps:get(max_attempts, Job, 20),
    ScheduledAt = maps:get(scheduled_at, Job, calendar:universal_time()),
    Meta = json:encode(maps:get(meta, Job, #{})),

    % Create placeholder string for this job's VALUES clause
    % Each job needs 8 parameters
    Offset = (Index - 1) * 8,
    ValueClause =
        iolist_to_binary(
            io_lib:format(
                "($~p, $~p, $~p, $~p, $~p, $~p, $~p, $~p)",
                [
                    Offset + 1,
                    Offset + 2,
                    Offset + 3,
                    Offset + 4,
                    Offset + 5,
                    Offset + 6,
                    Offset + 7,
                    Offset + 8
                ]
            )
        ),

    JobParams = [Worker, Queue, Args, State, Priority, MaxAttempts, ScheduledAt, Meta],

    build_batch_insert_params(Rest, Index + 1, [ValueClause | ValueClauses], [JobParams | Params]).

%% Parse unique options into {Period, States}
parse_unique_opts(true) ->
    % Default: check all non-terminal states, no time period
    {infinity, [<<"available">>, <<"scheduled">>, <<"executing">>, <<"retryable">>]};
parse_unique_opts(Period) when is_integer(Period) ->
    % Period in seconds, check all states (time-based uniqueness)
    {Period, [
        <<"available">>,
        <<"scheduled">>,
        <<"executing">>,
        <<"retryable">>,
        <<"completed">>,
        <<"cancelled">>,
        <<"discarded">>
    ]};
parse_unique_opts(#{period := Period, states := States}) ->
    % Custom period and states
    StateBins = [ensure_binary(S) || S <- States],
    {Period, StateBins};
parse_unique_opts(#{period := Period}) ->
    % Custom period, default states
    {Period, [<<"available">>, <<"scheduled">>, <<"executing">>, <<"retryable">>]};
parse_unique_opts(#{states := States}) ->
    % Custom states, no period
    StateBins = [ensure_binary(S) || S <- States],
    {infinity, StateBins}.

%% Check if a unique job already exists
check_unique_job(Worker, Queue, Args, Period, States, PoolName) ->
    % Build time condition
    TimeCondition =
        case Period of
            infinity ->
                <<"">>;
            Seconds ->
                iolist_to_binary([
                    <<" AND inserted_at > NOW() - INTERVAL '">>,
                    integer_to_binary(Seconds),
                    <<" seconds'">>
                ])
        end,

    SQL =
        iolist_to_binary([
            <<"SELECT id FROM dram_jobs WHERE worker = $1 AND queue = $2 AND args = $3::jsonb">>,
            <<" AND state = ANY($4)">>,
            TimeCondition,
            <<" ORDER BY id DESC LIMIT 1">>
        ]),

    case
        pgo:query(
            SQL,
            [Worker, Queue, Args, States],
            #{pool => PoolName, decode_opts => [return_rows_as_maps]}
        )
    of
        #{rows := [#{<<"id">> := JobId}]} ->
            {ok, JobId};
        #{rows := []} ->
            {ok, not_found};
        {error, Reason} ->
            {error, Reason}
    end.

%% Ensure value is binary
ensure_binary(Bin) when is_binary(Bin) ->
    Bin;
ensure_binary(Atom) when is_atom(Atom) ->
    atom_to_binary(Atom, utf8);
ensure_binary(List) when is_list(List) ->
    list_to_binary(List).

%% Fetch available jobs for a queue (using SELECT FOR UPDATE SKIP LOCKED)
fetch_jobs(Queue, Limit) ->
    fetch_jobs(Queue, Limit, dram_config:get_pool_name()).

fetch_jobs(Queue, Limit, PoolName) ->
    SQL =
        <<
            "\n"
            "        UPDATE dram_jobs\n"
            "        SET state = 'executing',\n"
            "            attempted_at = NOW(),\n"
            "            attempt = attempt + 1\n"
            "        WHERE id IN (\n"
            "            SELECT id FROM dram_jobs\n"
            "            WHERE state = 'available'\n"
            "              AND queue = $1\n"
            "              AND scheduled_at <= NOW()\n"
            "            ORDER BY priority ASC, scheduled_at ASC\n"
            "            LIMIT $2\n"
            "            FOR UPDATE SKIP LOCKED\n"
            "        )\n"
            "        RETURNING id, worker, queue, args, state, priority, attempt, max_attempts,\n"
            "                  errors, scheduled_at, attempted_at, meta, result\n"
            "    "
        >>,

    case
        pgo:query(
            SQL,
            [Queue, Limit],
            #{pool => PoolName, decode_opts => [return_rows_as_maps]}
        )
    of
        #{rows := Rows} ->
            Jobs = [parse_job_row(Row) || Row <- Rows],
            % Sort by priority and scheduled_at to match the selection order
            SortedJobs =
                lists:sort(
                    fun(A, B) ->
                        PrioA = maps:get(priority, A),
                        PrioB = maps:get(priority, B),
                        if
                            PrioA < PrioB ->
                                true;
                            PrioA > PrioB ->
                                false;
                            true ->
                                SchedA = maps:get(scheduled_at, A),
                                SchedB = maps:get(scheduled_at, B),
                                SchedA =< SchedB
                        end
                    end,
                    Jobs
                ),
            {ok, SortedJobs};
        {error, Reason} ->
            {error, Reason}
    end.

%% Mark job as completed
complete_job(JobId) ->
    complete_job(JobId, null).

complete_job(JobId, Result) ->
    complete_job(JobId, Result, dram_config:get_pool_name()).

complete_job(JobId, JobResult, PoolName) ->
    %% Encode result as JSONB (or NULL if no result)
    ResultJson =
        case JobResult of
            null -> null;
            _ -> json:encode(JobResult)
        end,

    SQL =
        <<
            "\n"
            "        UPDATE dram_jobs\n"
            "        SET state = 'completed',\n"
            "            completed_at = NOW(),\n"
            "            result = $2\n"
            "        WHERE id = $1\n"
            "    "
        >>,
    UpdateResult = execute_update(PoolName, SQL, [JobId, ResultJson]),
    case UpdateResult of
        ok ->
            dram_telemetry:job_complete(JobId);
        _ ->
            ok
    end,
    UpdateResult.

%% Mark job as failed (retryable or discarded)
fail_job(JobId, Error) ->
    fail_job(JobId, Error, dram_config:get_pool_name()).

fail_job(JobId, Error, PoolName) ->
    % First get the job to check attempt count
    GetSQL = <<"SELECT attempt, max_attempts FROM dram_jobs WHERE id = $1">>,

    case pgo:query(GetSQL, [JobId], #{pool => PoolName, decode_opts => [return_rows_as_maps]}) of
        #{rows := [#{<<"attempt">> := Attempt, <<"max_attempts">> := MaxAttempts}]} ->
            ErrorJson =
                json:encode(#{
                    attempt => Attempt,
                    error => format_error(Error),
                    at => format_datetime_iso8601(calendar:universal_time())
                }),

            if
                Attempt >= MaxAttempts ->
                    % Discard the job
                    discard_job(JobId, ErrorJson, PoolName);
                true ->
                    % Mark as retryable and calculate backoff
                    Backoff = dram_job:get_backoff_seconds(Attempt),
                    reschedule_job(JobId, Backoff, PoolName),
                    dram_telemetry:job_fail(JobId, Error),
                    append_error(JobId, ErrorJson, PoolName)
            end;
        {error, Reason} ->
            {error, Reason}
    end.

%% Cancel a job
cancel_job(JobId) ->
    cancel_job(JobId, dram_config:get_pool_name()).

cancel_job(JobId, PoolName) ->
    SQL =
        <<
            "\n"
            "        UPDATE dram_jobs\n"
            "        SET state = 'cancelled',\n"
            "            cancelled_at = NOW()\n"
            "        WHERE id = $1\n"
            "    "
        >>,
    Result = execute_update(PoolName, SQL, [JobId]),
    case Result of
        ok ->
            dram_telemetry:job_cancel(JobId);
        _ ->
            ok
    end,
    Result.

%% Get job by ID
get_job(JobId) ->
    get_job(JobId, dram_config:get_pool_name()).

get_job(JobId, PoolName) ->
    SQL = <<"SELECT * FROM dram_jobs WHERE id = $1">>,
    case pgo:query(SQL, [JobId], #{pool => PoolName, decode_opts => [return_rows_as_maps]}) of
        #{rows := [Row]} ->
            {ok, parse_job_row(Row)};
        #{rows := []} ->
            {error, not_found};
        {error, Reason} ->
            {error, Reason}
    end.

%% List all jobs in a specific queue (for DLQ inspection)
list_jobs_by_queue(QueueName) ->
    list_jobs_by_queue(QueueName, dram_config:get_pool_name()).

list_jobs_by_queue(QueueName, PoolName) ->
    SQL = <<"SELECT * FROM dram_jobs WHERE queue = $1 ORDER BY inserted_at DESC LIMIT 100">>,
    case pgo:query(SQL, [QueueName], #{pool => PoolName, decode_opts => [return_rows_as_maps]}) of
        #{rows := Rows} ->
            Jobs = [parse_job_row(Row) || Row <- Rows],
            {ok, Jobs};
        {error, Reason} ->
            {error, Reason}
    end.

%% Mark job as discarded
discard_job(JobId, Error) ->
    discard_job(JobId, Error, dram_config:get_pool_name()).

discard_job(JobId, Error, PoolName) ->
    % First get the full job to pass to on_discard hook
    case get_job(JobId, PoolName) of
        {ok, Job} ->
            SQL =
                <<
                    "\n"
                    "        UPDATE dram_jobs\n"
                    "        SET state = 'discarded',\n"
                    "            discarded_at = NOW(),\n"
                    "            errors = array_append(errors, $2::jsonb)\n"
                    "        WHERE id = $1\n"
                    "    "
                >>,
            Result = execute_update(PoolName, SQL, [JobId, Error]),
            case Result of
                ok ->
                    dram_telemetry:job_discard(JobId),
                    dram_metrics:job_discard(Job),
                    % Call on_discard hook and handle DLQ
                    call_discard_hook(Job, PoolName),
                    ok;
                _ ->
                    Result
            end;
        {error, Reason} ->
            {error, Reason}
    end.

%% Mark job as timed out (exceeded deadline)
timeout_job(JobId) ->
    timeout_job(JobId, dram_config:get_pool_name()).

timeout_job(JobId, PoolName) ->
    % Get job to check if retries available
    GetSQL = <<"SELECT attempt, max_attempts FROM dram_jobs WHERE id = $1">>,

    case pgo:query(GetSQL, [JobId], #{pool => PoolName, decode_opts => [return_rows_as_maps]}) of
        #{rows := [#{<<"attempt">> := Attempt, <<"max_attempts">> := MaxAttempts}]} ->
            ErrorJson =
                json:encode(#{
                    attempt => Attempt,
                    error => <<"Job exceeded execution deadline">>,
                    at => format_datetime_iso8601(calendar:universal_time())
                }),

            if
                Attempt >= MaxAttempts ->
                    % Discard - no retries left
                    discard_job(JobId, ErrorJson, PoolName);
                true ->
                    % Retry with backoff (use Attempt+1 for next attempt)
                    NextAttempt = Attempt + 1,
                    Backoff = dram_job:get_backoff_seconds(NextAttempt),
                    reschedule_job(JobId, Backoff, PoolName),
                    dram_telemetry:job_timeout(JobId),
                    append_error(JobId, ErrorJson, PoolName)
            end;
        {error, Reason} ->
            {error, Reason}
    end.

%% Helper to call on_discard hook and handle DLQ
call_discard_hook(Job, PoolName) ->
    #{worker := WorkerBin, errors := Errors} = Job,

    % First call worker's on_discard hook if exported
    try
        Worker = binary_to_existing_atom(WorkerBin, utf8),
        case erlang:function_exported(Worker, on_discard, 2) of
            true ->
                apply(Worker, on_discard, [Job, Errors]);
            false ->
                ok
        end
    catch
        _:_ ->
            ok
    end,

    % Then check if DLQ re-insertion is enabled
    DlqConfig = dram_config:get_dlq_config(),
    case maps:get(enabled, DlqConfig, false) of
        true ->
            case maps:get(reinsert, DlqConfig, false) of
                true ->
                    % Re-insert into DLQ queue
                    DlqQueue = maps:get(queue, DlqConfig, <<"dead_letter">>),
                    reinsert_to_dlq(Job, DlqQueue, Errors, PoolName);
                false ->
                    ok
            end;
        false ->
            ok
    end.

%% Re-insert discarded job into DLQ queue
reinsert_to_dlq(Job, DlqQueue, Errors, PoolName) ->
    #{worker := Worker, args := Args, meta := Meta, id := OriginalJobId} = Job,

    % Create new job for DLQ with original job data
    DlqArgs =
        Args#{
            <<"_dlq_original_id">> => OriginalJobId,
            <<"_dlq_errors">> => Errors,
            <<"_dlq_timestamp">> => format_datetime_iso8601(calendar:universal_time())
        },

    DlqJob =
        #{
            worker => Worker,
            queue => DlqQueue,
            args => DlqArgs,
            state => <<"available">>,
            priority => 9,
            max_attempts => 1,
            scheduled_at => calendar:universal_time(),
            meta => Meta#{dlq_source => <<"discarded">>}
        },

    insert_job(DlqJob, PoolName).

%% Reschedule job for retry (with backoff)
reschedule_job(JobId, BackoffSeconds) ->
    reschedule_job(JobId, BackoffSeconds, dram_config:get_pool_name()).

reschedule_job(JobId, BackoffSeconds, PoolName) ->
    BackoffBin = integer_to_binary(BackoffSeconds),
    SQL =
        <<
            "\n"
            "        UPDATE dram_jobs\n"
            "        SET state = 'retryable',\n"
            "            scheduled_at = NOW() + interval '",
            BackoffBin/binary,
            " seconds'\n"
            "        WHERE id = $1\n"
            "    "
        >>,
    execute_update(PoolName, SQL, [JobId]).

%% Transition scheduled jobs to available
transition_scheduled_to_available(PoolName) ->
    SQL =
        <<
            "\n"
            "        UPDATE dram_jobs\n"
            "        SET state = 'available'\n"
            "        WHERE state = 'scheduled'\n"
            "          AND scheduled_at <= NOW()\n"
            "        RETURNING queue\n"
            "    "
        >>,

    case pgo:query(SQL, [], #{pool => PoolName, decode_opts => [return_rows_as_maps]}) of
        #{rows := Rows} ->
            Queues = lists:usort([maps:get(<<"queue">>, Row) || Row <- Rows]),
            {ok, Queues};
        {error, Reason} ->
            {error, Reason}
    end.

%% Transition retryable jobs to available
transition_retryable_to_available(PoolName) ->
    SQL =
        <<
            "\n"
            "        UPDATE dram_jobs\n"
            "        SET state = 'available'\n"
            "        WHERE state = 'retryable'\n"
            "          AND scheduled_at <= NOW()\n"
            "        RETURNING queue\n"
            "    "
        >>,

    case pgo:query(SQL, [], #{pool => PoolName, decode_opts => [return_rows_as_maps]}) of
        #{rows := Rows} ->
            Queues = lists:usort([maps:get(<<"queue">>, Row) || Row <- Rows]),
            {ok, Queues};
        {error, Reason} ->
            {error, Reason}
    end.

%% Prune old jobs in terminal states
prune_jobs(MaxAge, Limit) ->
    prune_jobs(MaxAge, Limit, dram_config:get_pool_name()).

prune_jobs(MaxAgeSeconds, Limit, PoolName) ->
    % Convert to binary string for PostgreSQL interval concatenation
    MaxAgeBin = integer_to_binary(MaxAgeSeconds),

    SQL =
        <<
            "\n"
            "        DELETE FROM dram_jobs\n"
            "        WHERE id IN (\n"
            "            SELECT id FROM dram_jobs\n"
            "            WHERE state IN ('completed', 'cancelled', 'discarded')\n"
            "              AND (\n"
            "                  (state = 'completed' AND completed_at < NOW() - interval '",
            MaxAgeBin/binary,
            " seconds')\n"
            "                  OR (state = 'cancelled' AND cancelled_at < NOW() - interval '",
            MaxAgeBin/binary,
            " seconds')\n"
            "                  OR (state = 'discarded' AND discarded_at < NOW() - interval '",
            MaxAgeBin/binary,
            " seconds')\n"
            "              )\n"
            "            LIMIT $1\n"
            "        )\n"
            "    "
        >>,

    case pgo:query(SQL, [Limit], #{pool => PoolName}) of
        #{num_rows := Count} ->
            {ok, Count};
        {error, Reason} ->
            {error, Reason}
    end.

%% Private helper functions

append_error(JobId, ErrorJson, PoolName) ->
    SQL =
        <<
            "\n"
            "        UPDATE dram_jobs\n"
            "        SET errors = array_append(errors, $2::jsonb)\n"
            "        WHERE id = $1\n"
            "    "
        >>,
    execute_update(PoolName, SQL, [JobId, ErrorJson]).

execute_update(PoolName, SQL, Params) ->
    case pgo:query(SQL, Params, #{pool => PoolName}) of
        #{command := update} ->
            ok;
        {error, Reason} ->
            {error, Reason}
    end.

parse_job_row(Row) ->
    #{
        id => maps:get(<<"id">>, Row),
        worker => maps:get(<<"worker">>, Row),
        queue => maps:get(<<"queue">>, Row),
        args =>
            json:decode(
                maps:get(<<"args">>, Row)
            ),
        state => maps:get(<<"state">>, Row),
        priority => maps:get(<<"priority">>, Row),
        attempt => maps:get(<<"attempt">>, Row),
        max_attempts => maps:get(<<"max_attempts">>, Row),
        errors => maps:get(<<"errors">>, Row, []),
        scheduled_at => maps:get(<<"scheduled_at">>, Row),
        attempted_at => maps:get(<<"attempted_at">>, Row, null),
        meta =>
            json:decode(
                maps:get(<<"meta">>, Row)
            ),
        result =>
            case maps:get(<<"result">>, Row, null) of
                null -> null;
                Encoded -> json:decode(Encoded)
            end
    }.

format_error(Error) when is_binary(Error) ->
    Error;
format_error(Error) when is_atom(Error) ->
    atom_to_binary(Error, utf8);
format_error(Error) ->
    list_to_binary(io_lib:format("~p", [Error])).

format_datetime_iso8601({{Y, M, D}, {H, Min, S}}) ->
    list_to_binary(
        io_lib:format(
            "~4..0B-~2..0B-~2..0BT~2..0B:~2..0B:~2..0BZ",
            [Y, M, D, H, Min, S]
        )
    ).
