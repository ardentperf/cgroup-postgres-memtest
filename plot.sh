#!/usr/bin/env bash
set -Eeuo pipefail

if [[ $# -lt 2 || $# -gt 9 ]]; then
  echo "usage: $0 SAMPLES.csv OUTPUT_BASE.png [title] [run1-label] ... [run6-label]" >&2
  exit 2
fi

input=$1
output=$2
output_prefix=${output%.png}
title=${3:-Host/configuration}
declare -a labels
labels[1]=${4:-"agnhost stress 1Gi"}
labels[2]=${5:-"idle system, select...order by"}
labels[3]=${6:-"pgbench scale 4, select...order by"}
labels[4]=${7:-"pg_prewarm buffer cache, idle system, select...order by"}
labels[5]=${8:-"pgbench scale 20, select...order by"}
labels[6]=${9:-"pgbench scale 20, select...order by"}
shared_buffers_mib=${PLOT_SHARED_BUFFERS_MIB:-0,128,128,128,128,32}
IFS=',' read -r -a buffer_values <<<"$shared_buffers_mib"
(( ${#buffer_values[@]} == 6 )) || { echo "PLOT_SHARED_BUFFERS_MIB must contain six comma-separated values" >&2; exit 2; }

[[ -r "$input" ]] || { echo "input CSV is not readable: $input" >&2; exit 2; }
command -v gnuplot >/dev/null || { echo "gnuplot is required" >&2; exit 2; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

for phase in {1..6}; do
  awk -F, -v phase="run_$phase" 'NR == 1 || $1 == phase' "$input" >"$tmp/run_$phase.csv"
  if [[ $(wc -l <"$tmp/run_$phase.csv") -lt 2 ]]; then
    echo "input CSV must contain samples for run_$phase" >&2
    exit 2
  fi
done

phase_start() {
  awk -F, 'NR > 1 { if (!found || $4 < t) t = $4; found = 1 } END { print t }' "$1"
}

gp_quote() {
  local value=$1
  value=${value//\\/\\\\}
  value=${value//\"/\\\"}
  printf '%s' "$value"
}

declare -a files starts stage_cmd sort_cmd oom_cmd
for phase in {1..6}; do
  files[$phase]="$tmp/run_$phase.csv"
  starts[$phase]=$(phase_start "${files[$phase]}")

  stage_cmd[$phase]=$(awk -F, -v t0="${starts[$phase]}" '
    NR == 1 { next }
    {
      stage = $2
      if (stage == "pre_sort" || stage == "no_prewarm" || stage == "table_create" || stage == "between_sorts") next
      if (!seen[stage]++) {
        x = ($4 + 0) - t0
        printf "set arrow from %s, graph 0 to %s, graph 1 nohead dt 3 lw 1 lc rgb \"#999999\"\n", x, x
        if (stage != "baseline") {
          label = stage
          gsub("_", " ", label)
          label_x = x
          if (stage == "prewarm") label_x -= 0.4
          if (stage == "pgbench_init") label_x += 0.2
          printf "set label %d \"%s\" at %s, graph 1.03 rotate by 90 left tc rgb \"#666666\" font \",8\"\n", 1000 + ++count, label, label_x
        }
      }
    }
  ' "${files[$phase]}")

  sort_cmd[$phase]=$(awk -F, -v t0="${starts[$phase]}" '
    NR == 1 { next }
    {
      rows = $3 + 0
      if ($2 == "sort" && rows > 0 && !seen[rows]++) {
        if (rows >= 1000000 && rows % 1000000 == 0) row = sprintf("%.0fM", rows / 1000000)
        else if (rows >= 1000000) row = sprintf("%.1fM", rows / 1000000)
        else if (rows % 1000 == 0) row = sprintf("%.0fk", rows / 1000)
        else row = sprintf("%.0f", rows)
        if (++count == 1) label = sprintf("sort %s rows", row)
        else label = row
        x = ($4 + 0) - t0
        printf "set label %d \"%s\" at %s, graph 1.03 rotate by 90 left front tc rgb \"#444444\" font \",8\"\n", 3000 + count, label, x
      }
    }
  ' "${files[$phase]}")

  oom_cmd[$phase]=$(awk -F, '
    NR == 1 { next }
    {
      key = ($3 + 0) > 0 ? $3 : "all"
      if (($11 + 0) + ($12 + 0) > 0 && !seen[key]++) {
        x = ($4 + 0) - t0
        printf "set arrow from %s, graph 0 to %s, graph 1 nohead lw 2 lc rgb \"#d62728\" front\n", x, x
        printf "set label %d \"OOM\" at %s, graph 1.08 rotate by 90 left tc rgb \"#d62728\" font \",10\"\n", 2000 + ++count, x
      }
    }
  ' t0="${starts[$phase]}" "${files[$phase]}")
done

mkdir -p "$(dirname -- "$output_prefix")"
gp="$tmp/plot.gp"
{
  printf 'set datafile separator comma\n'
  printf 'set terminal pngcairo size 1800,600 noenhanced font "sans,12"\n'
  printf 'set xtics 10 nomirror out\nset mxtics 10\nset tics out\n'
  printf 'set border 27\nset key outside right center\nset grid xtics ytics\n'
  printf 'set style fill transparent solid 0.35 noborder\n'

  for phase in {1..6}; do
    plot_output="${output_prefix}-run_${phase}.png"
    phase_file=$(gp_quote "${files[$phase]}")
    start=${starts[$phase]}
    label=$(gp_quote "${labels[$phase]}")
    printf 'set output "%s"\n' "$(gp_quote "$plot_output")"
    printf 'set multiplot layout 1,1 rowsfirst title "%s"\n' "$(gp_quote "$title")"
    printf 'set tmargin 5\nset bmargin 3\n'
    printf 'set xlabel "Seconds from phase start"\nset ylabel "MiB"\n'
    printf 'set title "run_%d: %s" offset 0,0.6\n' "$phase" "$label"
    printf 'unset arrow\nunset label\n'
    printf '%s\n' "${stage_cmd[$phase]}"
    printf '%s\n' "${sort_cmd[$phase]}"
    printf '%s\n' "${oom_cmd[$phase]}"
    printf 'plot "%s" every ::1 using (($4-%s)/1.0):($6/1048576.0) with lines lw 3 lc rgb "#202020" title "memory.max", \\\n' "$phase_file" "$start"
    printf '  "%s" every ::1 using (($4-%s)/1.0):($8/1048576.0):(0) with filledcurves lc rgb "#e67e22" title "memory.stat shmem", \\\n' "$phase_file" "$start"
    printf '  "%s" every ::1 using (($4-%s)/1.0):(($7+$8)/1048576.0):($8/1048576.0) with filledcurves lc rgb "#00897b" title "memory.stat anon", \\\n' "$phase_file" "$start"
    if (( phase > 1 )); then
      printf '  "%s" every ::1 using (($4-%s)/1.0):(%s) with lines lw 2 lc rgb "#2ca02c" title "postgres shared_buffers", \\\n' "$phase_file" "$start" "${buffer_values[$((phase - 1))]}"
    fi
    printf '  "%s" every ::1 using (($4-%s)/1.0):(($5-$9)/1048576.0) with lines lw 2.5 lc rgb "#f1c40f" title "current - inactive_file", \\\n' "$phase_file" "$start"
    printf '  "%s" every ::1 using (($4-%s)/1.0):(($5-($9+$10))/1048576.0) with lines lc rgb "#1565c0" title "current-(inactive_file+active_file)"\n' "$phase_file" "$start"
    printf 'unset multiplot\n'
  done
} >"$gp"

gnuplot "$gp"
for phase in {1..6}; do
  echo "Memory plot: ${output_prefix}-run_${phase}.png"
done
