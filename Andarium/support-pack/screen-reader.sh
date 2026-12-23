#!/system/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Turns on TalkBack for the foreground user, once: a person who turns it off
# later finds it off at the next start. The shell user may write these settings,
# as adb does for the host application (ScreenReader.swift). What fails leaves
# the mark out, and the next start tries again.

mark=andarium_screen_reader_offered
talkback=com.android.talkback/com.google.android.marvin.talkback.TalkBackService
engine=com.reecedunn.espeak

user=$(am get-current-user) || exit 1
case "$user" in '' | *[!0-9]*) exit 1 ;; esac

get() {
    value=$(settings --user "$user" get secure "$1") || exit 1
    case "$value" in null) value= ;; esac
}
put() {
    settings --user "$user" put secure "$1" "$2" || exit 1
}

get $mark
[ -z "$value" ] || exit 0

# An engine of the firmware may need a download or its maker's account first,
# and a choice of the person's own stays.
get tts_default_synth
[ -n "$value" ] || put tts_default_synth $engine

get enabled_accessibility_services
case ":$value:" in
    *":$talkback:"*) ;;
    *) put enabled_accessibility_services "${value:+$value:}$talkback" ;;
esac
put accessibility_enabled 1
put $mark 1
