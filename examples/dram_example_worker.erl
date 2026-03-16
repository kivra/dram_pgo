-module(dram_example_worker).
-behaviour(dram_worker).

-export([perform/1]).

%% Example worker that processes jobs
perform(Job) ->
    #{args := Args} = Job,
    io:format("[~p] Processing job with args: ~p~n", [self(), Args]),

    % Simulate some work
    timer:sleep(1000),

    % Return success
    ok.
