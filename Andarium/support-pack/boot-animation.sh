#!/system/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Lets the boot animation of this system run where it is a slow one.
#
# The vendor's init turns every boot animation off (init.kernarium.rc sets
# debug.sf.nobootanimation), for the release's own has 60 frames a second, and
# drawing them cost 28 seconds of a cold start and 16 of a warm one while the
# system server needed the processors. The cost is that of the frames, each of
# which is drawn and then composed on the whole screen, and nothing in Android
# limits their number: the animation's file states it. So this reads the file. A
# system without one has Android's own animation, which stops at 12 frames a
# second "to preserve CPU" (BootAnimation.cpp); that is the limit here, too.
# HyperOS 4 has 5.
#
# Init goes on beside this script. SurfaceFlinger, which starts the animation, reads
# the property when it is ready itself, long after this has ended. Each step has an
# end, and whatever fails or comes too late leaves the animation off, as it was.

limit=12
root=$ANDARIUM_ROOT

# The files in the order in which BootAnimation.cpp looks for them.
file=
for path in /apex/com.android.bootanimation/etc /product/media /oem/media /system/media; do
    if [ -r "$root$path/bootanimation.zip" ]; then
        file=$root$path/bootanimation.zip
        break
    fi
done

# ro.product.bootanim.file can give the product's another name, and this domain may
# not read it. Where there is only such a file, its rate is not known.
if [ -z "$file" ]; then
    for path in "$root"/product/media/bootanimation*.zip; do
        [ ! -e "$path" ] || exit 0
    done
fi

if [ -n "$file" ]; then
    # The first line of the description: width, height, frames a second.
    line=$(timeout 5 unzip -p "$file" desc.txt 2>/dev/null | head -n 1 | tr -d '\r')
    set -f
    fields=
    for field in $line; do
        case $field in *[!0-9]*) break ;; esac
        fields=$((fields + 1))
        rate=$field
        [ $fields -lt 3 ] || break
    done
    [ "$fields" = 3 ] && [ "$rate" -ge 1 ] && [ "$rate" -le $limit ] || exit 0
fi
setprop debug.sf.nobootanimation 0
