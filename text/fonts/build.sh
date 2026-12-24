#!/bin/sh
# Rebuilds Inter.ttf from the official release's InterVariable.ttf (4.1):
# Latin, Greek and Cyrillic, weights 400 to 700. Needs fonttools.
#
#     ./build.sh InterVariable.ttf
set -eu
part=$(mktemp)
fonttools varLib.instancer "$1" opsz=14 wght=400:700 -o "$part"
fonttools subset "$part" --output-file="$(dirname "$0")/Inter.ttf" \
    --layout-features=kern,liga,calt,ccmp,locl,mark,mkmk,tnum,frac,case \
    --unicodes=U+0020-024F,U+02B0-0304,U+0308,U+0327,U+0328,U+0370-03FF,U+0400-052F,U+1E00-1EFF,U+2000-206F,U+2070-209F,U+20A0-20BF,U+2100-214F,U+2150-218F,U+2190-21FF,U+2200-22FF,U+25A0-25FF,U+FFFD
