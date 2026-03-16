-module(dram_notifier).

-include_lib("kernel/include/logger.hrl").

-behaviour(gen_server).

-export([start_link/0, listen/1, unlisten/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-record(state, {notif_pid :: pid() | undefined, listeners = #{} :: #{binary() => reference()}}).

%% Public API

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Start listening to a queue channel
listen(QueueName) ->
    gen_server:call(?MODULE, {listen, QueueName}).

%% Stop listening to a queue channel
unlisten(QueueName) ->
    gen_server:call(?MODULE, {unlisten, QueueName}).

%% gen_server callbacks

init([]) ->
    % Start pgo_notifications for LISTEN/NOTIFY
    case start_notifications() of
        {ok, NotifPid} ->
            % Listen to configured queues
            Queues = dram_config:get_queues(),
            Listeners =
                lists:foldl(
                    fun({QueueName, _Config}, Acc) ->
                        try
                            case listen_to_queue(NotifPid, QueueName) of
                                {ok, Ref} ->
                                    QueueBin = ensure_binary(QueueName),
                                    maps:put(QueueBin, Ref, Acc);
                                {error, ListenReason} ->
                                    ?LOG_WARNING(
                                        "Failed to listen to queue ~p: ~p",
                                        [QueueName, ListenReason]
                                    ),
                                    Acc
                            end
                        catch
                            Error:ExceptionReason ->
                                ?LOG_ERROR(
                                    "Exception listening to queue ~p: ~p:~p",
                                    [QueueName, Error, ExceptionReason]
                                ),
                                Acc
                        end
                    end,
                    #{},
                    Queues
                ),

            {ok, #state{notif_pid = NotifPid, listeners = Listeners}};
        {error, Reason} ->
            ?LOG_ERROR("Failed to start notifications: ~p", [Reason]),
            {ok, #state{}}
    end.

handle_call({listen, QueueName}, _From, State) ->
    case State#state.notif_pid of
        undefined ->
            {reply, {error, notifier_not_started}, State};
        NotifPid ->
            QueueBin = ensure_binary(QueueName),
            case maps:get(QueueBin, State#state.listeners, undefined) of
                undefined ->
                    case listen_to_queue(NotifPid, QueueBin) of
                        {ok, Ref} ->
                            NewListeners = maps:put(QueueBin, Ref, State#state.listeners),
                            {reply, ok, State#state{listeners = NewListeners}};
                        {error, Reason} ->
                            {reply, {error, Reason}, State}
                    end;
                _Ref ->
                    {reply, {error, already_listening}, State}
            end
    end;
handle_call({unlisten, QueueName}, _From, State) ->
    case State#state.notif_pid of
        undefined ->
            {reply, {error, notifier_not_started}, State};
        NotifPid ->
            QueueBin = ensure_binary(QueueName),
            case maps:get(QueueBin, State#state.listeners, undefined) of
                undefined ->
                    {reply, {error, not_listening}, State};
                Ref ->
                    pgo_notifications:unlisten(NotifPid, Ref),
                    NewListeners = maps:remove(QueueBin, State#state.listeners),
                    {reply, ok, State#state{listeners = NewListeners}}
            end
    end;
handle_call(_Request, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info({notification, _Pid, _Ref, Channel, _Payload}, State) ->
    % Extract queue name from channel (format: "dram_queue_name")
    case Channel of
        <<"dram_", QueueName/binary>> ->
            % Notify the queue to dispatch jobs
            dram_queue:dispatch(QueueName);
        _ ->
            ok
    end,
    {noreply, State};
handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, State) ->
    % Stop listening to all channels
    case State#state.notif_pid of
        undefined ->
            ok;
        NotifPid ->
            maps:foreach(
                fun(_Queue, Ref) -> pgo_notifications:unlisten(NotifPid, Ref) end,
                State#state.listeners
            )
    end,
    ok.

%% Private functions

start_notifications() ->
    case dram_config:get_pool_config() of
        {ok, Config} ->
            NotifConfig =
                #{
                    host => maps:get(host, Config, "127.0.0.1"),
                    port => maps:get(port, Config, 5432),
                    database => maps:get(database, Config),
                    user => maps:get(user, Config),
                    password => maps:get(password, Config, "")
                },
            pgo_notifications:start_link(NotifConfig);
        {error, Reason} ->
            {error, Reason}
    end.

listen_to_queue(NotifPid, QueueName) ->
    try
        QueueBin = ensure_binary(QueueName),
        Channel = <<"dram_", QueueBin/binary>>,
        pgo_notifications:listen(NotifPid, Channel)
    catch
        _:_ ->
            % pgo_notifications:listen failed, return error tuple
            {error, listen_failed}
    end.

ensure_binary(Name) when is_binary(Name) ->
    Name;
ensure_binary(Name) when is_atom(Name) ->
    atom_to_binary(Name, utf8);
ensure_binary(Name) when is_list(Name) ->
    list_to_binary(Name).
