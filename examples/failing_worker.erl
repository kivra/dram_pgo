-module(failing_worker).
-behaviour(dram_worker).

-export([perform/1]).

%% Example worker that always fails (for testing retry logic)
perform(Job) ->
    #{args := Args, attempt := Attempt} = Job,
    io:format("[~p] Attempt ~p failed for job with args: ~p~n", [self(), Attempt, Args]),

    % Return error to trigger retry
    {error, intentional_failure}.
