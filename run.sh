#!/usr/bin/env bash
set -Eeuo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

image=${POSTGRES_IMAGE:-postgres:18}
stress_image=${STRESS_IMAGE:-registry.k8s.io/e2e-test-images/agnhost:2.47}
memory_limit=${MEMORY_LIMIT:-512m}
shared_buffers=${SHARED_BUFFERS:-128MB}
comparison_shared_buffers=${COMPARISON_SHARED_BUFFERS:-32MB}
work_mem=${SORT_WORK_MEM:-1GB}
shared_buffer_rows=${SHARED_BUFFER_ROWS:-440000}
pgbench_scale=${PGBENCH_SCALE:-20}
half_buffer_pgbench_scale=${PGBENCH_HALF_BUFFER_SCALE:-4}
pgbench_duration=${PGBENCH_DURATION:-600}
stress_alloc_size=${STRESS_MEM_ALLOC_SIZE:-25Mi}
stress_alloc_sleep=${STRESS_MEM_ALLOC_SLEEP:-5s}
stress_total=${STRESS_MEM_TOTAL:-1Gi}
stress_duration=${STRESS_DURATION:-180}
row_list=${SORT_ROWS_LIST:-500000,1000000,1500000,2000000,2500000,3000000,3500000,4000000,4500000,5000000,5500000,6000000}
sample_interval=${SAMPLE_INTERVAL:-0.001}

stamp=$(date -u +%Y%m%dT%H%M%SZ)
output_dir=${OUTPUT_DIR:-"$script_dir/output"}
sample_name=${SAMPLES_OUTPUT:-graph-repro-samples-$stamp.csv}
plot_name=${PLOT_OUTPUT:-graph-repro-$stamp.png}
samples_output="$output_dir/$(basename -- "$sample_name")"
plot_output="$output_dir/$(basename -- "$plot_name")"
password=graphrepro
container=
pgbench_tail_pid=
overall_status=0

mkdir -p "$output_dir"
printf 'phase,stage,sort_rows,timestamp,memory_current,memory_max,anon,shmem,inactive_file,active_file,oom,oom_kill\n' >"$samples_output"

cleanup() {
  if [[ -n "$pgbench_tail_pid" ]]; then
    kill "$pgbench_tail_pid" || true
    wait "$pgbench_tail_pid" || true
  fi
  if [[ -n "$container" ]]; then
    docker rm -f "$container" >/dev/null || true
  fi
}
trap cleanup EXIT

sql() {
  docker exec --env PGPASSWORD="$password" "$container" \
    psql -X -U postgres -d postgres -v ON_ERROR_STOP=1 -c "$1"
}

wait_ready() {
  for _ in {1..90}; do
    if docker exec "$container" pg_isready -U postgres -d postgres >/dev/null 2>&1; then
      return 0
    fi
    [[ "$(docker inspect --format '{{.State.Running}}' "$container" 2>/dev/null || true)" == true ]] || return 1
    sleep 1
  done
  return 1
}

set_stage() {
  local stage=$1
  local rows=${2:-0}
  docker exec "$container" sh -c \
    "printf '%s\\n' '$stage' > /tmp/graph-repro-stage; printf '%s\\n' '$rows' > /tmp/graph-repro-rows" \
    >/dev/null
}

start_sampler() {
  set_stage baseline
  local sampler_script
  sampler_script=$(cat <<'SH'
rm -f /tmp/graph-repro-samples
echo $$ >/tmp/graph-repro-sampler.pid
while :; do
  timestamp=$(date -u +%s.%N)
  stage=$(cat /tmp/graph-repro-stage 2>/dev/null || echo unknown)
  rows=$(cat /tmp/graph-repro-rows 2>/dev/null || echo 0)
  current=$(cat /sys/fs/cgroup/memory.current)
  max=$(cat /sys/fs/cgroup/memory.max)
  anon=$(sed -n 's/^anon //p' /sys/fs/cgroup/memory.stat)
  shmem=$(sed -n 's/^shmem //p' /sys/fs/cgroup/memory.stat)
  inactive_file=$(sed -n 's/^inactive_file //p' /sys/fs/cgroup/memory.stat)
  active_file=$(sed -n 's/^active_file //p' /sys/fs/cgroup/memory.stat)
  oom=$(sed -n 's/^oom //p' /sys/fs/cgroup/memory.events)
  oom_kill=$(sed -n 's/^oom_kill //p' /sys/fs/cgroup/memory.events)
  [ "$max" = max ] && max=0
  printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
    "$timestamp" "$stage" "${rows:-0}" "${current:-0}" "${max:-0}" \
    "${anon:-0}" "${shmem:-0}" "${inactive_file:-0}" \
    "${active_file:-0}" "${oom:-0}" "${oom_kill:-0}" >>/tmp/graph-repro-samples
  sleep "$1"
done
SH
)
  docker exec -d "$container" sh -c "$sampler_script" sh "$sample_interval" >/dev/null
}

stop_sampler() {
  docker exec "$container" sh -c '
    if [ -r /tmp/graph-repro-sampler.pid ]; then
      kill "$(cat /tmp/graph-repro-sampler.pid)" 2>/dev/null || true
    fi
  ' || true
}

collect_samples() {
  local phase=$1
  local dir file
  dir=$(mktemp -d)
  file="$dir/samples"
  if ! docker cp "$container:/tmp/graph-repro-samples" "$file"; then
    echo "ERROR: unable to collect cgroup samples for $phase" >&2
    rm -rf "$dir"
    return 1
  fi
  awk -F, -v phase="$phase" \
    '{ printf "%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n", phase, $2, $3, $1, $4, $5, $6, $7, $8, $9, $10, $11 }' \
    "$file" >>"$samples_output"
  rm -rf "$dir"
}

append_oom_marker() {
  local phase=$1 last
  last=$(awk -F, -v phase="$phase" '$1 == phase { line = $0 } END { print line }' "$samples_output")
  if [[ -z "$last" ]]; then
    echo "ERROR: cannot add OOM marker for $phase without a sample" >&2
    return 1
  fi
  local _ stage rows _ current max anon shmem inactive active_file oom oom_kill
  IFS=',' read -r _ stage rows _ current max anon shmem inactive active_file oom oom_kill <<<"$last"
  printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
    "$phase" "$stage" "$rows" "$(date -u +%s.%N)" "$current" "$max" \
    "$anon" "$shmem" "$inactive" "$active_file" "$((oom + 1))" "$((oom_kill + 1))" \
    >>"$samples_output"
}

start_pgbench() {
  docker exec -d "$container" sh -c '
    rm -f /tmp/graph-repro-pgbench.stop /tmp/graph-repro-pgbench.pid /tmp/graph-repro-pgbench-child.pid
    : >/tmp/graph-repro-pgbench.log
    echo $$ >/tmp/graph-repro-pgbench.pid
    while [ ! -e /tmp/graph-repro-pgbench.stop ]; do
      pgbench -S -c 2 -j 2 -T "$1" -P 5 -U postgres postgres >>/tmp/graph-repro-pgbench.log 2>&1 &
      child=$!
      echo "$child" >/tmp/graph-repro-pgbench-child.pid
      wait "$child"
      status=$?
      rm -f /tmp/graph-repro-pgbench-child.pid
      [ -e /tmp/graph-repro-pgbench.stop ] && break
      echo "pgbench exited status=$status; restarting" >>/tmp/graph-repro-pgbench.log
      sleep 0.1
    done
  ' sh "$pgbench_duration"
  docker exec "$container" tail -f /tmp/graph-repro-pgbench.log &
  pgbench_tail_pid=$!
}

stop_pgbench() {
  [[ -n "$pgbench_tail_pid" ]] || return 0
  docker exec "$container" sh -c '
    touch /tmp/graph-repro-pgbench.stop
    if [ -r /tmp/graph-repro-pgbench-child.pid ]; then
      kill -INT "$(cat /tmp/graph-repro-pgbench-child.pid)" || true
    fi
    if [ -r /tmp/graph-repro-pgbench.pid ]; then
      kill -TERM "$(cat /tmp/graph-repro-pgbench.pid)" || true
    fi
  ' || true
  kill "$pgbench_tail_pid" || true
  wait "$pgbench_tail_pid" || true
  pgbench_tail_pid=
}

run_pg_phase() {
  local phase=$1 pgbench_enabled=$2 scale=$3 prewarm_enabled=$4 buffers=${5:-$shared_buffers}
  local query_status container_oom logs result sort_sql query_output
  container="graph-repro-${phase}-$$"
  query_output=$(mktemp)
  echo "[$phase] starting PostgreSQL (shared_buffers=$buffers)"

  docker run --name "$container" --memory "$memory_limit" --memory-swap "$memory_limit" \
    --env "POSTGRES_PASSWORD=$password" --detach "$image" -c "shared_buffers=$buffers" >/dev/null
  if ! wait_ready; then
    echo "PostgreSQL did not become ready in $phase" >&2
    docker rm -f "$container" >/dev/null || true
    container=
    rm -f "$query_output"
    return 1
  fi

  start_sampler
  sleep 0.05
  if [[ "$prewarm_enabled" == true ]]; then
    echo "[$phase] creating and prewarming shared buffer filler"
    set_stage table_create
    sql "CREATE TABLE shared_buffer_filler AS SELECT n, repeat(md5(n::text), 8) AS payload FROM generate_series(1, $shared_buffer_rows) AS input(n);"
    set_stage prewarm
    sql "CREATE EXTENSION IF NOT EXISTS pg_prewarm; SELECT pg_prewarm('shared_buffer_filler'::regclass, 'buffer');"
  else
    echo "[$phase] no prewarm"
    set_stage no_prewarm
  fi

  if [[ "$pgbench_enabled" == true ]]; then
    echo "[$phase] initializing pgbench scale $scale"
    set_stage pgbench_init
    set +e
    docker exec --env PGPASSWORD="$password" "$container" \
      pgbench -i -q -s "$scale" -U postgres postgres
    query_status=$?
    set -e
    if (( query_status != 0 )); then
      echo "pgbench initialization failed in $phase" >&2
      stop_sampler
      collect_samples "$phase"
      docker rm -f "$container" >/dev/null || true
      container=
      rm -f "$query_output"
      return 1
    fi
    sql "ALTER TABLE pgbench_accounts DROP CONSTRAINT IF EXISTS pgbench_accounts_pkey;"
  fi

  set_stage pre_sort
  if [[ "$pgbench_enabled" == true ]]; then
    echo "[$phase] starting unthrottled pgbench harness"
    start_pgbench
  fi

  IFS=',' read -r -a rows_list <<<"$row_list"
  for rows in "${rows_list[@]}"; do
    echo "[$phase] sorting $rows rows"
    set_stage sort "$rows"
    sleep 0.02
    sort_sql="SET work_mem = '$work_mem'; SET max_parallel_workers_per_gather = 0; SELECT count(*) FROM (SELECT md5(n::text) AS sort_key FROM generate_series(1, $rows) AS input(n) ORDER BY sort_key) AS sorted_values;"
    set +e
    docker exec --env PGPASSWORD="$password" "$container" \
      psql -X -U postgres -d postgres -v ON_ERROR_STOP=1 -c "$sort_sql" 2>&1 | tee "$query_output"
    query_status=${PIPESTATUS[0]}
    set -e

    container_oom=$(docker inspect --format '{{.State.OOMKilled}}' "$container" || echo false)
    logs=$(docker logs --tail 80 "$container" 2>&1 || true)
    result=completed
    if [[ "$container_oom" == true || "$query_status" -eq 137 ]] || \
       grep -Eiq 'out of memory|server process .*terminated by signal 9|signal 9: Killed' "$query_output" || \
       grep -Eiq 'out of memory|server process .*terminated by signal 9|signal 9: Killed' <<<"$logs"; then
      result=oom
    elif (( query_status != 0 )); then
      result=error
      overall_status=1
    fi
    echo "[$phase] $rows rows: $result"
    if [[ "$result" != completed && -n "$logs" ]]; then
      printf '%s\n' "$logs" >&2
    fi
    [[ "$result" == completed ]] && set_stage between_sorts
    [[ "$result" == completed ]] || break
  done

  [[ "$pgbench_enabled" == true ]] && stop_pgbench
  stop_sampler
  collect_samples "$phase"
  rm -f "$query_output"
  docker rm -f "$container" || true
  container=
}

run_stress_phase() {
  local phase=run_1 running deadline container_oom exit_code
  container="graph-repro-${phase}-$$"
  echo "[$phase] starting agnhost stress"
  docker run --name "$container" --memory "$memory_limit" --memory-swap "$memory_limit" \
    --detach "$stress_image" stress --mem-alloc-size "$stress_alloc_size" \
    --mem-alloc-sleep "$stress_alloc_sleep" --mem-total "$stress_total" >/dev/null
  start_sampler
  set_stage stress
  deadline=$((SECONDS + stress_duration))
  while [[ "$(docker inspect --format '{{.State.Running}}' "$container" 2>/dev/null || true)" == true ]] && (( SECONDS < deadline )); do
    sleep 0.1
  done
  running=$(docker inspect --format '{{.State.Running}}' "$container" 2>/dev/null || echo false)
  container_oom=$(docker inspect --format '{{.State.OOMKilled}}' "$container" || echo false)
  exit_code=$(docker inspect --format '{{.State.ExitCode}}' "$container" || echo unknown)
  if [[ "$running" == true ]]; then
    stop_sampler
    docker stop -t 2 "$container" >/dev/null || true
  else
    echo "[$phase] container exited (status=$exit_code OOMKilled=$container_oom)"
  fi
  collect_samples "$phase"
  [[ "$container_oom" == true ]] && append_oom_marker "$phase"
  docker rm -f "$container" >/dev/null || true
  container=
}

run_stress_phase || overall_status=1
run_pg_phase run_2 false 0 false "$shared_buffers" || overall_status=1
run_pg_phase run_3 true "$half_buffer_pgbench_scale" false "$shared_buffers" || overall_status=1
run_pg_phase run_4 false 0 true "$shared_buffers" || overall_status=1
run_pg_phase run_5 true "$pgbench_scale" true "$shared_buffers" || overall_status=1
run_pg_phase run_6 true "$pgbench_scale" true "$comparison_shared_buffers" || overall_status=1

os_distribution=$(awk -F= '$1 == "NAME" { gsub(/^"|"$/, "", $2); print $2; exit }' /etc/os-release)
os_version_id=$(awk -F= '$1 == "VERSION_ID" { gsub(/^"|"$/, "", $2); print $2; exit }' /etc/os-release)
kernel_version=$(uname -r)
mglru_mask=$(cat /sys/kernel/mm/lru_gen/enabled 2>/dev/null || echo unknown)
case "$mglru_mask" in
  0x0000|0) mglru_state="disabled ($mglru_mask)" ;;
  unknown) mglru_state=unknown ;;
  *) mglru_state="enabled ($mglru_mask)" ;;
esac
title="${os_distribution} ${os_version_id}; kernel ${kernel_version}; MGLRU ${mglru_state}"

"$script_dir/plot.sh" "$samples_output" "$plot_output" "$title" \
  "agnhost stress 1Gi" \
  "idle system, select...order by" \
  "pgbench scale ${half_buffer_pgbench_scale}, select...order by" \
  "pg_prewarm buffer cache, idle system, select...order by" \
  "pgbench scale ${pgbench_scale}, select...order by" \
  "pgbench scale ${pgbench_scale}, select...order by"

echo "Samples CSV: $samples_output"
exit "$overall_status"
