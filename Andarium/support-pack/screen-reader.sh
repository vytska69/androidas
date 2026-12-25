#!/system/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Turns on TalkBack for the foreground user, once, and stays until it runs: a
# person who turns it off later finds it off at the next start. Every step is in
# logcat under the tag below. It does what adb does for the host application
# (ScreenReader.swift), but as root: the firmware of some makers (Xiaomi) takes
# the permission to write settings from adb's user.
#
# It starts with the zygote and writes the setting in the seconds between
# Android's settings and its accessibility service (SystemServer.java,
# InstallSystemProviders and StartAccessibilityManagerService). The service then
# finds TalkBack there, as at every later start, and binds it while the rest of
# Android still starts. Where that moment is missed, the setting waits until the
# service can keep it.
#
# Why one write is not enough (AccessibilityManagerService.java of Android 17):
# what a changed package posts (scheduleUpdatePermittedServices) can run before
# the service has read which screen readers are installed. The service then takes
# itself for initialised and switchUser returns without reading them. A setting
# that is there already it leaves alone, without starting TalkBack, until any
# package changes; from one that is written now, it removes TalkBack. So this
# script changes a package itself, and writes where the list is not empty. Such a
# change is one of those that spoil switchUser, so at a later start, where the
# setting is there already, the script leaves switchUser its turn first.

tag=andarium_reader
mark=andarium_screen_reader_offered
# The TalkBack of this system is the first of these that it has, in the host's
# order (ScreenReader.services): the one the import adds, or a firmware's own.
readers="com.android.talkback/com.google.android.marvin.talkback.TalkBackService
com.google.android.marvin.talkback/com.google.android.marvin.talkback.TalkBackService
com.samsung.android.accessibility.talkback/com.samsung.android.marvin.talkback.TalkBackService"
# The voice that both odm images add, and the ones of firmware.
engine=com.reecedunn.espeak
voices="$engine com.google.android.tts com.samsung.SMT"
# The package to change is the first of these that the system has. Its process
# ends with that, so the first ones are of AOSP and have none that runs.
changeable="com.android.backupconfirm com.android.htmlviewer $voices"
# A round is five seconds and what the commands take. TalkBack has to run for
# `hold` of them, until the user is unlocked; after `rounds` the next start
# tries again. They count from the end of the start of Android, before which a
# round is longer, for the start needs the processors. `patience` rounds are for
# an empty list of readers; then the setting is written nevertheless.
pause=5
early_pause=10
hold=12
rounds=180
patience=10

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

booted=
booted() {
    [ -n "$booted" ] || [ "$(getprop sys.boot_completed)" != 1 ] || booted=1
    [ -n "$booted" ]
}
rest() {
    if booted; then sleep $pause; else sleep $early_pause; fi
}
# The rest after a `refresh` of a first start, in which Android drops a TalkBack
# that was written before it knew the readers. A look each second sees that at
# once, where the whole rest and the long question of `keeps` took 21 seconds from
# the reading of the readers to TalkBack's process.
watch() {
    seconds=0
    while [ $seconds -lt $early_pause ] && ! booted; do
        sleep 1
        seconds=$((seconds + 1))
        get enabled_accessibility_services || continue
        case ":$value:" in *":$talkback:"* | *":$short:"*) ;; *) return 0 ;; esac
    done
    refreshed=
}
# Before it, no application's service can start and no list of readers be read.
started=
user_started() {
    [ -n "$started" ] || case "$(am get-started-user-state "$user" 2>/dev/null)" in
        *BOOTING* | *RUNNING*) started=1 ;;
    esac
    [ -n "$started" ]
}

has() {
    case "$packages" in *"|package:$1|"*) ;; *) return 1 ;; esac
}
# Sets `talkback` to the system's own, or to nothing where it has none, `short`
# to the form in which Android itself writes it (flattenToShortString: Google's
# is .TalkBackService there) and `changed` to what `refresh` may change.
find_reader() {
    if ! packages=$(pm list packages --user "$user" 2>/dev/null) || [ -z "$packages" ]; then
        packages=
        return 1
    fi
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
    for name in $changeable; do
        if has "$name"; then
            changed=$name
            break
        fi
    done
}

# Without a chosen voice TalkBack takes the first one it finds, but drops it when
# the start of Android ends and when storage is mounted, and connects anew: it
# compares its voice with this setting alone (FailoverTextToSpeech.java,
# updateDefaultEngine and handleMediaStateChanged, the same in HyperOS's). In one
# start that cost 53 seconds. So the setting is written, before TalkBack runs,
# for a later change to another voice makes it connect anew, too. A choice of the
# person's stays.
#
# At the first start it is the added voice: Google's loads its data for 9 to 16
# seconds and answers its first questions for up to 14 more, and one of a firmware
# may need a download or its maker's account first. The person chooses another in
# Android's settings. At a later start they know a voice already, so it is the one
# that TalkBack found itself.
voice=
choose_voice() {
    [ -z "$voice" ] && get tts_default_synth || return 0
    if [ -n "$value" ]; then
        say "voice: $value"
        voice=1
        return 0
    fi
    chosen=
    if [ -z "$offered" ] && has $engine; then
        chosen=$engine
    else
        # In Android's order, which is TalkBack's: the first engine of its answer
        # that is not the added one and that the system has is the voice the person
        # knows, whatever its name. Only a name in `voices` is written; where an
        # unknown one comes first the setting is left empty, for a later known one
        # would replace the voice the person knows. The added one is taken only
        # where the answer names no other engine. Without an answer our own order
        # decides, and nothing falls through to the added one unknowingly.
        found=$(pm query-services --components --user "$user" \
            -a android.intent.action.TTS_SERVICE 2>/dev/null)
        other= espeak=
        for name in $found; do
            name=${name%%/*}
            has "$name" || continue
            [ "$name" = $engine ] && { espeak=1; continue; }
            other=1
            case " $voices " in *" $name "*) chosen=$name ;; esac
            break
        done
        if [ -z "$other" ]; then
            if [ -n "$espeak" ]; then
                chosen=$engine
            else
                for name in $voices; do
                    [ "$name" = $engine ] && continue
                    has "$name" && {
                        chosen=$name
                        break
                    }
                done
            fi
        fi
    fi
    if [ -z "$chosen" ]; then
        voice=1
    else
        put tts_default_synth "$chosen" && voice=1
    fi
}

# Starts the voice before TalkBack asks for it: the chosen one, and without a
# choice the firmware's, which Android takes then; none that is not in `voices`.
# Android gives a voice 30 seconds to connect (ServiceConnector.java); a first
# start, which unpacks its data, took longer in all four that were read for this,
# and TalkBack then drops its first words and connects anew up to three times. A
# service of an application in the background may start only from the list for a
# while; Android stops it by itself once nobody is bound to it and that time is
# over. The intent is the one with which Android itself binds a voice
# (TextToSpeechManagerPerUserService.java).
#
# Only a process counts as success. Before Android is ready for processes it takes
# the request and holds it (mProcessesOnHold in ProcessList.java), for 35 and 56
# seconds in two starts. A request that it took is not repeated before the end of
# the start: that only costs time then, and taking the entry away can stop a service
# that nobody is bound to yet. Before that end nothing is counted, for a request
# can come too early in several ways; after it there are three attempts.
warm=0
taken=
warm_voice() {
    [ $warm -lt 3 ] && get tts_default_synth || return 0
    speaker=$value
    if [ -z "$speaker" ]; then
        # The added one is chosen soon.
        ! has $engine || return 0
        for name in $voices; do
            if has "$name"; then
                speaker=$name
                break
            fi
        done
    fi
    case " $voices " in
        *" $speaker "*) ;;
        *)
            warm=3
            return 0
            ;;
    esac
    if pidof "$speaker" >/dev/null 2>&1; then
        say "the voice runs"
        warm=3
        return 0
    fi
    # The entry goes to the network policy, which the list knows from the boot phase
    # 500 on; one from before it kills the system server (mNetworkPolicyManagerInternal
    # in DeviceIdleController.java), as two first starts showed. This service is the
    # first that comes after that phase in every system (SystemServer.java).
    if ! booted; then
        case "$(service check safety_center 2>/dev/null)" in *": found"*) ;; *) return 0 ;; esac
        [ -z "$taken" ] || return 0
    else
        warm=$((warm + 1))
    fi
    # An entry from before the activity manager is known to the list never reaches
    # it, and a second one only prolongs that (DeviceIdleController.java,
    # addPowerSaveTempWhitelistAppDirectInternal): so it is taken away first.
    cmd deviceidle tempwhitelist -r -u "$user" "$speaker" >/dev/null 2>&1
    cmd deviceidle tempwhitelist -u "$user" -d 600000 "$speaker" >/dev/null 2>&1
    if am start-service --user "$user" -a android.intent.action.TTS_SERVICE \
        -p "$speaker" >/dev/null 2>&1; then
        taken=1
        say "asked for the voice"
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
    installed=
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

# Changes a package's enabled state and back, which makes the accessibility
# service read the installed screen readers. Both, for a state that the package
# has already changes nothing: at least one of them is a change, and none is left
# behind. One that the person disabled stays so, and without a package nothing is
# changed.
#
# At a later start it waits while the user is BOOTING: in four of four second
# starts switchUser came within that time and would have bound TalkBack, but the
# change that this script had made before made it return in three, and TalkBack's
# process started 40 to 106 seconds after it instead of 2. A first start does not
# wait: there the change is what bound TalkBack, before switchUser came. The first
# change that Android sees can still be the one that it skips
# (onSomePackagesChanged), so at a later start the next one follows sooner.
wait=0
refreshed=
refresh() {
    if [ -n "$offered" ] && ! booted; then
        case "$(am get-started-user-state "$user" 2>/dev/null)" in
            *BOOTING*) return 0 ;;
        esac
    fi
    wait=$((wait - 1))
    [ $wait -lt 0 ] && [ -n "$changed" ] || return 0
    wait=3
    [ -z "$offered" ] || wait=1
    disabled=$(pm list packages -d --user "$user" "$changed" 2>/dev/null) || return 0
    case "$disabled" in *$changed*) return 0 ;; esac
    say "asking Android to read the installed readers again ($changed)"
    for change in enable default-state; do
        pm $change --user "$user" "$changed" >/dev/null 2>&1 || say "pm $change failed"
    done
    refreshed=1
}

# Whether the accessibility service would keep TalkBack in the setting now: it
# does not exist yet, or it knows the installed readers. Asks it to read them
# where it does not.
asked=0
keeps() {
    case "$(service check accessibility 2>/dev/null)" in *": not found"*) return 0 ;; esac
    look
    if [ -z "$installed" ]; then
        # Too busy, or of another form: during the start there is time to wait.
        booted
        return
    fi
    [ "$installed" = 0 ] && [ -n "$changed" ] && [ $asked -lt $patience ] || return 0
    ! booted || asked=$((asked + 1))
    ! user_started || refresh
    return 1
}

# Returns only where the mark is missing and cannot be written.
finish() {
    [ -n "$offered" ] || put $mark 1 || return 0
    say "done: $1"
    exit 0
}

# The users of a system whose first one has no person are known at its end.
if [ "$(getprop ro.fw.mu.headless_system_user)" = true ]; then
    until booted; do sleep $early_pause; done
fi

# The packages are there some seconds before the settings, and the accessibility
# service some seconds after those.
round=0
user=
talkback=
packages=
while :; do
    [ -n "$user" ] || user=$(am get-current-user 2>/dev/null)
    case "$user" in
        '' | *[!0-9]*) user= ;;
        *) if [ -n "$packages" ] || find_reader; then get $mark && offered=$value && break; fi ;;
    esac
    if booted; then
        round=$((round + 1))
        if [ $round -ge 24 ]; then
            say "gave up: Android names no user, reads no settings or lists no packages"
            exit 1
        fi
        sleep $pause
    elif [ -n "$packages" ]; then
        sleep 1
    else
        sleep 4
    fi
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
seen=
while [ $round -lt $rounds ]; do
    ! booted || round=$((round + 1))
    # During the start the setting comes first, and the voice right after it.
    [ -n "$offered" ] || [ -z "$booted$wrote" ] || choose_voice
    if ! get enabled_accessibility_services; then
        say "could not read the setting"
        rest
        continue
    fi
    services=$value
    case ":$services:" in
        *":$talkback:"* | *":$short:"*)
            wrote=1
            seen=1
            choose_voice
            if ! user_started; then
                rest
                continue
            fi
            warm_voice
            look
            say "TalkBack is on and $state; ${installed:-?} readers installed"
            case $state in
                running | unknown)
                    missing=0
                    ! booted || held=$((held + 1))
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
            # What goes during the start, Android dropped, not the person.
            [ -z "$offered" ] || { [ -n "$seen" ] && ! booted; } ||
                finish "the person turned TalkBack off"
            if [ $held -ge $hold ]; then
                # Without the mark, too, it stays off; the mark is tried again.
                finish "TalkBack ran and was turned off"
                rest
                continue
            fi
            held=0
            [ -z "$wrote" ] || say "Android dropped TalkBack from the setting (round $round)"
            # What goes right after a `refresh` goes because Android has read the
            # readers, so it is written without a question, and once: a second time
            # shows that it was something else.
            if [ -n "$refreshed" ] || keeps; then
                refreshed=
                turn_on && wrote=1 && choose_voice
            else
                refreshed=
                say "Android does not know the installed readers yet"
            fi
            ;;
    esac
    if [ -n "$refreshed" ] && [ -z "$offered$booted" ]; then
        watch
    else
        refreshed=
        rest
    fi
done
[ $held -lt $hold ] || finish "TalkBack stays on, the user is still locked"
say "gave up: TalkBack does not run; the next start tries again"
exit 1
