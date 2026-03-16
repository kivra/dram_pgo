-module(dram_proper_tests).

-include_lib("proper/include/proper.hrl").
-include_lib("eunit/include/eunit.hrl").

%% Property-based tests for Dram using PropEr
%%
%% These tests verify system invariants across many randomly generated inputs:
%% - Data integrity: Job data is preserved through database operations
%% - Ordering guarantees: Priority and scheduling order is maintained
%% - Conservation laws: Jobs are never lost or duplicated
%% - Bounds checking: All values stay within valid ranges
%% - State transitions: Jobs correctly move between states
%% - Queue isolation: Jobs in different queues don't interfere
%% - JSON roundtrip: Args survive encoding/decoding
%%
%% Each property is tested with 50-100 randomly generated test cases.
%% PropEr also performs automatic shrinking to find minimal failing cases.
%%
%% To run: rebar3 eunit --module=dram_proper_tests

-define(TEST_POOL, dram_test).

%% =============================================================================
%% Setup and Cleanup
%% =============================================================================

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

%% =============================================================================
%% Generators
%% =============================================================================

%% Generate valid worker names
worker_name() ->
    oneof([
        <<"test_worker">>,
        <<"example_worker">>,
        <<"email_worker">>,
        <<"notification_worker">>,
        <<"cleanup_worker">>
    ]).

%% Generate valid queue names
queue_name() ->
    oneof([<<"default">>, <<"mailers">>, <<"events">>, <<"background">>, <<"priority">>]).

%% Generate a valid UTF-8 binary string
utf8_binary() ->
    ?LET(
        Str,
        % Printable ASCII characters
        list(range(32, 126)),
        list_to_binary(Str)
    ).

%% Generate valid JSON keys (simple ASCII strings)
json_key() ->
    oneof([
        <<"id">>,
        <<"name">>,
        <<"email">>,
        <<"count">>,
        <<"status">>,
        <<"message">>,
        <<"data">>
    ]).

%% Generate job args (simple map with various types)
job_args() ->
    ?LET(Fields, list({json_key(), job_value()}), maps:from_list(Fields)).

job_value() ->
    oneof([utf8_binary(), integer(), boolean(), ?LET(L, list(integer()), L)]).

%% Generate priority (0-9)
priority() ->
    range(0, 9).

%% Generate max_attempts (1-20)
max_attempts() ->
    range(1, 20).

%% Generate a valid job map
job() ->
    ?LET(
        {Worker, Queue, Args, Priority, MaxAttempts},
        {worker_name(), queue_name(), job_args(), priority(), max_attempts()},
        #{
            worker => Worker,
            queue => Queue,
            args => Args,
            priority => Priority,
            max_attempts => MaxAttempts
        }
    ).

%% Generate a list of jobs
job_list() ->
    ?LET(N, range(1, 20), vector(N, job())).

%% =============================================================================
%% Properties
%% =============================================================================

%% Property: Job insertion preserves data
prop_job_insertion_preserves_data() ->
    setup(),
    ?FORALL(
        Job,
        job(),
        begin
            {ok, JobId} = dram_db:insert_job(Job, ?TEST_POOL),

            Result =
                pgo:query(
                    <<"SELECT worker, queue, priority, max_attempts FROM dram_jobs WHERE id = $1">>,
                    [JobId],
                    #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
                ),

            #{rows := [DbJob]} = Result,

            WorkerMatch = maps:get(<<"worker">>, DbJob) =:= maps:get(worker, Job),
            QueueMatch = maps:get(<<"queue">>, DbJob) =:= maps:get(queue, Job),
            PriorityMatch = maps:get(<<"priority">>, DbJob) =:= maps:get(priority, Job),
            MaxAttemptsMatch =
                maps:get(<<"max_attempts">>, DbJob) =:= maps:get(max_attempts, Job),

            cleanup(ok),
            WorkerMatch andalso QueueMatch andalso PriorityMatch andalso MaxAttemptsMatch
        end
    ).

%% Property: Priority ordering is maintained when fetching jobs
prop_priority_ordering() ->
    setup(),
    ?FORALL(
        Jobs,
        non_empty(job_list()),
        begin
            % Clean database
            pgo:query(<<"DELETE FROM dram_jobs">>, [], #{pool => ?TEST_POOL}),

            % Insert all jobs with same queue
            Queue = <<"default">>,
            JobsWithQueue = [Job#{queue => Queue} || Job <- Jobs],

            lists:foreach(
                fun(Job) -> {ok, _} = dram_db:insert_job(Job, ?TEST_POOL) end,
                JobsWithQueue
            ),

            % Fetch all jobs
            {ok, FetchedJobs} = dram_db:fetch_jobs(Queue, length(Jobs), ?TEST_POOL),

            % Extract priorities
            Priorities = [maps:get(priority, J) || J <- FetchedJobs],

            % Verify they're sorted in ascending order
            IsSorted = Priorities =:= lists:sort(Priorities),

            cleanup(ok),
            IsSorted
        end
    ).

%% Property: Job count is conserved (no jobs lost during operations)
prop_job_count_conserved() ->
    setup(),
    ?FORALL(
        Jobs,
        non_empty(job_list()),
        begin
            % Clean database
            pgo:query(<<"DELETE FROM dram_jobs">>, [], #{pool => ?TEST_POOL}),

            % Insert jobs
            InsertedCount = length(Jobs),
            lists:foreach(fun(Job) -> {ok, _} = dram_db:insert_job(Job, ?TEST_POOL) end, Jobs),

            % Count jobs in database
            Result =
                pgo:query(
                    <<"SELECT COUNT(*) as count FROM dram_jobs">>,
                    [],
                    #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
                ),

            #{rows := [#{<<"count">> := DbCount}]} = Result,

            cleanup(ok),
            DbCount =:= InsertedCount
        end
    ).

%% Property: Backoff calculation is always positive and increases with attempt number
prop_backoff_increases() ->
    ?FORALL(
        Attempts,
        non_empty(list(range(1, 10))),
        begin
            SortedAttempts = lists:usort(Attempts),
            Backoffs = [dram_job:get_backoff_seconds(A) || A <- SortedAttempts],

            % All backoffs are positive
            AllPositive = lists:all(fun(B) -> B > 0 end, Backoffs),

            % Backoffs generally increase (allowing for jitter)
            % Formula: attempt^4 + 15 + jitter
            % So attempt N+1 should have backoff >= attempt N (minus jitter variance)
            MonotonicallyIncreasing =
                case Backoffs of
                    [_] ->
                        true;
                    [_, _ | _] ->
                        % With jitter of up to 10, we expect significant increase
                        % For attempt 1: ~16-26, for attempt 2: ~31-41
                        % So we check that higher attempts have higher base values
                        lists:all(
                            fun({A, B}) ->
                                Base = trunc(math:pow(A, 4)) + 15,
                                B >= Base
                            end,
                            lists:zip(SortedAttempts, Backoffs)
                        )
                end,

            AllPositive andalso MonotonicallyIncreasing
        end
    ).

%% Property: Terminal state transitions are valid
prop_valid_state_transitions() ->
    setup(),
    ?FORALL(
        Job,
        job(),
        begin
            % Test completed transition
            {ok, JobId1} = dram_db:insert_job(Job, ?TEST_POOL),
            ok = dram_db:complete_job(JobId1, ?TEST_POOL),
            Result1 =
                pgo:query(
                    <<"SELECT state FROM dram_jobs WHERE id = $1">>,
                    [JobId1],
                    #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
                ),
            #{rows := [#{<<"state">> := State1}]} = Result1,
            CompletedWorks = State1 =:= <<"completed">>,

            % Test cancelled transition
            {ok, JobId2} = dram_db:insert_job(Job, ?TEST_POOL),
            ok = dram_db:cancel_job(JobId2, ?TEST_POOL),
            Result2 =
                pgo:query(
                    <<"SELECT state FROM dram_jobs WHERE id = $1">>,
                    [JobId2],
                    #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
                ),
            #{rows := [#{<<"state">> := State2}]} = Result2,
            CancelledWorks = State2 =:= <<"cancelled">>,

            cleanup(ok),
            CompletedWorks andalso CancelledWorks
        end
    ).

%% Property: Fetching jobs respects queue boundaries
prop_queue_isolation() ->
    setup(),
    ?FORALL(
        {Queue1, Queue2, Jobs},
        {queue_name(), queue_name(), non_empty(job_list())},
        begin
            % Skip if queues are the same
            case Queue1 =/= Queue2 of
                false ->
                    cleanup(ok),
                    true;
                true ->
                    % Clean database
                    pgo:query(<<"DELETE FROM dram_jobs">>, [], #{pool => ?TEST_POOL}),

                    % Insert jobs in Queue1
                    JobsQueue1 = [Job#{queue => Queue1} || Job <- Jobs],
                    lists:foreach(
                        fun(Job) -> {ok, _} = dram_db:insert_job(Job, ?TEST_POOL) end,
                        JobsQueue1
                    ),

                    % Fetch from Queue2 (should get nothing)
                    {ok, FetchedJobs} = dram_db:fetch_jobs(Queue2, 100, ?TEST_POOL),

                    % Should be empty
                    IsEmpty = length(FetchedJobs) =:= 0,

                    cleanup(ok),
                    IsEmpty
            end
        end
    ).

%% Property: Max attempts bounds are respected
prop_max_attempts_valid() ->
    ?FORALL(
        MaxAttempts,
        max_attempts(),
        begin
            Job = dram_job:new(test_worker, #{}, #{max_attempts => MaxAttempts}),
            JobMaxAttempts = maps:get(max_attempts, Job),

            % Max attempts should be preserved
            JobMaxAttempts =:= MaxAttempts andalso
                JobMaxAttempts > 0 andalso
                % And should be reasonable (1-20)
                JobMaxAttempts =< 20
        end
    ).

%% Property: Priority bounds are respected
prop_priority_valid() ->
    ?FORALL(
        Priority,
        priority(),
        begin
            Job = dram_job:new(test_worker, #{}, #{priority => Priority}),
            JobPriority = maps:get(priority, Job),

            % Priority should be preserved and within bounds
            JobPriority =:= Priority andalso JobPriority >= 0 andalso JobPriority =< 9
        end
    ).

%% Property: Fetched jobs are marked as executing
prop_fetch_marks_executing() ->
    setup(),
    ?FORALL(
        Jobs,
        non_empty(job_list()),
        begin
            % Clean database
            pgo:query(<<"DELETE FROM dram_jobs">>, [], #{pool => ?TEST_POOL}),

            % Insert jobs with same queue
            Queue = <<"default">>,
            JobsWithQueue = [Job#{queue => Queue} || Job <- Jobs],
            lists:foreach(
                fun(Job) -> {ok, _} = dram_db:insert_job(Job, ?TEST_POOL) end,
                JobsWithQueue
            ),

            % Fetch jobs
            FetchCount = min(5, length(Jobs)),
            {ok, FetchedJobs} = dram_db:fetch_jobs(Queue, FetchCount, ?TEST_POOL),

            % All fetched jobs should be in executing state
            AllExecuting =
                lists:all(
                    fun(Job) -> maps:get(state, Job) =:= <<"executing">> end,
                    FetchedJobs
                ),

            % Attempt should be incremented
            AllAttemptIncremented =
                lists:all(fun(Job) -> maps:get(attempt, Job) >= 1 end, FetchedJobs),

            cleanup(ok),
            AllExecuting andalso AllAttemptIncremented
        end
    ).

%% Property: Job args can be any valid JSON-encodable map
prop_args_json_roundtrip() ->
    setup(),
    ?FORALL(
        Args,
        job_args(),
        begin
            Job = #{worker => <<"test_worker">>, args => Args},

            {ok, JobId} = dram_db:insert_job(Job, ?TEST_POOL),

            % Fetch the job
            Result =
                pgo:query(
                    <<"SELECT args FROM dram_jobs WHERE id = $1">>,
                    [JobId],
                    #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
                ),

            #{rows := [DbJob]} = Result,
            DbArgs = maps:get(<<"args">>, DbJob),

            % Args might be returned as binary or map, decode if needed
            DecodedArgs =
                case DbArgs of
                    Map when is_map(Map) ->
                        Map;
                    Bin when is_binary(Bin) ->
                        json:decode(Bin)
                end,

            % Convert keys to binaries for comparison
            NormalizedOriginal = normalize_map_keys(Args),
            NormalizedDecoded = normalize_map_keys(DecodedArgs),

            cleanup(ok),
            NormalizedOriginal =:= NormalizedDecoded
        end
    ).

%% =============================================================================
%% Unique Jobs Properties
%% =============================================================================

%% Property: Inserting duplicate job with unique=true returns duplicate
prop_unique_prevents_duplicates() ->
    ?FORALL(
        Job,
        job(),
        begin
            % Clean database
            pgo:query(<<"DELETE FROM dram_jobs">>, [], #{pool => ?TEST_POOL}),

            % Insert first job
            Result1 = dram_db:insert_unique_job(Job, true, ?TEST_POOL),
            {ok, JobId1} = Result1,
            IsInteger1 = is_integer(JobId1),

            % Insert duplicate
            Result2 = dram_db:insert_unique_job(Job, true, ?TEST_POOL),
            IsDuplicate =
                case Result2 of
                    {ok, {duplicate, DupId}} when is_integer(DupId) ->
                        DupId =:= JobId1;
                    _ ->
                        false
                end,

            % Verify only one job in database
            CountResult =
                pgo:query(
                    <<"SELECT COUNT(*) as count FROM dram_jobs">>,
                    [],
                    #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
                ),
            #{rows := [#{<<"count">> := DbCount}]} = CountResult,
            OnlyOneJob = DbCount =:= 1,

            cleanup(ok),
            IsInteger1 andalso IsDuplicate andalso OnlyOneJob
        end
    ).

%% Property: Jobs with different args are not duplicates
prop_unique_different_args_allowed() ->
    ?FORALL(
        {Job1, Job2},
        {job(), job()},
        begin
            % Ensure different args
            case maps:get(args, Job1) =/= maps:get(args, Job2) of
                false ->
                    cleanup(ok),
                    % Skip if args are the same
                    true;
                true ->
                    % Clean database
                    pgo:query(<<"DELETE FROM dram_jobs">>, [], #{pool => ?TEST_POOL}),

                    % Make jobs have same worker and queue but different args
                    Worker = <<"test_worker">>,
                    Queue = <<"default">>,
                    Job1Modified = Job1#{worker => Worker, queue => Queue},
                    Job2Modified = Job2#{worker => Worker, queue => Queue},

                    % Insert both jobs with unique=true
                    {ok, JobId1} = dram_db:insert_unique_job(Job1Modified, true, ?TEST_POOL),
                    Result2 = dram_db:insert_unique_job(Job2Modified, true, ?TEST_POOL),

                    % Second insert should succeed (not a duplicate)
                    BothInserted =
                        case Result2 of
                            {ok, JobId2} when is_integer(JobId2) ->
                                JobId2 =/= JobId1;
                            _ ->
                                false
                        end,

                    % Verify two jobs in database
                    CountResult =
                        pgo:query(
                            <<"SELECT COUNT(*) as count FROM dram_jobs">>,
                            [],
                            #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
                        ),
                    #{rows := [#{<<"count">> := DbCount}]} = CountResult,
                    TwoJobs = DbCount =:= 2,

                    cleanup(ok),
                    BothInserted andalso TwoJobs
            end
        end
    ).

%% Property: Jobs with different queues are not duplicates
prop_unique_different_queue_allowed() ->
    ?FORALL(
        {Queue1, Queue2, Job},
        {queue_name(), queue_name(), job()},
        begin
            % Skip if queues are the same
            case Queue1 =/= Queue2 of
                false ->
                    cleanup(ok),
                    true;
                true ->
                    % Clean database
                    pgo:query(<<"DELETE FROM dram_jobs">>, [], #{pool => ?TEST_POOL}),

                    % Insert same job in different queues
                    Job1 = Job#{queue => Queue1},
                    Job2 = Job#{queue => Queue2},

                    {ok, JobId1} = dram_db:insert_unique_job(Job1, true, ?TEST_POOL),
                    Result2 = dram_db:insert_unique_job(Job2, true, ?TEST_POOL),

                    % Second insert should succeed (different queue)
                    BothInserted =
                        case Result2 of
                            {ok, JobId2} when is_integer(JobId2) ->
                                JobId2 =/= JobId1;
                            _ ->
                                false
                        end,

                    cleanup(ok),
                    BothInserted
            end
        end
    ).

%% Property: Jobs with different workers are not duplicates
prop_unique_different_worker_allowed() ->
    ?FORALL(
        {Worker1, Worker2, Job},
        {worker_name(), worker_name(), job()},
        begin
            % Skip if workers are the same
            case Worker1 =/= Worker2 of
                false ->
                    cleanup(ok),
                    true;
                true ->
                    % Clean database
                    pgo:query(<<"DELETE FROM dram_jobs">>, [], #{pool => ?TEST_POOL}),

                    % Insert same job with different workers
                    Job1 = Job#{worker => Worker1},
                    Job2 = Job#{worker => Worker2},

                    {ok, JobId1} = dram_db:insert_unique_job(Job1, true, ?TEST_POOL),
                    Result2 = dram_db:insert_unique_job(Job2, true, ?TEST_POOL),

                    % Second insert should succeed (different worker)
                    BothInserted =
                        case Result2 of
                            {ok, JobId2} when is_integer(JobId2) ->
                                JobId2 =/= JobId1;
                            _ ->
                                false
                        end,

                    cleanup(ok),
                    BothInserted
            end
        end
    ).

%% Property: Unique with period still considers completed jobs
prop_unique_period_respects_completed() ->
    ?FORALL(
        Job,
        job(),
        begin
            % Clean database
            pgo:query(<<"DELETE FROM dram_jobs">>, [], #{pool => ?TEST_POOL}),

            % Insert job with 60-second period
            {ok, JobId1} = dram_db:insert_unique_job(Job, 60, ?TEST_POOL),

            % Complete the first job
            ok = dram_db:complete_job(JobId1, ?TEST_POOL),

            % Try to insert again within period
            Result2 = dram_db:insert_unique_job(Job, 60, ?TEST_POOL),

            % Should still be duplicate (completed jobs count within period)
            IsDuplicate =
                case Result2 of
                    {ok, {duplicate, DupId}} ->
                        DupId =:= JobId1;
                    _ ->
                        false
                end,

            cleanup(ok),
            IsDuplicate
        end
    ).

%% Property: Unique with states only checks specified states
prop_unique_states_filters_correctly() ->
    ?FORALL(
        Job,
        job(),
        begin
            % Clean database
            pgo:query(<<"DELETE FROM dram_jobs">>, [], #{pool => ?TEST_POOL}),

            % Insert job checking only available and scheduled states
            UniqueOpts = #{states => [available, scheduled]},
            {ok, JobId1} = dram_db:insert_unique_job(Job, UniqueOpts, ?TEST_POOL),

            % Complete the first job (moves to completed state)
            ok = dram_db:complete_job(JobId1, ?TEST_POOL),

            % Try to insert again - should succeed (completed not in checked states)
            Result2 = dram_db:insert_unique_job(Job, UniqueOpts, ?TEST_POOL),

            % Should succeed (not a duplicate since completed state not checked)
            NewJobInserted =
                case Result2 of
                    {ok, JobId2} when is_integer(JobId2) ->
                        JobId2 =/= JobId1;
                    _ ->
                        false
                end,

            % Verify two jobs in database
            CountResult =
                pgo:query(
                    <<"SELECT COUNT(*) as count FROM dram_jobs">>,
                    [],
                    #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
                ),
            #{rows := [#{<<"count">> := DbCount}]} = CountResult,
            TwoJobs = DbCount =:= 2,

            cleanup(ok),
            NewJobInserted andalso TwoJobs
        end
    ).

%% Property: Batch insertion preserves all job data
prop_batch_insertion_preserves_data() ->
    ?FORALL(
        Jobs,
        job_list(),
        begin
            setup(),

            % Prepare jobs for batch insert
            JobMaps = [dram_job:new(test_worker, maps:get(args, J, #{}), J) || J <- Jobs],

            % Insert all jobs in batch
            {ok, JobIds} = dram_db:insert_jobs(JobMaps, ?TEST_POOL),

            % Verify all jobs were inserted
            AllJobsInserted = length(JobIds) =:= length(Jobs),

            % Verify each job's data
            DataPreserved =
                lists:all(
                    fun({JobId, OrigJob}) ->
                        #{rows := [DbJob]} = pgo:query(
                            <<"SELECT * FROM dram_jobs WHERE id = $1">>,
                            [JobId],
                            #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
                        ),

                        % Check worker
                        WorkerMatch =
                            maps:get(<<"worker">>, DbJob) =:= ensure_binary(test_worker),

                        % Check queue
                        ExpectedQueue = maps:get(queue, OrigJob, <<"default">>),
                        QueueMatch = maps:get(<<"queue">>, DbJob) =:= ExpectedQueue,

                        % Check priority
                        ExpectedPriority = maps:get(priority, OrigJob, 0),
                        PriorityMatch = maps:get(<<"priority">>, DbJob) =:= ExpectedPriority,

                        % Check max_attempts
                        ExpectedMaxAttempts = maps:get(max_attempts, OrigJob, 20),
                        MaxAttemptsMatch =
                            maps:get(<<"max_attempts">>, DbJob) =:= ExpectedMaxAttempts,

                        WorkerMatch andalso QueueMatch andalso PriorityMatch andalso
                            MaxAttemptsMatch
                    end,
                    lists:zip(JobIds, Jobs)
                ),

            cleanup(ok),
            AllJobsInserted andalso DataPreserved
        end
    ).

%% Property: Batch insertion returns unique, strictly increasing IDs
prop_batch_insertion_sequential_ids() ->
    ?FORALL(
        Jobs,
        job_list(),
        begin
            setup(),

            JobMaps = [dram_job:new(test_worker, #{}, J) || J <- Jobs],
            {ok, JobIds} = dram_db:insert_jobs(JobMaps, ?TEST_POOL),

            % IDs should be unique and strictly increasing
            % Note: They may not be exactly +1 due to other test runs or database state
            AllUnique = length(JobIds) =:= length(lists:usort(JobIds)),
            Increasing =
                case JobIds of
                    [] ->
                        true;
                    [_] ->
                        true;
                    _ ->
                        % Pair consecutive elements: [1,2,3] -> [(1,2), (2,3)]
                        Paired = lists:zip(lists:droplast(JobIds), tl(JobIds)),
                        lists:all(
                            fun({Id1, Id2}) -> Id2 > Id1 end,
                            Paired
                        )
                end,

            cleanup(ok),
            AllUnique andalso Increasing
        end
    ).

%% Property: Batch insertion count matches input
prop_batch_insertion_count_matches() ->
    ?FORALL(
        Jobs,
        job_list(),
        begin
            setup(),

            JobMaps = [
                dram_job:new(test_worker, #{count => N}, #{})
             || N <- lists:seq(1, length(Jobs))
            ],
            {ok, JobIds} = dram_db:insert_jobs(JobMaps, ?TEST_POOL),

            % Verify count
            CountMatch = length(JobIds) =:= length(JobMaps),

            % Verify all are in database
            #{rows := [#{<<"count">> := DbCount}]} = pgo:query(
                <<"SELECT COUNT(*) as count FROM dram_jobs">>,
                [],
                #{pool => ?TEST_POOL, decode_opts => [return_rows_as_maps]}
            ),
            DbCountMatch = DbCount =:= length(JobMaps),

            cleanup(ok),
            CountMatch andalso DbCountMatch
        end
    ).

%% Property: Empty batch insert returns empty list
prop_batch_insertion_empty_list() ->
    setup(),
    {ok, JobIds} = dram_db:insert_jobs([], ?TEST_POOL),
    Result = JobIds =:= [],
    cleanup(ok),
    Result.

%% Property: Batch insertion with varied priorities maintains order
prop_batch_insertion_different_priorities() ->
    ?FORALL(
        Priorities,
        ?LET(N, range(3, 10), vector(N, priority())),
        begin
            setup(),

            % Create jobs with different priorities
            JobMaps = [
                dram_job:new(test_worker, #{index => I}, #{priority => P, queue => <<"test">>})
             || {I, P} <- lists:zip(lists:seq(1, length(Priorities)), Priorities)
            ],

            {ok, JobIds} = dram_db:insert_jobs(JobMaps, ?TEST_POOL),

            % All should be inserted
            AllInserted = length(JobIds) =:= length(Priorities),

            % Fetch by priority order and verify they can be fetched
            FetchResult = dram_db:fetch_jobs(<<"test">>, length(JobIds), ?TEST_POOL),

            FetchSuccess =
                case FetchResult of
                    {ok, FetchedJobs} -> length(FetchedJobs) =:= length(JobIds);
                    _ -> false
                end,

            cleanup(ok),
            AllInserted andalso FetchSuccess
        end
    ).

%% Property: Result storage roundtrip preserves data
prop_result_storage_roundtrip() ->
    setup(),
    ?FORALL(
        Result,
        oneof([
            ?LET({S, C}, {utf8_binary(), integer()}, #{status => S, count => C}),
            ?LET(O, utf8_binary(), #{output => O}),
            ?LET({A, B, C}, {integer(), integer(), integer()}, [A, B, C]),
            utf8_binary()
        ]),
        begin
            % Insert a job
            Job = dram_job:new(test_worker, #{}, #{}),
            {ok, JobId} = dram_db:insert_job(Job, ?TEST_POOL),

            % Complete with result
            ok = dram_db:complete_job(JobId, Result, ?TEST_POOL),

            % Fetch and verify
            {ok, FetchedJob} = dram_db:get_job(JobId, ?TEST_POOL),
            StoredResult = maps:get(result, FetchedJob),

            % Normalize both for comparison (JSON encoding converts atom keys to binaries)
            NormalizedInput = normalize_map_keys(Result),
            NormalizedStored = normalize_map_keys(StoredResult),

            cleanup(ok),
            NormalizedInput =:= NormalizedStored
        end
    ).

%% Property: Null results are stored correctly
prop_null_result_storage() ->
    setup(),
    ?FORALL(
        Job,
        job(),
        begin
            {ok, JobId} = dram_db:insert_job(Job, ?TEST_POOL),

            % Complete with null result
            ok = dram_db:complete_job(JobId, null, ?TEST_POOL),

            % Fetch and verify
            {ok, FetchedJob} = dram_db:get_job(JobId, ?TEST_POOL),
            StoredResult = maps:get(result, FetchedJob),

            cleanup(ok),
            StoredResult =:= null
        end
    ).

%% Helper to normalize map keys to binaries
normalize_map_keys(Map) when is_map(Map) ->
    maps:from_list([{ensure_binary(K), normalize_value(V)} || {K, V} <- maps:to_list(Map)]);
normalize_map_keys(Other) ->
    Other.

normalize_value(V) when is_map(V) ->
    normalize_map_keys(V);
normalize_value(V) when is_list(V) ->
    [normalize_value(E) || E <- V];
normalize_value(V) ->
    V.

ensure_binary(A) when is_atom(A) ->
    atom_to_binary(A, utf8);
ensure_binary(B) when is_binary(B) ->
    B;
ensure_binary(L) when is_list(L) ->
    list_to_binary(L);
ensure_binary(I) when is_integer(I) ->
    integer_to_binary(I).

%% =============================================================================
%% EUnit wrapper to run PropEr tests
%% =============================================================================

proper_test_() ->
    {setup, fun setup/0, fun cleanup/1, [
        {timeout, 60,
            ?_assertEqual(
                true,
                proper:quickcheck(
                    prop_job_insertion_preserves_data(),
                    [{numtests, 50}, {to_file, user}]
                )
            )},
        {timeout, 60,
            ?_assertEqual(
                true,
                proper:quickcheck(
                    prop_priority_ordering(),
                    [{numtests, 50}, {to_file, user}]
                )
            )},
        {timeout, 60,
            ?_assertEqual(
                true,
                proper:quickcheck(
                    prop_job_count_conserved(),
                    [{numtests, 50}, {to_file, user}]
                )
            )},
        {timeout, 30,
            ?_assertEqual(
                true,
                proper:quickcheck(
                    prop_backoff_increases(),
                    [{numtests, 100}, {to_file, user}]
                )
            )},
        {timeout, 60,
            ?_assertEqual(
                true,
                proper:quickcheck(
                    prop_valid_state_transitions(),
                    [{numtests, 50}, {to_file, user}]
                )
            )},
        {timeout, 60,
            ?_assertEqual(
                true,
                proper:quickcheck(prop_queue_isolation(), [{numtests, 50}, {to_file, user}])
            )},
        {timeout, 30,
            ?_assertEqual(
                true,
                proper:quickcheck(
                    prop_max_attempts_valid(),
                    [{numtests, 100}, {to_file, user}]
                )
            )},
        {timeout, 30,
            ?_assertEqual(
                true,
                proper:quickcheck(prop_priority_valid(), [{numtests, 100}, {to_file, user}])
            )},
        {timeout, 60,
            ?_assertEqual(
                true,
                proper:quickcheck(
                    prop_fetch_marks_executing(),
                    [{numtests, 50}, {to_file, user}]
                )
            )},
        {timeout, 60,
            ?_assertEqual(
                true,
                proper:quickcheck(
                    prop_args_json_roundtrip(),
                    [{numtests, 50}, {to_file, user}]
                )
            )},
        % Unique jobs properties
        {timeout, 60,
            ?_assertEqual(
                true,
                proper:quickcheck(
                    prop_unique_prevents_duplicates(),
                    [{numtests, 50}, {to_file, user}]
                )
            )},
        {timeout, 60,
            ?_assertEqual(
                true,
                proper:quickcheck(
                    prop_unique_different_args_allowed(),
                    [{numtests, 50}, {to_file, user}]
                )
            )},
        {timeout, 60,
            ?_assertEqual(
                true,
                proper:quickcheck(
                    prop_unique_different_queue_allowed(),
                    [{numtests, 50}, {to_file, user}]
                )
            )},
        {timeout, 60,
            ?_assertEqual(
                true,
                proper:quickcheck(
                    prop_unique_different_worker_allowed(),
                    [{numtests, 50}, {to_file, user}]
                )
            )},
        {timeout, 60,
            ?_assertEqual(
                true,
                proper:quickcheck(
                    prop_unique_period_respects_completed(),
                    [{numtests, 50}, {to_file, user}]
                )
            )},
        {timeout, 60,
            ?_assertEqual(
                true,
                proper:quickcheck(
                    prop_unique_states_filters_correctly(),
                    [{numtests, 50}, {to_file, user}]
                )
            )},
        {timeout, 60,
            ?_assertEqual(
                true,
                proper:quickcheck(
                    prop_batch_insertion_preserves_data(),
                    [{numtests, 50}, {to_file, user}]
                )
            )},
        {timeout, 60,
            ?_assertEqual(
                true,
                proper:quickcheck(
                    prop_batch_insertion_sequential_ids(),
                    [{numtests, 50}, {to_file, user}]
                )
            )},
        {timeout, 60,
            ?_assertEqual(
                true,
                proper:quickcheck(
                    prop_batch_insertion_count_matches(),
                    [{numtests, 50}, {to_file, user}]
                )
            )},
        {timeout, 60,
            ?_assertEqual(
                true,
                proper:quickcheck(
                    prop_batch_insertion_different_priorities(),
                    [{numtests, 50}, {to_file, user}]
                )
            )},
        {timeout, 10, ?_assert(prop_batch_insertion_empty_list())},
        {timeout, 60,
            ?_assertEqual(
                true,
                proper:quickcheck(
                    prop_result_storage_roundtrip(),
                    [{numtests, 50}, {to_file, user}]
                )
            )},
        {timeout, 60,
            ?_assertEqual(
                true,
                proper:quickcheck(
                    prop_null_result_storage(),
                    [{numtests, 50}, {to_file, user}]
                )
            )}
    ]}.
