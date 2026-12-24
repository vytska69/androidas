#!/system/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Turns on TalkBack for the foreground user, once, and stays until it runs: a
# person who turns it off later finds it off at the next start. Every step is in
# logcat under the tag below. It does what adb does for the host application
# (ScreenReader.swift), but as root: the firmware of some makers (Xiaomi) takes
# the permission to write settings from adb's user.
#
# Why one write is not enough (AccessibilityManagerService.java of Android 17):
# what a changed package posts (scheduleUpdatePermittedServices) can run before
# the service has read which screen readers are installed. The service then takes
# itself for initialised and switchUser returns without reading them. With an
# empty list it removes TalkBack from the setting, or leaves it there without
# starting it, until any package changes. So this script writes again, and
# changes a package itself: the voice, whose process that ends, not TalkBack.

tag=andarium_reader
mark=andarium_screen_reader_offered
# The TalkBack of this system is the first of these that it has, in the host's
# order (ScreenReader.services): the one the import adds, or a firmware's own.
readers="com.android.talkback/com.google.android.marvin.talkback.TalkBackService
com.google.android.marvin.talkback/com.google.android.marvin.talkback.TalkBackService
com.samsung.android.accessibility.talkback/com.samsung.android.marvin.talkback.TalkBackService"
# The voice that comes with the added TalkBack, and the ones of firmware.
engine=com.reecedunn.espeak
voices="$engine com.google.android.tts com.samsung.SMT"
# A round is five seconds and what the commands take. TalkBack has to run for
# `hold` of them, until the user is unlocked; after `rounds` the next start
# tries again.
pause=5
hold=12
rounds=180

said=
say() {
    [ "$*" = "$said" ] || log -p i -t $tag "$*"
    said=$*
}
get() {
    value=$(settings --user "$user" get secure "$1" 2>/dev/null) || return 1
    case "$value" in null) value= ;; esac
}
put() {
    if settings --user "$user" put secure "$1" "$2" >/dev/null 2>&1; then
        say "wrote $1=$2"
    else
        say "could not write $1"
        return 1
    fi
}

has() {
    case "$packages" in *"|package:$1|"*) ;; *) return 1 ;; esac
}
# Sets `talkback` to the system's own, or to nothing where it has none, `short`
# to the form in which Android itself writes it (flattenToShortString: Google's
# is .TalkBackService there) and `changed` to the voice that `refresh` may change.
find_reader() {
    packages=$(pm list packages --user "$user" 2>/dev/null) && [ -n "$packages" ] || return 1
    packages="|$(printf '%s' "$packages" | tr '\n' '|')|"
    talkback=
    for service in $readers; do
        package=${service%%/*}
        if has "$package"; then
            talkback=$service
            class=${service#*/}
            short=$package/${class#"$package"}
            break
        fi
    done
    changed=
    for name in $voices; do
        if has "$name"; then
            changed=$name
            break
        fi
    done
}

# An engine of the firmware may need a download or its maker's account first,
# so the added one is chosen where there is one, and a choice of the person's
# own stays. Without it Android takes the firmware's.
voice=
choose_voice() {
    has $engine && [ -z "$voice" ] && get tts_default_synth || return 0
    if [ -n "$value" ]; then
        say "voice: $value"
        voice=1
    else
        put tts_default_synth $engine && voice=1
    fi
}

# Android itself keeps accessibility_enabled; a 1 from here would outlive a
# TalkBack that it dropped.
turn_on() {
    put enabled_accessibility_services "${services:+$services:}$talkback"
}

# What the accessibility service says of TalkBack: running, starting, crashed or
# absent; unknown where its answer has another form.
look() {
    state=unknown
    dump=$(dumpsys -t 30 accessibility 2>/dev/null)
    # Every user's state is there; another's says nothing.
    case "$dump" in *"attributes:{id=$user,"*) ;; *) return ;; esac
    dump=${dump#*"attributes:{id=$user,"}
    case "$dump" in
        *"installedServiceCount="*"Bound services:{"*"Enabled services:{"*"Binding services:{"*"Crashed services:{"*) ;;
        *) return ;;
    esac
    installed=${dump#*"installedServiceCount="}
    installed=${installed%%[!0-9]*}
    dump=${dump#*"Bound services:{"}
    bound=${dump%%"Enabled services:{"*}
    dump=${dump#*"Enabled services:{"}
    enabled=${dump%%"Binding services:{"*}
    dump=${dump#*"Binding services:{"}
    binding=${dump%%"Crashed services:{"*}
    dump=${dump#*"Crashed services:{"}
    crashed=${dump%%"Client list"*}
    state=absent
    case "$enabled" in *"$package/"*) ;; *) return ;; esac
    case "$bound" in *"Service["*) state=running ;; esac
    case "$binding" in *"$package/"*) state=starting ;; esac
    case "$crashed" in *"$package/"*) state=crashed ;; esac
}

# Changes the voice's package between its two enabled states, which makes the
# accessibility service read the installed screen readers. A state that the
# package has already changes nothing, so the next call takes the other. One
# that the person disabled stays so, and without a voice nothing is changed.
next=enable
wait=0
refresh() {
    wait=$((wait - 1))
    [ $wait -lt 0 ] && [ -n "$changed" ] || return 0
    wait=3
    disabled=$(pm list packages -d --user "$user" "$changed" 2>/dev/null) || return 0
    case "$disabled" in *$changed*) return 0 ;; esac
    say "asking Android to read the installed readers again ($next)"
    pm $next --user "$user" "$changed" >/dev/null 2>&1 || say "pm $next failed"
    case $next in enable) next=default-state ;; *) next=enable ;; esac
}

# Returns only where the mark is missing and cannot be written.
finish() {
    [ -n "$offered" ] || put $mark 1 || return 0
    say "done: $1"
    exit 0
}

round=0
while :; do
    user=$(am get-current-user 2>/dev/null)
    case "$user" in
        '' | *[!0-9]*) say "no user yet" ;;
        *) get $mark && offered=$value && find_reader && break ;;
    esac
    round=$((round + 1))
    if [ $round -ge 24 ]; then
        say "gave up: Android names no user, reads no settings or lists no packages"
        exit 1
    fi
    sleep $pause
done
if [ -z "$talkback" ]; then
    say "this system has no TalkBack"
    exit 0
fi
say "start: user $user, $package, offered before: ${offered:-no}"

round=0
held=0
missing=0
wrote=
while [ $round -lt $rounds ]; do
    round=$((round + 1))
    [ -n "$offered" ] || choose_voice
    if ! get enabled_accessibility_services; then
        say "could not read the setting"
        sleep $pause
        continue
    fi
    services=$value
    case ":$services:" in
        *":$talkback:"* | *":$short:"*)
            wrote=1
            look
            say "TalkBack is on and $state; ${installed:-?} readers installed"
            case $state in
                running | unknown)
                    missing=0
                    held=$((held + 1))
                    # A system too busy to answer in time is asked again.
                    [ -z "$offered" ] || [ $state = unknown ] || finish "TalkBack is $state"
                    if [ $held -ge $hold ]; then
                        case "$(am get-started-user-state "$user" 2>/dev/null)" in
                            *RUNNING_UNLOCKED*) finish "TalkBack stays on" ;;
                        esac
                    fi
                    ;;
                absent)
                    held=0
                    # Its main thread was seen 20 seconds behind; an empty list
                    # needs no waiting.
                    missing=$((missing + 1))
                    if [ "$installed" = 0 ] || [ $missing -ge 3 ]; then refresh; fi
                    ;;
                *) held=0 ;;
            esac
            ;;
        *)
            [ -z "$offered" ] || finish "the person turned TalkBack off"
            if [ $held -ge $hold ]; then
                # Without the mark, too, it stays off; the mark is tried again.
                finish "TalkBack ran and was turned off"
                sleep $pause
                continue
            fi
            held=0
            if [ -n "$wrote" ]; then
                say "Android dropped TalkBack from the setting (round $round)"
                refresh
            fi
            turn_on && wrote=1
            ;;
    esac
    sleep $pause
done
[ $held -lt $hold ] || finish "TalkBack stays on, the user is still locked"
say "gave up: TalkBack does not run; the next start tries again"
exit 1
