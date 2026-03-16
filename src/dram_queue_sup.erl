-module(dram_queue_sup).

-behaviour(supervisor).

-export([start_link/0, start_queue/1, start_queue/2, stop_queue/1, init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

%% Start a queue with default config
start_queue(QueueName) ->
    start_queue(QueueName, #{limit => 10}).

%% Start a queue with custom config
start_queue(QueueName, Config) ->
    ChildSpec = queue_child_spec(QueueName, Config),
    case supervisor:start_child(?MODULE, ChildSpec) of
        {ok, _Pid} ->
            ok;
        {error, {already_started, _Pid}} ->
            {error, already_started};
        {error, Reason} ->
            {error, Reason}
    end.

%% Stop a queue
stop_queue(QueueName) ->
    ChildId = queue_child_id(QueueName),
    case supervisor:terminate_child(?MODULE, ChildId) of
        ok ->
            supervisor:delete_child(?MODULE, ChildId);
        {error, Reason} ->
            {error, Reason}
    end.

init([]) ->
    SupFlags =
        #{
            strategy => one_for_one,
            intensity => 10,
            period => 10
        },

    % Start queues from configuration
    Queues = dram_config:get_queues(),
    Children = [queue_child_spec(QueueName, Config) || {QueueName, Config} <- Queues],

    {ok, {SupFlags, Children}}.

%% Private functions

queue_child_id(QueueName) when is_binary(QueueName) ->
    binary_to_atom(<<"dram_queue_", QueueName/binary>>, utf8);
queue_child_id(QueueName) when is_atom(QueueName) ->
    queue_child_id(atom_to_binary(QueueName, utf8));
queue_child_id(QueueName) when is_list(QueueName) ->
    queue_child_id(list_to_binary(QueueName)).

queue_child_spec(QueueName, Config) ->
    NameBin = ensure_binary(QueueName),
    #{
        id => queue_child_id(NameBin),
        start => {dram_queue, start_link, [NameBin, normalize_config(Config)]},
        restart => permanent,
        shutdown => 5000,
        type => worker,
        modules => [dram_queue]
    }.

ensure_binary(Name) when is_binary(Name) ->
    Name;
ensure_binary(Name) when is_atom(Name) ->
    atom_to_binary(Name, utf8);
ensure_binary(Name) when is_list(Name) ->
    list_to_binary(Name).

normalize_config(Limit) when is_integer(Limit) ->
    #{limit => Limit};
normalize_config(Config) when is_map(Config) ->
    Config.
