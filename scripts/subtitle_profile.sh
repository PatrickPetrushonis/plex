#!/usr/bin/env bash
# subtitle_profile.sh: Measures a subtitle file so a script can tell a full track
# from a forced one, a duplicate from a different track, and a closed-caption track
# from a plain one by content instead of by file name or position.
# Sourced by media_rename.sh and media_encode.sh. Source, don't run directly.
#
# Functions:
#   subtitle_profile FILE               Sets SUB_CUES, SUB_MARKS and SUB_HASH
#   subtitle_is_forced_size CUES MAX    Returns 0 when CUES is under FORCED_MAX_PERCENT of MAX
#
# shellcheck disable=SC2034
# File-wide: SUB_CUES, SUB_MARKS and SUB_HASH are written here and read by the
# scripts that source this file; shellcheck cannot see across that boundary standalone.

# Include guard: safe to source twice.
[[ -n "${SUBTITLE_PROFILE_LOADED:-}" ]] && return 0
SUBTITLE_PROFILE_LOADED=1

# A track whose cue count is under this percentage of the largest track of the same
# language and episode is forced-sized. Measured on one release: a track of 3 cues
# beside tracks of 43 KB and 44 KB. Whether the same percentage holds on other releases
# is Unknown.
FORCED_MAX_PERCENT=10

# Measures FILE. SUB_CUES counts the lines with a "-->" timing arrow (srt, vtt) or a
# leading "Dialogue:" (ass, ssa); SUB_MARKS counts the lines with a square bracket, a
# parenthesis or a music note, the marks of sound descriptions; SUB_HASH is the
# sha256 of the whole file. An unreadable file gives 0, 0 and an empty hash.
subtitle_profile() {
    local n
    SUB_CUES=0; SUB_MARKS=0; SUB_HASH=""
    [[ -r "$1" ]] || return 0
    n="$(LC_ALL=C grep -a -c -E -e '-->|^Dialogue:' -- "$1" 2>/dev/null)" || true
    SUB_CUES="${n:-0}"
    n="$(LC_ALL=C grep -a -c -E -e '[][()]|♪|♫' -- "$1" 2>/dev/null)" || true
    SUB_MARKS="${n:-0}"
    SUB_HASH="$(sha256sum -- "$1" 2>/dev/null)" || true
    SUB_HASH="${SUB_HASH%% *}"
    return 0
}

# Returns 0 when CUES is under FORCED_MAX_PERCENT of MAX, the cue count of the
# largest track beside it. Returns 1 when MAX is 0. Arguments: cues, max.
subtitle_is_forced_size() {
    (( $2 > 0 )) || return 1
    (( $1 * 100 < $2 * FORCED_MAX_PERCENT ))
}
