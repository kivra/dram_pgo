# Dram Test Suite

This directory contains comprehensive tests for the Dram job processing system.

## Test Files

### 1. dram_basic_tests.erl
Basic unit tests for core functionality:
- Job creation with `dram_job:new/2` and `dram_job:new/3`
- Job configuration options (queue, priority, max_attempts)
- Backoff calculation algorithm verification

```bash
rebar3 eunit --module=dram_basic_tests
```

### 2. dram_integration_tests.erl
Database integration tests covering:
- **Job Insertion**: Insert jobs with various configurations
- **Job Lifecycle**: Complete, cancel, and fail jobs
- **Job Fetching**: Fetch available jobs with queue filtering and priority ordering
- **Edge Cases**:
  - Max attempts exceeded (job gets discarded after exhausting retries)
  - Empty args (jobs with no arguments)
  - Worker does not exist (handling non-existent worker modules)
- Uses the `dram_integration_tests` module as a test worker implementation

```bash
rebar3 eunit --module=dram_integration_tests
```

### 3. dram_e2e_tests.erl
End-to-end tests that start the full Dram application:
- Full application startup and job execution
- Multiple concurrent jobs processing
- Scheduled jobs with stager integration
- **Edge Cases**:
  - Scheduled in the past (jobs with past timestamps execute immediately)
  - Pause prevents new jobs (paused queues don't process jobs until resumed)
- Uses the `dram_e2e_tests` module as a test worker

```bash
rebar3 eunit --module=dram_e2e_tests
```

### 4. test_workers.erl
Reusable test worker implementations:
- `success_worker/1` - Always succeeds
- `failing_worker/1` - Always fails with error
- `slow_worker/1` - Simulates slow processing
- `counter_worker/1` - Increments a counter (for concurrency testing)

### 5. dram_proper_tests.erl
Property-based tests using PropEr that verify invariants across many randomly generated inputs:
- **Job insertion preserves data**: Worker, queue, priority, and max_attempts are correctly stored
- **Priority ordering**: Jobs are fetched in ascending priority order
- **Job count conservation**: No jobs are lost or duplicated during operations
- **Backoff increases**: Backoff calculation is positive and increases with attempt number
- **Terminal state transitions**: Jobs can transition to completed and cancelled states
- **Queue isolation**: Fetching from one queue doesn't return jobs from another
- **Max attempts bounds**: Max attempts are constrained to valid range (1-20)
- **Priority bounds**: Priority is constrained to valid range (0-9)
- **Fetch marks executing**: Fetched jobs are marked as executing with incremented attempt
- **Args JSON roundtrip**: Job arguments survive encoding/decoding through database

```bash
rebar3 eunit --module=dram_proper_tests
```

## Prerequisites

Before running tests, ensure you have created the test database:

```bash
createdb dram_test
```

## Running All Tests

```bash
# Run all tests
rebar3 eunit

# Run specific test module
rebar3 eunit --module=dram_integration_tests

# Run with verbose output
rebar3 eunit --verbose
```

## Test Database

All tests use the `dram_test` pool and database:
- **Host**: localhost
- **Port**: 5432
- **Database**: dram_test
- **User**: postgres
- **Password**: postgres

Tests automatically:
1. Check database connectivity and provide helpful error messages
2. Run migrations before tests
3. Clean up data after each test fixture

## Writing New Tests

### Worker Implementation

Test workers should implement the `dram_worker` behavior:

```erlang
-behaviour(dram_worker).
-export([perform/1]).

perform(Job) ->
    #{args := Args} = Job,
    % Your test logic here
    ok.  % or {error, Reason} or {cancel, Reason}
```

### Test Structure

Use EUnit's setup/cleanup fixtures:

```erlang
my_test_() ->
    {setup,
     fun setup/0,
     fun cleanup/1,
     fun(_) ->
         [
          ?_test(test_something()),
          ?_test(test_something_else())
         ]
     end}.
```

### Best Practices

1. **Clean state**: Each test should start with a clean database
2. **Timeouts**: Use `{timeout, Seconds, TestFun}` for async tests
3. **ETS tables**: Clean up ETS tables in cleanup functions
4. **Database queries**: Use test pool constant `?TEST_POOL`
5. **Error messages**: Provide helpful messages if database doesn't exist

## Troubleshooting

### Database doesn't exist
```
ERROR: Test database 'dram_test' does not exist!
Please create it with: createdb dram_test
```

### Connection refused
Check if PostgreSQL is running:
```bash
pg_isready
```

### Authentication failed
Update credentials in test setup functions if your PostgreSQL uses different authentication.
