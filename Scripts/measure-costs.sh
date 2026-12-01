#!/bin/zsh
# What each catalog set costs in memory with an app running: the measurement behind the set
# costs in ServiceSets.swift (with the catalog profiles, one boot, simflock's default device and
# runtime, and Fixtures/SampleApp as the app).
#
# usage: Scripts/measure-costs.sh [out-dir]
#   MEASURE_SETS      sets to measure (default: every catalog set)
#   MEASURE_BATCH     simulators measured at once (default: the prepare limit, 2)
#   MEASURE_MINUTES   how long the app runs on each (default 5)
#   MEASURE_INTERVAL  seconds between samples (default 30)
# Each batch prepares its simulators at once, installs and launches the sample app on each, and
# samples `simslim measure` and the Mac's memory pressure; then deletes them. `account` is not
# signed in. Run it alone. Output in out-dir: samples.tsv, summary.md (printed at the end).
setopt no_unset pipe_fail
source ${0:A:h}/measure-lib.zsh

measure_init "${1:-}" costs
sets=(${=${MEASURE_SETS:-$M_SETS}})
batch=${MEASURE_BATCH:-$M_LIMIT}
minutes=${MEASURE_MINUTES:-5}
interval=${MEASURE_INTERVAL:-30}
for s in $sets; do [[ -n ${M_COST[$s]:-} ]] || { print -u2 "unknown set $s"; exit 64; }; done
print "measure-costs: ${(j:, :)sets} in batches of $batch, $minutes min each, output $M_OUT"

bundle=org.simflock.SampleApp
print "  building the sample app"
xcodebuild build -project $M_ROOT/Fixtures/SampleApp/SampleApp.xcodeproj -scheme SampleApp \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath $M_OUT/DerivedData \
    >$M_OUT/build-app.log 2>&1 || { print -u2 "sample app build failed: $M_OUT/build-app.log"; exit 1; }
app=$M_OUT/DerivedData/Build/Products/Debug-iphonesimulator/SampleApp.app
[[ -d $app ]] || { print -u2 "no $app"; exit 1; }

prepares=$M_OUT/prepares.tsv samples=$M_OUT/samples.tsv
: >$prepares
: >$samples
b=0
for ((first = 1; first <= $#sets; first += batch)); do
    b=$((b + 1))
    group=(${sets[first,first+batch-1]})
    typeset -A udid
    udid=()
    for s in $group; do measure_prepare "simflock-measure cost-$s" $s $prepares >$M_OUT/$s.udid & done
    wait
    for s in $group; do
        udid[$s]=$(<$M_OUT/$s.udid); rm -f $M_OUT/$s.udid
        [[ -n $udid[$s] ]] || { print -u2 "create failed for $s: $M_OUT/logs"; exit 1; }
        xcrun simctl install $udid[$s] $app >>$M_OUT/logs/install.log 2>&1 \
            && xcrun simctl launch $udid[$s] $bundle >>$M_OUT/logs/install.log 2>&1 \
            || { print -u2 "install or launch failed on $s: $M_OUT/logs/install.log"; exit 1; }
    done
    print "  batch $b (${(j:, :)group}): prepared and launched; sampling"
    # samples.tsv: batch, elapsed s, set, GB, processes, pressure level, swap used, free %
    for ((t = 0; t <= minutes * 60; t += interval)); do
        pressure=$(measure_pressure)
        for s in $group; do
            m=$(simslim measure $udid[$s] 2>&1 | grep -oE '[0-9]+ processes, [0-9.]+ [MG]B' | head -1)
            procs=${m%% *} size=${${m#*, }% *} unit=${m##* }
            [[ $unit == MB ]] && size=$(printf %.2f $((size / 1024.0)))
            print -r -- "$b$T$t$T$s$T${size:--}$T${procs:--}$T$pressure" >>$samples
        done
        ((t + interval <= minutes * 60)) && sleep $interval
    done
    measure_delete ${(v)udid}
    sleep 10
done

{
    cat $M_OUT/about.txt
    print "app: Fixtures/SampleApp, running $minutes min; sampled every $interval s; $batch at once\n"
    print "| set | catalog GB | at launch | max | last | max vs catalog | pressure level max | prepare (s) |"
    print "|---|---|---|---|---|---|---|---|"
    for s in $sets; do
        cost=$M_COST[$s]
        line=$(awk -F'\t' -v s=$s -v c=$cost '$3 == s && $4 != "-" {
                if (n++ == 0) first = $4; last = $4; if ($4 + 0 > max + 0) max = $4; if ($6 + 0 > lvl + 0) lvl = $6 }
            END { if (n == 0) { print "- | - | - | - | -"; exit }
                  printf "%.2f | %.2f | %.2f | %+.0f %% | %s", first, max, last, (max - c) / c * 100, lvl }' $samples)
        prep=$(awk -F'\t' -v s=$s '$2 == s { print $6 " (exit " $7 ")" }' $prepares)
        print "| $s | $cost | $line | ${prep:--} |"
    done
    print "\nPressure levels: 1 normal, 2 warning, 4 critical. A set is within its cost when max vs catalog is 0 % or less."
} >$M_OUT/summary.md
print
cat $M_OUT/summary.md
