#!/system/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Does what init.compile.rc takes away from the start of Android: checks and
# compiles the code of the installed applications, once for each version of the
# system. Android's own job for this waits for an idle device that charges, and
# without either the code is checked again at every start of an application.
#
# A run that ends with the machine goes on at the next start, after the packages
# that it has finished. The priority is ART's for the background: a low one, with
# the threads that init.compile.rc sets. The steps are in logcat under the tag
# below.

tag=andarium_compile
# The version that is done, in the shell user's own directory: a maker may refuse
# that user the settings. It goes with the data of the virtual machine.
mark=${ANDARIUM_COMPILED:-/data/local/tmp/andarium_compiled}
# Until then: the version in the first line, then a finished package in each.
finished=$mark.list
# Another number makes a system that is done go through its packages once more.
revision=2
# The property exists only where init has started the screen reader's script.
reader=init.svc.andarium_screen_reader
# The screen reader and the voice that comes with it get machine code for all of
# their code (speed), whatever ART's record of their use names. The packages below
# get ART's filter for the background, which is machine code for what such a record
# names, and where there is none only checks the code: that is all that the reader
# got in four of four first starts ("there is no valid profile").
first="com.android.talkback com.google.android.marvin.talkback
com.samsung.android.accessibility.talkback com.reecedunn.espeak"
# What every start runs, while the reader waits for its processors: the firmware's
# voices and the settings, the system's own, the interface around it. Until they
# are checked, each start checks them again; that took up to 29 seconds for one of
# them (com.google.android.as) in a second start.
second="com.google.android.tts com.samsung.SMT com.android.settings
org.lineageos.lineagesettings org.lineageos.lineageparts
com.android.permissioncontroller com.google.android.permissioncontroller
com.android.providers.media.module com.google.android.providers.media.module
com.google.android.as com.android.providers.contacts com.android.phone
com.android.server.telecom com.android.networkstack
com.google.android.networkstack
com.android.inputmethod.latin com.google.android.inputmethod.latin
com.android.launcher3 com.miui.home com.stevesoltys.seedvault
com.android.statementservice com.android.devicelockcontroller"
# The interface takes the longest by far, so it is the last one.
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
# for the screen reader; the rounds to wait for its first words, and the seconds
# that it has to itself after them.
memory=262144
rounds=180
silence=60
words=60

say() { log -p i -t $tag "$*"; }

# The system as far as its precompiled files depend on it.
version() {
    modules=$(pm list packages --apex-only --show-versioncode 2>/dev/null) || return 1
    [ -n "$modules" ] || return 1
    version=$({
        echo $revision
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
# The first words need the processors more than this does: at three first starts
# compiling began one to two and a half minutes before them. Android records every
# text that a voice has spoken. The wait has an end, for a person who has turned the
# reader off.
if [ -n "$(getprop $reader)" ]; then
    round=0
    while [ $round -lt $silence ]; do
        case "$(logcat -b events -d -s tts_speak_success 2>/dev/null)" in
            *tts_speak_success*)
                sleep $words
                break
                ;;
        esac
        round=$((round + 1))
        sleep $pause
    done
fi

# The packages of this system, each between spaces, without the overlays: those
# have resources and no code. A path may have a "=" of its own, or a space.
listed=" "
count=0
lines=$(pm list packages -f 2>/dev/null | sort -u)
fields=$IFS
IFS='
'
for line in $lines; do
    count=$((count + 1))
    case $line in
        */overlay/*) ;;
        *=*) listed="$listed${line##*=} " ;;
    esac
done
IFS=$fields
if [ $count = 0 ]; then
    say "gave up: Android names no packages"
    exit 1
fi

# Moves the named packages that the system has from `listed` to `taken`.
take() {
    taken=
    for name in "$@"; do
        case "$listed" in
            *" $name "*)
                taken="$taken $name"
                listed="${listed%%" $name "*} ${listed#*" $name "}"
                ;;
        esac
    done
}
take $first
first=$taken
take $second
second=$taken
take $interface
interface=$taken

before=" $(cat "$finished" 2>/dev/null | tr '\n' ' ') "
case "$before" in
    " $version "*) ;;
    *)
        before=" "
        { echo "$version" >"$finished"; } 2>/dev/null
        ;;
esac
say "start: $count packages"

begun=$(date +%s)
failed=0
lost=0
missed=
filter="-m speed"
# The two marks are where another part begins.
for package in $first : $second :: $listed $interface; do
    case "$package" in
        :)
            filter=
            continue
            ;;
        ::)
            [ -n "$missed" ] || say "what every start runs is done"
            continue
            ;;
    esac
    case "$before" in *" $package "*) continue ;; esac
    if ! wait_for_memory; then
        say "gave up: too little memory; the next start goes on"
        exit 1
    fi
    since=$(date +%s)
    answered=1
    if answer=$(pm compile $filter -r bg-dexopt "$package" 2>&1); then
        lost=0
        case "$answer" in
            *Failure*)
                failed=$((failed + 1))
                say "$package failed"
                # Compiling all of it can take more memory or time than there is.
                # Checked code is what the others get, and spares the check at
                # each start.
                [ -z "$filter" ] || pm compile -r bg-dexopt "$package" >/dev/null 2>&1
                ;;
        esac
    else
        case "$answer" in
            # Removed since the list was made.
            *"Error: "*) lost=0 ;;
            *)
                answered=
                missed=1
                lost=$((lost + 1))
                if [ $lost -ge 5 ]; then
                    say "gave up: Android does not answer; the next start goes on"
                    exit 1
                fi
                ;;
        esac
    fi
    [ -z "$answered" ] || { echo "$package" >>"$finished"; } 2>/dev/null
    took=$(($(date +%s) - since))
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
rm -f "$finished"
say "done after $(($(date +%s) - begun)) seconds, $failed failed"
