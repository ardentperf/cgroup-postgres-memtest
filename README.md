# Memory graph reproducer

This directory contains two scripts:

- `run.sh` runs six disposable Docker-container workloads, continuously samples cgroup memory, and calls `plot.sh`.
- `plot.sh` reads the raw sample CSV and writes six annotated PNG graphs.

The scripts require Docker and gnuplot. `run.sh` uses `postgres:18` and `registry.k8s.io/e2e-test-images/agnhost:2.47`.

## `run.sh`

Run the complete workload with:

```sh
./run.sh
```

Each PostgreSQL container has a 512MB memory limit and no additional swap. Sampling starts before setup and continues until the container is removed. The default pgbench scale is 20, the sort uses 1GB `work_mem`, and sort sizes increase in 500,000-row steps from 500,000 through 6,000,000 rows.

The six runs are:

1. agnhost stress: 25Mi allocations every 5 seconds, up to 1Gi.
2. Idle PostgreSQL with no pgbench workload or prewarm.
3. pgbench scale 4 with no prewarm.
4. Idle PostgreSQL with a prewarmed shared-buffer filler.
5. pgbench scale 20 with 128MB `shared_buffers` and a prewarmed filler.
6. pgbench scale 20 with 32MB `shared_buffers` and a prewarmed filler.

### Run 1: agnhost stress

The first run starts agnhost with:

```sh
docker run --name <container> --memory 512m --memory-swap 512m \
  --detach registry.k8s.io/e2e-test-images/agnhost:2.47 \
  stress --mem-alloc-size 25Mi --mem-alloc-sleep 5s --mem-total 1Gi
```

### Runs 2–6: PostgreSQL

Each PostgreSQL run starts with:

```sh
docker run --name <container> --memory 512m --memory-swap 512m \
  --env POSTGRES_PASSWORD=graphrepro --detach postgres:18 \
  -c shared_buffers=<buffers>
```

Runs 2 and 3 do not create or prewarm a filler table. Run 2 immediately executes the progressive sort query:

```sql
SET work_mem = '1GB';
SET max_parallel_workers_per_gather = 0;
SELECT count(*)
FROM (
  SELECT md5(n::text) AS sort_key
  FROM generate_series(1, <SORT_ROWS>) AS input(n)
  ORDER BY sort_key
) AS sorted_values;
```

### Run 3: pgbench scale 4

Run 3 initializes pgbench with:

```sh
pgbench -i -q -s 4 -U postgres postgres
```

It then drops the accounts index:

```sql
ALTER TABLE pgbench_accounts
  DROP CONSTRAINT IF EXISTS pgbench_accounts_pkey;
```

The background workload is:

```sh
pgbench -S -c 2 -j 2 -T <PGBENCH_DURATION> -P 5 -U postgres postgres
```

The same progressive sort query is then executed while the background workload runs.

### Run 4: shared-buffer filler and prewarm

Run 4 creates a filler table using 440,000 rows by default:

```sql
CREATE TABLE shared_buffer_filler AS
SELECT n, repeat(md5(n::text), 8) AS payload
FROM generate_series(1, <SHARED_BUFFER_ROWS>) AS input(n);
```

It then executes:

```sql
CREATE EXTENSION IF NOT EXISTS pg_prewarm;
SELECT pg_prewarm('shared_buffer_filler'::regclass, 'buffer');
```

Run 4 then executes the progressive sort query without pgbench.

### Runs 5 and 6: prewarm plus pgbench scale 20

Runs 5 and 6 perform the same filler-table creation and buffer-mode prewarm as run 4, then initialize pgbench at scale 20:

```sh
pgbench -i -q -s 20 -U postgres postgres
```

They drop the accounts index and run the same two-client background workload as run 3, followed by the progressive sort query. Run 5 uses 128MB `shared_buffers`; run 6 uses 32MB.

`PGBENCH_SCALE` changes runs 5 and 6. `PGBENCH_HALF_BUFFER_SCALE` changes run 3. Other useful overrides are `MEMORY_LIMIT`, `SHARED_BUFFERS`, `COMPARISON_SHARED_BUFFERS`, `SORT_WORK_MEM`, `SHARED_BUFFER_ROWS`, `SORT_ROWS_LIST`, `SAMPLE_INTERVAL`, `PGBENCH_DURATION`, `STRESS_MEM_ALLOC_SIZE`, `STRESS_MEM_ALLOC_SLEEP`, `STRESS_MEM_TOTAL`, and `STRESS_DURATION`.

### Outputs

The raw CSV records phase, stage, sort size, timestamp, `memory.current`, `memory.max`, cgroup `anon`, cgroup `shmem`, `inactive_file`, `active_file`, `oom`, and `oom_kill`. Output is written under `output/` by default. A run creates one CSV and six PNG files named `graph-repro-<timestamp>-run_1.png` through `run_6.png`.

## `plot.sh`

Regenerate graphs from an existing sample file:

```sh
./plot.sh samples.csv graph.png "Host/configuration"
```

The second argument is an output filename base. The script writes `graph-run_1.png` through `graph-run_6.png`. Optional arguments provide the overall title and six run titles.

Each graph shows `memory.max`, stacked cgroup `shmem` and `anon` areas with shmem on the bottom, PostgreSQL `shared_buffers`, `current - inactive_file`, and `current - (inactive_file + active_file)`. It annotates prewarm, pgbench initialization, sort sizes, and OOM events. The x-axis is time from the start of that run, with one-second minor ticks and ten-second labels.
