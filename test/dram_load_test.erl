-module(dram_load_test).

-export([run/0, run/1, throughput_test/1, latency_test/1, concurrent_test/1]).

-define(DEFAULT_POOL, dram).

%% Quick load test - 10k jobs, no work, measure throughput
run() ->
    run(#{
        jobs => 10000,
        work_ms => 0,
        queue => default
    }).

%% Custom load test
%% Options:
%%   - jobs: number of jobs to insert (default: 10000)
%%   - work_ms: simulated work duration per job in ms (default: 0)
%%   - queue: queue name (default: default)
%%   - concurrency: queue limit (default: 10)
run(Opts) ->
    Jobs = maps:get(jobs, Opts, 10000),
    WorkMs = maps:get(work_ms, Opts, 0),
    Queue = maps:get(queue, Opts, default),
    Concurrency = maps:get(concurrency, Opts, 10),

    io:format("~n=== Dram Load Test ===~n"),
    io:format("Jobs: ~p~n", [Jobs]),
    io:format("Work per job: ~pms~n", [WorkMs]),
    io:format("Queue: ~p~n", [Queue]),
    io:format("Concurrency: ~p~n~n", [Concurrency]),

    % Start dram
    ensure_dram_started(Concurrency, Queue),

    % Clean database
    pgo:query(<<"DELETE FROM dram_jobs">>, [], #{pool => ?DEFAULT_POOL}),

    % Insert jobs and measure
    io:format("Inserting ~p jobs...~n", [Jobs]),
    InsertStart = erlang:monotonic_time(millisecond),

    lists:foreach(
        fun(_) ->
            dram:insert(benchmark_worker, #{work_ms => WorkMs}, #{queue => Queue})
        end,
        lists:seq(1, Jobs)
    ),

    InsertEnd = erlang:monotonic_time(millisecond),
    InsertDuration = InsertEnd - InsertStart,
    InsertRate = Jobs * 1000 / InsertDuration,

    io:format(
        "✓ Inserted ~p jobs in ~pms (~.2f jobs/sec)~n~n",
        [Jobs, InsertDuration, InsertRate]
    ),

    % Wait for all jobs to complete
    io:format("Waiting for jobs to complete...~n"),
    ExecutionStart = erlang:monotonic_time(millisecond),
    wait_for_completion(Jobs),
    ExecutionEnd = erlang:monotonic_time(millisecond),

    TotalDuration = ExecutionEnd - InsertStart,
    ExecutionDuration = ExecutionEnd - ExecutionStart,
    Throughput = Jobs * 1000 / TotalDuration,

    % Calculate stats
    Stats = get_job_stats(),

    io:format("~n=== Results ===~n"),
    io:format("Insert rate:       ~.2f jobs/sec~n", [InsertRate]),
    io:format("Execution time:    ~pms~n", [ExecutionDuration]),
    io:format("Total time:        ~pms~n", [TotalDuration]),
    io:format("Throughput:        ~.2f jobs/sec~n", [Throughput]),
    io:format("~nJob States:~n"),
    io:format("  Completed:       ~p~n", [maps:get(completed, Stats, 0)]),
    io:format("  Failed:          ~p~n", [maps:get(failed, Stats, 0)]),
    io:format("  Other:           ~p~n", [maps:get(other, Stats, 0)]),
    io:format("~n"),

    ok.

%% Throughput test - measure max jobs/sec with minimal work
throughput_test(Jobs) ->
    io:format("~n=== Throughput Test ===~n"),
    io:format("Testing with ~p jobs and 50 concurrent workers~n~n", [Jobs]),
    run(#{
        jobs => Jobs,
        work_ms => 0,
        concurrency => 50
    }).

%% Latency test - measure end-to-end latency with realistic work
latency_test(Jobs) ->
    io:format("~n=== Latency Test ===~n"),
    io:format("Testing with ~p jobs, 10ms work per job~n~n", [Jobs]),

    ensure_dram_started(10, default),
    pgo:query(<<"DELETE FROM dram_jobs">>, [], #{pool => ?DEFAULT_POOL}),

    % Insert jobs with timestamps
    InsertTimes =
        lists:map(
            fun(_) ->
                Timestamp = erlang:monotonic_time(millisecond),
                {ok, JobId} = dram:insert(benchmark_worker, #{work_ms => 10}),
                {JobId, Timestamp}
            end,
            lists:seq(1, Jobs)
        ),

    % Wait for completion
    wait_for_completion(Jobs),

    % Calculate latencies
    Latencies =
        lists:filtermap(
            fun({JobId, InsertTime}) ->
                SQL =
                    <<"SELECT completed_at, inserted_at FROM dram_jobs WHERE id = $1">>,
                case
                    pgo:query(
                        SQL,
                        [JobId],
                        #{
                            pool => ?DEFAULT_POOL,
                            decode_opts => [return_rows_as_maps]
                        }
                    )
                of
                    #{
                        rows :=
                            [
                                #{
                                    <<"completed_at">> := CompletedAt,
                                    <<"inserted_at">> := InsertedAt
                                }
                            ]
                    } when
                        CompletedAt =/= null
                    ->
                        % Convert timestamps to milliseconds
                        CompletedMs =
                            calendar:datetime_to_gregorian_seconds(
                                {
                                    {
                                        element(
                                            1,
                                            CompletedAt
                                        ),
                                        element(
                                            2,
                                            CompletedAt
                                        ),
                                        element(
                                            3,
                                            CompletedAt
                                        )
                                    },
                                    {
                                        element(
                                            4,
                                            CompletedAt
                                        ),
                                        element(
                                            5,
                                            CompletedAt
                                        ),
                                        trunc(
                                            element(
                                                6,
                                                CompletedAt
                                            )
                                        )
                                    }
                                }
                            ) *
                                1000,
                        InsertedMs =
                            calendar:datetime_to_gregorian_seconds(
                                {
                                    {
                                        element(
                                            1,
                                            InsertedAt
                                        ),
                                        element(
                                            2,
                                            InsertedAt
                                        ),
                                        element(
                                            3,
                                            InsertedAt
                                        )
                                    },
                                    {
                                        element(
                                            4,
                                            InsertedAt
                                        ),
                                        element(
                                            5,
                                            InsertedAt
                                        ),
                                        trunc(
                                            element(
                                                6,
                                                InsertedAt
                                            )
                                        )
                                    }
                                }
                            ) *
                                1000,
                        Latency = CompletedMs - InsertedMs,
                        {true, Latency};
                    _ ->
                        false
                end
            end,
            InsertTimes
        ),

    % Calculate percentiles
    SortedLatencies = lists:sort(Latencies),
    Count = length(SortedLatencies),

    P50 = lists:nth(max(1, round(Count * 0.50)), SortedLatencies),
    P95 = lists:nth(max(1, round(Count * 0.95)), SortedLatencies),
    P99 = lists:nth(max(1, round(Count * 0.99)), SortedLatencies),
    Min = lists:min(SortedLatencies),
    Max = lists:max(SortedLatencies),
    Avg = lists:sum(SortedLatencies) / Count,

    io:format("~n=== Latency Results (insert to completion) ===~n"),
    io:format("Min:  ~.2fms~n", [Min]),
    io:format("Avg:  ~.2fms~n", [Avg]),
    io:format("P50:  ~.2fms~n", [P50]),
    io:format("P95:  ~.2fms~n", [P95]),
    io:format("P99:  ~.2fms~n", [P99]),
    io:format("Max:  ~.2fms~n~n", [Max]),

    ok.

%% Concurrent queues test - run multiple queues simultaneously
concurrent_test(JobsPerQueue) ->
    io:format("~n=== Concurrent Queues Test ===~n"),
    io:format("Testing 3 queues with ~p jobs each~n~n", [JobsPerQueue]),

    ensure_dram_started(10, default),
    pgo:query(<<"DELETE FROM dram_jobs">>, [], #{pool => ?DEFAULT_POOL}),

    % Start 3 concurrent queue tests
    Parent = self(),
    Queues = [default, events, mailers],

    Pids =
        lists:map(
            fun(Queue) ->
                spawn_link(fun() ->
                    Start = erlang:monotonic_time(millisecond),
                    lists:foreach(
                        fun(_) ->
                            dram:insert(
                                benchmark_worker,
                                #{work_ms => 5},
                                #{queue => Queue}
                            )
                        end,
                        lists:seq(1, JobsPerQueue)
                    ),
                    End = erlang:monotonic_time(millisecond),
                    Parent ! {queue_inserted, Queue, End - Start}
                end)
            end,
            Queues
        ),

    % Wait for all insertions
    InsertTimes =
        lists:map(
            fun(_) ->
                receive
                    {queue_inserted, Q, Time} ->
                        {Q, Time}
                end
            end,
            Pids
        ),

    TotalJobs = JobsPerQueue * length(Queues),
    io:format("Inserted ~p total jobs across ~p queues~n", [TotalJobs, length(Queues)]),
    lists:foreach(fun({Q, Time}) -> io:format("  ~p: ~pms~n", [Q, Time]) end, InsertTimes),

    % Wait for completion
    io:format("~nWaiting for all jobs to complete...~n"),
    Start = erlang:monotonic_time(millisecond),
    wait_for_completion(TotalJobs),
    End = erlang:monotonic_time(millisecond),

    Duration = End - Start,
    Throughput = TotalJobs * 1000 / Duration,

    io:format(
        "✓ Completed ~p jobs in ~pms (~.2f jobs/sec)~n~n",
        [TotalJobs, Duration, Throughput]
    ),

    ok.

%% Private functions

ensure_dram_started(Concurrency, Queue) ->
    % Stop dram if running
    application:stop(dram),

    % Configure for testing
    application:set_env(
        dram,
        pool,
        #{
            pool_name => ?DEFAULT_POOL,
            pool_size => 20,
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
        [
            {default, #{limit => Concurrency, dispatch_cooldown => 1}},
            {events, #{limit => Concurrency, dispatch_cooldown => 1}},
            {mailers, #{limit => Concurrency, dispatch_cooldown => 1}}
        ]
    ),
    application:set_env(dram, stager, #{interval => 50}),
    application:set_env(dram, pruner, #{enabled => false}),

    % Start dram
    {ok, _} = application:ensure_all_started(dram),

    % Give it time to initialize
    timer:sleep(100),
    ok.

wait_for_completion(ExpectedJobs) ->
    wait_for_completion(ExpectedJobs, 0, 300).

wait_for_completion(ExpectedJobs, Iteration, MaxIterations) when
    Iteration >= MaxIterations
->
    io:format("Warning: Timeout waiting for jobs to complete~n"),
    ok;
wait_for_completion(ExpectedJobs, Iteration, MaxIterations) ->
    SQL =
        <<"SELECT COUNT(*) as count FROM dram_jobs WHERE state IN ('completed', 'cancelled', 'discarded')">>,
    case pgo:query(SQL, [], #{pool => ?DEFAULT_POOL, decode_opts => [return_rows_as_maps]}) of
        #{rows := [#{<<"count">> := Count}]} when Count >= ExpectedJobs ->
            ok;
        #{rows := [#{<<"count">> := Count}]} ->
            if
                Iteration rem 10 =:= 0 ->
                    io:format("Progress: ~p/~p jobs completed~n", [Count, ExpectedJobs]);
                true ->
                    ok
            end,
            timer:sleep(100),
            wait_for_completion(ExpectedJobs, Iteration + 1, MaxIterations);
        {error, Reason} ->
            io:format("Error checking completion: ~p~n", [Reason]),
            timer:sleep(100),
            wait_for_completion(ExpectedJobs, Iteration + 1, MaxIterations)
    end.

get_job_stats() ->
    SQL = <<"SELECT state, COUNT(*) as count FROM dram_jobs GROUP BY state">>,
    case pgo:query(SQL, [], #{pool => ?DEFAULT_POOL, decode_opts => [return_rows_as_maps]}) of
        #{rows := Rows} ->
            lists:foldl(
                fun(#{<<"state">> := State, <<"count">> := Count}, Acc) ->
                    case State of
                        <<"completed">> ->
                            maps:put(completed, Count, Acc);
                        <<"cancelled">> ->
                            maps:update_with(failed, fun(V) -> V + Count end, Count, Acc);
                        <<"discarded">> ->
                            maps:update_with(failed, fun(V) -> V + Count end, Count, Acc);
                        _ ->
                            maps:update_with(other, fun(V) -> V + Count end, Count, Acc)
                    end
                end,
                #{
                    completed => 0,
                    failed => 0,
                    other => 0
                },
                Rows
            );
        {error, _} ->
            #{
                completed => 0,
                failed => 0,
                other => 0
            }
    end.
