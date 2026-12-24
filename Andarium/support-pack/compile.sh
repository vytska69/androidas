#!/system/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Does what init.compile.rc takes away from the start of Android: checks and
# compiles the code of the installed applications, once for each version of the
# system. Android's own job for this waits for an idle device that charges, and
# without either the code is checked again at every start of an application.
#
# ART skips a package that has what it needs, so a run that ends with the machine
# goes on at the next start. The priority is ART's for the background: a low one,
# with the threads that init.compile.rc sets. The steps are in logcat under the
# tag below.

tag=andarium_compile
# The version that is done, in the shell user's own directory: a maker may refuse
# that user the settings. It goes with the data of the virtual machine.
mark=${ANDARIUM_COMPILED:-/data/local/tmp/andarium_compiled}
reader=init.svc.andarium_screen_reader
interface=com.android.systemui
# Seconds: the time an Android that has just started has to itself, a round of
# waiting, and the longest rest after a package. The rest is as long as the
# package took, so that at least half of the time belongs to the person. The
# system's interface still starts for minutes after Android calls itself booted,
# for that no longer waits for the wallpaper (boot-overlay).
settle=300
pause=10
longest=30
# The memory in KiB that has to be available, and the rounds to wait for it or
# for the screen reader.
memory=262144
rounds=180

say() { log -p i -t $tag "$*"; }

# The system as far as its precompiled files depend on it.
version() {
    modules=$(pm list packages --apex-only --show-versioncode 2>/dev/null) || return 1
    [ -n "$modules" ] || return 1
    version=$({
        getprop ro.build.fingerprint
        getprop ro.odm.build.fingerprint
        echo "$modules" | sort
    } | cksum) || return 1
    version=${version% *}-${version#* }
}

wait_for_memory() {
    round=0
    while :; do
        available=$(grep MemAvailable: /proc/meminfo)
        available=${available#*:}
        available=${available% kB}
        # Without a number there is nothing to wait for.
        [ "$((available + 0))" -gt 0 ] 2>/dev/null || return 0
        [ "$((available + 0))" -lt $memory ] || return 0
        round=$((round + 1))
        [ $round -lt $rounds ] || return 1
        sleep $pause
    done
}

round=0
until version; do
    round=$((round + 1))
    if [ $round -ge 24 ]; then
        say "gave up: Android does not answer"
        exit 1
    fi
    sleep $pause
done
[ "$(cat "$mark" 2>/dev/null)" != "$version" ] || exit 0

sleep $settle
round=0
while [ "$(getprop $reader)" = running ] && [ $round -lt $rounds ]; do
    round=$((round + 1))
    sleep $pause
done

packages=
count=0
first=
last=
for package in $(pm list packages 2>/dev/null | sort -u); do
    package=${package#package:}
    count=$((count + 1))
    # The screen reader and its voice come first, so that the next start has their
    # machine code even where this one ends soon; both have run for minutes by
    # now, and ART compiles what its record of that names. The interface takes the
    # longest by far.
    case $package in
        com.android.talkback | com.google.android.marvin.talkback | \
            com.samsung.android.accessibility.talkback | com.reecedunn.espeak)
            first="$first $package"
            ;;
        "$interface") last=$interface ;;
        *) packages="$packages $package" ;;
    esac
done
if [ $count = 0 ]; then
    say "gave up: Android names no packages"
    exit 1
fi
say "start: $count packages"

begun=$(date +%s)
failed=0
lost=0
missed=
for package in $first $packages $last; do
    if ! wait_for_memory; then
        say "gave up: too little memory; the next start goes on"
        exit 1
    fi
    before=$(date +%s)
    if answer=$(pm compile -r bg-dexopt "$package" 2>&1); then
        lost=0
        case "$answer" in
            *Failure*)
                failed=$((failed + 1))
                say "$package failed"
                ;;
        esac
    else
        case "$answer" in
            # Removed since the list was made.
            *"Error: "*) lost=0 ;;
            *)
                missed=1
                lost=$((lost + 1))
                if [ $lost -ge 5 ]; then
                    say "gave up: Android does not answer; the next start goes on"
                    exit 1
                fi
                ;;
        esac
    fi
    took=$(($(date +%s) - before))
    [ $took -lt 5 ] || say "$package took $took seconds"
    [ $took -ge 1 ] || took=1
    [ $took -le $longest ] || took=$longest
    sleep $took
done

if [ -n "$missed" ]; then
    say "not complete; the next start goes on"
    exit 1
fi
if ! { echo "$version" >"$mark"; } 2>/dev/null; then
    say "could not write $mark; the next start looks again"
    exit 1
fi
say "done after $(($(date +%s) - begun)) seconds, $failed failed"
