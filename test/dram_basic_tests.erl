-module(dram_basic_tests).

-include_lib("eunit/include/eunit.hrl").

%% Basic tests for dram functionality
%% To run: rebar3 eunit

-define(TEST_POOL, dram_test).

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
            io:format("~n"),
            io:format("Please create it with: createdb dram_test~n"),
            io:format("~n~n"),
            error(database_does_not_exist);
        error:{pgsql_error, #{code := <<"28P01">>}} ->
            io:format("~n~n"),
            io:format("ERROR: Authentication failed for test database!~n"),
            io:format("~n"),
            io:format("Check your PostgreSQL credentials.~n"),
            io:format("~n~n"),
            error(authentication_failed);
        Type:Error ->
            io:format("~n~n"),
            io:format("ERROR: Failed to connect to test database: ~p:~p~n", [Type, Error]),
            io:format("~n"),
            io:format("Make sure PostgreSQL is running and the database exists.~n"),
            io:format("~n~n"),
            error({database_connection_failed, {Type, Error}})
    end.

cleanup(_) ->
    % Drop test table
    SQL = <<"DROP TABLE IF EXISTS dram_jobs CASCADE">>,
    pgo:query(SQL, [], #{pool => ?TEST_POOL}),
    ok.

job_creation_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) ->
        [?_test(test_new_job()), ?_test(test_job_with_options())]
    end}.

test_new_job() ->
    Job = dram_job:new(test_worker, #{key => <<"value">>}),
    ?assertEqual(<<"test_worker">>, maps:get(worker, Job)),
    ?assertEqual(#{key => <<"value">>}, maps:get(args, Job)),
    ?assertEqual(<<"default">>, maps:get(queue, Job)),
    ?assertEqual(0, maps:get(priority, Job)),
    ?assertEqual(20, maps:get(max_attempts, Job)).

test_job_with_options() ->
    Opts =
        #{
            queue => <<"custom">>,
            priority => 5,
            max_attempts => 10
        },
    Job = dram_job:new(custom_worker, #{data => 123}, Opts),
    ?assertEqual(<<"custom">>, maps:get(queue, Job)),
    ?assertEqual(5, maps:get(priority, Job)),
    ?assertEqual(10, maps:get(max_attempts, Job)).

backoff_calculation_test() ->
    % Test exponential backoff formula: attempt^4 + 15 + jitter
    Backoff1 = dram_job:get_backoff_seconds(1),
    % 1^4 + 15 + [1-10]
    ?assert(Backoff1 >= 16 andalso Backoff1 =< 26),

    Backoff2 = dram_job:get_backoff_seconds(2),
    % 2^4 + 15 + [1-10]
    ?assert(Backoff2 >= 31 andalso Backoff2 =< 41),

    Backoff3 = dram_job:get_backoff_seconds(3),
    % 3^4 + 15 + [1-10]
    ?assert(Backoff3 >= 96 andalso Backoff3 =< 106).
