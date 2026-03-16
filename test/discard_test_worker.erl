-module(discard_test_worker).
-behaviour(dram_worker).

-export([perform/1, on_discard/2]).

%% Worker that always fails to trigger discard
perform(_Job) ->
    {error, <<"Intentional failure for discard testing">>}.

%% Hook called when job is discarded after max attempts
on_discard(Job, Errors) ->
    % Record discard event in ETS for test verification
    case ets:whereis(test_results) of
        undefined ->
            ets:new(test_results, [named_table, public, bag]);
        _ ->
            ok
    end,
    ets:insert(
        test_results,
        {discard_hook_called, maps:get(id, Job), length(Errors), erlang:timestamp()}
    ),
    ok.
