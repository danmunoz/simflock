#!/bin/zsh
# How long simflock's cold prepares take with 1 to 4 at once, idle and during a compile: the
# measurement behind the prepare limit (with the catalog's `base` profile and one boot, on
# simflock's default device and runtime).
#
# usage: Scripts/measure-prepares.sh [idle|load|both] [out-dir]
#   idle  N = 1, 2, 3, 4, twice each, 20 s apart (about 10 min).
#   load  N = 1, 2, 3, 4, 2, 3, each with the build in SIMFLOCK_LOAD_BUILD (run with
#         /bin/zsh -c) started LOAD_LEAD seconds (default 45) before the prepares and stopped
#         after them. Any build of 3 minutes or more works.
#   Default: both when SIMFLOCK_LOAD_BUILD is set, idle otherwise. MEASURE_SET picks another
#   catalog set than `base`.
# Run it alone: it loads the Mac. Output in out-dir: runs.tsv (one line per prepare) and
# summary.md, printed at the end.
setopt no_unset pipe_fail
source ${0:A:h}/measure-lib.zsh

mode=${1:-${SIMFLOCK_LOAD_BUILD:+both}}; mode=${mode:-idle}
[[ $mode == (idle|load|both) ]] || { print -u2 "usage: $0 [idle|load|both] [out-dir]"; exit 64; }
if [[ $mode != idle && -z ${SIMFLOCK_LOAD_BUILD:-} ]]; then
    print -u2 "$mode needs SIMFLOCK_LOAD_BUILD: a build command of 3 minutes or more"; exit 64
fi
measure_init "${2:-}" prepares
set=${MEASURE_SET:-base}
[[ -n ${M_COST[$set]:-} ]] || { print -u2 "unknown set $set"; exit 64; }
tsv=$M_OUT/runs.tsv
: >$tsv
print "measure-prepares: $mode, set $set, $M_DEVICE_NAME $M_RUNTIME_NAME, output $M_OUT"

# run <run> <mode> <n> <load>: n prepares at once; one runs.tsv line each: run, mode, n, load
# (- idle, yes the build ran throughout, ended it did not), then the prepare's.
run() {
    local r=$1 md=$2 n=$3 i part=$M_OUT/$1.part
    local -a udids pids
    : >$part
    for i in {1..$n}; do measure_prepare "simflock-measure $r-$i" $set $part >$M_OUT/$r-$i.udid & pids+=$!; done
    wait $pids  # not a bare wait: the build runs in the background too
    for i in {1..$n}; do udids+=($(<$M_OUT/$r-$i.udid)); rm -f $M_OUT/$r-$i.udid; done
    while IFS= read -r line; do print -r -- "$r$T$md$T$n$T${4}$T$line" >>$tsv; done <$part
    rm -f $part
    measure_delete $udids
    print "  $r: $(awk -F'\t' -v r=$r '$1 == r { printf "%s%s s", sep, $10; sep = ", " }' $tsv)"
}

if [[ $mode != load ]]; then
    for rep in 1 2; do for n in 1 2 3 4; do run idle$rep-n$n idle $n -; sleep 20; done; done
fi
if [[ $mode != idle ]]; then
    k=0
    for n in 1 2 3 4 2 3; do
        k=$((k + 1))
        # In a process group of its own, so it is stopped as one (zsh scripts cannot `set -m`).
        perl -e 'setpgrp(0, 0); exec @ARGV' /bin/zsh -c "$SIMFLOCK_LOAD_BUILD" >$M_OUT/build-$k.log 2>&1 &
        b=$!
        sleep ${LOAD_LEAD:-45}
        if ! kill -0 $b 2>/dev/null; then
            print -u2 "the build ended within ${LOAD_LEAD:-45} s: $M_OUT/build-$k.log"; exit 1
        fi
        run load$k-n$n load $n pending
        load=ended; kill -0 $b 2>/dev/null && load=yes
        sed -i '' "s/^\(load$k-n$n\tload\t$n\t\)pending/\1$load/" $tsv
        kill -TERM -- -$b 2>/dev/null; wait $b 2>/dev/null
        sleep 20
    done
fi

{
    cat $M_OUT/about.txt
    print "set: $set; prepare limit in code: $M_LIMIT\n"
    print "| mode | N | run | load | totals (s) | slowest: create / on / verify | verify exits |"
    print "|---|---|---|---|---|---|---|"
    sort -t$'\t' -k2,2 -k3,3n -k1,1 -k10,10n $tsv | awk -F'\t' '
        { key = $1; if (!(key in seen)) { order[++k] = key; seen[key] = 1 }
          mode[key] = $2; n[key] = $3; load[key] = $4
          tot[key] = tot[key] sep[key] $10; sep[key] = ", "; ex[key] = ex[key] esep[key] $11; esep[key] = ","
          if ($10 + 0 >= worst[key] + 0) { worst[key] = $10; steps[key] = $7 " / " $8 " / " $9 } }
        END { for (i = 1; i <= k; i++) { r = order[i]
          printf "| %s | %s | %s | %s | %s | %s | %s |\n", mode[r], n[r], r, load[r], tot[r], steps[r], ex[r] } }'
    print "\n| mode | N | slowest prepare (s) | under 120 s |"
    print "|---|---|---|---|"
    awk -F'\t' '{ k = $2 "\t" $3; if ($10 + 0 > w[k] + 0) w[k] = $10 }
        END { for (k in w) { split(k, p, "\t"); printf "%s\t%s\t%s\t%s\n", p[1], p[2], w[k], (w[k] < 120 ? "yes" : "no") } }' $tsv \
        | sort -k1,1 -k2,2n | awk -F'\t' '{ printf "| %s | %s | %s | %s |\n", $1, $2, $3, $4 }'
} >$M_OUT/summary.md
print
cat $M_OUT/summary.md
