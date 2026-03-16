-module(dram_e2e_tests).

-include_lib("eunit/include/eunit.hrl").

%% End-to-end tests that start the full dram application
%% To run: rebar3 eunit --module=dram_e2e_tests

-define(TEST_POOL, dram_test).

%% Simple test worker that implements dram_worker behavior
-behaviour(dram_worker).

-export([perform/1]).

perform(Job) ->
    #{args := Args} = Job,
    Action = maps:get(action, Args, success),

    % Store result in ETS (table created in test setup)
    ets:insert(e2e_test_results, {executed, maps:get(id, Job), Action, erlang:timestamp()}),

    case Action of
        success ->
            ok;
        error ->
            {error, <<"Test error">>};
        cancel ->
            {cancel, <<"Test cancel">>}
    end.

setup() ->
    % Set test configuration
    application:set_env(
        dram,
        pool,
        #{
            pool_name => ?TEST_POOL,
            pool_size => 2,
            host => "localhost",
            port => 5432,
            database => "dram_test",
            user => "postgres",
            password => "postgres"
        }
    ),

    application:set_env(
        dram,
        queues,
        [{default, #{limit => 5}}, {test_queue, #{limit => 2}}]
    ),

    application:set_env(
        dram,
        stager,
        % Fast staging for tests
        #{interval => 100}
    ),

    application:set_env(
        dram,
        pruner,
        % Disable pruner for tests
        #{enabled => false}
    ),

    % Create ETS table in test process (so it survives worker process exit)
    case ets:whereis(e2e_test_results) of
        undefined ->
            ets:new(e2e_test_results, [named_table, public, bag]);
        _Tid ->
            ets:delete_all_objects(e2e_test_results)
    end,

    % Start pgo first
    application:ensure_all_started(pgo),

    % Verify database connection
    test_database_connection(),

    % Clean database
    pgo:query(<<"DROP TABLE IF EXISTS dram_jobs CASCADE">>, [], #{pool => ?TEST_POOL}),

    % Run migrations
    dram_migrations:up(?TEST_POOL),

    ok.

test_database_connection() ->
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
            ok;
        {error, {already_started, _}} ->
            ok;
        {error, PoolReason} ->
            error({database_pool_failed, PoolReason})
    end,

    try
        case pgo:query(<<"SELECT 1">>, [], #{pool => ?TEST_POOL}) of
            #{num_rows := 1} ->
                ok;
            {error, QueryReason} ->
                error({database_connection_failed, QueryReason})
        end
    catch
        error:{pgsql_error, #{code := <<"3D000">>}} ->
            io:format("~n~nERROR: Test database 'dram_test' does not exist!~n"),
            io:format("Please create it with: createdb dram_test~n~n"),
            error(database_does_not_exist);
        Type:Error ->
            io:format("~n~nERROR: Failed to connect: ~p:~p~n~n", [Type, Error]),
            error({database_connection_failed, {Type, Error}})
    end.

cleanup(_) ->
    % Stop dram application
    application:stop(dram),

    % Clean database
    pgo:query(<<"DELETE FROM dram_jobs">>, [], #{pool => ?TEST_POOL}),

    % Clean ETS
    case ets:whereis(e2e_test_results) of
        undefined ->
            ok;
        _ ->
            ets:delete_all_objects(e2e_test_results)
    end,

    ok.

%% Test fixtures

basic_job_execution_test_() ->
    {setup, fun setup/0, fun cleanup/1, {timeout, 10, fun test_job_executes/0}}.

multiple_jobs_test_() ->
    {setup, fun setup/0, fun cleanup/1, {timeout, 10, fun test_multiple_jobs_execute/0}}.

scheduled_job_test_() ->
    {setup, fun setup/0, fun cleanup/1, {timeout, 15, fun test_scheduled_job_executes/0}}.

edge_cases_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) ->
        [
            {timeout, 10, ?_test(test_scheduled_in_past())},
            {timeout, 10, ?_test(test_pause_prevents_new_jobs())}
        ]
    end}.

%% Test implementations

test_job_executes() ->
    % Ensure the module atom exists
    _ = ?MODULE,

    % Start dram
    {ok, Apps} = application:ensure_all_started(dram),
    io:format("Started apps: ~p~n", [Apps]),

    % Give it time to start
    timer:sleep(200),

    % Insert a job
    Job = #{
        worker => atom_to_binary(?MODULE, utf8),
        args => #{action => success, test => <<"basic">>}
    },

    io:format("Inserting job: ~p~n", [Job]),
    {ok, JobId} = dram_db:insert_job(Job, ?TEST_POOL),
    io:format("Inserted job with ID: ~p~n", [JobId]),
    ?assert(is_integer(JobId)),

    % Check job is in database
    CheckResult =
        pgo:query(
            <<"SELECT * FROM dram_jobs WHERE id = $1">>,
            [JobId],
            #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
        ),
    io:format("Job in DB: ~p~n", [CheckResult]),

    % Check if queue is running
    QueueStatus =
        try dram_queue:status(<<"default">>) of
            Status ->
                Status
        catch
            _:Err ->
                {error, Err}
        end,
    io:format("Queue status: ~p~n", [QueueStatus]),

    % Check pool config
    PoolName = dram_config:get_pool_name(),
    io:format("Configured pool name: ~p~n", [PoolName]),

    % Manually dispatch queue (since LISTEN/NOTIFY might not work in tests)
    io:format("Dispatching queue default~n"),
    dram_queue:dispatch(<<"default">>),

    % Wait for job to execute
    timer:sleep(1500),

    % Check final job state in database
    FinalResult =
        pgo:query(
            <<"SELECT state, errors FROM dram_jobs WHERE id = $1">>,
            [JobId],
            #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
        ),
    io:format("Final job state: ~p~n", [FinalResult]),

    % Check if job executed
    case ets:whereis(e2e_test_results) of
        undefined ->
            io:format("ERROR: ETS table e2e_test_results doesn't exist!~n"),
            % ETS table should exist
            ?assert(false);
        _ ->
            Results = ets:lookup(e2e_test_results, executed),
            ?assert(length(Results) > 0),

            % Verify our job executed
            Executed = lists:any(fun({executed, Id, _Action, _Time}) -> Id =:= JobId end, Results),
            ?assert(Executed)
    end,

    % Verify job is completed in database
    DbResult =
        pgo:query(
            <<"SELECT state FROM dram_jobs WHERE id = $1">>,
            [JobId],
            #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
        ),

    #{rows := [DbJob]} = DbResult,
    ?assertEqual(<<"completed">>, maps:get(<<"state">>, DbJob)).

test_multiple_jobs_execute() ->
    % Ensure the module atom exists
    _ = ?MODULE,

    % Start dram
    {ok, _} = application:ensure_all_started(dram),
    timer:sleep(200),

    % Insert multiple jobs
    JobIds =
        lists:map(
            fun(N) ->
                Job = #{
                    worker => atom_to_binary(?MODULE, utf8),
                    args => #{action => success, num => N}
                },
                {ok, JobId} = dram_db:insert_job(Job, ?TEST_POOL),
                JobId
            end,
            lists:seq(1, 5)
        ),

    io:format("Inserted jobs: ~p~n", [JobIds]),

    % Dispatch queue
    dram_queue:dispatch(<<"default">>),

    % Wait for all jobs to execute
    timer:sleep(1500),

    % Verify all jobs executed
    Results =
        case ets:whereis(e2e_test_results) of
            undefined ->
                [];
            _ ->
                ets:tab2list(e2e_test_results)
        end,

    ExecutedIds = [Id || {executed, Id, _Action, _Time} <- Results],
    ?assertEqual(5, length(ExecutedIds)),

    % Verify all our jobs are in the executed list
    lists:foreach(fun(JobId) -> ?assert(lists:member(JobId, ExecutedIds)) end, JobIds),

    % Verify all jobs are completed in database
    DbResult =
        pgo:query(
            <<"SELECT COUNT(*) as count FROM dram_jobs WHERE state = 'completed'">>,
            [],
            #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
        ),

    #{rows := [#{<<"count">> := Count}]} = DbResult,
    ?assertEqual(5, Count).

test_scheduled_job_executes() ->
    % Ensure the module atom exists
    _ = ?MODULE,

    % Start dram (stager will transition scheduled jobs)
    {ok, _} = application:ensure_all_started(dram),
    timer:sleep(200),

    % Insert a job scheduled for 2 seconds from now
    Now = calendar:universal_time(),
    FutureSeconds = calendar:datetime_to_gregorian_seconds(Now) + 2,
    FutureTime = calendar:gregorian_seconds_to_datetime(FutureSeconds),

    Job = #{
        worker => atom_to_binary(?MODULE, utf8),
        args => #{action => success, test => <<"scheduled">>},
        state => <<"scheduled">>,
        scheduled_at => FutureTime
    },

    {ok, JobId} = dram_db:insert_job(Job, ?TEST_POOL),
    io:format("Inserted scheduled job: ~p~n", [JobId]),

    % Job should not execute immediately
    timer:sleep(500),
    Results1 =
        case ets:whereis(e2e_test_results) of
            undefined ->
                [];
            _ ->
                ets:lookup(e2e_test_results, executed)
        end,
    Executed1 = lists:any(fun({executed, Id, _Action, _Time}) -> Id =:= JobId end, Results1),
    ?assertNot(Executed1),

    % Wait for scheduled time + stager interval + execution time
    timer:sleep(2500),

    % Manually dispatch to ensure it runs
    dram_queue:dispatch(<<"default">>),
    timer:sleep(500),

    % Now job should have executed
    Results2 =
        case ets:whereis(e2e_test_results) of
            undefined ->
                [];
            _ ->
                ets:lookup(e2e_test_results, executed)
        end,
    Executed2 = lists:any(fun({executed, Id, _Action, _Time}) -> Id =:= JobId end, Results2),
    ?assert(Executed2).

test_scheduled_in_past() ->
    % Ensure the module atom exists
    _ = ?MODULE,

    % Start dram
    {ok, _} = application:ensure_all_started(dram),
    timer:sleep(200),

    % Insert a job scheduled in the past (should execute immediately)
    Now = calendar:universal_time(),
    PastSeconds = calendar:datetime_to_gregorian_seconds(Now) - 10,
    PastTime = calendar:gregorian_seconds_to_datetime(PastSeconds),

    Job = #{
        worker => atom_to_binary(?MODULE, utf8),
        args => #{action => success, test => <<"past">>},
        state => <<"scheduled">>,
        scheduled_at => PastTime
    },

    {ok, JobId} = dram_db:insert_job(Job, ?TEST_POOL),
    io:format("Inserted job scheduled in past: ~p~n", [JobId]),

    % Trigger stager to transition the job
    timer:sleep(300),

    % Manually dispatch queue
    dram_queue:dispatch(<<"default">>),

    % Wait for execution
    timer:sleep(1000),

    % Verify job executed
    Results =
        case ets:whereis(e2e_test_results) of
            undefined ->
                [];
            _ ->
                ets:lookup(e2e_test_results, executed)
        end,
    Executed = lists:any(fun({executed, Id, _Action, _Time}) -> Id =:= JobId end, Results),
    ?assert(Executed),

    % Verify job is completed in database
    DbResult =
        pgo:query(
            <<"SELECT state FROM dram_jobs WHERE id = $1">>,
            [JobId],
            #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
        ),
    #{rows := [DbJob]} = DbResult,
    ?assertEqual(<<"completed">>, maps:get(<<"state">>, DbJob)).

test_pause_prevents_new_jobs() ->
    % Ensure the module atom exists
    _ = ?MODULE,

    % Start dram
    {ok, _} = application:ensure_all_started(dram),
    timer:sleep(200),

    % Pause the default queue
    ok = dram_queue:pause(<<"default">>),
    io:format("Paused default queue~n"),

    % Insert a job
    Job = #{
        worker => atom_to_binary(?MODULE, utf8),
        args => #{action => success, test => <<"paused">>}
    },
    {ok, JobId} = dram_db:insert_job(Job, ?TEST_POOL),
    io:format("Inserted job while queue paused: ~p~n", [JobId]),

    % Try to dispatch (should be ignored due to pause)
    dram_queue:dispatch(<<"default">>),

    % Wait to ensure job doesn't execute
    timer:sleep(1000),

    % Verify job did NOT execute
    Results1 =
        case ets:whereis(e2e_test_results) of
            undefined ->
                [];
            _ ->
                ets:lookup(e2e_test_results, executed)
        end,
    Executed1 = lists:any(fun({executed, Id, _Action, _Time}) -> Id =:= JobId end, Results1),
    ?assertNot(Executed1),

    % Resume the queue
    ok = dram_queue:resume(<<"default">>),
    io:format("Resumed default queue~n"),

    % Dispatch again
    dram_queue:dispatch(<<"default">>),

    % Wait for execution
    timer:sleep(1000),

    % Now verify job DID execute
    Results2 =
        case ets:whereis(e2e_test_results) of
            undefined ->
                [];
            _ ->
                ets:lookup(e2e_test_results, executed)
        end,
    Executed2 = lists:any(fun({executed, Id, _Action, _Time}) -> Id =:= JobId end, Results2),
    ?assert(Executed2),

    % Verify job is completed in database
    DbResult =
        pgo:query(
            <<"SELECT state FROM dram_jobs WHERE id = $1">>,
            [JobId],
            #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
        ),
    #{rows := [DbJob]} = DbResult,
    ?assertEqual(<<"completed">>, maps:get(<<"state">>, DbJob)).
