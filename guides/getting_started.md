# Getting Started with Dram

Dram is a PostgreSQL-backed job queue for Erlang/OTP applications. It provides reliable, distributed job processing with advanced features like execution deadlines, dead letter queues, and lifecycle hooks.

## Installation

Add dram to your `rebar.config` dependencies:

```erlang
{deps, [
    {dram, {git, "https://github.com/yourusername/dram.git", {branch, "main"}}}
]}.
```

## Quick Setup

### 1. Configure PostgreSQL Connection

Create or update `config/sys.config`:

```erlang
[
    {dram, [
        % PostgreSQL connection pool configuration
        {pool, #{
            host => "localhost",
            port => 5432,
            database => "myapp_dev",
            user => "postgres",
            password => "postgres",
            pool_size => 10
        }},

        % Queue configuration
        {queues, [
            {default, #{concurrency => 10}},
            {mailers, #{concurrency => 5}},
            {analytics, #{concurrency => 2}}
        ]},

        % Stager configuration (polls for available jobs)
        {stager, #{
            interval => 1000,  % Check every 1 second
            limit => 100       % Fetch up to 100 jobs per poll
        }},

        % Pruner configuration (cleans up old jobs)
        {pruner, #{
            interval => 60000,    % Run every 60 seconds
            max_age => 3600       % Delete completed jobs older than 1 hour
        }}
    ]}
].
```

### 2. Run Database Migrations

Dram includes database migrations to create the required tables:

```bash
# Start PostgreSQL (if using Docker)
make docker-up

# Compile and run migrations
make setup

# Or manually run migrations in the Erlang shell
rebar3 shell
> dram_migrations:up(dram).
```

This creates the `dram_jobs` table with all necessary columns and indices.

### 3. Start Dram in Your Application

Add dram to your application's supervision tree:

```erlang
-module(myapp_sup).
-behaviour(supervisor).

-export([start_link/0, init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    SupFlags = #{
        strategy => one_for_one,
        intensity => 10,
        period => 5
    },

    Children = [
        % Your application workers...

        % Add dram supervisor
        #{
            id => dram_sup,
            start => {dram_sup, start_link, []},
            type => supervisor,
            restart => permanent,
            shutdown => 5000
        }
    ],

    {ok, {SupFlags, Children}}.
```

Or start dram manually:

```erlang
% In your application start/2 callback
application:ensure_all_started(dram),
dram_sup:start_link().
```

## Your First Worker

### 1. Create a Worker Module

Workers implement the `dram_worker` behavior:

```erlang
-module(email_worker).
-behaviour(dram_worker).

-export([perform/1]).

%% Required callback - performs the job
perform(Job) ->
    #{args := #{to := To, subject := Subject, body := Body}} = Job,

    % Send email using your email service
    case send_email(To, Subject, Body) of
        ok ->
            {ok, #{sent_at => calendar:universal_time()}};
        {error, Reason} ->
            {error, Reason}
    end.

send_email(To, Subject, Body) ->
    % Your email sending logic here
    io:format("Sending email to ~s: ~s~n", [To, Subject]),
    ok.
```

### 2. Insert Jobs

```erlang
% Insert a job to be processed immediately
{ok, JobId} = dram:insert(email_worker, #{
    to => "user@example.com",
    subject => "Welcome!",
    body => "Thanks for signing up."
}).

% Insert with options
{ok, JobId} = dram:insert(email_worker, #{
    to => "user@example.com",
    subject => "Weekly Report",
    body => "Here is your report..."
}, #{
    queue => mailers,           % Use 'mailers' queue
    priority => 1,              % Higher priority (lower number = higher priority)
    max_attempts => 5,          % Retry up to 5 times on failure
    scheduled_at => {{2026, 1, 26}, {10, 0, 0}}  % Schedule for specific time
}).
```

### 3. Query Job Status

```erlang
% Get job by ID
{ok, Job} = dram:get_job(JobId).

% Check job state
State = maps:get(state, Job).
% States: <<"scheduled">>, <<"available">>, <<"executing">>,
%         <<"completed">>, <<"retryable">>, <<"cancelled">>, <<"discarded">>

% Get job errors (if any)
Errors = maps:get(errors, Job).
```

### 4. Cancel Jobs

```erlang
% Cancel a specific job
ok = dram:cancel_job(JobId).

% Cancel all jobs for a specific worker
ok = dram:cancel_all_jobs(email_worker).
```

## Job States

Jobs flow through the following states:

- **scheduled** - Job is waiting for its scheduled time
- **available** - Job is ready to be picked up by a worker
- **executing** - Job is currently being processed
- **completed** - Job finished successfully
- **retryable** - Job failed but has retries remaining
- **cancelled** - Job was manually cancelled
- **discarded** - Job exceeded max_attempts and will not retry

## Retry Behavior

When a job fails (worker returns `{error, Reason}`), dram automatically:

1. Increments the attempt counter
2. Stores the error in the job's `errors` array
3. Checks if `attempt < max_attempts`
4. If retries remain, calculates backoff delay and reschedules
5. If no retries remain, marks job as `discarded`

**Backoff Formula**: `attempt^4 + 15 + random(1-10)` seconds

Example backoff delays:
- Attempt 1: ~16-26 seconds
- Attempt 2: ~31-41 seconds
- Attempt 3: ~96-106 seconds
- Attempt 4: ~271-281 seconds

## Next Steps

- Learn about [Worker Lifecycle Hooks](workers.md) to add custom behavior
- Configure [Execution Deadlines](execution_deadlines.md) for time-sensitive jobs
- Set up a [Dead Letter Queue](dead_letter_queue.md) for handling discarded jobs
- Explore the [Architecture Guide](architecture.md) to understand how dram works
- See [Configuration Reference](configuration.md) for all available options
