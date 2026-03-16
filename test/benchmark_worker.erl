-module(benchmark_worker).

-export([perform/1]).

%% Simple benchmark worker that simulates work
%% Configure work duration via args: #{work_ms => integer()}
perform(#{args := Args}) ->
    % Get work duration (default 0ms for throughput testing)
    WorkMs = maps:get(work_ms, Args, 0),

    % Simulate work by sleeping
    if
        WorkMs > 0 ->
            timer:sleep(WorkMs);
        true ->
            ok
    end,

    ok.
