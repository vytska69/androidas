#!/system/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Copies the useful end of logcat to the kernel's log while Android does not start.
# The console is all that the host application keeps of such a start ("Share
# console log"), and it has the kernel's and init's lines alone: they say that the
# zygote ended, but not why. adb, which could tell, is often not up by then.
#
# As "slow" it runs from early in the start and writes when the machine has run for
# about 3, 8, 18, 38 and 78 minutes; as "crash" init starts it each time the zygote
# has ended, with which the system server ends and begins. That one rests for half as
# long as the machine has run before init can start it again, so a system that crashes
# for ever has fewer and fewer of them. Either ends without a word once Android is up.
#
# The first time is before the application offers the log at a start that is not the
# first (3 minutes), the second before it does at a first start (8 minutes). The
# application counts from before the kernel, and init comes to this script after half
# a minute or, on a slow host, some minutes: so the first is by the machine's clock.

kind=$1
kmsg=${ANDARIUM_KMSG:-/dev/kmsg}
uptime=${ANDARIUM_UPTIME:-/proc/uptime}
# Seconds.
first=150
second=300
times=5
settle=3
shortest=60
# What one run may write: bytes and lines of each part, and bytes of a line. With
# the 50 or so bytes that the kernel and the prefix add to each line it is below
# 80 KB, so the application's last MiB of the console holds all of a long start.
crash_bytes=16000
crash_lines=130
error_bytes=32000
error_lines=270
step_bytes=3000
step_lines=30
line_bytes=300
# Below errors, only what says that something waits, or why a process was killed.
errors="*:E Watchdog:W ServiceManager:W libbinder.ServiceManagerCppClient:I
servicemanager:W HidlServiceManagement:I hwservicemanager:W SystemServiceManager:W
Zygote:W BootAnimation:W SurfaceFlinger:W PackageManager:W"
# How far the system server came.
steps="SystemServer SystemServerTiming SystemServiceManager Zygote"

# How long the machine has run.
up() {
    read -r seconds rest <"$uptime"
    echo "${seconds%%.*}"
}
started() { [ "$(getprop sys.boot_completed)" = 1 ]; }

# One write is one line of the kernel's log, whole, whatever else is written then.
say() { echo "<5>andarium-log: $*" >&3; }

# Copies its input, without what the application, or the runtime that waits for the
# end of the start, takes for a line of the kernel's or init's own wherever it is in
# a line (BootDiagnosis.swift, Boot.swift, console_boot_signal.hpp). A backslash
# would be an escape to some shells' echo.
copy() {
    cut -b "1-$line_bytes" | tail -n "$2" | tail -c "$1" | tr -d '\r' | sed \
        -e 's/\\/|/g' \
        -e 's/init: /init - /g' \
        -e 's/apexd: /apexd - /g' \
        -e 's/processing action/processing-action/g' \
        -e 's/Linux version/Linux-version/g' \
        -e 's/Kernel panic/Kernel-panic/g' \
        -e 's/system_server/system-server/g' \
        -e 's/NetBpfLoad/Net-BpfLoad/g' \
        -e 's/reboot_on_failure/reboot-on-failure/g' \
        -e 's/bpfloader-failed/bpfloader failed/g' |
        while IFS= read -r line; do
            [ -z "$line" ] || say "$line"
        done
}
# A service of logcat that does not answer must not hold the script.
read_log() { timeout 30 logcat -d -v time "$@" 2>/dev/null; }

dump() {
    states=
    for service in vold keystore2 surfaceflinger bootanim zygote; do
        states="$states $service=$(getprop init.svc.$service)"
    done
    say "begin: $1;$states"
    say "part: crashes"
    read_log -b crash | copy $crash_bytes $crash_lines
    say "part: errors and waits"
    set -f
    read_log -b main,system $errors | copy $error_bytes $error_lines
    say "part: steps of the system server"
    read_log -b main,system -s $steps | copy $step_bytes $step_lines
    set +f
    say "end"
}

! started || exit 0
# Not for appending, which the policy knows as another permission. An end with an
# error at each end of the zygote would be a service that keeps failing, to the
# application, and hide which one does; the policy's own record says what failed.
# So it is tried first: exec would end the shell with an error by itself.
true 3>"$kmsg" || exit 0
exec 3>"$kmsg"

case $kind in
    slow)
        wait=$((first - $(up)))
        [ $wait -ge $shortest ] || wait=$shortest
        sleep $wait
        count=1
        pause=$second
        while ! started; do
            dump "Android is not up, look $count of $times"
            [ $count -lt $times ] || exit 0
            count=$((count + 1))
            sleep $pause
            pause=$((pause * 2))
        done
        ;;
    crash)
        # The crash's own record can come after the end of the process.
        sleep $settle
        dump "the zygote ended before Android was up"
        rest=$(($(up) / 2))
        [ $rest -ge $shortest ] || rest=$shortest
        sleep $rest
        ;;
esac
