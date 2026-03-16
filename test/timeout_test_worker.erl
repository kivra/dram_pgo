-module(timeout_test_worker).
-behaviour(dram_worker).

-export([perform/1, on_timeout/1]).

%% Worker that sleeps to trigger timeout
perform(Job) ->
    #{args := Args} = Job,
    SleepMs = maps:get(sleep_ms, Args, 5000),
    timer:sleep(SleepMs),
    ok.

%% Hook called when job times out
on_timeout(Job) ->
    % Record timeout event in ETS for test verification
    case ets:whereis(test_results) of
        undefined ->
            ets:new(test_results, [named_table, public, bag]);
        _ ->
            ok
    end,
    ets:insert(test_results, {timeout_hook_called, maps:get(id, Job), erlang:timestamp()}),
    ok.
