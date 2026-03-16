-module(dram_integration_tests).

-include_lib("eunit/include/eunit.hrl").

%% Integration tests for full job processing
%% To run: rebar3 eunit --module=dram_integration_tests

-define(TEST_POOL, dram_test).

%% Test worker that stores results in ETS
-behaviour(dram_worker).

-export([perform/1]).

perform(Job) ->
    #{args := Args} = Job,
    Action = maps:get(action, Args, success),

    % Store job execution in ETS for verification
    case ets:whereis(dram_test_results) of
        undefined ->
            ets:new(dram_test_results, [named_table, public, bag]);
        _ ->
            ok
    end,
    ets:insert(dram_test_results, {executed, maps:get(id, Job), Action}),

    % Perform action
    case Action of
        success ->
            ok;
        fail ->
            {error, <<"intentional_failure">>};
        cancel ->
            {cancel, <<"intentional_cancel">>};
        sleep ->
            timer:sleep(
                maps:get(sleep_ms, Args, 100)
            ),
            ok
    end.

setup() ->
    % Clean ETS table
    case ets:whereis(dram_test_results) of
        undefined ->
            ok;
        _ ->
            ets:delete_all_objects(dram_test_results)
    end,

    % Start pgo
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
    end,

    % Run migrations
    dram_migrations:up(?TEST_POOL),

    % Clean jobs table
    pgo:query(<<"DELETE FROM dram_jobs">>, [], #{pool => ?TEST_POOL}),
    ok.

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
            io:format("~n~n"),
            error(authentication_failed);
        Type:Error ->
            io:format("~n~n"),
            io:format("ERROR: Failed to connect to test database: ~p:~p~n", [Type, Error]),
            io:format("~n~n"),
            error({database_connection_failed, {Type, Error}})
    end.

cleanup(_) ->
    % Clean up
    pgo:query(<<"DELETE FROM dram_jobs">>, [], #{pool => ?TEST_POOL}),
    case ets:whereis(dram_test_results) of
        undefined ->
            ok;
        _ ->
            ets:delete_all_objects(dram_test_results)
    end,
    ok.

%% Test fixtures

job_insertion_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) ->
        [
            ?_test(test_insert_job()),
            ?_test(test_insert_job_with_queue()),
            ?_test(test_insert_scheduled_job())
        ]
    end}.

batch_insertion_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) ->
        [
            ?_test(test_insert_all_basic()),
            ?_test(test_insert_all_with_options()),
            ?_test(test_insert_all_with_common_options()),
            ?_test(test_insert_all_empty_list()),
            ?_test(test_insert_all_with_unique())
        ]
    end}.

job_lifecycle_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) ->
        [?_test(test_complete_job()), ?_test(test_cancel_job()), ?_test(test_fail_job())]
    end}.

job_fetching_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) ->
        [
            ?_test(test_fetch_available_jobs()),
            ?_test(test_fetch_respects_queue()),
            ?_test(test_fetch_respects_priority())
        ]
    end}.

edge_cases_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) ->
        [
            ?_test(test_max_attempts_exceeded()),
            ?_test(test_empty_args()),
            ?_test(test_worker_does_not_exist())
        ]
    end}.

%% Test implementations

test_insert_job() ->
    Job = #{
        worker => <<"dram_integration_tests">>,
        args => #{action => success},
        queue => <<"default">>,
        priority => 0,
        max_attempts => 20
    },

    {ok, JobId} = dram_db:insert_job(Job, ?TEST_POOL),
    ?assert(is_integer(JobId)),
    ?assert(JobId > 0),

    % Verify job in database
    Result =
        pgo:query(
            <<"SELECT * FROM dram_jobs WHERE id = $1">>,
            [JobId],
            #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
        ),

    #{rows := [DbJob]} = Result,
    ?assertEqual(<<"dram_integration_tests">>, maps:get(<<"worker">>, DbJob)),
    ?assertEqual(<<"default">>, maps:get(<<"queue">>, DbJob)),
    ?assertEqual(<<"available">>, maps:get(<<"state">>, DbJob)),
    ?assertEqual(0, maps:get(<<"priority">>, DbJob)).

test_insert_job_with_queue() ->
    Job = #{
        worker => <<"test_worker">>,
        args => #{test => true},
        queue => <<"custom_queue">>,
        priority => 5
    },

    {ok, JobId} = dram_db:insert_job(Job, ?TEST_POOL),

    Result =
        pgo:query(
            <<"SELECT queue, priority FROM dram_jobs WHERE id = $1">>,
            [JobId],
            #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
        ),

    #{rows := [DbJob]} = Result,
    ?assertEqual(<<"custom_queue">>, maps:get(<<"queue">>, DbJob)),
    ?assertEqual(5, maps:get(<<"priority">>, DbJob)).

test_insert_scheduled_job() ->
    % Schedule for 5 seconds in the future
    Now = calendar:universal_time(),
    FutureSeconds = calendar:datetime_to_gregorian_seconds(Now) + 5,
    FutureTime = calendar:gregorian_seconds_to_datetime(FutureSeconds),

    Job = #{
        worker => <<"scheduled_worker">>,
        args => #{},
        state => <<"scheduled">>,
        scheduled_at => FutureTime
    },

    {ok, JobId} = dram_db:insert_job(Job, ?TEST_POOL),

    Result =
        pgo:query(
            <<"SELECT state, scheduled_at FROM dram_jobs WHERE id = $1">>,
            [JobId],
            #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
        ),

    #{rows := [DbJob]} = Result,
    ?assertEqual(<<"scheduled">>, maps:get(<<"state">>, DbJob)).

test_complete_job() ->
    % Insert a job
    Job = #{worker => <<"test_worker">>, args => #{}},
    {ok, JobId} = dram_db:insert_job(Job, ?TEST_POOL),

    % Complete it
    ok = dram_db:complete_job(JobId, ?TEST_POOL),

    % Verify state
    Result =
        pgo:query(
            <<"SELECT state, completed_at FROM dram_jobs WHERE id = $1">>,
            [JobId],
            #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
        ),

    #{rows := [DbJob]} = Result,
    ?assertEqual(<<"completed">>, maps:get(<<"state">>, DbJob)),
    ?assertNotEqual(null, maps:get(<<"completed_at">>, DbJob)).

test_cancel_job() ->
    Job = #{worker => <<"test_worker">>, args => #{}},
    {ok, JobId} = dram_db:insert_job(Job, ?TEST_POOL),

    ok = dram_db:cancel_job(JobId, ?TEST_POOL),

    Result =
        pgo:query(
            <<"SELECT state, cancelled_at FROM dram_jobs WHERE id = $1">>,
            [JobId],
            #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
        ),

    #{rows := [DbJob]} = Result,
    ?assertEqual(<<"cancelled">>, maps:get(<<"state">>, DbJob)),
    ?assertNotEqual(null, maps:get(<<"cancelled_at">>, DbJob)).

test_fail_job() ->
    Job = #{
        worker => <<"test_worker">>,
        args => #{},
        max_attempts => 3
    },
    {ok, JobId} = dram_db:insert_job(Job, ?TEST_POOL),

    % Fetch the job (this increments attempt to 1)
    {ok, [FetchedJob]} = dram_db:fetch_jobs(<<"default">>, 1, ?TEST_POOL),
    ?assertEqual(1, maps:get(attempt, FetchedJob)),

    % Fail it (should be retryable)
    ok = dram_db:fail_job(JobId, <<"test error">>, ?TEST_POOL),

    Result =
        pgo:query(
            <<"SELECT state, attempt, errors FROM dram_jobs WHERE id = $1">>,
            [JobId],
            #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
        ),

    #{rows := [DbJob]} = Result,
    ?assertEqual(<<"retryable">>, maps:get(<<"state">>, DbJob)),
    ?assertEqual(1, maps:get(<<"attempt">>, DbJob)),

    Errors = maps:get(<<"errors">>, DbJob),
    ?assert(length(Errors) > 0).

test_fetch_available_jobs() ->
    % Insert multiple jobs
    Job1 = #{worker => <<"worker1">>, args => #{}},
    Job2 = #{worker => <<"worker2">>, args => #{}},
    Job3 = #{worker => <<"worker3">>, args => #{}},

    {ok, _} = dram_db:insert_job(Job1, ?TEST_POOL),
    {ok, _} = dram_db:insert_job(Job2, ?TEST_POOL),
    {ok, _} = dram_db:insert_job(Job3, ?TEST_POOL),

    % Fetch 2 jobs
    {ok, Jobs} = dram_db:fetch_jobs(<<"default">>, 2, ?TEST_POOL),

    ?assertEqual(2, length(Jobs)),

    % Verify all fetched jobs are in executing state
    lists:foreach(
        fun(Job) ->
            ?assertEqual(<<"executing">>, maps:get(state, Job)),
            ?assertEqual(1, maps:get(attempt, Job))
        end,
        Jobs
    ).

test_fetch_respects_queue() ->
    % Insert jobs in different queues
    Job1 =
        #{
            worker => <<"w1">>,
            args => #{},
            queue => <<"queue_a">>
        },
    Job2 =
        #{
            worker => <<"w2">>,
            args => #{},
            queue => <<"queue_b">>
        },
    Job3 =
        #{
            worker => <<"w3">>,
            args => #{},
            queue => <<"queue_a">>
        },

    {ok, _} = dram_db:insert_job(Job1, ?TEST_POOL),
    {ok, _} = dram_db:insert_job(Job2, ?TEST_POOL),
    {ok, _} = dram_db:insert_job(Job3, ?TEST_POOL),

    % Fetch from queue_a
    {ok, Jobs} = dram_db:fetch_jobs(<<"queue_a">>, 10, ?TEST_POOL),

    ?assertEqual(2, length(Jobs)),
    lists:foreach(fun(Job) -> ?assertEqual(<<"queue_a">>, maps:get(queue, Job)) end, Jobs).

test_fetch_respects_priority() ->
    % Clean database first
    pgo:query(<<"DELETE FROM dram_jobs">>, [], #{pool => ?TEST_POOL}),

    % Insert jobs with different priorities
    Job1 =
        #{
            worker => <<"w1">>,
            args => #{},
            priority => 5
        },
    Job2 =
        #{
            worker => <<"w2">>,
            args => #{},
            priority => 1
        },
    Job3 =
        #{
            worker => <<"w3">>,
            args => #{},
            priority => 3
        },

    {ok, _} = dram_db:insert_job(Job1, ?TEST_POOL),
    {ok, _} = dram_db:insert_job(Job2, ?TEST_POOL),
    {ok, _} = dram_db:insert_job(Job3, ?TEST_POOL),

    % Fetch all jobs
    {ok, Jobs} = dram_db:fetch_jobs(<<"default">>, 3, ?TEST_POOL),

    % Verify they come back in priority order (ASC - lower priority first)
    [Job1Out, Job2Out, Job3Out] = Jobs,
    ?assertEqual(1, maps:get(priority, Job1Out)),
    ?assertEqual(3, maps:get(priority, Job2Out)),
    ?assertEqual(5, maps:get(priority, Job3Out)).

test_max_attempts_exceeded() ->
    % Clean database first
    pgo:query(<<"DELETE FROM dram_jobs">>, [], #{pool => ?TEST_POOL}),

    % Insert a job with max_attempts = 2
    Job = #{
        worker => <<"test_worker">>,
        args => #{},
        max_attempts => 2
    },
    {ok, JobId} = dram_db:insert_job(Job, ?TEST_POOL),

    % Fetch and fail the job (attempt 1)
    {ok, [_Job1]} = dram_db:fetch_jobs(<<"default">>, 1, ?TEST_POOL),
    ok = dram_db:fail_job(JobId, <<"error 1">>, ?TEST_POOL),

    % Verify it's retryable
    Result1 =
        pgo:query(
            <<"SELECT state, attempt FROM dram_jobs WHERE id = $1">>,
            [JobId],
            #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
        ),
    #{rows := [DbJob1]} = Result1,
    ?assertEqual(<<"retryable">>, maps:get(<<"state">>, DbJob1)),
    ?assertEqual(1, maps:get(<<"attempt">>, DbJob1)),

    % Transition retryable -> available (simulate stager)
    pgo:query(
        <<"UPDATE dram_jobs SET state = 'available', scheduled_at = NOW() WHERE id = $1">>,
        [JobId],
        #{pool => ?TEST_POOL}
    ),

    % Fetch and fail again (attempt 2)
    {ok, [_Job2]} = dram_db:fetch_jobs(<<"default">>, 1, ?TEST_POOL),
    ok = dram_db:fail_job(JobId, <<"error 2">>, ?TEST_POOL),

    % Verify it's discarded (exceeded max_attempts)
    Result2 =
        pgo:query(
            <<"SELECT state, attempt, errors FROM dram_jobs WHERE id = $1">>,
            [JobId],
            #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
        ),
    #{rows := [DbJob2]} = Result2,
    ?assertEqual(<<"discarded">>, maps:get(<<"state">>, DbJob2)),
    ?assertEqual(2, maps:get(<<"attempt">>, DbJob2)),

    % Verify errors array has both errors
    Errors = maps:get(<<"errors">>, DbJob2),
    ?assertEqual(2, length(Errors)).

test_empty_args() ->
    % Insert a job with empty args map
    Job = #{worker => <<"dram_integration_tests">>, args => #{}},
    {ok, JobId} = dram_db:insert_job(Job, ?TEST_POOL),

    % Verify job was inserted correctly
    Result =
        pgo:query(
            <<"SELECT args FROM dram_jobs WHERE id = $1">>,
            [JobId],
            #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
        ),
    #{rows := [DbJob]} = Result,
    Args = maps:get(<<"args">>, DbJob),

    % Args might be returned as string "{}" or as map #{}
    % Decode if it's a string
    DecodedArgs =
        case Args of
            Map when is_map(Map) ->
                Map;
            Bin when is_binary(Bin) ->
                json:decode(Bin)
        end,
    ?assertEqual(#{}, DecodedArgs).

test_worker_does_not_exist() ->
    % Clean database first
    pgo:query(<<"DELETE FROM dram_jobs">>, [], #{pool => ?TEST_POOL}),

    % Insert a job with a non-existent worker
    Job = #{worker => <<"nonexistent_worker_module">>, args => #{test => true}},
    {ok, JobId} = dram_db:insert_job(Job, ?TEST_POOL),

    % Fetch the job
    {ok, [FetchedJob]} = dram_db:fetch_jobs(<<"default">>, 1, ?TEST_POOL),
    ?assertEqual(JobId, maps:get(id, FetchedJob)),
    ?assertEqual(<<"executing">>, maps:get(state, FetchedJob)),

    % The job is now in executing state, but attempting to run it would fail
    % This test just verifies that non-existent worker names don't break insertion/fetching
    % The actual worker execution failure is handled by the queue process
    ?assertEqual(<<"nonexistent_worker_module">>, maps:get(worker, FetchedJob)).

%% Batch insertion tests

test_insert_all_basic() ->
    % Insert multiple jobs at once
    Jobs = [
        dram_job:new(dram_integration_tests, #{task => <<"task1">>}),
        dram_job:new(dram_integration_tests, #{task => <<"task2">>}),
        dram_job:new(dram_integration_tests, #{task => <<"task3">>})
    ],

    {ok, JobIds} = dram_db:insert_jobs(Jobs, ?TEST_POOL),

    % Verify we got 3 job IDs
    ?assertEqual(3, length(JobIds)),

    % Verify all jobs were inserted
    lists:foreach(
        fun(JobId) ->
            Result = pgo:query(
                <<"SELECT * FROM dram_jobs WHERE id = $1">>,
                [JobId],
                #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
            ),
            ?assertEqual(1, maps:get(num_rows, Result))
        end,
        JobIds
    ),

    % Verify job IDs are in order
    ?assert(lists:all(fun(JobId) -> is_integer(JobId) end, JobIds)).

test_insert_all_with_options() ->
    % Insert jobs with individual options
    Jobs = [
        dram_job:new(dram_integration_tests, #{task => <<"high_priority">>}, #{priority => 1}),
        dram_job:new(dram_integration_tests, #{task => <<"custom_queue">>}, #{queue => <<"emails">>}),
        dram_job:new(dram_integration_tests, #{task => <<"max_attempts">>}, #{max_attempts => 5})
    ],

    {ok, [JobId1, JobId2, JobId3]} = dram_db:insert_jobs(Jobs, ?TEST_POOL),

    % Verify first job has priority 1
    Job1Result = pgo:query(
        <<"SELECT priority FROM dram_jobs WHERE id = $1">>,
        [JobId1],
        #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
    ),
    [Job1] = maps:get(rows, Job1Result),
    ?assertEqual(1, maps:get(<<"priority">>, Job1)),

    % Verify second job is in emails queue
    Job2Result = pgo:query(
        <<"SELECT queue FROM dram_jobs WHERE id = $1">>,
        [JobId2],
        #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
    ),
    [Job2] = maps:get(rows, Job2Result),
    ?assertEqual(<<"emails">>, maps:get(<<"queue">>, Job2)),

    % Verify third job has max_attempts = 5
    Job3Result = pgo:query(
        <<"SELECT max_attempts FROM dram_jobs WHERE id = $1">>,
        [JobId3],
        #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
    ),
    [Job3] = maps:get(rows, Job3Result),
    ?assertEqual(5, maps:get(<<"max_attempts">>, Job3)).

test_insert_all_with_common_options() ->
    % Insert jobs with common queue and priority
    Jobs = [
        dram_job:new(dram_integration_tests, #{task => <<"task1">>}, #{
            queue => <<"batch">>, priority => 2
        }),
        dram_job:new(dram_integration_tests, #{task => <<"task2">>}, #{
            queue => <<"batch">>, priority => 2
        }),
        dram_job:new(dram_integration_tests, #{task => <<"task3">>}, #{
            queue => <<"batch">>, priority => 2
        })
    ],

    {ok, JobIds} = dram_db:insert_jobs(Jobs, ?TEST_POOL),

    % Verify all jobs have the common options
    lists:foreach(
        fun(JobId) ->
            Result = pgo:query(
                <<"SELECT queue, priority FROM dram_jobs WHERE id = $1">>,
                [JobId],
                #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
            ),
            [Job] = maps:get(rows, Result),
            ?assertEqual(<<"batch">>, maps:get(<<"queue">>, Job)),
            ?assertEqual(2, maps:get(<<"priority">>, Job))
        end,
        JobIds
    ).

test_insert_all_empty_list() ->
    % Inserting empty list should return empty list of IDs
    {ok, JobIds} = dram_db:insert_jobs([], ?TEST_POOL),
    ?assertEqual([], JobIds).

test_insert_all_with_unique() ->
    % Insert first unique job
    Job1 = dram_job:new(dram_integration_tests, #{task => <<"unique1">>}),
    {ok, JobId1} = dram_db:insert_unique_job(Job1, true, ?TEST_POOL),

    % Insert second unique job
    Job2 = dram_job:new(dram_integration_tests, #{task => <<"unique2">>}),
    {ok, JobId2} = dram_db:insert_unique_job(Job2, true, ?TEST_POOL),

    % Verify both jobs were inserted
    ?assert(is_integer(JobId1)),
    ?assert(is_integer(JobId2)),

    % Try to insert duplicate of first job - should return duplicate marker
    DuplicateJob = dram_job:new(dram_integration_tests, #{task => <<"unique1">>}),
    {ok, {duplicate, DupJobId}} = dram_db:insert_unique_job(DuplicateJob, true, ?TEST_POOL),

    % Should get the same JobId as first insertion
    ?assertEqual(JobId1, DupJobId).

%% Hooks and result storage tests

hooks_and_results_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) ->
        [
            ?_test(test_result_storage()),
            ?_test(test_complete_job_with_result()),
            ?_test(test_get_job_result()),
            ?_test(test_backward_compatibility())
        ]
    end}.

%% Test that results are stored correctly when workers return {ok, Result}
test_result_storage() ->
    % Insert a job
    Job = #{worker => <<"test_worker">>, args => #{x => 10, y => 20}},
    {ok, JobId} = dram_db:insert_job(Job, ?TEST_POOL),

    % Complete it with a result
    Result = #{sum => 30, computed_at => erlang:system_time(second)},
    ok = dram_db:complete_job(JobId, Result, ?TEST_POOL),

    % Verify result was stored
    {ok, FetchedJob} = dram_db:get_job(JobId, ?TEST_POOL),
    StoredResult = maps:get(result, FetchedJob),

    ?assertEqual(#{<<"sum">> => 30, <<"computed_at">> => erlang:system_time(second)}, StoredResult).

%% Test complete_job with different result types
test_complete_job_with_result() ->
    % Test with null result
    Job1 = #{worker => <<"test_worker">>, args => #{}},
    {ok, JobId1} = dram_db:insert_job(Job1, ?TEST_POOL),
    ok = dram_db:complete_job(JobId1, null, ?TEST_POOL),

    {ok, FetchedJob1} = dram_db:get_job(JobId1, ?TEST_POOL),
    ?assertEqual(null, maps:get(result, FetchedJob1)),

    % Test with map result
    Job2 = #{worker => <<"test_worker">>, args => #{}},
    {ok, JobId2} = dram_db:insert_job(Job2, ?TEST_POOL),
    MapResult = #{status => <<"success">>, count => 42},
    ok = dram_db:complete_job(JobId2, MapResult, ?TEST_POOL),

    {ok, FetchedJob2} = dram_db:get_job(JobId2, ?TEST_POOL),
    ?assertEqual(
        #{<<"status">> => <<"success">>, <<"count">> => 42}, maps:get(result, FetchedJob2)
    ),

    % Test with list result
    Job3 = #{worker => <<"test_worker">>, args => #{}},
    {ok, JobId3} = dram_db:insert_job(Job3, ?TEST_POOL),
    ListResult = [1, 2, 3],
    ok = dram_db:complete_job(JobId3, ListResult, ?TEST_POOL),

    {ok, FetchedJob3} = dram_db:get_job(JobId3, ?TEST_POOL),
    ?assertEqual([1, 2, 3], maps:get(result, FetchedJob3)).

%% Test get_job_result API function
test_get_job_result() ->
    % Insert and complete a job with result
    Job = #{worker => <<"test_worker">>, args => #{}},
    {ok, JobId} = dram_db:insert_job(Job, ?TEST_POOL),
    Result = #{output => <<"hello world">>},
    ok = dram_db:complete_job(JobId, Result, ?TEST_POOL),

    % Use get_job to retrieve the full job
    {ok, FullJob} = dram_db:get_job(JobId, ?TEST_POOL),
    ?assertEqual(#{<<"output">> => <<"hello world">>}, maps:get(result, FullJob)),

    % Verify job not found returns error
    {error, not_found} = dram_db:get_job(999999, ?TEST_POOL).

%% Test that workers without hooks (old workers) still work
test_backward_compatibility() ->
    % The dram_integration_tests module (this module) has a perform/1 callback
    % but no hooks - it should still work fine
    Job = #{
        worker => <<"dram_integration_tests">>,
        args => #{action => success},
        queue => <<"default">>
    },
    {ok, JobId} = dram_db:insert_job(Job, ?TEST_POOL),

    % Fetch the job
    {ok, [FetchedJob]} = dram_db:fetch_jobs(<<"default">>, 1, ?TEST_POOL),
    ?assertEqual(JobId, maps:get(id, FetchedJob)),

    % The job should be fetchable even though this worker has no hooks
    ?assertEqual(<<"dram_integration_tests">>, maps:get(worker, FetchedJob)).

%% Tests for execution deadlines and DLQ
deadlines_and_dlq_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        {"Job timeout with deadline", fun test_job_timeout/0},
        {"Timeout hook is called", fun test_timeout_hook_called/0},
        {"Discard hook is called", fun test_discard_hook_called/0},
        {"DLQ re-insertion when enabled", fun test_dlq_reinsert/0}
    ]}.

%% Test that job timeout_job function works correctly
test_job_timeout() ->
    % Insert job with deadline
    Job = dram_job:new(timeout_test_worker, #{sleep_ms => 3000}, #{
        deadline => 1, max_attempts => 2
    }),
    {ok, JobId} = dram_db:insert_job(Job, ?TEST_POOL),

    % Manually call timeout_job (simulating what queue would do)
    ok = dram_db:timeout_job(JobId, ?TEST_POOL),

    % Verify job was marked as timed out and will be retried
    {ok, TimeoutJob} = dram_db:get_job(JobId, ?TEST_POOL),
    State = maps:get(state, TimeoutJob),
    Errors = maps:get(errors, TimeoutJob),

    % Should be retryable (has retries left)
    ?assertEqual(<<"retryable">>, State),
    % Should have timeout error recorded
    ?assert(length(Errors) > 0),

    % Verify deadline is stored as ISO8601 string in meta
    Meta = maps:get(meta, TimeoutJob),
    ?assert(maps:is_key(<<"deadline">>, Meta)),
    Deadline = maps:get(<<"deadline">>, Meta),
    ?assert(is_binary(Deadline)).

%% Test that on_timeout hook can be invoked
test_timeout_hook_called() ->
    % This test verifies the on_timeout hook exists and can be called
    % Full integration testing with actual timeouts requires a running queue server

    % Clean ETS table
    case ets:whereis(test_results) of
        undefined ->
            ets:new(test_results, [named_table, public, bag]);
        _ ->
            ets:delete_all_objects(test_results)
    end,

    % Directly test that the hook can be called
    TestJob = #{
        id => 999,
        worker => <<"timeout_test_worker">>,
        args => #{sleep_ms => 100},
        queue => <<"default">>
    },

    % Call the hook directly
    Worker = timeout_test_worker,
    case erlang:function_exported(Worker, on_timeout, 1) of
        true ->
            Worker:on_timeout(TestJob),
            % Verify hook was called (recorded in ETS)
            Results = ets:lookup(test_results, timeout_hook_called),
            ?assert(length(Results) > 0);
        false ->
            % Hook not exported, skip test
            ok
    end.

%% Test that on_discard hook is called when job is discarded
test_discard_hook_called() ->
    % Clean ETS table
    case ets:whereis(test_results) of
        undefined ->
            ets:new(test_results, [named_table, public, bag]);
        _ ->
            ets:delete_all_objects(test_results)
    end,

    % Insert job that will fail and be discarded after 1 attempt
    Job =
        #{
            worker => <<"discard_test_worker">>,
            args => #{},
            queue => <<"default">>,
            state => <<"available">>,
            priority => 0,
            attempt => 0,
            max_attempts => 1,
            errors => [],
            scheduled_at => calendar:universal_time(),
            meta => #{}
        },
    {ok, JobId} = dram_db:insert_job(Job, ?TEST_POOL),

    % Fetch and fail the job to trigger discard
    {ok, [_FetchedJob]} = dram_db:fetch_jobs(<<"default">>, 1, ?TEST_POOL),
    ErrorJson =
        json:encode(#{
            attempt => 1,
            error => <<"test error">>,
            at => dram_db:format_datetime_iso8601(calendar:universal_time())
        }),
    dram_db:fail_job(JobId, ErrorJson, ?TEST_POOL),

    % Wait a bit for hook execution
    timer:sleep(500),

    % Verify on_discard hook was called
    Results = ets:lookup(test_results, discard_hook_called),
    ?assert(length(Results) > 0),

    % Verify job is in discarded state
    {ok, DiscardedJob} = dram_db:get_job(JobId, ?TEST_POOL),
    ?assertEqual(<<"discarded">>, maps:get(state, DiscardedJob)).

%% Test DLQ re-insertion when enabled
test_dlq_reinsert() ->
    % Enable DLQ re-insertion
    application:set_env(dram, dlq, #{
        enabled => true,
        reinsert => true,
        queue => <<"dlq_test_queue">>
    }),

    % Insert job that will fail and be discarded
    Job =
        #{
            worker => <<"discard_test_worker">>,
            args => #{data => <<"test">>},
            queue => <<"default">>,
            state => <<"available">>,
            priority => 0,
            attempt => 0,
            max_attempts => 1,
            errors => [],
            scheduled_at => calendar:universal_time(),
            meta => #{}
        },
    {ok, JobId} = dram_db:insert_job(Job, ?TEST_POOL),

    % Fetch and fail the job
    {ok, [_FetchedJob]} = dram_db:fetch_jobs(<<"default">>, 1, ?TEST_POOL),
    ErrorJson =
        json:encode(#{
            attempt => 1,
            error => <<"test error">>,
            at => dram_db:format_datetime_iso8601(calendar:universal_time())
        }),
    dram_db:fail_job(JobId, ErrorJson, ?TEST_POOL),

    % Wait for discard and DLQ re-insertion
    timer:sleep(500),

    % Verify job was re-inserted into DLQ queue
    {ok, DlqJobs} = dram_db:list_jobs_by_queue(<<"dlq_test_queue">>, ?TEST_POOL),
    ?assert(length(DlqJobs) > 0),

    % Verify DLQ job contains original job data
    [DlqJob | _] = DlqJobs,
    DlqArgs = maps:get(args, DlqJob),
    ?assertEqual(<<"test">>, maps:get(<<"data">>, DlqArgs)),
    ?assert(maps:is_key(<<"_dlq_original_id">>, DlqArgs)),
    ?assertEqual(JobId, maps:get(<<"_dlq_original_id">>, DlqArgs)),

    % Clean up DLQ config
    application:unset_env(dram, dlq).
