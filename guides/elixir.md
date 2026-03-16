# Using Dram from Elixir

Dram is an Erlang library, but it works seamlessly with Elixir applications. This guide shows you how to use Dram in your Elixir projects.

## Why Use Dram from Elixir?

- **Native Erlang performance** - No overhead from Elixir abstractions
- **Simple and focused** - Essential job queue features without enterprise bloat
- **Compatible** - Works alongside existing Elixir code
- **Rate limiting** - Built-in global rate limiting
- **No vendor lock-in** - PostgreSQL-backed, open source

## Installation

### 1. Add Dram to Dependencies

In your `mix.exs`:

```elixir
defp deps do
  [
    {:dram, git: "https://github.com/yourusername/dram.git", branch: "main"},
    # Optional: For Prometheus metrics
    {:prometheus, "~> 4.11"},
    {:prometheus_ex, "~> 3.0"},
    # Optional: For OpenTelemetry
    {:opentelemetry_api, "~> 1.0"}
  ]
end
```

### 2. Configure Dram

In `config/config.exs`:

```elixir
config :dram,
  # PostgreSQL connection pool
  pool: %{
    pool_name: :dram,
    pool_size: 10,
    host: "localhost",
    port: 5432,
    database: "my_app_dev",
    user: "postgres",
    password: "postgres"
  },
  # Job queues
  queues: [
    {:default, %{limit: 10}},
    {:email, %{
      limit: 50,
      rate_limit: %{allowed: 100, per: 60}  # 100 emails/minute
    }},
    {:background, %{limit: 5}}
  ],
  # Stager (job state transitions)
  stager: %{interval: 1000},
  # Pruner (cleanup old jobs)
  pruner: %{
    interval: 60_000,   # Run every 60 seconds
    max_age: 3600       # Delete jobs older than 1 hour
  },
  # Dead letter queue
  dlq: %{
    enabled: true,
    queue: "dead_letter",
    reinsert: true
  }
```

For production, use environment-based config in `config/runtime.exs`:

```elixir
import Config

if config_env() == :prod do
  config :dram,
    pool: %{
      pool_size: String.to_integer(System.get_env("POOL_SIZE") || "20"),
      host: System.get_env("DATABASE_HOST"),
      port: String.to_integer(System.get_env("DATABASE_PORT") || "5432"),
      database: System.get_env("DATABASE_NAME"),
      user: System.get_env("DATABASE_USER"),
      password: System.get_env("DATABASE_PASSWORD")
    }
end
```

### 3. Create Database

```bash
mix ecto.create
# OR if not using Ecto:
createdb my_app_dev
```

### 4. Add to Application Supervision Tree

In `lib/my_app/application.ex`:

```elixir
defmodule MyApp.Application do
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      # Start Dram (it will run migrations automatically)
      %{
        id: :dram,
        start: {:dram, :start, []}
      },
      # Your other supervisors...
      MyApp.Repo,
      MyAppWeb.Endpoint
    ]

    opts = [strategy: :one_for_one, name: MyApp.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
```

## Creating Workers

Workers are modules that implement the `dram_worker` behavior.

### Basic Worker

Create a file `lib/my_app/workers/email_worker.ex`:

```elixir
defmodule MyApp.Workers.EmailWorker do
  @moduledoc """
  Worker for sending emails asynchronously.
  """

  @behaviour :dram_worker

  @impl :dram_worker
  def perform(job) do
    %{args: %{"to" => to, "subject" => subject, "body" => body}} = job

    # Send email
    case MyApp.Mailer.send_email(to, subject, body) do
      {:ok, _} ->
        :ok

      {:error, :rate_limited} ->
        # Will retry with exponential backoff
        {:error, "Rate limit exceeded"}

      {:error, :invalid_email} ->
        # Won't retry - discard immediately
        {:cancel, "Invalid email address"}

      {:error, reason} ->
        {:error, inspect(reason)}
    end
  end
end
```

### Worker with Lifecycle Hooks

```elixir
defmodule MyApp.Workers.DataProcessingWorker do
  @behaviour :dram_worker

  require Logger

  @impl :dram_worker
  def perform(job) do
    %{args: %{"file_path" => path}} = job

    # Process file
    path
    |> File.read!()
    |> process_data()
    |> save_results()

    {:ok, %{rows_processed: 1000}}
  end

  # Optional: Called before perform/1
  def before_process(job) do
    %{args: %{"file_path" => path}} = job

    if File.exists?(path) do
      :ok
    else
      {:error, "File not found: #{path}"}
    end
  end

  # Optional: Called after successful perform/1
  def after_process(job, result) do
    Logger.info("Job #{job.id} completed: #{inspect(result)}")
    :ok
  end

  # Optional: Called when job fails or errors
  def on_error(job, error) do
    Logger.error("Job #{job.id} failed: #{inspect(error)}")
    # Could send alert, increment error counter, etc.
    :ok
  end

  # Optional: Called when job exceeds deadline
  def on_timeout(job) do
    Logger.warning("Job #{job.id} timed out")
    :ok
  end

  # Optional: Called when job is discarded (max attempts exceeded)
  def on_discard(job, error) do
    Logger.error("Job #{job.id} discarded after max attempts: #{inspect(error)}")
    # Could send alert, store in separate table, etc.
    :ok
  end

  defp process_data(data), do: data  # Your processing logic
  defp save_results(data), do: :ok   # Your save logic
end
```

## Inserting Jobs

### From Elixir Code

```elixir
# Simple job insertion
{:ok, job_id} = :dram.insert(:email_worker, %{
  to: "user@example.com",
  subject: "Welcome!",
  body: "Welcome to our service"
})

# With options
{:ok, job_id} = :dram.insert(
  :email_worker,
  %{to: "user@example.com", subject: "Alert", body: "Important message"},
  %{
    queue: "email",
    priority: 1,                    # 0-9, lower = higher priority
    max_attempts: 5,
    scheduled_at: {{2024, 3, 15}, {14, 30, 0}},  # Erlang datetime tuple
    meta: %{user_id: 123}
  }
)

# Bulk insertion (efficient for many jobs)
jobs = [
  {:email_worker, %{to: "user1@example.com"}},
  {:email_worker, %{to: "user2@example.com"}, %{priority: 1}},
  {:email_worker, %{to: "user3@example.com"}}
]

{:ok, job_ids} = :dram.insert_all(jobs)
```

### Scheduled Jobs

```elixir
# Schedule for specific time
future_time = DateTime.utc_now() |> DateTime.add(3600, :second)
erlang_datetime = future_time |> DateTime.to_naive() |> NaiveDateTime.to_erl()

:dram.insert(
  :reminder_worker,
  %{message: "Don't forget!"},
  %{scheduled_at: erlang_datetime}
)

# Or use Elixir helper
defmodule MyApp.Jobs do
  def schedule_in(worker, args, seconds) do
    future = DateTime.utc_now() |> DateTime.add(seconds, :second)
    scheduled_at = future |> DateTime.to_naive() |> NaiveDateTime.to_erl()

    :dram.insert(worker, args, %{scheduled_at: scheduled_at})
  end
end

# Use it
MyApp.Jobs.schedule_in(:cleanup_worker, %{resource_id: 123}, 3600)
```

### With Execution Deadlines (Timeouts)

```elixir
# Job must complete within 30 seconds
deadline = DateTime.utc_now() |> DateTime.add(30, :second)
deadline_iso = DateTime.to_iso8601(deadline)

:dram.insert(
  :time_sensitive_worker,
  %{data: "important"},
  %{meta: %{deadline: deadline_iso}}
)
```

## Rate Limiting Examples

### Email Queue (100 emails per minute)

```elixir
# In config.exs
config :dram,
  queues: [
    {:email, %{
      limit: 50,                          # 50 concurrent workers
      rate_limit: %{allowed: 100, per: 60}  # 100 jobs/minute max
    }}
  ]

# In your code
:dram.insert(:email_worker, %{to: "user@example.com"}, %{queue: "email"})
```

### API Queue (1000 requests per hour)

```elixir
config :dram,
  queues: [
    {:api_calls, %{
      limit: 10,
      rate_limit: %{allowed: 1000, per: 3600}  # 1000 requests/hour
    }}
  ]

# Use it
:dram.insert(:api_worker, %{endpoint: "/users"}, %{queue: "api_calls"})
```

### Burst-Friendly Queue

```elixir
config :dram,
  queues: [
    {:image_processing, %{
      limit: 20,
      rate_limit: %{allowed: 500, per: 60}  # Allow bursts up to 500, avg 500/min
    }}
  ]
```

## Queue Management

### From Elixir Console (IEx)

```elixir
# Pause a queue
:dram.pause_queue("email")

# Resume a queue
:dram.resume_queue("email")

# Check queue status
{:ok, status} = :dram_queue.status("email")
# => %{
#      queue: "email",
#      limit: 50,
#      running: 23,
#      paused: false,
#      rate_limit: %{allowed: 100, per: 60, current_tokens: 47}
#    }

# Get a specific job
{:ok, job} = :dram.get_job(123)

# Cancel a job
:dram.cancel_job(123)
```

## Working with Results

### In Phoenix Controllers

```elixir
defmodule MyAppWeb.UserController do
  use MyAppWeb, :controller

  def create(conn, %{"user" => user_params}) do
    # Create user synchronously
    {:ok, user} = Accounts.create_user(user_params)

    # Send welcome email asynchronously
    {:ok, _job_id} = :dram.insert(
      :welcome_email_worker,
      %{user_id: user.id, email: user.email},
      %{queue: "email"}
    )

    conn
    |> put_flash(:info, "User created successfully")
    |> redirect(to: ~p"/users/#{user.id}")
  end
end
```

### In Ecto Callbacks

```elixir
defmodule MyApp.Accounts.User do
  use Ecto.Schema

  schema "users" do
    field :email, :string
    field :name, :string
    timestamps()
  end

  # After insert callback
  def __after_insert__(user) do
    # Queue welcome email
    :dram.insert(
      :welcome_email_worker,
      %{user_id: user.id},
      %{queue: "email", priority: 1}
    )

    user
  end
end
```

## Dead Letter Queue

### Handling Failed Jobs

```elixir
defmodule MyApp.Workers.DLQInspector do
  @behaviour :dram_worker

  @impl :dram_worker
  def perform(job) do
    # This worker processes jobs that have been moved to DLQ
    %{args: original_args, meta: meta} = job

    # Log the failure
    IO.inspect(original_args, label: "Failed job args")
    IO.inspect(meta, label: "Failed job meta")

    # Send alert, store in separate table, etc.

    :ok
  end
end
```

### Manually Retry DLQ Jobs

```elixir
# List all DLQ jobs
{:ok, dlq_jobs} = :dram.list_dead_letter_jobs()

# Retry a specific job
:dram.retry_dead_letter_job(job_id)

# Delete a DLQ job permanently
:dram.delete_dead_letter_job(job_id)
```

## Testing

### In ExUnit Tests

```elixir
defmodule MyApp.Workers.EmailWorkerTest do
  use ExUnit.Case, async: true

  alias MyApp.Workers.EmailWorker

  describe "perform/1" do
    test "sends email successfully" do
      job = %{
        id: 1,
        args: %{
          "to" => "test@example.com",
          "subject" => "Test",
          "body" => "Test body"
        }
      }

      assert :ok = EmailWorker.perform(job)
    end

    test "returns error for invalid email" do
      job = %{
        id: 1,
        args: %{
          "to" => "invalid",
          "subject" => "Test",
          "body" => "Test body"
        }
      }

      assert {:cancel, _reason} = EmailWorker.perform(job)
    end
  end
end
```

### Integration Tests with Database

```elixir
defmodule MyApp.Jobs.IntegrationTest do
  use MyApp.DataCase

  setup do
    # Start Dram for testing
    :ok = :dram.start()
    :ok = :dram.run_migrations()

    on_exit(fn ->
      # Cleanup
      :application.stop(:dram)
    end)

    :ok
  end

  test "job is processed successfully" do
    {:ok, job_id} = :dram.insert(:test_worker, %{data: "test"})

    # Wait for job to complete
    Process.sleep(100)

    {:ok, job} = :dram.get_job(job_id)
    assert job.state == "completed"
  end
end
```

## Monitoring (Prometheus + Grafana)

### Add Prometheus Exporter

In `mix.exs`:

```elixir
defp deps do
  [
    {:dram, ...},
    {:prometheus_ex, "~> 3.0"},
    {:prometheus_plugs, "~> 1.1"}  # If using Phoenix
  ]
end
```

In your Phoenix endpoint (`lib/my_app_web/endpoint.ex`):

```elixir
defmodule MyAppWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :my_app

  # Add metrics endpoint
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]

  # Prometheus metrics endpoint
  plug PrometheusEx.PlugExporter

  # Your other plugs...
end
```

Now metrics are available at `http://localhost:4000/metrics`

### Available Metrics

All Dram Prometheus metrics are automatically exported:

- `dram_job_insert_total` - Jobs inserted
- `dram_job_complete_total` - Jobs completed
- `dram_job_fail_total` - Jobs failed
- `dram_queue_rate_limited_total` - Rate limiting events
- And many more (see [Grafana README](../grafana/README.md))

## Common Patterns

### Batch Processing

```elixir
defmodule MyApp.Jobs.BatchImport do
  def import_csv(file_path) do
    # Read CSV and create jobs for each row
    file_path
    |> File.stream!()
    |> CSV.decode(headers: true)
    |> Stream.map(fn {:ok, row} ->
      {:process_row_worker, %{data: row}}
    end)
    |> Stream.chunk_every(100)  # Batch in chunks of 100
    |> Enum.each(fn batch ->
      :dram.insert_all(batch)
    end)
  end
end
```

### Retry with Custom Backoff

```elixir
defmodule MyApp.Workers.RetryableWorker do
  @behaviour :dram_worker

  @impl :dram_worker
  def perform(job) do
    case do_work(job) do
      :ok ->
        :ok

      {:error, :temporary} ->
        # Let Dram handle retry with exponential backoff
        {:error, "Temporary failure"}

      {:error, :permanent} ->
        # Don't retry
        {:cancel, "Permanent failure"}
    end
  end

  defp do_work(_job), do: :ok
end
```

### Worker Composition

```elixir
defmodule MyApp.Workers.CompositeWorker do
  @behaviour :dram_worker

  @impl :dram_worker
  def perform(job) do
    %{args: %{"task_type" => task_type}} = job

    case task_type do
      "email" -> MyApp.Workers.EmailWorker.perform(job)
      "sms" -> MyApp.Workers.SMSWorker.perform(job)
      "push" -> MyApp.Workers.PushWorker.perform(job)
      _ -> {:cancel, "Unknown task type"}
    end
  end
end
```

## Troubleshooting

### Worker Module Not Found

If you see `Worker module not found` errors:

```elixir
# Make sure the worker module is compiled
mix compile

# Ensure the module name matches what you're passing to :dram.insert
# Elixir module names are atoms: MyApp.Workers.EmailWorker
# But pass to Dram as: :email_worker (snake_case atom)
```

### Jobs Not Processing

```elixir
# Check if Dram is started
:application.which_applications()
# Should include {:dram, ...}

# Check queue status
:dram_queue.status("default")

# Check if queue is paused
:dram.resume_queue("default")
```

### Database Connection Issues

```elixir
# Test database connection
:pgo.query("SELECT 1", [], pool: :dram)

# Check pool configuration
Application.get_env(:dram, :pool)
```

## Additional Resources

- [Getting Started Guide](getting_started.md)
- [Workers and Lifecycle Hooks](workers.md)
- [Configuration Reference](configuration.md)
- [Execution Deadlines](execution_deadlines.md)
- [Dead Letter Queue](dead_letter_queue.md)
- [Grafana Dashboard](../grafana/README.md)
