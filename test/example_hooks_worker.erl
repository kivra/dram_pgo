-module(example_hooks_worker).
-behaviour(dram_worker).

%% Required callback
-export([perform/1]).

%% Optional callbacks
-export([before_process/1, after_process/2, on_error/2]).

-include_lib("kernel/include/logger.hrl").

%% Called before job execution
%% Returns ok to proceed, or {error, Reason} to fail immediately
before_process(Job) ->
    #{id := JobId, args := Args} = Job,
    ?LOG_INFO("Job ~p: Starting with args: ~p", [JobId, Args]),

    %% Example: Validate required arguments
    case maps:get(required_field, Args, undefined) of
        undefined ->
            {error, <<"Missing required_field in args">>};
        _ ->
            ok
    end.

%% Main job execution
%% Returns:
%%   ok - success with no result
%%   {ok, Result} - success with result
%%   {error, Reason} - error (will retry or discard)
%%   {cancel, Reason} - cancel the job
perform(Job) ->
    #{args := Args} = Job,

    %% Simulate some work based on args
    case maps:get(action, Args, compute) of
        compute ->
            %% Do computation and return result
            Input = maps:get(input, Args, 0),
            Result = Input * 2,
            {ok, #{output => Result, processed_at => erlang:system_time(second)}};
        sleep ->
            %% Sleep for a bit, no result
            Duration = maps:get(duration_ms, Args, 100),
            timer:sleep(Duration),
            ok;
        fail ->
            %% Intentionally fail for testing
            {error, <<"Intentional failure">>};
        crash ->
            %% Intentionally crash for testing exception handling
            error(intentional_crash)
    end.

%% Called after successful execution
%% Receives the job map and the result (null if perform returned ok)
after_process(Job, Result) ->
    #{id := JobId} = Job,
    ?LOG_INFO("Job ~p: Completed successfully with result: ~p", [JobId, Result]),
    ok.

%% Called when job fails (error return or exception)
%% Receives the job map and the error
on_error(Job, Error) ->
    #{id := JobId} = Job,
    ?LOG_ERROR("Job ~p: Failed with error: ~p", [JobId, Error]),
    ok.
