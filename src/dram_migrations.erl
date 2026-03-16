-module(dram_migrations).

-export([up/1, down/1]).

%% Run migrations (create tables and triggers)
up(PoolName) ->
    create_jobs_table(PoolName),
    create_indexes(PoolName),
    add_result_column(PoolName),
    create_notify_trigger(PoolName),
    ok.

%% Rollback migrations (drop tables)
down(PoolName) ->
    drop_notify_trigger(PoolName),
    drop_jobs_table(PoolName),
    ok.

%% Private functions

create_jobs_table(PoolName) ->
    SQL =
        <<
            "\n"
            "        CREATE TABLE IF NOT EXISTS dram_jobs (\n"
            "            id BIGSERIAL PRIMARY KEY,\n"
            "            worker TEXT NOT NULL,\n"
            "            queue TEXT NOT NULL DEFAULT 'default',\n"
            "            args JSONB NOT NULL DEFAULT '{}',\n"
            "            state TEXT NOT NULL CHECK (state IN ('scheduled', 'available', 'executing', 'completed', 'retryable', 'cancelled', 'discarded')),\n"
            "            priority INTEGER NOT NULL DEFAULT 0 CHECK (priority >= 0 AND priority <= 9),\n"
            "            attempt INTEGER NOT NULL DEFAULT 0,\n"
            "            max_attempts INTEGER NOT NULL DEFAULT 20,\n"
            "            errors JSONB[] NOT NULL DEFAULT '{}',\n"
            "            scheduled_at TIMESTAMP NOT NULL DEFAULT NOW(),\n"
            "            attempted_at TIMESTAMP,\n"
            "            completed_at TIMESTAMP,\n"
            "            discarded_at TIMESTAMP,\n"
            "            cancelled_at TIMESTAMP,\n"
            "            inserted_at TIMESTAMP NOT NULL DEFAULT NOW(),\n"
            "            meta JSONB NOT NULL DEFAULT '{}'\n"
            "        )\n"
            "    "
        >>,
    execute(PoolName, SQL).

create_indexes(PoolName) ->
    SQL1 =
        <<
            "CREATE INDEX IF NOT EXISTS dram_jobs_fetch_idx\n"
            "              ON dram_jobs (state, queue, priority, scheduled_at)"
        >>,
    SQL2 =
        <<
            "CREATE INDEX IF NOT EXISTS dram_jobs_queue_state_idx\n"
            "              ON dram_jobs (queue, state)"
        >>,
    execute(PoolName, SQL1),
    execute(PoolName, SQL2).

add_result_column(PoolName) ->
    SQL = <<"ALTER TABLE dram_jobs ADD COLUMN IF NOT EXISTS result JSONB DEFAULT NULL">>,
    execute(PoolName, SQL).

create_notify_trigger(PoolName) ->
    FunctionSQL =
        <<
            "\n"
            "        CREATE OR REPLACE FUNCTION dram_jobs_notify()\n"
            "        RETURNS TRIGGER AS $$\n"
            "        BEGIN\n"
            "            PERFORM pg_notify('dram_' || NEW.queue, '');\n"
            "            RETURN NEW;\n"
            "        END;\n"
            "        $$ LANGUAGE plpgsql\n"
            "    "
        >>,
    DropTriggerSQL = <<"DROP TRIGGER IF EXISTS dram_jobs_insert_notify ON dram_jobs">>,
    CreateTriggerSQL =
        <<
            "\n"
            "        CREATE TRIGGER dram_jobs_insert_notify\n"
            "        AFTER INSERT ON dram_jobs\n"
            "        FOR EACH ROW\n"
            "        EXECUTE FUNCTION dram_jobs_notify()\n"
            "    "
        >>,
    execute(PoolName, FunctionSQL),
    execute(PoolName, DropTriggerSQL),
    execute(PoolName, CreateTriggerSQL).

drop_notify_trigger(PoolName) ->
    SQL = <<"DROP TRIGGER IF EXISTS dram_jobs_insert_notify ON dram_jobs">>,
    execute(PoolName, SQL).

drop_jobs_table(PoolName) ->
    SQL = <<"DROP TABLE IF EXISTS dram_jobs CASCADE">>,
    execute(PoolName, SQL).

execute(PoolName, SQL) ->
    case pgo:query(SQL, [], #{pool => PoolName}) of
        #{command := _} ->
            ok;
        {error, Reason} ->
            {error, Reason}
    end.
