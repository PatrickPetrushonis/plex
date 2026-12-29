#!/usr/bin/env bash
# config.sh: Paths and settings for media.sh. Source, don't run directly.
# VIDEOS_BASE, DOWNLOADS_BASE, BACKUP_BASE, NAS_MOUNT, CRF, PRESET, TUNE, MAX_COPY_KBPS,
# MAX_OUTPUT_GB and STAGE_SETTLE_SECONDS take overrides at call time, e.g.:
#   VIDEOS_BASE=/mnt/scratch/Videos ./media.sh encode
#   DOWNLOADS_BASE=/mnt/scratch/Downloads ./media.sh rename
#   BACKUP_BASE=/mnt/scratch/backup ./media.sh encode -n
#   NAS_MOUNT=/mnt/other/plexmedia ./media.sh stage -n
#   CRF=18 PRESET=slow ./media.sh encode
#   TUNE=animation MAX_COPY_KBPS=0 ./media.sh encode
#   MAX_OUTPUT_GB=0 ./media.sh encode
# The directories below derive from the four base variables; a direct override is ignored.
#
# shellcheck disable=SC2034
# File-wide: INPUT_DIR, UNENCODED_DIR, MAGNETS_DIR, DOWNLOADS_INPUT_DIR,
# NAS_STAGE_DIR, NAS_LIBRARY_DIR, STAGE_SETTLE_SECONDS and ENCODER_ARGS are
# written here and read by media.sh; shellcheck cannot see across that boundary standalone.

: "${VIDEOS_BASE:=$HOME/Videos}"
: "${DOWNLOADS_BASE:=$HOME/Downloads}"
# Video backup pool: encoded sources (media_encode.sh -A) and the magnet files.
: "${BACKUP_BASE:=$HOME/backup/videos}"
# Mount point of the NAS share (see nas_setup_mount.sh). The share root, not a
# subpath: nas_setup_mount.sh refuses a "#" in a subpath, so the "#staging"
# folder name is added below instead.
: "${NAS_MOUNT:=/mnt/nas/plexmedia}"

INPUT_DIR="$VIDEOS_BASE/input"
OUTPUT_DIR="$VIDEOS_BASE/output"
ARCHIVE_DIR="$VIDEOS_BASE/encoded"
BACKUP_DIR="$BACKUP_BASE"
# Where media_encode.sh -A moves a title that does not fit on the drive holding its
# folder under $BACKUP_DIR.
OVERFLOW_DIR="$BACKUP_BASE/#overflow"
UNENCODED_DIR="$VIDEOS_BASE/unencoded"
# Magnet files, <Category>/<Name>.md, that media_inventory.py compares with the media.
MAGNETS_DIR="$BACKUP_BASE/#magnets"

DOWNLOADS_INPUT_DIR="$DOWNLOADS_BASE/Complete"

# NAS folder that media_stage.sh fills from $ARCHIVE_DIR.
NAS_STAGE_DIR="$NAS_MOUNT/#staging"

# NAS folder whose category folders media_prod.sh moves finished files into.
NAS_LIBRARY_DIR="$NAS_MOUNT"

CRF="${CRF:-20}"
PRESET="${PRESET:-slow}"

# x264 -tune value; empty passes none. animation suits anime and other 2D
# animation with flat textures; 3D animation and live action suit film or none.
TUNE="${TUNE:-}"

# An h264 source whose overall bitrate (kb/s, audio included) is above this is
# re-encoded instead of copied, so Blu-ray remuxes shrink; 0 always copies.
MAX_COPY_KBPS="${MAX_COPY_KBPS:-8000}"

# Size limit for each encoded video file, in decimal GB; 0 for none. A source larger than
# this is encoded in two passes at a bitrate computed to fit, and an output over it is
# rejected (see README: Output size limit).
MAX_OUTPUT_GB="${MAX_OUTPUT_GB:-10}"

# Seconds a file in $ARCHIVE_DIR must have gone unmodified before stage moves it,
# so a copy media_encode.sh -M is still writing is not picked up; 0 skips the check.
STAGE_SETTLE_SECONDS="${STAGE_SETTLE_SECONDS:-60}"

ENCODER_ARGS=(-r -s -c "$CRF" -p "$PRESET" -K "$MAX_COPY_KBPS" -X "$MAX_OUTPUT_GB" -o "$OUTPUT_DIR" -M "$ARCHIVE_DIR" -A "$BACKUP_DIR" -V "$OVERFLOW_DIR")
[[ -z "$TUNE" ]] || ENCODER_ARGS+=(-T "$TUNE")
