-module(test_workers).

%% Test worker implementations for testing

-export([
    success_worker/1,
    failing_worker/1,
    slow_worker/1,
    counter_worker/1,
    timeout_worker/1,
    timeout_hook_worker/1,
    discard_hook_worker/1
]).

%% Success worker - always succeeds
success_worker(Job) ->
    #{args := Args} = Job,
    % Store execution in ETS for verification
    case ets:whereis(test_results) of
        undefined ->
            ets:new(test_results, [named_table, public, bag]);
        _ ->
            ok
    end,
    ets:insert(test_results, {success, maps:get(id, Job), Args, erlang:timestamp()}),
    ok.

%% Failing worker - always fails
failing_worker(Job) ->
    #{args := Args} = Job,
    case ets:whereis(test_results) of
        undefined ->
            ets:new(test_results, [named_table, public, bag]);
        _ ->
            ok
    end,
    ets:insert(test_results, {failed, maps:get(id, Job), Args, erlang:timestamp()}),
    {error, <<"Worker failed intentionally">>}.

%% Slow worker - takes time to complete
slow_worker(Job) ->
    #{args := Args} = Job,
    SleepMs = maps:get(sleep_ms, Args, 500),
    timer:sleep(SleepMs),
    case ets:whereis(test_results) of
        undefined ->
            ets:new(test_results, [named_table, public, bag]);
        _ ->
            ok
    end,
    ets:insert(test_results, {slow, maps:get(id, Job), SleepMs, erlang:timestamp()}),
    ok.

%% Counter worker - increments a counter
counter_worker(Job) ->
    #{args := Args} = Job,
    case ets:whereis(test_counters) of
        undefined ->
            ets:new(test_counters, [named_table, public, set]);
        _ ->
            ok
    end,

    CounterName = maps:get(counter, Args, default),
    Current =
        case ets:lookup(test_counters, CounterName) of
            [{CounterName, Val}] ->
                Val;
            [] ->
                0
        end,

    NewVal = Current + 1,
    ets:insert(test_counters, {CounterName, NewVal}),
    ok.

%% Timeout worker - sleeps longer than deadline (for timeout testing)
timeout_worker(Job) ->
    #{args := Args} = Job,
    SleepMs = maps:get(sleep_ms, Args, 5000),
    timer:sleep(SleepMs),
    case ets:whereis(test_results) of
        undefined ->
            ets:new(test_results, [named_table, public, bag]);
        _ ->
            ok
    end,
    ets:insert(test_results, {timeout_completed, maps:get(id, Job), erlang:timestamp()}),
    ok.

%% Timeout hook worker - records when timeout hook is called
timeout_hook_worker(Job) ->
    #{args := Args} = Job,
    SleepMs = maps:get(sleep_ms, Args, 5000),
    timer:sleep(SleepMs),
    ok.

%% Discard hook worker - records when discard hook is called
discard_hook_worker(Job) ->
    #{args := Args} = Job,
    case maps:get(should_fail, Args, true) of
        true ->
            {error, <<"Intentional failure for discard testing">>};
        false ->
            ok
    end.
