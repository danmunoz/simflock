# Shared by Scripts/measure-prepares.sh and Scripts/measure-costs.sh; sourced, not run.
# It takes simflock's own catalog (default device, runtime, profiles, costs, prepare limit)
# from `simflock-testhelper measure-inputs`, so the scripts never copy it. They call real
# `simctl` and SimSlim and delete every simulator they created, also when interrupted.

zmodload zsh/datetime
T=$'\t'

M_ROOT=${0:A:h:h}
typeset -gA M_COST M_PROFILE
typeset -g M_DEVICE M_DEVICE_NAME M_RUNTIME M_RUNTIME_NAME M_LIMIT M_OUT M_UDIDS
typeset -ga M_SETS

# measure_init <out-dir> <name>: the output folder, the catalog, the cleanup trap.
measure_init() {
    M_OUT=${1:-${TMPDIR:-/tmp}/simflock-measure/$2-$(date +%Y%m%d-%H%M%S)}
    mkdir -p $M_OUT || exit 1
    M_OUT=${M_OUT:A}
    M_UDIDS=$M_OUT/udids
    : >$M_UDIDS
    command -v simslim >/dev/null || { print -u2 "simslim is not on PATH"; exit 1; }
    (cd $M_ROOT && swift build --product simflock-testhelper >$M_OUT/build-helper.log 2>&1) \
        || { print -u2 "swift build failed: $M_OUT/build-helper.log"; exit 1; }
    local kind a b c
    while IFS=$'\t' read -r kind a b c; do
        case $kind in
            device) M_DEVICE=$a M_DEVICE_NAME=$b ;;
            runtime) M_RUNTIME=$a M_RUNTIME_NAME=$b ;;
            prepareLimit) M_LIMIT=$a ;;
            set) M_SETS+=$a; M_COST[$a]=$b; M_PROFILE[$a]=$c ;;
        esac
    done < <($M_ROOT/.build/debug/simflock-testhelper measure-inputs $M_OUT/profiles)
    [[ -n $M_DEVICE && -n $M_RUNTIME ]] || { print -u2 "no device or runtime from measure-inputs"; exit 1; }
    trap measure_cleanup EXIT
    trap 'exit 130' INT TERM
    {
        print "date: $(date '+%Y-%m-%d %H:%M')"
        print "mac: $(sysctl -n machdep.cpu.brand_string), $(( $(sysctl -n hw.memsize) / 1073741824 )) GB, macOS $(sw_vers -productVersion)"
        print "xcode: $(xcodebuild -version 2>/dev/null | head -1); $(simslim --version 2>&1)"
        print "device: $M_DEVICE_NAME, $M_RUNTIME_NAME"
    } >$M_OUT/about.txt
}

# measure_prepare <name> <set> <tsv>: one simflock prepare (one boot): create, `simslim on
# --profile`, verify. Appends a line: name, set, create, on, verify, total (s), verify exit.
# Prints the UDID, or nothing when create failed.
measure_prepare() {
    local name=$1 set=$2 tsv=$3 log=$M_OUT/logs/${1// /-}.log s0=$EPOCHREALTIME s udid rc=0 v
    local -a d
    mkdir -p $M_OUT/logs
    udid=$(xcrun simctl create "$name" $M_DEVICE $M_RUNTIME 2>>$log)
    d+=$(printf %.1f $((EPOCHREALTIME - s0)))
    if [[ -z $udid ]]; then
        print -r -- "$name$T$set$T${d[1]}$T-$T-$T-${T}create-failed" >>$tsv
        return
    fi
    print $udid >>$M_UDIDS
    s=$EPOCHREALTIME; simslim on $udid --profile $M_PROFILE[$set] >>$log 2>&1 || rc=on-$?
    d+=$(printf %.1f $((EPOCHREALTIME - s)))
    s=$EPOCHREALTIME; simslim verify $udid --profile $M_PROFILE[$set] --json >>$log 2>&1; v=$?
    [[ $rc == 0 ]] && rc=$v
    d+=$(printf %.1f $((EPOCHREALTIME - s)))
    print -r -- "$name$T$set$T${(pj:\t:)d}$T$(printf %.1f $((EPOCHREALTIME - s0)))$T$rc" >>$tsv
    print $udid
}

# measure_delete <udid>...: shut down and delete, and forget them.
measure_delete() {
    local u
    for u in "$@"; do
        xcrun simctl shutdown $u >/dev/null 2>&1
        xcrun simctl delete $u >/dev/null 2>&1
        sed -i '' "/^$u\$/d" $M_UDIDS
    done
}

measure_cleanup() {
    [[ -s $M_UDIDS ]] && measure_delete $(<$M_UDIDS)
}

# One line: pressure level (1 normal, 2 warn, 4 critical), swap used, free memory %.
measure_pressure() {
    local level=$(sysctl -n kern.memorystatus_vm_pressure_level)
    local swap=$(sysctl -n vm.swapusage | sed -E 's/.*used = ([0-9.]+M).*/\1/')
    local free=$(memory_pressure | sed -nE 's/.*free percentage: ([0-9]+%).*/\1/p')
    print -r -- "$level$T$swap$T$free"
}
