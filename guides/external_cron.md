# Using External Cron with Dram

Dram does not include a built-in cron scheduler. Instead, use system cron or other scheduling tools to trigger dram workers at specific intervals.

This approach:
- **Keeps dram focused** - Core job queue functionality only
- **Leverages battle-tested tools** - Unix cron, systemd timers, Kubernetes CronJobs
- **Simpler architecture** - No leader election or distributed cron coordination needed
- **More flexible** - Use any scheduling system you prefer

## Using System Crontab

### Option 1: Shell Script Trigger

Create a script that inserts jobs:

```bash
#!/bin/bash
# /usr/local/bin/dram-daily-report.sh

cd /opt/myapp
erl -noshell -pa _build/default/lib/*/ebin \
    -eval "application:ensure_all_started(dram), \
           dram:insert(daily_report_worker, #{date => date()}), \
           init:stop()."
```

Add to crontab:
```bash
# Daily report at 2 AM
0 2 * * * /usr/local/bin/dram-daily-report.sh
```

### Option 2: Remote Shell via Cookie

If your Erlang node is running:

```bash
#!/bin/bash
# Connect to running node and insert job

erl -noshell -name trigger@localhost -setcookie myapp_cookie \
    -eval "
        rpc:call('myapp@localhost', dram, insert,
                 [daily_report_worker, #{date => date()}]),
        init:stop()."
```

### Option 3: HTTP Endpoint

Expose an HTTP endpoint in your application:

```erlang
% In your web handler
handle_cron_trigger(Req, State) ->
    % Authenticate the request
    case authenticate_cron(Req) of
        ok ->
            dram:insert(scheduled_worker, #{
                triggered_at => calendar:universal_time()
            }),
            {ok, Req, State};
        {error, unauthorized} ->
            {401, Req, State}
    end.
```

Trigger via curl in crontab:
```bash
0 * * * * curl -X POST -H "X-Cron-Secret: $SECRET" http://localhost:8080/cron/hourly
```

## Using Systemd Timers

Create a service file:

```ini
# /etc/systemd/system/dram-daily-report.service
[Unit]
Description=Dram Daily Report Job

[Service]
Type=oneshot
User=myapp
WorkingDirectory=/opt/myapp
ExecStart=/usr/local/bin/dram-daily-report.sh
```

Create a timer file:
```ini
# /etc/systemd/system/dram-daily-report.timer
[Unit]
Description=Run daily report at 2 AM

[Timer]
OnCalendar=daily 02:00
Persistent=true

[Install]
WantedBy=timers.target
```

Enable the timer:
```bash
systemctl enable dram-daily-report.timer
systemctl start dram-daily-report.timer
```

## Using Kubernetes CronJobs

```yaml
apiVersion: batch/v1
kind: CronJob
metadata:
  name: dram-daily-report
spec:
  schedule: "0 2 * * *"
  jobTemplate:
    spec:
      template:
        spec:
          containers:
          - name: trigger
            image: myapp:latest
            command:
            - /bin/bash
            - -c
            - |
              erl -noshell -name trigger -setcookie ${ERLANG_COOKIE} \
                  -eval "rpc:call('myapp@myapp-service', dram, insert,
                                 [daily_report_worker, #{}]), init:stop()."
          restartPolicy: OnFailure
```

## Self-Rescheduling Pattern

For jobs that need to run periodically, workers can reschedule themselves:

```erlang
-module(hourly_cleanup_worker).
-behaviour(dram_worker).

-export([perform/1]).

perform(Job) ->
    % Do cleanup work
    cleanup_temp_files(),

    % Schedule next run (1 hour from now)
    NextRun = calendar:datetime_to_gregorian_seconds(calendar:universal_time()) + 3600,
    NextTime = calendar:gregorian_seconds_to_datetime(NextRun),

    dram:insert(?MODULE, #{}, #{scheduled_at => NextTime}),
    ok.
```

Start the cycle once:
```erlang
% On application startup
dram:insert(hourly_cleanup_worker, #{}).
```

## Best Practices

### 1. Use Idempotent Workers

Cron jobs may trigger multiple times (retries, clock issues):

```erlang
perform(Job) ->
    #{args := #{date := Date}} = Job,

    % Check if report already exists
    case report_db:exists(Date) of
        true ->
            ok;  % Already processed
        false ->
            generate_report(Date),
            report_db:mark_complete(Date)
    end.
```

### 2. Use Unique Jobs

Prevent duplicate jobs from cron overlap:

```erlang
% In cron trigger script
dram:insert(daily_report_worker, #{date => today()}, #{
    unique => true  % Won't insert if job already queued
}).
```

### 3. Monitor Cron Triggers

Log when jobs are triggered:

```erlang
perform(Job) ->
    logger:info("Cron-triggered job started", #{
        worker => ?MODULE,
        args => maps:get(args, Job)
    }),
    do_work(Job).
```

### 4. Handle Cron Failures

Use dead letter queue for cron jobs that fail:

```erlang
-export([perform/1, on_discard/2]).

on_discard(Job, Errors) ->
    % Alert if daily report fails
    alerting:send_alert(#{
        title => "Daily cron job failed",
        worker => ?MODULE,
        errors => Errors
    }),
    ok.
```

## Comparison with Built-in Cron

| Feature | External Cron | Built-in Cron |
|---------|--------------|---------------|
| **Complexity** | Simple (uses existing tools) | Complex (needs leader election) |
| **Dependencies** | System cron/systemd | None |
| **Distributed** | Requires coordination | Handled automatically |
| **Flexibility** | Any scheduling tool | Limited to plugin config |
| **Debugging** | Standard cron logs | Application logs only |

**Recommendation:** Use external cron for simplicity and reliability. Only consider built-in cron if you need dynamic schedule changes or distributed coordination.

## Next Steps

- Review [Workers Guide](workers.md) for implementing cron-triggered workers
- See [Dead Letter Queue](dead_letter_queue.md) for handling failed cron jobs
- Read [Configuration Reference](configuration.md) for unique job options
