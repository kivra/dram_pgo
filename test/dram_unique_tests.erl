-module(dram_unique_tests).

-include_lib("eunit/include/eunit.hrl").

%% Tests for unique job functionality
%% To run: rebar3 eunit --module=dram_unique_tests

-define(TEST_POOL, dram_test).

setup() ->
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
            ok;
        {error, {already_started, _}} ->
            ok;
        {error, Reason} ->
            error({database_pool_failed, Reason})
    end,

    % Run migrations
    dram_migrations:up(?TEST_POOL),

    % Clean jobs table
    pgo:query(<<"DELETE FROM dram_jobs">>, [], #{pool => ?TEST_POOL}),
    ok.

cleanup(_) ->
    pgo:query(<<"DELETE FROM dram_jobs">>, [], #{pool => ?TEST_POOL}),
    ok.

%% Test fixtures

unique_jobs_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) ->
        [
            ?_test(test_unique_true()),
            ?_test(test_unique_period()),
            ?_test(test_unique_with_states()),
            ?_test(test_unique_different_args()),
            ?_test(test_unique_different_queue())
        ]
    end}.

%% Test implementations

test_unique_true() ->
    % Clean database first
    pgo:query(<<"DELETE FROM dram_jobs">>, [], #{pool => ?TEST_POOL}),

    Job1 =
        #{
            worker => <<"test_worker">>,
            args => #{user_id => 123},
            queue => <<"default">>
        },

    % Insert first job - should succeed
    {ok, JobId1} = dram_db:insert_unique_job(Job1, true, ?TEST_POOL),
    ?assert(is_integer(JobId1)),

    % Insert duplicate - should return existing job ID
    Result = dram_db:insert_unique_job(Job1, true, ?TEST_POOL),
    ?assertMatch({ok, {duplicate, _}}, Result),
    {ok, {duplicate, DuplicateId}} = Result,
    ?assertEqual(JobId1, DuplicateId).

test_unique_period() ->
    % Clean database first
    pgo:query(<<"DELETE FROM dram_jobs">>, [], #{pool => ?TEST_POOL}),

    Job = #{
        worker => <<"cache_worker">>,
        args => #{key => <<"users">>},
        queue => <<"default">>
    },

    % Insert first job - should succeed
    {ok, JobId1} = dram_db:insert_unique_job(Job, 60, ?TEST_POOL),
    ?assert(is_integer(JobId1)),

    % Insert within period - should be duplicate
    Result = dram_db:insert_unique_job(Job, 60, ?TEST_POOL),
    ?assertMatch({ok, {duplicate, _}}, Result),

    % Mark first job as completed
    dram_db:complete_job(JobId1, ?TEST_POOL),

    % Insert again - should still be duplicate (completed is still within period)
    Result2 = dram_db:insert_unique_job(Job, 60, ?TEST_POOL),
    ?assertMatch({ok, {duplicate, _}}, Result2).

test_unique_with_states() ->
    % Clean database first
    pgo:query(<<"DELETE FROM dram_jobs">>, [], #{pool => ?TEST_POOL}),

    Job = #{
        worker => <<"export_worker">>,
        args => #{user_id => 456},
        queue => <<"default">>
    },

    % Insert first job - should succeed
    {ok, JobId1} =
        dram_db:insert_unique_job(Job, #{states => [available, scheduled]}, ?TEST_POOL),
    ?assert(is_integer(JobId1)),

    % Insert duplicate - should be found
    Result = dram_db:insert_unique_job(Job, #{states => [available, scheduled]}, ?TEST_POOL),
    ?assertMatch({ok, {duplicate, _}}, Result),

    % Mark job as completed
    dram_db:complete_job(JobId1, ?TEST_POOL),

    % Insert again - should succeed now (completed is not in checked states)
    {ok, JobId2} =
        dram_db:insert_unique_job(Job, #{states => [available, scheduled]}, ?TEST_POOL),
    ?assert(is_integer(JobId2)),
    ?assertNotEqual(JobId1, JobId2).

test_unique_different_args() ->
    % Clean database first
    pgo:query(<<"DELETE FROM dram_jobs">>, [], #{pool => ?TEST_POOL}),

    Job1 =
        #{
            worker => <<"test_worker">>,
            args => #{user_id => 123},
            queue => <<"default">>
        },

    Job2 =
        #{
            worker => <<"test_worker">>,
            % Different args
            args => #{user_id => 456},
            queue => <<"default">>
        },

    % Insert first job - should succeed
    {ok, JobId1} = dram_db:insert_unique_job(Job1, true, ?TEST_POOL),
    ?assert(is_integer(JobId1)),

    % Insert job with different args - should succeed (not a duplicate)
    {ok, JobId2} = dram_db:insert_unique_job(Job2, true, ?TEST_POOL),
    ?assert(is_integer(JobId2)),
    ?assertNotEqual(JobId1, JobId2).

test_unique_different_queue() ->
    % Clean database first
    pgo:query(<<"DELETE FROM dram_jobs">>, [], #{pool => ?TEST_POOL}),

    Job1 =
        #{
            worker => <<"test_worker">>,
            args => #{user_id => 123},
            queue => <<"queue_a">>
        },

    Job2 =
        #{
            worker => <<"test_worker">>,
            % Same args
            args => #{user_id => 123},
            % Different queue
            queue => <<"queue_b">>
        },

    % Insert first job - should succeed
    {ok, JobId1} = dram_db:insert_unique_job(Job1, true, ?TEST_POOL),
    ?assert(is_integer(JobId1)),

    % Insert job in different queue - should succeed (not a duplicate)
    {ok, JobId2} = dram_db:insert_unique_job(Job2, true, ?TEST_POOL),
    ?assert(is_integer(JobId2)),
    ?assertNotEqual(JobId1, JobId2).
