#!/usr/bin/bash
# Usage: run-build-with-retry.sh <attempts> <stall-minutes> <command...>
#
# Runs <command> and re-runs it if it fails or prints nothing for
# <stall-minutes>. Used on riscv64, where the emulated builders hit
# intermittent .NET hangs (csc/VBCSCompiler deadlocks) and MSBuild node
# crashes. The VMR build skips repos that already finished
# (repo-projects/Directory.Build.targets: RepoBuild Outputs=Build.complete),
# so a retry resumes at the repo that failed.

attempts=$1
stall_seconds=$(( $2 * 60 ))
shift 2

log=$(mktemp)
# Leftover MSBuild/compiler servers keep sbuild's pipe open even after a
# successful build (1500 min idle in Test 4 resolute), so kill them on any exit.
trap 'rm -f "$log"; pkill -KILL -f -- "/nodemode:|VBCSCompiler" 2>/dev/null' EXIT

for (( attempt = 1; attempt <= attempts; attempt++ )); do
    # .NET 11 build.sh fakes .git/{config,HEAD}, then rejects --release-manifest on re-run.
    [[ -d .git && ! -e .git/index ]] && rm -rf .git
    echo "=== Build attempt $attempt/$attempts started at $(date)"
    : > "$log"

    # Own process group, so a stalled build can be killed with all its children.
    setsid "$@" > >(tee "$log") 2>&1 &
    pid=$!

    # The child stays a zombie until `wait`, so check its state, not kill -0.
    while [[ "$(ps -o stat= -p "$pid")" != Z* && -n "$(ps -o stat= -p "$pid")" ]]; do
        sleep 10
        idle=$(( $(date +%s) - $(stat --format=%Y "$log") ))
        if (( idle >= stall_seconds )); then
            echo "=== No build output for $(( idle / 60 )) minutes at $(date), killing the build"
            ps -eo pid,etime,time,stat,args --sort=start_time | grep -E '/dotnet|VBCSCompiler|MSBuild|bincore/csc' | grep -v grep | cut -c1-200
            for p in $(pgrep -f '/dotnet|/nodemode:|VBCSCompiler|bincore/csc'); do
                echo "--- threads of $p: $(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | cut -c1-150)"
                for t in /proc/"$p"/task/*; do echo "$(cat "$t/comm") $(cut -d' ' -f3 "$t/stat") $(cat "$t/wchan")"; done 2>/dev/null
                command -v gdb >/dev/null && timeout 120 gdb -batch -p "$p" -ex 'thread apply all bt 12' 2>&1 | head -400
            done
            kill -TERM -- "-$pid" 2>/dev/null
            sleep 30
            kill -KILL -- "-$pid" 2>/dev/null
        fi
    done

    wait "$pid"
    rc=$?
    (( rc == 0 )) && exit 0
    echo "=== Build attempt $attempt/$attempts failed with exit code $rc at $(date)"

    # A hung compiler server would be reused by the next attempt (same pipe name).
    pkill -KILL -f -- '/nodemode:|VBCSCompiler' 2>/dev/null
    sleep 5
done

exit "$rc"
