-module(dram_sup).

-behaviour(supervisor).

-export([start_link/0, init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    SupFlags =
        #{
            strategy => one_for_one,
            intensity => 10,
            period => 10
        },

    Children =
        % Queue supervisor - manages individual queue processes
        [
            #{
                id => dram_queue_sup,
                start => {dram_queue_sup, start_link, []},
                restart => permanent,
                shutdown => infinity,
                type => supervisor,
                modules => [dram_queue_sup]
            },
            % Stager - transitions jobs between states
            #{
                id => dram_stager,
                start => {dram_stager, start_link, []},
                restart => permanent,
                shutdown => 5000,
                type => worker,
                modules => [dram_stager]
            },
            % Pruner - cleans up old jobs
            #{
                id => dram_pruner,
                start => {dram_pruner, start_link, []},
                restart => permanent,
                shutdown => 5000,
                type => worker,
                modules => [dram_pruner]
            },
            % Notifier - handles LISTEN/NOTIFY
            #{
                id => dram_notifier,
                start => {dram_notifier, start_link, []},
                restart => permanent,
                shutdown => 5000,
                type => worker,
                modules => [dram_notifier]
            }
        ],

    {ok, {SupFlags, Children}}.
