-module(dram_worker).

%% Required callback
-callback perform(Job :: map()) ->
    ok | {ok, Result :: term()} | {error, Reason :: term()} | {cancel, Reason :: term()}.

%% Optional lifecycle hooks
-callback before_process(Job :: map()) -> ok | {error, Reason :: term()}.
-callback after_process(Job :: map(), Result :: term()) -> ok.
-callback on_error(Job :: map(), Error :: term()) -> ok.
-callback on_timeout(Job :: map()) -> ok.
-callback on_discard(Job :: map(), Errors :: list()) -> ok.

%% Optional callbacks
-optional_callbacks([before_process/1, after_process/2, on_error/2, on_timeout/1, on_discard/2]).
