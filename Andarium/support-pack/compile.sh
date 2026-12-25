#!/system/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Does what init.compile.rc takes away from the start of Android: checks and
# compiles the code of the installed applications, once for each version of the
# system. Android's own job for this waits for an idle device that charges, and
# without either the code is checked again at every start of an application.
#
# A run that ends with the machine goes on at the next start, after the packages
# that it has finished, so the short steps that a start gains most from come first.
# The priority is ART's for the background: a low one, with the threads and the
# weight that init.compile.rc sets. The steps are in logcat under the tag below.

tag=andarium_compile
# The version that is done, in the shell user's own directory: a maker may refuse
# that user the settings. It goes with the data of the virtual machine.
mark=${ANDARIUM_COMPILED:-/data/local/tmp/andarium_compiled}
# Until then: the version in the first line, then a finished step in each.
finished=$mark.list
# Another number makes a system that is done go through its packages once more.
revision=3
# The property exists only where init has started the screen reader's script.
reader=init.svc.andarium_screen_reader
# The screen reader. All of its code to machine code (speed) took three to five
# minutes, which a short session does not have: the parts that ART saw in use
# (speed-profile) come first, and the whole later, where ART has a record of them.
readers="com.android.talkback com.google.android.marvin.talkback
com.samsung.android.accessibility.talkback"
# The voice that comes with it is small and gets the whole at once.
voice=com.reecedunn.espeak
# The firmware's voices, with ART's record of their use.
voices="com.google.android.tts com.samsung.SMT"
# The interface. HyperOS has machine code for it, but made for another list of
# libraries than the one it runs with, so ART refuses that at every start. With
# the maker's own record beside it this is a short job. Where the firmware wants
# all of its code compiled (speed) it takes the longest by far and is the last.
interface=com.android.systemui
# Large, and at every start in use beside the reader, without any checked code in
# HyperOS: over nine minutes of checking, added up over the threads of a second
# start. First only checked (verify); ART's filter for the background gets its turn
# with the rest.
large="com.google.android.gms com.google.android.googlequicksearchbox"
# What the person touches most, with no machine code in HyperOS this machine takes:
# the keyboard every letter, the home screen every return to it, the settings and the
# dialer. Compiled whole (speed) so no letter, swipe or page waits for the interpreter,
# before the large background pair below. The giants (gms, search) stay at verify: all
# of their code to machine code would take the data disk and many minutes for little
# that the person feels.
heavy="com.google.android.inputmethod.latin com.android.settings
com.android.launcher3 com.miui.home com.android.phone"
# What else every start runs, while the reader waits for its processors: the
# settings, the system's own, the interface around it. Until they are checked, each
# start checks them again; that took up to 29 seconds for one of them
# (com.google.android.as) in a second start. They and the rest get ART's filter for
# the background, which is machine code for what a record of their use names, and
# where there is none only checks the code.
second="org.lineageos.lineagesettings org.lineageos.lineageparts
com.android.permissioncontroller com.google.android.permissioncontroller
com.android.providers.media.module com.google.android.providers.media.module
com.google.android.as com.android.providers.contacts
com.android.server.telecom com.android.networkstack
com.google.android.networkstack com.google.android.setupwizard com.xiaomi.xmsf
com.android.inputmethod.latin
com.stevesoltys.seedvault
com.android.statementservice com.android.devicelockcontroller"
# Seconds: the time an Android that has just started has to itself without a screen
# reader, a round of waiting, and the longest rest after a step. The rest is as long
# as the step took, so that at least half of the time belongs to the person. The
# system's interface still starts for minutes after Android calls itself booted,
# for that no longer waits for the wallpaper (boot-overlay).
settle=300
pause=10
longest=30
# The memory in KiB that has to be available, and the rounds to wait for it; the
# space in KiB that has to be free on the data disk; the rounds to wait for the
# reader's first words, and the seconds that it has to itself after them.
memory=262144
rounds=180
space=1048576
silence=60
words=30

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

# With a screen reader its first words are the sign: they need the processors more
# than this does, and after them there is no reason to wait. At three first starts
# compiling began one to two and a half minutes before them, and one that waited
# longer had not finished one package before the session ended. Android records every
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
else
    sleep $settle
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
take $readers
readers=$taken
take $voice
voice=$taken
take $voices
voices=$taken
take $interface
interface=$taken
take $large
large=$taken
take $heavy
heavy=$taken
take $second
second=$taken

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

# The name of a step in the list: a package alone stands for ART's own filter.
name() {
    case $1 in own) step=$2 ;; *) step=$1/$2 ;; esac
}
done_before() {
    name "$1" "$2"
    case "$before" in *" $step "*) ;; *) return 1 ;; esac
}
# Whether the package has machine code for a part of it.
has_part() {
    case "$(pm art dump "$1" 2>/dev/null)" in *"[status=speed-profile]"*) ;; *) return 1 ;; esac
}

# One step: how (part, speed, verify or own) and the package.
compile() {
    ! done_before "$1" "$2" || return 0
    package=$2
    case $1 in
        # A record of one short session is below ART's limit for using it.
        part) filter="--force-merge-profile" ;;
        own) filter= ;;
        *) filter="-m $1" ;;
    esac
    if ! wait_for_memory; then
        say "gave up: too little memory; the next start goes on"
        exit 1
    fi
    # Without a number there is no limit.
    free=$(df -k /data 2>/dev/null | tail -n 1 | tr -s ' ' | cut -d ' ' -f 4)
    case $free in
        '' | *[!0-9]*) ;;
        *)
            if [ "$free" -lt $space ]; then
                say "gave up: too little space; the next start goes on"
                exit 1
            fi
            ;;
    esac
    since=$(date +%s)
    answered=1
    if answer=$(pm compile $filter -r bg-dexopt "$package" 2>&1); then
        lost=0
        case "$answer" in
            *Failure*)
                # At the end of the machine ART's service can go before this
                # script, and the step has not failed then.
                sleep $pause
                failed=$((failed + 1))
                say "$package failed"
                # Compiling all of it can take more memory or time than there is.
                # Checked code is what the others get, and spares the check at
                # each start.
                [ "$1" != speed ] || pm compile -r bg-dexopt "$package" >/dev/null 2>&1
                ;;
        esac
    else
        case "$answer" in
            # Removed since the list was made, or an option that ART lacks.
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
    # Without a record of its use there is no part: the next start asks again.
    if [ "$1" = part ] && [ -n "$answered" ] && ! has_part "$package"; then answered=; fi
    [ -z "$answered" ] || { echo "$step" >>"$finished"; } 2>/dev/null
    took=$(($(date +%s) - since))
    [ $took -lt 5 ] || say "$step took $took seconds"
    [ $took -ge 1 ] || took=1
    [ $took -le $longest ] || took=$longest
    sleep $took
}

whole=
for package in $readers; do
    ! done_before speed "$package" || continue
    compile part "$package"
    if has_part "$package"; then
        whole="$whole $package"
    else
        compile speed "$package"
    fi
done
for package in $voice; do compile speed "$package"; done
for package in $voices; do compile part "$package"; done
[ -n "$missed" ] || say "the reader and the voice are ready for the next start"
case "$(getprop dalvik.vm.systemuicompilerfilter)" in
    speed | everything) ;;
    *)
        for package in $interface; do compile own "$package"; done
        interface=
        ;;
esac
for package in $heavy; do compile speed "$package"; done
for package in $large; do compile verify "$package"; done
for package in $second; do compile own "$package"; done
for package in $whole; do compile speed "$package"; done
[ -n "$missed" ] || say "what every start runs is done"
for package in $listed $voices $large $interface; do compile own "$package"; done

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
