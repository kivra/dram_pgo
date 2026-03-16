-module(dram_app).

-behaviour(application).

-include_lib("kernel/include/logger.hrl").

-export([start/2, stop/1]).

start(_StartType, _StartArgs) ->
    % Start pgo pool from dram configuration
    case start_pgo_pool() of
        ok ->
            % Check if migrations have been run before starting
            case check_migrations() of
                ok ->
                    % Setup Prometheus metrics
                    dram_metrics:setup(),
                    dram_sup:start_link();
                {error, not_migrated} ->
                    dram:run_migrations(),
                    % Setup Prometheus metrics
                    dram_metrics:setup(),
                    dram_sup:start_link();
                {error, Reason} ->
                    ?LOG_ERROR(
                        "Failed to connect to database: ~p. Check pool configuration in config/sys.config",
                        [Reason]
                    ),
                    {error, {database_error, Reason}}
            end;
        {error, Reason} ->
            format_startup_error(Reason)
    end.

stop(_State) ->
    ok.

%% Start the pgo pool from dram configuration
start_pgo_pool() ->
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
                test_connection(PoolName)
            catch
                error:{badmatch, {error, {already_started, _}}} ->
                    % Pool already started, that's fine
                    test_connection(PoolName);
                error:{badmatch, {error, Reason}} ->
                    {error, Reason}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

%% Test database connection to provide helpful error messages
test_connection(PoolName) ->
    try
        case pgo:query(<<"SELECT 1">>, [], #{pool => PoolName}) of
            #{num_rows := 1} ->
                ok;
            {error, Reason} ->
                format_connection_error(Reason)
        end
    catch
        error:{timeout, _} ->
            {error,
                {connection_timeout,
                    "Database connection timed out. Check if PostgreSQL is running."}};
        error:{pgsql_error, #{code := <<"3D000">>}} ->
            {error, {database_does_not_exist, "Database does not exist. Please create it first."}};
        error:{pgsql_error, #{code := <<"28P01">>}} ->
            {error, {authentication_failed, "Authentication failed. Check username and password."}};
        error:{pgsql_error, Error} ->
            Code = maps:get(code, Error, unknown),
            Message = maps:get(message, Error, "Unknown error"),
            {error, {database_error, io_lib:format("Database error ~p: ~s", [Code, Message])}};
        Type:Error ->
            {error, {connection_failed, io_lib:format("Failed to connect: ~p:~p", [Type, Error])}}
    end.

format_connection_error({pgsql_error, #{code := <<"3D000">>}}) ->
    {error, {database_does_not_exist, "Database does not exist. Please create it first."}};
format_connection_error({pgsql_error, #{code := <<"28P01">>}}) ->
    {error, {authentication_failed, "Authentication failed. Check username and password."}};
format_connection_error({pgsql_error, Error}) ->
    Code = maps:get(code, Error, unknown),
    Message = maps:get(message, Error, "Unknown error"),
    {error, {database_error, io_lib:format("Database error ~p: ~s", [Code, Message])}};
format_connection_error(Reason) ->
    {error, Reason}.

%% Format startup errors with helpful messages
format_startup_error({database_does_not_exist, Message}) ->
    DbName =
        case dram_config:get_pool_config() of
            {ok, Config} ->
                maps:get(database, Config, "dram_dev");
            _ ->
                "dram_dev"
        end,
    ?LOG_ERROR("Database does not exist: ~s. Create it with: createdb ~s", [Message, DbName]),
    {error, database_does_not_exist};
format_startup_error({authentication_failed, Message}) ->
    ?LOG_ERROR(
        "Database authentication failed: ~s. Check credentials in config/sys.config",
        [Message]
    ),
    {error, authentication_failed};
format_startup_error({connection_timeout, Message}) ->
    ?LOG_ERROR(
        "Database connection timeout: ~s. Check if PostgreSQL is running (pg_isready)",
        [Message]
    ),
    {error, connection_timeout};
format_startup_error({connection_failed, Message}) ->
    ?LOG_ERROR(
        "Database connection failed: ~s. Check pool configuration in config/sys.config",
        [Message]
    ),
    {error, connection_failed};
format_startup_error(Reason) ->
    ?LOG_ERROR(
        "Failed to start database pool: ~p. Check pool configuration in config/sys.config",
        [Reason]
    ),
    {error, {pool_start_failed, Reason}}.

%% Check if the dram_jobs table exists
check_migrations() ->
    PoolName = dram_config:get_pool_name(),
    SQL =
        <<
            "SELECT EXISTS (\n"
            "               SELECT FROM information_schema.tables\n"
            "               WHERE table_schema = 'public'\n"
            "               AND table_name = 'dram_jobs'\n"
            "             )"
        >>,

    try
        case pgo:query(SQL, [], #{pool => PoolName, decode_opts => [return_rows_as_maps]}) of
            #{rows := [#{<<"exists">> := true}]} ->
                ok;
            #{rows := [#{<<"exists">> := false}]} ->
                {error, not_migrated};
            {error, Reason} ->
                {error, Reason}
        end
    catch
        _:Error ->
            {error, Error}
    end.
