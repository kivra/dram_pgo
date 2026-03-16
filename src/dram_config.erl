-module(dram_config).

-export([
    get_queues/0,
    get_stager_config/0,
    get_pruner_config/0,
    get_pool_name/0,
    get_pool_config/0,
    get_dlq_config/0
]).

%% Get pool configuration (for starting pgo pool)
get_pool_config() ->
    case application:get_env(dram, pool) of
        {ok, Config} when is_map(Config) ->
            {ok, Config};
        undefined ->
            {error, no_pool_configured}
    end.

%% Get pgo pool name
get_pool_name() ->
    case get_pool_config() of
        {ok, Config} ->
            maps:get(pool_name, Config, dram);
        {error, _} ->
            dram
    end.

%% Get queue configurations
%% Returns: [{QueueName, QueueConfig}, ...]
get_queues() ->
    case application:get_env(dram, queues) of
        {ok, Queues} when is_list(Queues) ->
            Queues;
        undefined ->
            [{default, #{limit => 10}}]
    end.

%% Get stager configuration
get_stager_config() ->
    case application:get_env(dram, stager) of
        {ok, Config} when is_map(Config) ->
            Config;
        undefined ->
            #{interval => 1000}
    end.

%% Get pruner configuration
get_pruner_config() ->
    case application:get_env(dram, pruner) of
        {ok, Config} when is_map(Config) ->
            Config;
        undefined ->
            #{
                enabled => true,
                interval => 30000,
                max_age => 60
            }
    end.

%% Get DLQ (Dead Letter Queue) configuration
get_dlq_config() ->
    case application:get_env(dram, dlq) of
        {ok, Config} when is_map(Config) ->
            Config;
        undefined ->
            #{enabled => false}
    end.
