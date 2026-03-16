-module(dram_stager).

-include_lib("kernel/include/logger.hrl").

-behaviour(gen_server).

-export([start_link/0, stage_now/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-record(state, {interval :: integer(), timer :: reference() | undefined, pool_name :: atom()}).

%% Public API

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Manually trigger staging (useful for testing)
stage_now() ->
    gen_server:cast(?MODULE, stage).

%% gen_server callbacks

init([]) ->
    Config = dram_config:get_stager_config(),
    Interval = maps:get(interval, Config, 1000),
    PoolName = dram_config:get_pool_name(),

    % Schedule first staging
    self() ! stage,

    {ok, #state{interval = Interval, pool_name = PoolName}}.

handle_call(_Request, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast(stage, State) ->
    NewState = perform_staging(State),
    {noreply, NewState};
handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(stage, State) ->
    NewState = perform_staging(State),
    schedule_next_stage(NewState),
    {noreply, NewState};
handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

%% Private functions

perform_staging(State) ->
    PoolName = State#state.pool_name,

    % Track total transitions for metrics
    TransitionCount1 =
        case dram_db:transition_scheduled_to_available(PoolName) of
            {ok, ScheduledQueues} ->
                notify_queues(ScheduledQueues),
                length(ScheduledQueues);
            {error, Reason1} ->
                ?LOG_ERROR("Error transitioning scheduled jobs: ~p", [Reason1]),
                0
        end,

    TransitionCount2 =
        case dram_db:transition_retryable_to_available(PoolName) of
            {ok, RetryableQueues} ->
                notify_queues(RetryableQueues),
                length(RetryableQueues);
            {error, Reason2} ->
                ?LOG_ERROR("Error transitioning retryable jobs: ~p", [Reason2]),
                0
        end,

    % Emit telemetry and metrics
    TotalTransitions = TransitionCount1 + TransitionCount2,
    dram_telemetry:stager_run(TotalTransitions),
    dram_metrics:stager_run(TotalTransitions),

    State.

notify_queues(Queues) ->
    lists:foreach(fun(Queue) -> dram_queue:dispatch(Queue) end, Queues).

schedule_next_stage(State) ->
    case State#state.timer of
        undefined ->
            ok;
        OldTimer ->
            erlang:cancel_timer(OldTimer)
    end,
    NewTimer = erlang:send_after(State#state.interval, self(), stage),
    State#state{timer = NewTimer}.
