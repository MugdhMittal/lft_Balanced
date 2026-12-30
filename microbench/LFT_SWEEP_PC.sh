#!/bin/bash
# Throughput sweep: original vs fat-node vs padded fat-node tree, for several array sizes.
#
#   ./LFT_SWEEP_PC.sh             start a new sweep in LFT_SWEEP_PC_<date>_<time>/
#   ./LFT_SWEEP_PC.sh <folder>    continue a sweep that was stopped
#
# The settings below can be overridden, e.g. for a quick test:
#   SIZES="10" THREADS="4" KEYS="2000" UPDATES="25" REPS=1 MS=500 ./LFT_SWEEP_PC.sh

cd "$(dirname "$0")" || exit 1
OUT=${1%/}

# a continued sweep must use the settings it was started with
if [ -n "$OUT" ]; then
    [ -f "$OUT/config.txt" ] || { echo "error: $OUT/config.txt not found"; exit 1; }
    source "$OUT/config.txt"
else
    OUT=LFT_SWEEP_PC_$(date +%Y%m%d_%H%M%S)
    mkdir -p "$OUT" || exit 1
    cat > "$OUT/config.txt" <<EOF
SIZES="${SIZES:-1 5 10 50 100 500}"
THREADS="${THREADS:-1 2 4 8 12 16 22}"
KEYS="${KEYS:-2000 10000 20000 50000 100000}"
UPDATES="${UPDATES:-1 25 50}"
REPS=${REPS:-3}
MS=${MS:-3000}
PREFILL_THREADS=${PREFILL_THREADS:-12}
RUN_TIMEOUT=${RUN_TIMEOUT:-40}
EOF
    source "$OUT/config.txt"
fi
mkdir -p "$OUT/bin" "$OUT/build_logs" "$OUT/run_logs" "$OUT/source"

ORIG=ellen_augmented_ext_bst_lf
FAT=LFT_Augmented_Fatnode
PAD=PAD_LFT_Augmented_Fatnode
MEM_LIMIT_KB=$(awk '/^MemTotal/ {printf "%d", $2*0.9}' /proc/meminfo)   # a run above this fails instead of crashing WSL
CSV=$OUT/raw.csv

trap 'echo; echo "stopped. continue with:  ./LFT_SWEEP_PC.sh $OUT"; exit 130' INT TERM

############################ system details ############################

section() { echo; echo "==================== $1 ===================="; }

system_info() {
    section "date";              date
    section "os / kernel";       uname -a; grep -E '^(NAME|VERSION)=' /etc/os-release
    section "cpu (cores, threads, cache, numa)"; lscpu
    section "cache levels";      lscpu -C
    section "core map";          lscpu -e
    section "numa nodes";        numactl --hardware 2>&1; numactl --show 2>&1
    section "topology";          lstopo-no-graphics --of console 2>/dev/null || hwloc-ls --of console 2>&1
    section "ram (as seen by WSL)"; free -h; echo; cat /proc/meminfo
    section "storage";           lsblk -o NAME,SIZE,TYPE,ROTA,MODEL,MOUNTPOINT 2>&1; echo; df -hT . / 2>&1
    section "kernel settings"
    for f in /sys/devices/system/clocksource/clocksource0/current_clocksource \
             /sys/kernel/mm/transparent_hugepage/enabled \
             /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor \
             /proc/sys/vm/swappiness /proc/sys/vm/overcommit_memory /proc/sys/kernel/randomize_va_space; do
        echo "$f: $(cat $f 2>/dev/null || echo 'not available')"
    done
    section "limits";            ulimit -a; echo "memory limit per run (kB): $MEM_LIMIT_KB"
    section "compiler";          g++ --version | head -1; make --version | head -1; ldd --version | head -1
    section "load and processes at start"; uptime; ps -eo pid,pcpu,pmem,rss,args --sort=-pcpu | head -15 | cut -c1-150

    if command -v powershell.exe >/dev/null; then
        section "windows host"
        powershell.exe -NoProfile -NonInteractive -Command '
            "--- windows"; Get-CimInstance Win32_OperatingSystem | Format-List Caption,Version,BuildNumber,LastBootUpTime,TotalVisibleMemorySize,FreePhysicalMemory
            "--- machine"; Get-CimInstance Win32_ComputerSystem | Format-List Manufacturer,Model,TotalPhysicalMemory,NumberOfProcessors,NumberOfLogicalProcessors
            "--- cpu"; Get-CimInstance Win32_Processor | Format-List Name,NumberOfCores,NumberOfLogicalProcessors,MaxClockSpeed,CurrentClockSpeed,L2CacheSize,L3CacheSize
            "--- ram modules"; Get-CimInstance Win32_PhysicalMemory | Format-Table Manufacturer,PartNumber,Capacity,Speed,ConfiguredClockSpeed -AutoSize
            "--- disks"; Get-PhysicalDisk | Format-Table FriendlyName,MediaType,BusType,Size -AutoSize
            "--- power (BatteryStatus 2 = plugged in)"; powercfg /getactivescheme; Get-CimInstance Win32_Battery | Format-List BatteryStatus,EstimatedChargeRemaining
            "--- programs using the most memory"; Get-Process | Sort-Object WorkingSet64 -Descending | Select-Object -First 20 | Format-Table ProcessName,Id,@{n="MB";e={[int]($_.WorkingSet64/1MB)}} -AutoSize
            "--- .wslconfig"; Get-Content "$env:USERPROFILE\.wslconfig" -ErrorAction SilentlyContinue
        ' </dev/null 2>&1 | tr -d '\r'
        section "wsl version";   wsl.exe --version </dev/null 2>&1 | tr -d '\0\r'
    fi
}

info=$OUT/system_info.txt
[ -e "$info" ] && info=$OUT/system_info_continued_$(date +%Y%m%d_%H%M%S).txt
echo "recording system details in $info"
system_info > "$info" 2>&1

############################ build ############################

build() { # tree, name, [array size]
    [ -x "$OUT/bin/$2" ] && return
    local dir=$OUT/build_$2 log=$OUT/build_logs/$2.log
    make $1.debra has_libpapi=0 has_libnuma=$NUMA bin_dir=$dir ${3:+xargs=-DFATNODE_ARRAY_SIZE=$3} > "$log" 2>&1
    if [ ! -x "$dir/$1.debra" ] || ! grep -q -- -DDEBRA_NODE_RETIRE "$log"; then echo "BUILD FAILED: $2 (see $log)"; return; fi
    mv "$dir/$1.debra" "$OUT/bin/$2" && rmdir "$dir"
    echo "built $2"
}

TREES=orig
for t in fat pad; do for s in $SIZES; do TREES="$TREES ${t}_$s"; done; done

echo "building"
NUMA=$(./_check_lib.sh numa)   # checked once: its temp file is not safe for parallel builds
build $ORIG orig &
for s in $SIZES; do
    for job in "$FAT fat_$s" "$PAD pad_$s"; do
        while [ "$(jobs -rp | wc -l)" -ge 3 ]; do wait -n; done   # 3 at a time
        build $job $s &
    done
done
wait
for b in $TREES; do [ -x "$OUT/bin/$b" ] || exit 1; done

# keep the exact code and binaries that were measured
if [ ! -e "$OUT/source/checksums.txt" ]; then
    cp -r ../ds/$ORIG ../ds/$FAT ../ds/$PAD ../common/recordmgr/reclaimer_debra.h Makefile main.cpp LFT_SWEEP_PC.sh "$OUT/source/"
    (cd "$OUT" && sha256sum bin/* > source/checksums.txt)
fi

############################ run ############################

run() { # tree updates keys threads rep try -> sets tput, status
    local log=$OUT/run_logs/$1_u$2_k$3_n$4_r$5_try$6.log rc elapsed
    ( ulimit -c 0 -v $MEM_LIMIT_KB
      exec timeout --foreground -k 5 $RUN_TIMEOUT "$OUT/bin/$1" -nwork $4 -nprefill $PREFILL_THREADS \
           -insdel $2 $2 -rq 0 -k $3 -t $MS ) > "$log" 2>&1
    rc=$?
    tput=$(awk -F= '/^total_throughput=/ {print $2}' "$log")
    elapsed=$(awk -F: '/^elapsed milliseconds/ {print $2+0}' "$log")
    if grep -q bad_alloc "$log"; then status=OUT_OF_MEMORY
    elif [ $rc = 124 ] || [ $rc = 137 ]; then status=TIMEOUT
    elif [ $rc != 0 ] || [ -z "$tput" ]; then status=CRASH
    # the benchmark uses the system clock, which WSL can adjust during a run
    elif [ "$elapsed" -lt $((MS-50)) ] || [ "$elapsed" -gt $((MS+150)) ]; then status=BAD_CLOCK
    else status=OK; fi
    [ $status = OK ] || tput=
    gzip -f "$log"
}

average() {
    echo "tree,update_percent_each,keys,threads,avg_throughput,min,max,stddev,good_runs"
    awk -F, 'NR>1 && $7=="OK" { i=$1","$2","$3","$4; x=$6; if (!(i in c)) o[++m]=i
                 c[i]++; s[i]+=x; q[i]+=x*x; if (c[i]==1||x<lo[i]) lo[i]=x; if (x>hi[i]) hi[i]=x }
             END { for (j=1;j<=m;j++) { i=o[j]; a=s[i]/c[i]; v=c[i]>1?(q[i]-c[i]*a*a)/(c[i]-1):0
                   printf "%s,%.0f,%d,%d,%.0f,%d\n", i, a, lo[i], hi[i], sqrt(v>0?v:0), c[i] } }' "$CSV"
}

[ -e "$CSV" ] || echo "tree,update_percent_each,keys,threads,rep,throughput,status,time" > "$CSV"
total=$(( $(wc -w <<< "$TREES") * $(wc -w <<< "$UPDATES") * $(wc -w <<< "$KEYS") * $(wc -w <<< "$THREADS") * REPS ))
echo "running $total runs, results in $CSV"
n=0; new=0; t0=$SECONDS

for r in $(seq $REPS); do for u in $UPDATES; do for k in $KEYS; do for th in $THREADS; do
for b in $TREES; do
    n=$((n+1))
    grep -q "^$b,$u,$k,$th,$r," "$CSV" && continue
    run $b $u $k $th $r 1
    [ $status = OK ] || run $b $u $k $th $r 2
    echo "$b,$u,$k,$th,$r,$tput,$status,$(date +%H:%M:%S)" >> "$CSV"
    new=$((new+1)); left=$(( (SECONDS-t0) * (total-n) / new / 60 ))
    echo "[$n/$total, ~${left} min left] $b insdel=$u k=$k threads=$th rep=$r: ${tput:--} $status"
done; done; done; done
average > "$OUT/average.csv"
done

echo "finished $(date)" | tee -a "$OUT/finished.txt"
echo "averages: $OUT/average.csv"
awk -F, 'NR>1 && $7!="OK"' "$CSV" | cut -d, -f7 | sort | uniq -c
