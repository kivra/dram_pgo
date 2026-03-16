-module(dram).

-include_lib("kernel/include/logger.hrl").

-export([
    start/0,
    stop/0,
    insert/2,
    insert/3,
    insert_all/1,
    insert_all/2,
    cancel_job/1,
    get_job/1,
    get_job_result/1,
    pause_queue/1,
    resume_queue/1,
    start_queue/1,
    stop_queue/1,
    run_migrations/0,
    list_dead_letter_jobs/0,
    list_dead_letter_jobs/1,
    retry_dead_letter_job/1,
    delete_dead_letter_job/1
]).

%% Start the dram application and dependencies
start() ->
    application:ensure_all_started(dram).

%% Stop the dram application
stop() ->
    application:stop(dram).

%% Insert a job with default options
insert(Worker, Args) ->
    insert(Worker, Args, #{}).

%% Insert a job with options
%% Options: queue, priority, scheduled_at, max_attempts, meta, unique
%%
%% unique can be:
%%   - true: Job is unique based on worker + args + queue (checks all non-terminal states)
%%   - Period (integer): Job is unique within Period seconds
%%   - Map: #{period => Seconds, states => [State1, State2]}
insert(Worker, Args, Opts) when is_atom(Worker), is_map(Args), is_map(Opts) ->
    Job = dram_job:new(Worker, Args, Opts),
    case maps:get(unique, Opts, false) of
        false ->
            dram_db:insert_job(Job);
        UniqueOpts ->
            dram_db:insert_unique_job(Job, UniqueOpts)
    end.

%% Insert multiple jobs in a single transaction
%% Jobs is a list of {Worker, Args} or {Worker, Args, Opts}
%% Returns {ok, [JobId]} or {error, Reason}
%%
%% Example:
%%   dram:insert_all([
%%       {my_worker, #{task => <<"task1">>}},
%%       {my_worker, #{task => <<"task2">>}, #{priority => 1}},
%%       {other_worker, #{data => <<"data">>}}
%%   ])
insert_all(Jobs) when is_list(Jobs) ->
    insert_all(Jobs, #{}).

%% Insert multiple jobs with common options
%% CommonOpts are merged with individual job options (individual job options take precedence)
insert_all(Jobs, CommonOpts) when is_list(Jobs), is_map(CommonOpts) ->
    % Build job maps from the input list
    JobMaps = lists:map(fun(JobSpec) -> build_job_from_spec(JobSpec, CommonOpts) end, Jobs),

    % Check if any jobs have unique constraints
    HasUnique = lists:any(
        fun(#{opts := Opts}) -> maps:get(unique, Opts, false) =/= false end, JobMaps
    ),

    case HasUnique of
        true ->
            % If any jobs have unique constraints, we need to process them individually
            % to check for duplicates. We still use a transaction for atomicity.
            insert_all_with_unique_checks(JobMaps);
        false ->
            % No unique constraints, can batch insert efficiently
            Jobs2 = [Job || #{job := Job} <- JobMaps],
            dram_db:insert_jobs(Jobs2)
    end.

%% Private: Build a job map from various input formats
build_job_from_spec({Worker, Args}, CommonOpts) ->
    build_job_from_spec({Worker, Args, #{}}, CommonOpts);
build_job_from_spec({Worker, Args, Opts}, CommonOpts) when
    is_atom(Worker), is_map(Args), is_map(Opts)
->
    % Merge common options with job-specific options (job-specific takes precedence)
    MergedOpts = maps:merge(CommonOpts, Opts),
    Job = dram_job:new(Worker, Args, MergedOpts),
    #{job => Job, opts => MergedOpts}.

%% Private: Insert jobs with unique constraint checks in a transaction
insert_all_with_unique_checks(JobMaps) ->
    PoolName = dram_config:get_pool_name(),
    TransactionFun = fun() ->
        lists:map(
            fun(#{job := Job, opts := Opts}) ->
                case maps:get(unique, Opts, false) of
                    false ->
                        case dram_db:insert_job(Job, PoolName) of
                            {ok, JobId} -> JobId;
                            {error, Reason} -> throw({insert_error, Reason})
                        end;
                    UniqueOpts ->
                        case dram_db:insert_unique_job(Job, UniqueOpts, PoolName) of
                            {ok, {duplicate, JobId}} -> JobId;
                            {ok, JobId} -> JobId;
                            {error, Reason} -> throw({insert_error, Reason})
                        end
                end
            end,
            JobMaps
        )
    end,

    try
        pgo:transaction(TransactionFun, #{pool => PoolName})
    catch
        throw:{insert_error, Reason} ->
            {error, Reason}
    end.

%% Cancel a job by ID
cancel_job(JobId) when is_integer(JobId) ->
    dram_db:cancel_job(JobId).

%% Get complete job information by ID
get_job(JobId) when is_integer(JobId) ->
    dram_db:get_job(JobId).

%% Get just the result of a completed job
get_job_result(JobId) when is_integer(JobId) ->
    case dram_db:get_job(JobId) of
        {ok, Job} ->
            {ok, maps:get(result, Job, null)};
        Error ->
            Error
    end.

%% Pause a queue (stops processing new jobs)
pause_queue(QueueName) ->
    dram_queue:pause(QueueName).

%% Resume a paused queue
resume_queue(QueueName) ->
    dram_queue:resume(QueueName).

%% Start a queue dynamically
start_queue(QueueName) ->
    dram_queue_sup:start_queue(QueueName, #{limit => 10}).

%% Stop a queue
stop_queue(QueueName) ->
    dram_queue_sup:stop_queue(QueueName).

%% Run database migrations
%% This ensures pgo is started and the pool is configured before running migrations
run_migrations() ->
    % Ensure pgo application is started
    case application:ensure_all_started(pgo) of
        {ok, _} ->
            % Ensure the pool is started
            case ensure_pool_started() of
                ok ->
                    PoolName = dram_config:get_pool_name(),
                    dram_migrations:up(PoolName);
                {error, PoolReason} ->
                    {error, PoolReason}
            end;
        {error, PgoReason} ->
            ?LOG_ERROR("Failed to start pgo: ~p", [PgoReason]),
            {error, PgoReason}
    end.

%% Private: Ensure the pgo pool is started
ensure_pool_started() ->
    case dram_config:get_pool_config() of
        {ok, Config} ->
            PoolName = maps:get(pool_name, Config, dram),
            PgoConfig =
                #{
                    pool_size => maps:get(pool_size, Config, 10),
                    host => maps:get(host, Config, "127.0.0.1"),
                    port => maps:get(port, Config, 5432),
                    database => maps:get(database, Config),
                    user => maps:get(user, Config),
                    password => maps:get(password, Config, "")
                },
            try
                {ok, _} = pgo:start_pool(PoolName, PgoConfig),
                ok
            catch
                error:{badmatch, {error, {already_started, _}}} ->
                    % Pool already started, that's fine
                    ok;
                error:{badmatch, {error, Reason}} ->
                    {error, Reason}
            end;
        {error, Reason} ->
            ?LOG_ERROR(
                "No pool configuration found. Please configure dram in config/sys.config: {dram, [{pool, #{...}}, ...]}"
            ),
            {error, Reason}
    end.

%% List jobs in the dead letter queue
list_dead_letter_jobs() ->
    DlqConfig = dram_config:get_dlq_config(),
    DlqQueue = maps:get(queue, DlqConfig, <<"dead_letter">>),
    list_dead_letter_jobs(DlqQueue).

list_dead_letter_jobs(QueueName) ->
    dram_db:list_jobs_by_queue(QueueName).

%% Retry a dead letter job by re-inserting it into its original queue
retry_dead_letter_job(JobId) when is_integer(JobId) ->
    case dram_db:get_job(JobId) of
        {ok, Job} ->
            % Extract original job data
            #{args := Args, worker := WorkerBin, meta := Meta} = Job,
            OriginalQueue = maps:get(<<"_dlq_original_queue">>, Args, <<"default">>),

            % Cancel DLQ job
            dram_db:cancel_job(JobId),

            % Re-insert into original queue with cleaned args
            CleanArgs =
                maps:without(
                    [<<"_dlq_original_id">>, <<"_dlq_errors">>, <<"_dlq_timestamp">>],
                    Args
                ),
            Worker = binary_to_existing_atom(WorkerBin, utf8),
            insert(Worker, CleanArgs, #{queue => OriginalQueue, meta => Meta});
        {error, _} = Error ->
            Error
    end.

%% Delete a dead letter job
delete_dead_letter_job(JobId) when is_integer(JobId) ->
    dram_db:cancel_job(JobId).
