-module(dram_rate_limit_tests).

-include_lib("eunit/include/eunit.hrl").

%% Rate limiting tests for dram
%% These tests verify the token bucket algorithm and rate limit configuration

-define(TEST_POOL, dram_test).

%%====================================================================
%% Configuration Parsing Tests
%%====================================================================

parse_rate_limit_config_no_limit_test() ->
    % No rate limit configured returns undefined
    {undefined, +0.0, 0} = dram_queue:parse_rate_limit_config(#{limit => 10}).

parse_rate_limit_config_valid_test() ->
    % Valid rate limit config returns parsed values
    Config = #{rate_limit => #{allowed => 100, per => 60}},
    {RateLimitConfig, InitialTokens, LastRefill} = dram_queue:parse_rate_limit_config(Config),
    ?assertEqual(#{allowed => 100, per => 60}, RateLimitConfig),
    ?assertEqual(100.0, InitialTokens),
    ?assert(is_integer(LastRefill)),
    ?assert(LastRefill > 0).

parse_rate_limit_config_invalid_negative_allowed_test() ->
    % Invalid rate limit with negative allowed (warning expected)
    % Suppress logger to avoid cluttering test output
    logger:set_primary_config(level, none),
    Config = #{rate_limit => #{allowed => -10, per => 60}},
    {RateLimitConfig, InitialTokens, _} = dram_queue:parse_rate_limit_config(Config),
    logger:set_primary_config(level, info),
    ?assertEqual(undefined, RateLimitConfig),
    ?assertEqual(+0.0, InitialTokens).

parse_rate_limit_config_invalid_negative_period_test() ->
    % Invalid rate limit with negative period (warning expected)
    logger:set_primary_config(level, none),
    Config = #{rate_limit => #{allowed => 100, per => -60}},
    {RateLimitConfig, InitialTokens, _} = dram_queue:parse_rate_limit_config(Config),
    logger:set_primary_config(level, info),
    ?assertEqual(undefined, RateLimitConfig),
    ?assertEqual(+0.0, InitialTokens).

parse_rate_limit_config_invalid_zero_allowed_test() ->
    % Invalid rate limit with zero allowed (warning expected)
    logger:set_primary_config(level, none),
    Config = #{rate_limit => #{allowed => 0, per => 60}},
    {RateLimitConfig, InitialTokens, _} = dram_queue:parse_rate_limit_config(Config),
    logger:set_primary_config(level, info),
    ?assertEqual(undefined, RateLimitConfig),
    ?assertEqual(+0.0, InitialTokens).

parse_rate_limit_config_missing_allowed_test() ->
    % Invalid rate limit with missing 'allowed' field (warning expected)
    logger:set_primary_config(level, none),
    Config = #{rate_limit => #{per => 60}},
    {RateLimitConfig, InitialTokens, _} = dram_queue:parse_rate_limit_config(Config),
    logger:set_primary_config(level, info),
    ?assertEqual(undefined, RateLimitConfig),
    ?assertEqual(+0.0, InitialTokens).

parse_rate_limit_config_invalid_type_test() ->
    % Invalid rate limit with non-map value (warning expected)
    logger:set_primary_config(level, none),
    Config = #{rate_limit => "invalid"},
    {RateLimitConfig, InitialTokens, _} = dram_queue:parse_rate_limit_config(Config),
    logger:set_primary_config(level, info),
    ?assertEqual(undefined, RateLimitConfig),
    ?assertEqual(+0.0, InitialTokens).

%%====================================================================
%% Integration Tests
%% These tests require a running PostgreSQL database and test the
%% rate limiting functionality end-to-end.
%%====================================================================

setup() ->
    % Start application with test config
    application:ensure_all_started(pgo),
    Config =
        #{
            pool_size => 2,
            host => "localhost",
            port => 5432,
            database => "dram_test",
            user => "postgres",
            password => "postgres"
        },
    case pgo:start_pool(?TEST_POOL, Config) of
        {ok, _} ->
            test_database_connection();
        {error, {already_started, _}} ->
            test_database_connection();
        {error, Reason} ->
            error({database_pool_failed, Reason})
    end.

test_database_connection() ->
    try
        case pgo:query(<<"SELECT 1">>, [], #{pool => ?TEST_POOL}) of
            #{num_rows := 1} ->
                ok;
            {error, Reason} ->
                error({database_connection_failed, Reason})
        end
    catch
        error:{pgsql_error, #{code := <<"3D000">>}} ->
            io:format("~n~n"),
            io:format("ERROR: Test database 'dram_test' does not exist!~n"),
            io:format("Please create it with: createdb dram_test~n~n"),
            error(database_does_not_exist);
        error:{pgsql_error, #{code := <<"28P01">>}} ->
            io:format("~n~n"),
            io:format("ERROR: Authentication failed for test database!~n"),
            error(authentication_failed);
        Type:Error ->
            io:format("~n~n"),
            io:format("ERROR: Failed to connect to test database: ~p:~p~n", [Type, Error]),
            error({database_connection_failed, {Type, Error}})
    end.

cleanup(_) ->
    % Drop test table
    SQL = <<"DROP TABLE IF EXISTS dram_jobs CASCADE">>,
    pgo:query(SQL, [], #{pool => ?TEST_POOL}),
    ok.

%%====================================================================
%% Queue Status Tests
%%====================================================================

queue_status_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) ->
        [
            ?_test(test_queue_status_without_rate_limit()),
            ?_test(test_queue_status_with_rate_limit())
        ]
    end}.

test_queue_status_without_rate_limit() ->
    % Start a queue without rate limiting
    QueueConfig = #{limit => 10},
    {ok, _Pid} = dram_queue:start_link(test_queue_no_limit, QueueConfig),

    % Get status
    Status = dram_queue:status(test_queue_no_limit),

    % Verify status does not include rate_limit field
    ?assertEqual(<<"test_queue_no_limit">>, maps:get(queue, Status)),
    ?assertEqual(10, maps:get(limit, Status)),
    ?assertEqual(false, maps:is_key(rate_limit, Status)),

    % Cleanup
    gen_server:stop(dram_queue_test_queue_no_limit).

test_queue_status_with_rate_limit() ->
    % Start a queue with rate limiting
    QueueConfig = #{
        limit => 10,
        rate_limit => #{allowed => 100, per => 60}
    },
    {ok, _Pid} = dram_queue:start_link(test_queue_with_limit, QueueConfig),

    % Get status
    Status = dram_queue:status(test_queue_with_limit),

    % Verify status includes rate_limit field
    ?assertEqual(<<"test_queue_with_limit">>, maps:get(queue, Status)),
    ?assertEqual(10, maps:get(limit, Status)),
    ?assert(maps:is_key(rate_limit, Status)),

    % Verify rate limit details
    RateLimitInfo = maps:get(rate_limit, Status),
    ?assertEqual(100, maps:get(allowed, RateLimitInfo)),
    ?assertEqual(60, maps:get(per, RateLimitInfo)),
    ?assertEqual(100, maps:get(current_tokens, RateLimitInfo)),  % Starts full

    % Cleanup
    gen_server:stop(dram_queue_test_queue_with_limit).

%%====================================================================
%% Note on Additional Integration Tests
%%====================================================================

%% Additional integration tests would require:
%% 1. Full Dram application setup with migrations
%% 2. Worker modules
%% 3. Job insertion and execution
%% 4. Timing verification to ensure rate limiting is enforced
%%
%% These tests are better suited for test/dram_integration_tests.erl
%% where the full application stack is already set up.
