#!/usr/bin/env bash
set -euo pipefail

if (( BASH_VERSINFO[0] < 4 )); then
    echo "ERROR: bash 4.0+ required (current: $BASH_VERSION)" >&2
    exit 1
fi

# Usage:
#   ./media_scan_hdr.sh [path]
#
# Scans every .mkv under [path] at any depth (default: current directory) and
# lists each file whose first video stream is h264 with a PQ or HLG colour
# transfer. An h264 stream tagged this way is not an HDR combination Roku lists
# for h264, and such files stop on a Roku running the Plex app (README: HEVC
# and HDR sources). They need re-encoding with media_encode.sh, which
# tone-maps them to SDR BT.709.
#
# HEVC files are not reported: HDR10 on HEVC is a combination Roku lists.
# Hidden files (names starting with ".") are skipped.
# Read-only: no file is modified.
#
# Example for the NAS share mounted at /mnt/nas/plexmedia:
#   ./media_scan_hdr.sh /mnt/nas/plexmedia/Movies

TARGET="${1:-.}"

require() { command -v "$1" &>/dev/null || { echo "ERROR: '$1' not found on PATH" >&2; exit 1; }; }
require ffprobe
require find
require sort

[[ -d "$TARGET" ]] || { echo "ERROR: not a directory: $TARGET" >&2; exit 1; }

# Returns 0 if the colour transfer name is an HDR curve (PQ or HLG), 1 otherwise.
is_hdr_transfer() {
    [[ "$1" == "smpte2084" || "$1" == "arib-std-b67" ]]
}

# Probes the first video stream of a file. Sets PROBE_CODEC, PROBE_TRANSFER,
# PROBE_PRIMARIES and PROBE_DV_PROFILE. PROBE_TRANSFER and PROBE_PRIMARIES are
# "unknown" when untagged; PROBE_CODEC and PROBE_DV_PROFILE are empty when
# absent. Returns 1 if ffprobe fails.
probe_video() {
    local FILE="$1" INFO TRANSFER PRIMARIES
    PROBE_CODEC=""; PROBE_TRANSFER="unknown"; PROBE_PRIMARIES="unknown"; PROBE_DV_PROFILE=""

    # stdin is redirected so ffprobe can never consume the file list the
    # calling loop is reading.
    INFO="$(ffprobe -v error -select_streams v:0 -show_streams -i "$FILE" 2>/dev/null < /dev/null)" || return 1

    PROBE_CODEC="$(grep -m1 '^codec_name=' <<< "$INFO" | cut -d= -f2)" || true
    TRANSFER="$(grep -m1 '^color_transfer=' <<< "$INFO" | cut -d= -f2)" || true
    PRIMARIES="$(grep -m1 '^color_primaries=' <<< "$INFO" | cut -d= -f2)" || true
    PROBE_DV_PROFILE="$(grep -m1 '^dv_profile=' <<< "$INFO" | cut -d= -f2)" || true
    PROBE_TRANSFER="${TRANSFER:-unknown}"
    PROBE_PRIMARIES="${PRIMARIES:-unknown}"
    return 0
}

SCANNED=0
FLAGGED=0
PROBE_FAILED=0

echo "Scanning: $TARGET"
echo

while IFS= read -r -d '' FILE; do
    SCANNED=$(( SCANNED + 1 ))

    if ! probe_video "$FILE"; then
        echo "WARNING: could not probe: $FILE" >&2
        PROBE_FAILED=$(( PROBE_FAILED + 1 ))
        continue
    fi

    if [[ "$PROBE_CODEC" == "h264" ]] && is_hdr_transfer "$PROBE_TRANSFER"; then
        FLAGGED=$(( FLAGGED + 1 ))
        DETAIL="transfer=$PROBE_TRANSFER primaries=$PROBE_PRIMARIES"
        if [[ -n "$PROBE_DV_PROFILE" ]]; then
            DETAIL+=" dv_profile=$PROBE_DV_PROFILE"
        fi
        echo "REENCODE: $FILE  [$DETAIL]"
    fi
done < <(find "$TARGET" -type f -iname '*.mkv' ! -name '.*' -print0 | sort -z)

echo
echo "Scanned:        $SCANNED"
echo "Need re-encode: $FLAGGED"
echo "Probe failed:   $PROBE_FAILED"

if [[ -t 0 ]]; then
    echo
    read -n 1 -s -r -p "Press any key to close..."
    echo
fi
