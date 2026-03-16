-module(dram_queue).

-include_lib("kernel/include/logger.hrl").

-behaviour(gen_server).

-export([start_link/2, pause/1, resume/1, dispatch/1, status/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

%% Exports for testing
-ifdef(TEST).
-export([parse_rate_limit_config/1, check_rate_limit/2, consume_rate_limit_tokens/2]).
-endif.

-record(state, {
    name :: binary(),
    limit :: integer(),
    dispatch_cooldown :: integer(),
    paused = false :: boolean(),
    running_jobs = #{} :: #{pid() => map()},
    dispatch_timer :: reference() | undefined,
    % Rate limiting fields
    rate_limit_config :: map() | undefined,    % #{allowed => N, per => Seconds}
    rate_limit_tokens :: float(),               % Current available tokens (0.0 to allowed)
    rate_limit_last_refill :: integer()         % Last refill timestamp (erlang:system_time(second))
}).

%% Public API

start_link(QueueName, Config) ->
    gen_server:start_link({local, queue_name(QueueName)}, ?MODULE, {QueueName, Config}, []).

pause(QueueName) ->
    gen_server:call(queue_name(QueueName), pause).

resume(QueueName) ->
    gen_server:call(queue_name(QueueName), resume).

dispatch(QueueName) ->
    gen_server:cast(queue_name(QueueName), dispatch).

status(QueueName) ->
    gen_server:call(queue_name(QueueName), status).

%% gen_server callbacks

init({QueueName, Config}) ->
    NameBin = ensure_binary(QueueName),
    Limit = maps:get(limit, Config, 10),
    Cooldown = maps:get(dispatch_cooldown, Config, 5),

    % Parse and validate rate_limit config
    {RateLimitConfig, InitialTokens, LastRefill} = parse_rate_limit_config(Config),

    % Initial dispatch
    self() ! dispatch,

    % Schedule periodic backlog reporting (every 10 seconds)
    schedule_backlog_report(),

    {ok, #state{
        name = NameBin,
        limit = Limit,
        dispatch_cooldown = Cooldown,
        running_jobs = #{},
        rate_limit_config = RateLimitConfig,
        rate_limit_tokens = InitialTokens,
        rate_limit_last_refill = LastRefill
    }}.

handle_call(pause, _From, State) ->
    NewState = State#state{paused = true},
    {reply, ok, NewState};
handle_call(resume, _From, State) ->
    NewState = State#state{paused = false},
    self() ! dispatch,
    {reply, ok, NewState};
handle_call(status, _From, State) ->
    BaseStatus =
        #{
            queue => State#state.name,
            limit => State#state.limit,
            running => maps:size(State#state.running_jobs),
            paused => State#state.paused
        },

    % Add rate limit info if configured
    Status = case State#state.rate_limit_config of
        undefined ->
            BaseStatus;
        #{allowed := Allowed, per := Period} ->
            BaseStatus#{
                rate_limit => #{
                    allowed => Allowed,
                    per => Period,
                    current_tokens => trunc(State#state.rate_limit_tokens)
                }
            }
    end,

    {reply, Status, State};
handle_call(_Request, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast(dispatch, State) ->
    NewState = maybe_dispatch_jobs(State),
    {noreply, NewState};
handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(dispatch, State) ->
    NewState = maybe_dispatch_jobs(State),
    schedule_dispatch(NewState),
    {noreply, NewState};
handle_info({job_timeout, Pid, JobId}, State) ->
    ?LOG_WARNING("Job ~p (pid: ~p) timed out", [JobId, Pid]),

    % Mark job as timed out in database
    dram_db:timeout_job(JobId),

    % Try to call on_timeout hook if worker module exists and emit metrics
    case maps:get(Pid, State#state.running_jobs, undefined) of
        {Job, _MonitorRef} ->
            #{worker := WorkerBin} = Job,
            dram_metrics:job_timeout(Job),
            try
                Worker = binary_to_existing_atom(WorkerBin, utf8),
                call_if_exported(Worker, on_timeout, [Job])
            catch
                _:_ ->
                    ok
            end;
        undefined ->
            ok
    end,

    % Remove from running jobs
    NewState = handle_job_completion(Pid, timeout, State),

    % Dispatch new jobs to fill the slot
    self() ! dispatch,
    {noreply, NewState};
handle_info({'DOWN', _Ref, process, Pid, Reason}, State) ->
    NewState = handle_job_completion(Pid, Reason, State),
    % Dispatch new jobs to fill the slot
    self() ! dispatch,
    {noreply, NewState};
handle_info(backlog_report, State) ->
    #state{name = QueueName, running_jobs = Running} = State,

    % Get current counts
    ExecutingCount = maps:size(Running),
    AvailableCount = get_available_job_count(QueueName),

    % Emit telemetry and metrics
    dram_telemetry:queue_backlog(QueueName, AvailableCount, ExecutingCount),
    dram_metrics:queue_backlog(QueueName, AvailableCount, ExecutingCount),

    % Schedule next report
    schedule_backlog_report(),
    {noreply, State};
handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

%% Private functions

queue_name(QueueName) when is_binary(QueueName) ->
    binary_to_atom(<<"dram_queue_", QueueName/binary>>, utf8);
queue_name(QueueName) when is_atom(QueueName) ->
    binary_to_atom(<<"dram_queue_", (atom_to_binary(QueueName, utf8))/binary>>, utf8).

ensure_binary(Name) when is_binary(Name) ->
    Name;
ensure_binary(Name) when is_atom(Name) ->
    atom_to_binary(Name, utf8);
ensure_binary(Name) when is_list(Name) ->
    list_to_binary(Name).

maybe_dispatch_jobs(#state{paused = true} = State) ->
    State;
maybe_dispatch_jobs(State) ->
    #state{
        name = QueueName,
        limit = Limit,
        running_jobs = Running,
        rate_limit_config = RateLimitConfig
    } =
        State,

    CurrentRunning = maps:size(Running),
    Available = Limit - CurrentRunning,

    if
        Available > 0 ->
            % Check rate limit before fetching
            case check_rate_limit(State, Available) of
                {ok, AllowedJobs, NewState} when AllowedJobs > 0 ->
                    % Rate limit allows dispatching
                    case dram_db:fetch_jobs(QueueName, AllowedJobs) of
                        {ok, Jobs} when length(Jobs) > 0 ->
                            % Consume tokens for dispatched jobs
                            FinalState = consume_rate_limit_tokens(NewState, length(Jobs)),
                            NewRunning = spawn_jobs(Jobs, Running),
                            FinalState#state{running_jobs = NewRunning};
                        {ok, []} ->
                            NewState;
                        {error, Reason} ->
                            ?LOG_ERROR("Error fetching jobs: ~p", [Reason]),
                            NewState
                    end;
                {rate_limited, NewState} ->
                    % Rate limited - emit telemetry and skip fetch
                    emit_rate_limit_event(QueueName, RateLimitConfig),
                    NewState
            end;
        true ->
            State
    end.

spawn_jobs(Jobs, Running) ->
    lists:foldl(
        fun(Job, Acc) ->
            Pid = spawn_job_process(Job),
            MonitorRef = erlang:monitor(process, Pid),
            maps:put(Pid, {Job, MonitorRef}, Acc)
        end,
        Running,
        Jobs
    ).

spawn_job_process(Job) ->
    ParentPid = self(),
    JobPid = spawn_link(fun() -> execute_job(Job) end),

    % Check if job has deadline (stored as ISO8601 string in meta)
    Deadline =
        case maps:get(meta, Job, #{}) of
            #{deadline := DL} when is_binary(DL) ->
                % Parse ISO8601 string to datetime tuple
                parse_iso8601_datetime(DL);
            #{deadline := DL} when is_tuple(DL) ->
                % Already a tuple (backward compatibility)
                DL;
            _ ->
                undefined
        end,

    case Deadline of
        undefined ->
            ok;
        DeadlineTimestamp ->
            % Calculate milliseconds until deadline
            Now = calendar:universal_time(),
            NowSecs = calendar:datetime_to_gregorian_seconds(Now),
            DeadlineSecs = calendar:datetime_to_gregorian_seconds(DeadlineTimestamp),
            TimeoutMs = max(0, (DeadlineSecs - NowSecs) * 1000),

            % Spawn timer process to kill job if it exceeds deadline
            spawn(fun() ->
                timer:sleep(TimeoutMs),
                % Check if job still running
                case is_process_alive(JobPid) of
                    true ->
                        ?LOG_WARNING("Job ~p exceeded deadline, killing process", [
                            maps:get(id, Job)
                        ]),
                        exit(JobPid, kill),
                        % Notify parent to handle timeout
                        ParentPid ! {job_timeout, JobPid, maps:get(id, Job)};
                    false ->
                        ok
                end
            end)
    end,

    JobPid.

execute_job(Job) ->
    #{id := JobId, worker := WorkerBin} = Job,

    % Start telemetry span and record metrics
    dram_telemetry:job_execute_start(Job),
    dram_metrics:job_execute_start(Job),

    try
        % Convert worker binary to atom
        Worker = binary_to_existing_atom(WorkerBin, utf8),

        % Call before_process hook
        case call_if_exported(Worker, before_process, [Job]) of
            ok ->
                % Proceed with execution
                execute_with_hooks(Worker, Job, JobId);
            {error, BeforeError} ->
                % before_process failed, fail job immediately
                dram_db:fail_job(JobId, BeforeError),
                dram_telemetry:job_execute_stop(Job, {error, BeforeError}),
                error
        end
    catch
        error:badarg ->
            % Worker module doesn't exist
            Error = iolist_to_binary(io_lib:format("Worker module ~s not found", [WorkerBin])),
            dram_db:fail_job(JobId, Error),
            error;
        Class:ExceptionReason:Stacktrace ->
            % Unexpected error during execution
            Error = iolist_to_binary(io_lib:format("~p:~p", [Class, ExceptionReason])),
            ?LOG_ERROR("Job ~p failed: ~p, Stacktrace: ~p", [JobId, ExceptionReason, Stacktrace]),
            dram_db:fail_job(JobId, Error),
            % Call on_error hook for exceptions (if worker module exists)
            try
                WorkerModule = binary_to_existing_atom(WorkerBin, utf8),
                call_if_exported(WorkerModule, on_error, [Job, {Class, ExceptionReason}])
            catch
                % Worker module doesn't exist, skip on_error hook
                _:_ -> ok
            end,
            error
    end.

%% Helper to execute worker with hooks
execute_with_hooks(Worker, Job, JobId) ->
    % Measure execution duration
    {DurationMicros, Result} =
        timer:tc(fun() ->
            case Worker:perform(Job) of
                ok ->
                    % Success with no result
                    dram_db:complete_job(JobId, null),
                    call_if_exported(Worker, after_process, [Job, null]),
                    dram_metrics:job_complete(Job),
                    ok;
                {ok, JobResult} ->
                    % Success with result
                    dram_db:complete_job(JobId, JobResult),
                    call_if_exported(Worker, after_process, [Job, JobResult]),
                    dram_metrics:job_complete(Job),
                    ok;
                {error, Reason} ->
                    % Error (will retry or discard)
                    dram_db:fail_job(JobId, Reason),
                    call_if_exported(Worker, on_error, [Job, Reason]),
                    dram_metrics:job_fail(Job),
                    {error, Reason};
                {cancel, Reason} ->
                    % Cancelled
                    dram_db:cancel_job(JobId),
                    dram_metrics:job_cancel(Job),
                    {cancel, Reason}
            end
        end),

    % Emit telemetry and metrics
    dram_telemetry:job_execute_stop(Job, Result),
    dram_metrics:job_execute_stop(Job, DurationMicros),

    case Result of
        ok -> ok;
        {error, _} -> error;
        {cancel, _} -> cancelled
    end.

%% Helper to call function if exported
call_if_exported(Module, Function, Args) ->
    case erlang:function_exported(Module, Function, length(Args)) of
        true ->
            apply(Module, Function, Args);
        false ->
            ok
    end.

handle_job_completion(Pid, _Reason, State) ->
    Running = State#state.running_jobs,
    NewRunning = maps:remove(Pid, Running),
    State#state{running_jobs = NewRunning}.

schedule_dispatch(State) ->
    case State#state.dispatch_timer of
        undefined ->
            ok;
        OldTimer ->
            erlang:cancel_timer(OldTimer)
    end,
    NewTimer = erlang:send_after(State#state.dispatch_cooldown, self(), dispatch),
    State#state{dispatch_timer = NewTimer}.

%% Parse ISO8601 datetime string to Erlang datetime tuple
%% Example: <<"2026-01-25T14:44:13Z">> -> {{2026,1,25},{14,44,13}}
parse_iso8601_datetime(Bin) when is_binary(Bin) ->
    % Parse format: YYYY-MM-DDTHH:MM:SSZ
    <<Y:4/binary, "-", M:2/binary, "-", D:2/binary, "T", H:2/binary, ":", Min:2/binary, ":",
        S:2/binary, _Rest/binary>> = Bin,
    {{binary_to_integer(Y), binary_to_integer(M), binary_to_integer(D)}, {
        binary_to_integer(H), binary_to_integer(Min), binary_to_integer(S)
    }}.

%% Schedule periodic backlog reporting
schedule_backlog_report() ->
    erlang:send_after(10000, self(), backlog_report).

%% Get count of available jobs for this queue
get_available_job_count(QueueName) ->
    PoolName = dram_config:get_pool_name(),
    SQL = <<"SELECT COUNT(*) as count FROM dram_jobs WHERE queue = $1 AND state = 'available'">>,
    case pgo:query(SQL, [QueueName], #{pool => PoolName, decode_opts => [return_rows_as_maps]}) of
        #{rows := [#{<<"count">> := Count}]} ->
            Count;
        _ ->
            0
    end.

%% Parse and validate rate_limit configuration
%% Returns: {RateLimitConfig | undefined, InitialTokens, LastRefill}
parse_rate_limit_config(Config) ->
    case maps:get(rate_limit, Config, undefined) of
        undefined ->
            % No rate limiting configured
            {undefined, 0.0, 0};
        RateLimitMap when is_map(RateLimitMap) ->
            % Validate required fields
            case {maps:get(allowed, RateLimitMap, undefined),
                  maps:get(per, RateLimitMap, undefined)} of
                {Allowed, Per} when is_integer(Allowed), Allowed > 0,
                                   is_integer(Per), Per > 0 ->
                    % Valid configuration - start with full bucket
                    Now = erlang:system_time(second),
                    {RateLimitMap, float(Allowed), Now};
                _ ->
                    % Invalid configuration - log warning and disable
                    ?LOG_WARNING("Invalid rate_limit config: ~p. Must have positive integers for 'allowed' and 'per'. Rate limiting disabled.", [RateLimitMap]),
                    {undefined, 0.0, 0}
            end;
        Invalid ->
            ?LOG_WARNING("Invalid rate_limit config type: ~p. Expected map. Rate limiting disabled.", [Invalid]),
            {undefined, 0.0, 0}
    end.

%% Check if rate limit allows dispatching jobs
%% Returns: {ok, AllowedCount, NewState} | {rate_limited, NewState}
check_rate_limit(#state{rate_limit_config = undefined} = State, Available) ->
    % No rate limiting configured - allow all
    {ok, Available, State};
check_rate_limit(State, Available) ->
    #state{
        rate_limit_config = #{allowed := MaxTokens, per := Period},
        rate_limit_tokens = Tokens,
        rate_limit_last_refill = LastRefill
    } = State,

    % Refill tokens based on time elapsed
    Now = erlang:system_time(second),
    ElapsedSeconds = Now - LastRefill,

    % Calculate refill rate: tokens per second
    RefillRate = MaxTokens / Period,

    % Calculate new token count (capped at max)
    NewTokens = min(float(MaxTokens), Tokens + (ElapsedSeconds * RefillRate)),

    % Determine how many jobs we can dispatch
    AvailableFromLimit = min(Available, trunc(NewTokens)),

    UpdatedState = State#state{
        rate_limit_tokens = NewTokens,
        rate_limit_last_refill = Now
    },

    if
        AvailableFromLimit > 0 ->
            {ok, AvailableFromLimit, UpdatedState};
        true ->
            {rate_limited, UpdatedState}
    end.

%% Consume tokens after successful dispatch
consume_rate_limit_tokens(#state{rate_limit_config = undefined} = State, _Count) ->
    State;
consume_rate_limit_tokens(State, Count) ->
    #state{rate_limit_tokens = Tokens} = State,
    NewTokens = max(0.0, Tokens - float(Count)),
    State#state{rate_limit_tokens = NewTokens}.

%% Emit telemetry/metrics when rate limited
emit_rate_limit_event(QueueName, #{allowed := Allowed, per := Period}) ->
    dram_telemetry:queue_rate_limited(QueueName, Allowed, Period),
    dram_metrics:queue_rate_limited(QueueName, Allowed, Period),
    ok.
