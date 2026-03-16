-module(dram_pruner).

-include_lib("kernel/include/logger.hrl").

-behaviour(gen_server).

-export([start_link/0, prune_now/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-record(state, {
    enabled :: boolean(),
    interval :: integer(),
    max_age :: integer(),
    timer :: reference() | undefined,
    pool_name :: atom()
}).

-define(BATCH_SIZE, 10000).

%% Public API

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Manually trigger pruning (useful for testing)
prune_now() ->
    gen_server:cast(?MODULE, prune).

%% gen_server callbacks

init([]) ->
    Config = dram_config:get_pruner_config(),
    Enabled = maps:get(enabled, Config, true),
    Interval = maps:get(interval, Config, 30000),
    MaxAge = maps:get(max_age, Config, 60),
    PoolName = dram_config:get_pool_name(),

    % Schedule first pruning if enabled
    case Enabled of
        true ->
            self() ! prune;
        false ->
            ok
    end,

    {ok, #state{
        enabled = Enabled,
        interval = Interval,
        max_age = MaxAge,
        pool_name = PoolName
    }}.

handle_call(_Request, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast(prune, State) ->
    NewState = perform_pruning(State),
    {noreply, NewState};
handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(prune, State) ->
    NewState = perform_pruning(State),
    schedule_next_prune(NewState),
    {noreply, NewState};
handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

%% Private functions

perform_pruning(#state{enabled = false} = State) ->
    State;
perform_pruning(State) ->
    MaxAge = State#state.max_age,
    PoolName = State#state.pool_name,

    DeletedCount =
        case dram_db:prune_jobs(MaxAge, ?BATCH_SIZE, PoolName) of
            {ok, Count} when Count > 0 ->
                ?LOG_INFO("Pruned ~p jobs", [Count]),
                Count;
            {ok, 0} ->
                0;
            {error, Reason} ->
                ?LOG_ERROR("Error pruning jobs: ~p", [Reason]),
                0
        end,

    % Emit telemetry and metrics
    dram_telemetry:pruner_run(DeletedCount),
    dram_metrics:pruner_run(DeletedCount),

    State.

schedule_next_prune(#state{enabled = false} = State) ->
    State;
schedule_next_prune(State) ->
    case State#state.timer of
        undefined ->
            ok;
        OldTimer ->
            erlang:cancel_timer(OldTimer)
    end,
    NewTimer = erlang:send_after(State#state.interval, self(), prune),
    State#state{timer = NewTimer}.
