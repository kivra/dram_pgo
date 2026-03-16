# Getting Started with Dram

## Step-by-step walkthrough

### 1. Ensure PostgreSQL is running

```bash
# Check if postgres is running
pg_isready

# If not running, start it
# macOS (homebrew):
brew services start postgresql

# Linux (systemd):
sudo systemctl start postgresql
```

### 2. Create the database

```bash
createdb dram_dev
```

### 3. Start the Erlang shell

```bash
cd /path/to/dram
rebar3 shell
```

### 4. Start dram

Just start dram - it will automatically run migrations if needed:

```erlang
dram:start().
```

On first run, you'll see dram automatically:
1. Start the pgo pool
2. Detect that migrations haven't been run
3. Run migrations (create tables, indexes, triggers)
4. Start the application

You should see:
```
{ok,[pgo,dram]}
```

This automatically creates:
- `dram_jobs` table
- Database indexes
- PostgreSQL trigger for LISTEN/NOTIFY

### 5. Insert and process jobs

```erlang
% Insert a simple job
dram:insert(dram_example_worker, #{message => <<"Hello, Dram!">>}).

% You should see output:
% [<0.123.0>] Processing job with args: #{message => <<"Hello, Dram!">>}
```

### 6. Check job status in database

```erlang
pgo:query("SELECT id, worker, state, attempt FROM dram_jobs ORDER BY id DESC LIMIT 5",
          [], #{decode_opts => [return_rows_as_maps]}).
```

### 7. Test retry logic with a failing worker

```erlang
% Insert a job that will fail
dram:insert(failing_worker, #{test => true}).

% Watch it retry with backoff
% Check the errors in database:
pgo:query("SELECT id, state, attempt, errors FROM dram_jobs WHERE worker = 'failing_worker' ORDER BY id DESC LIMIT 1",
          [], #{decode_opts => [return_rows_as_maps]}).
```

### 8. Test scheduled jobs

```erlang
% Schedule a job for 5 seconds from now
Now = calendar:universal_time(),
FutureSeconds = calendar:datetime_to_gregorian_seconds(Now) + 5,
FutureTime = calendar:gregorian_seconds_to_datetime(FutureSeconds),

dram:insert(dram_example_worker,
            #{message => <<"Future job!">>},
            #{scheduled_at => FutureTime}).

% Wait 5 seconds and you'll see it execute
```

### 9. Queue management

```erlang
% Check queue status
dram_queue:status(<<"default">>).
% Returns: #{limit => 10, paused => false, queue => <<"default">>, running => 0}

% Pause a queue
dram:pause_queue(<<"default">>).

% Insert a job while paused
dram:insert(dram_example_worker, #{message => <<"Paused">>}).
% Job won't execute yet

% Resume the queue
dram:resume_queue(<<"default">>).
% Job executes now
```

## Common Issues

### Database connection error

If you see:
```
ERROR: Failed to connect to database: ...
```

Check your `config/sys.config` pgo pool configuration:
- Is the database created?
- Are the credentials correct?
- Is PostgreSQL running?

### Table already exists

If migrations fail with "table already exists", you can:
```erlang
% Drop and recreate
dram_migrations:down(default).
dram_migrations:up(default).
```

### Jobs not processing

1. Check if dram is running: `application:which_applications().`
2. Check queue status: `dram_queue:status(<<"default">>).`
3. Check if queue is paused: If `paused => true`, run `dram:resume_queue(<<"default">>).`
4. Check database for jobs: `pgo:query("SELECT * FROM dram_jobs WHERE state = 'available'", [], #{decode_opts => [return_rows_as_maps]}).`
