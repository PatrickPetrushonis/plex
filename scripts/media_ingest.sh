#!/usr/bin/env bash
# media_ingest.sh: Rename finished downloads into Plex naming and move them to the
#            holding directory, stopping for a person only when something
#            needs a decision.
#
# Usage:  ./media_ingest.sh [OPTIONS] <source_dir> <holding_dir>
#
# Steps, in order, against <source_dir> (the completed-downloads directory):
#   0. Assess: each top-level entry is checked before anything is renamed. An
#      entry stays untouched and is listed for review when it holds a file the
#      pipeline does not handle (anything that is not a video, a subtitle the
#      encoder can pair with a video, or a disposable file: DISPOSABLE_EXTS and
#      DISPOSABLE_NAMES below), a video file ffprobe finds no video stream in, or
#      no video file at all.
#      That covers music, books, applications, archives and unfinished or
#      corrupt videos. An assessed-out entry is passed to media_rename.sh -E, so
#      the rename never touches it, and is never purged, classified or moved.
#   1. Snapshot: the size and modification time of every file under <source_dir>
#      are recorded. The record is compared again after the rename (step 3).
#   2. Preview: media_rename.sh -n -x on the whole directory. A failure (exit 1)
#      stops the run before anything changes. A skipped, unmatched or
#      to-be-deleted file (exit 2) does not stop it: the rename still runs.
#   3. Rename: media_rename.sh -x with no input attached, so a subtitle-deletion
#      prompt is answered "no" instead of blocking an unattended run. Every file
#      that can be renamed is renamed. A failure (exit 1) stops the run before
#      the move. Exit 2 (a file skipped or left unmatched) stops the run with
#      exit 2 before the move, after the renames.
#      The rename does not delete anything but unsupported-language subtitles.
#   4. Classify: media_classify.py names a category folder for each top-level
#      entry that holds a video file (the categories are listed in
#      media_categories.sh). An entry it cannot place stays and is listed for
#      review; an entry whose lookup could not complete stays and the next run
#      retries it. Classification also holds a movie whose TMDB runtime and
#      file duration disagree.
#   5. Tidy and move: an entry that was classified first loses its disposable
#      files and the subtitles in folders with no video that no video of the
#      entry names. A subtitle that has a video but is not beside it stays, is
#      reported and makes the run exit 2. They are moved to
#      OPDIR/Trash/<date_time>/, never deleted, and a file of any other kind is
#      never touched. Folders this empties are removed. A dry run lists the
#      disposable files and does not judge subtitles, which the rename has not
#      moved yet. Then each classified entry moves to <holding_dir>/<Category>/, unless
#      the files changed during step 3. An entry with no video stays. A folder
#      whose name already exists in its category folder is merged into it at file
#      level: each file moves to the same relative path, a file whose name already
#      exists there stays and is reported, and the folders emptied by the moves are
#      removed. A file whose name already exists as a different kind of entry
#      stays and is reported.
#
# Options:
#   -n              Dry run: runs the preview, then prints
#                   what a real run does; renames and moves nothing, takes no
#                   lock and writes no log (default: off)
#   -C FILE         Category overrides for the classifier: "Title (YYYY)", a
#                   tab, a category, one per line. A missing file means no
#                   overrides (default: ../data/ingest_categories.tsv)
#   -L FILE         Library folder list for the classifier: the label stage's
#                   plex_folders.csv, which gives it the shows already in Plex
#                   (default: ../data/plex_folders.csv)
#   -O DIR          Operational directory: logs (OPDIR/Logs) and the lock file
#                   (OPDIR/.locks), never <source_dir> itself; real runs only.
#                   Default: this script's own directory
#   -h              Show this help
#
# Files written by a real run (under OPDIR/Logs):
#   Ingest.log          One line per move, hold, collision and failure
#   Trash/              The files tidied from classified entries, one folder per run
#   Ingest_review.txt   What needs a person: the preview output, or the held and
#                       colliding entries. Rewritten only when its content
#                       changes; removed when nothing needs review
#   Ingest_state        The exit code and a hash of the source and holding
#                       directories after a run that stopped non-zero; removed
#                       after a run that exits 0
#
# Exit codes:
#   0  Nothing to do, files changed during the rename, every entry moved, or
#      entries deferred to the next run because a lookup could not complete
#   1  media_rename.sh failed, a move failed, or bad usage
#   2  Something needs a person (see Ingest_review.txt): an assessed-out entry
#      counts, so a run with one exits 2 even after everything else moved
#
# Notes:
#   • Refuses to run as root: the folders and logs it creates must belong to
#     the user who owns the library
#   • Requires bash 4.4+ (mapfile -d), GNU find (-printf), flock, sha256sum,
#     realpath, python3, ffprobe, and media_rename.sh, media_classify.py,
#     media_categories.sh, media_progress.sh and video_exts.sh alongside this
#     script. A real run
#     needs the TMDB_API_KEY environment variable (the key plex_labels.sh uses),
#     checked before anything is renamed
#   • One run per <source_dir> at a time; a second run exits 1 immediately. The
#     lock file is named ingest_<hash>.lock, apart from media_rename.sh's
#     <hash>.lock for the same directory, so the two never block each other
#   • A run that finds both directories exactly as the last non-zero run left
#     them repeats that exit code at once, with no rename or log
#     line. Renaming a file, or adding or removing a name in either directory,
#     starts the run over
#   • The category is chosen from the renamed names, so a dry run does not show
#     it. A lookup that cannot complete defers the entry. While an entry is
#     deferred the run records no state, so the next run retries it even when
#     another entry needs a person
#   • A top-level entry is moved whole. With a clean preview every video under
#     it is already renamed, so a folder never leaves half renamed
#   • Merging never overwrites: a file that already exists at its destination stays in
#     <source_dir>, with its folder, and is listed in the review file. The entry then counts
#     as a collision, not as moved, and the next run merges what is left once the
#     collision is resolved
#   • On a terminal, the preview, rename and each classification show a spinner
#     with the elapsed time. A run without a terminal (a callback, cron) prints
#     none of it
#   • Known limitation: an entry that arrives between the snapshot and the
#     preview is renamed with the rest. The change is detected after the rename
#     and the move waits for the next run, but the rename has already happened

set -euo pipefail

# Bash version guard (mapfile -d, used below, arrived in bash 4.4)
if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4) )); then
    echo "ERROR: bash 4.4+ required (current: $BASH_VERSION)" >&2
    exit 1
fi

# Dependency check
require() { command -v "$1" &>/dev/null || { echo "ERROR: '$1' not found on PATH" >&2; exit 1; }; }
require find
require flock
require sha256sum
require sort
require cmp
require mktemp
require sleep
require python3
require ffprobe
require realpath
find / -maxdepth 0 -printf '' &>/dev/null || {
    echo "ERROR: find must support -printf (GNU findutils)" >&2
    exit 1
}

# The script creates folders and logs the library's owner must be able to use;
# under sudo they would belong to root.
if [[ $EUID -eq 0 ]]; then
    echo "ERROR: do not run this with sudo, it creates folders and logs a normal user needs to own." >&2
    exit 1
fi

# Defaults
DRY_RUN=0
OPERATIONAL_DIR=""
OVERRIDES_FILE=""
FOLDERS_FILE=""

# Usage
usage() {
    grep '^#' "$0" | grep -v '#!/' | sed 's/^# \{0,2\}//' || true
    exit 0
}

# Arg parsing
while getopts ":C:L:O:nh" opt; do
    case $opt in
        C) OVERRIDES_FILE="$OPTARG" ;;
        L) FOLDERS_FILE="$OPTARG" ;;
        O) OPERATIONAL_DIR="$OPTARG" ;;
        n) DRY_RUN=1 ;;
        h) usage ;;
        :) echo "ERROR: Option -$OPTARG requires an argument." >&2; exit 1 ;;
        \?) echo "ERROR: Unknown option: -$OPTARG" >&2; exit 1 ;;
    esac
done
shift $(( OPTIND - 1 ))

[[ $# -eq 2 ]] || {
    echo "Usage: $0 [OPTIONS] <source_dir> <holding_dir>" >&2
    echo "  Run $0 -h for full help." >&2
    exit 1
}
SOURCE_DIR="${1%/}"
HOLD_DIR="${2%/}"

if [[ ! -d "$SOURCE_DIR" ]]; then
    echo "ERROR: Source directory '$SOURCE_DIR' does not exist." >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -z "$OPERATIONAL_DIR" ]] && OPERATIONAL_DIR="$SCRIPT_DIR"

RENAME_SH="${SCRIPT_DIR}/media_rename.sh"
[[ -x "$RENAME_SH" ]] || {
    echo "ERROR: media_rename.sh not found or not executable next to this script (${SCRIPT_DIR})" >&2
    exit 1
}

# Video extensions (video_exts.sh, alongside this script): the same list
# media_rename.sh and media_encode.sh read.
[[ -r "${SCRIPT_DIR}/video_exts.sh" ]] || {
    echo "ERROR: video_exts.sh not found next to this script (${SCRIPT_DIR})" >&2
    exit 1
}
# shellcheck source=./video_exts.sh
source "${SCRIPT_DIR}/video_exts.sh"

# The classifier and the category list (media_categories.sh, which
# media_release.sh also reads), alongside this script.
CLASSIFY_PY="${SCRIPT_DIR}/media_classify.py"
[[ -r "$CLASSIFY_PY" ]] || {
    echo "ERROR: media_classify.py not found next to this script (${SCRIPT_DIR})" >&2
    exit 1
}
[[ -r "${SCRIPT_DIR}/media_categories.sh" ]] || {
    echo "ERROR: media_categories.sh not found next to this script (${SCRIPT_DIR})" >&2
    exit 1
}
# shellcheck source=./media_categories.sh
source "${SCRIPT_DIR}/media_categories.sh"
# Spinner and runtime helpers (media_progress.sh, alongside this script).
[[ -r "${SCRIPT_DIR}/media_progress.sh" ]] || {
    echo "ERROR: media_progress.sh not found next to this script (${SCRIPT_DIR})" >&2
    exit 1
}
# shellcheck source=./media_progress.sh
source "${SCRIPT_DIR}/media_progress.sh"
[[ -n "$OVERRIDES_FILE" ]] || OVERRIDES_FILE="${SCRIPT_DIR}/../data/ingest_categories.tsv"
[[ -n "$FOLDERS_FILE" ]] || FOLDERS_FILE="${SCRIPT_DIR}/../data/plex_folders.csv"
# The classifier looks up every entry on TMDB. Checked here, before the rename,
# so a missing key never leaves renamed entries that cannot be sorted.
if (( ! DRY_RUN )) && [[ -z "${TMDB_API_KEY:-}" ]]; then
    echo "ERROR: TMDB_API_KEY is not set; put it in ~/.config/plex_env (template: plex_env.example), a TMDB v3 API key that media_classify.py needs" >&2
    exit 1
fi
# Without the library list the classifier cannot tell a series movie from a
# movie, so say so once here instead of once per entry.
if [[ ! -f "$FOLDERS_FILE" ]]; then
    echo "WARNING: library list not found: $FOLDERS_FILE; series movies are not detected" >&2
    FOLDERS_FILE=""
fi

# Canonical paths, so the nesting check below holds for any spelling of them.
SOURCE_REAL="$(realpath -- "$SOURCE_DIR")"
HOLD_REAL="$(realpath -m -- "$HOLD_DIR")"

# The holding directory is never the source or inside it: a move would then
# target the directory it is reading from.
if [[ "$HOLD_REAL" == "$SOURCE_REAL" || "$HOLD_REAL" == "$SOURCE_REAL"/* ]]; then
    echo "ERROR: holding directory '$HOLD_DIR' is the source directory or inside it." >&2
    exit 1
fi

# Set once this run holds the lock and has made its scratch directory; the EXIT
# trap below removes each, only when this run created it.
LOCK_FILE=""
WORK_DIR=""

# Concurrency lock, on descriptor 7 (media_rename.sh uses 8 and 9, and runs as a
# child of this script). A dry run only reads: it takes no lock and creates no
# directory or file.
LOG_FILE="/dev/null"
REVIEW_FILE=""
STATE_FILE=""
TRASH_DIR=""
TRASH_STAMP=""
if (( ! DRY_RUN )); then
    LOCK_DIR="${OPERATIONAL_DIR}/.locks"
    mkdir -p -- "$LOCK_DIR"
    LOCK_HASH="$(printf '%s' "$SOURCE_REAL" | sha256sum | cut -d' ' -f1)"
    LOCK_PATH="${LOCK_DIR}/ingest_${LOCK_HASH}.lock"
    exec 7>"$LOCK_PATH"
    if ! flock -n 7; then
        echo "ERROR: another ingest is already running against $SOURCE_DIR (lock: $LOCK_PATH)" >&2
        exit 1
    fi
    # Registered only after the lock is acquired, so a failed acquisition never
    # deletes another process's lock file, and before any step that could fail.
    LOCK_FILE="$LOCK_PATH"
    # Removes the lock file on any exit, including SIGINT and SIGTERM (SIGKILL
    # skips EXIT traps). WORK_DIR is removed too once it exists.
    trap '[[ -z "$WORK_DIR" ]] || rm -rf -- "$WORK_DIR" 2>/dev/null || true; rm -f -- "$LOCK_FILE" 2>/dev/null || true' EXIT

    WORK_DIR="$(mktemp -d)"
    LOG_DIR="${OPERATIONAL_DIR}/Logs"
    mkdir -p -- "$LOG_DIR" "$HOLD_DIR"
    LOG_FILE="${LOG_DIR}/Ingest.log"
    TRASH_DIR="${OPERATIONAL_DIR}/Trash"
    TRASH_STAMP="$(date '+%Y%m%d_%H%M%S')"
    REVIEW_FILE="${LOG_DIR}/Ingest_review.txt"
    STATE_FILE="${LOG_DIR}/Ingest_state"
fi

# Appends one timestamped line to LOG_FILE. Sets nothing.
log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG_FILE"; }

# Counters
PROMOTED=0
HELD=0
UNCLASSIFIED=0
DEFERRED_LOOKUP=0
COLLIDED=0
MERGED=0
FAILED=0
ASSESS_HELD_COUNT=0
declare -A ASSESS_HELD=()
declare -a EXCLUDE_ARGS=()
REVIEW_TEXT=""
CLASS_CATEGORY=""
CLASS_REASON=""
ENTRY_NUM=0
ENTRY_TOTAL=0

# Appends one line to REVIEW_TEXT, the text a person must read. Argument: line.
add_review() { REVIEW_TEXT+="$1"$'\n'; }

# Reports an entry left untouched because the assessment found something the
# pipeline does not handle: prints, logs and counts it, and adds it to the review
# text. Arguments: name, reason.
report_assess_hold() {
    echo "NEEDS A DECISION (assessed: $2; left untouched): $1"
    log "ASSESSED OUT ($2): $1"
    add_review "NEEDS A DECISION (assessed: $2; left untouched in $SOURCE_DIR): $1. Remove what does not belong, or move the entry out by hand; the next run assesses it again."
    ASSESS_HELD_COUNT=$(( ASSESS_HELD_COUNT + 1 ))
}

# Reports an entry left in the source directory because it holds no video file:
# prints, logs and counts it, and adds it to the review text. Argument: name.
report_held() {
    echo "HELD (no video file inside; left in place): $1"
    log "HELD (no video file): $1"
    add_review "HELD (no video file inside; left in $SOURCE_DIR): $1"
    HELD=$(( HELD + 1 ))
}

# Reports an entry left in the source directory because its name already exists
# in its category folder in the holding directory and cannot be merged (a file, or a
# folder and a file with the same name). Prints, logs and counts it, and adds it to
# the review text. Arguments: name, category folder.
report_collision() {
    echo "COLLISION (name already exists in $2 and cannot be merged; source kept): $1"
    log "COLLISION: $2/$1"
    add_review "COLLISION (name already exists in $2 and cannot be merged; source kept in $SOURCE_DIR): $1"
    COLLIDED=$(( COLLIDED + 1 ))
}

# Reports one file of a merged entry that stays in the source directory because its
# destination exists: prints, logs and adds it to the review text; the caller counts the
# entry. Arguments: path relative to the category folder, the reason.
report_file_collision() {
    echo "COLLISION ($2; source kept): $1"
    log "COLLISION: $1 ($2)"
    add_review "COLLISION ($2; source kept in $SOURCE_DIR): $1"
}

# Reports an entry left in the source directory because the classifier needs a
# person to place it: prints, logs and counts it, and adds it to the review
# text. Arguments: name, reason.
report_unclassified() {
    echo "NEEDS A DECISION ($2; left in place): $1"
    log "UNCLASSIFIED ($2): $1"
    add_review "NEEDS A DECISION ($2; left in $SOURCE_DIR): $1. Name its category in $OVERRIDES_FILE, or move it into a category folder under $HOLD_DIR by hand."
    UNCLASSIFIED=$(( UNCLASSIFIED + 1 ))
}

# Reports an entry left in the source directory because a lookup could not
# complete: prints, logs and counts it. It is not added to the review text; the
# next run retries it. Arguments: name, reason.
report_deferred() {
    echo "DEFERRED ($2; the next run retries): $1"
    log "DEFERRED ($2): $1"
    DEFERRED_LOOKUP=$(( DEFERRED_LOOKUP + 1 ))
}

# Reports a move that did not complete: prints, logs and counts it. Argument:
# name, with the reason when it is not a failed mv.
report_failure() {
    echo "  [FAILED] move: $1" >&2
    log "FAILED (move): $1"
    FAILED=$(( FAILED + 1 ))
}

# Publishes REVIEW_TEXT as REVIEW_FILE only when it differs from the file's
# current content, so a problem that persists across runs is logged once, and
# removes REVIEW_FILE when nothing needs review. Real runs only. Sets nothing.
finish_review() {
    (( DRY_RUN )) && return 0
    if [[ -z "$REVIEW_TEXT" ]]; then
        rm -f -- "$REVIEW_FILE"
        return 0
    fi
    if [[ ! -f "$REVIEW_FILE" ]] || ! printf '%s' "$REVIEW_TEXT" | cmp -s - "$REVIEW_FILE"; then
        printf '%s' "$REVIEW_TEXT" > "$REVIEW_FILE"
        log "NEEDS REVIEW: $REVIEW_FILE"
        echo "Review file written: $REVIEW_FILE"
    fi
    return 0
}

# Prints one hash of the size and modification time of every file under DIR. It
# changes when a file is added, removed, grown or rewritten, and not when files
# are renamed or moved, so it can be compared across the rename. Argument: dir.
tree_signature() {
    find "$1" -type f -printf '%s\t%T@\n' | LC_ALL=C sort | sha256sum | cut -d' ' -f1
}

# Prints one hash of every path under the source directory with its type, size
# and modification time, plus the top-level names in the holding directory.
# Unlike tree_signature it changes when a file is renamed, a held name appears or
# disappears (in a category folder too), or the overrides file changes, so a
# person's fix makes the next run start over.
state_signature() {
    {
        find "$SOURCE_DIR" -mindepth 1 -printf '%P\t%y\t%s\t%T@\n'
        find "$HOLD_DIR" -mindepth 1 -maxdepth 2 -printf 'held\t%P\n'
        if [[ -f "$OVERRIDES_FILE" ]]; then
            printf 'overrides\t%s\n' "$(sha256sum < "$OVERRIDES_FILE")"
        fi
    } | LC_ALL=C sort | sha256sum | cut -d' ' -f1
}

# Records RC and the current state_signature in STATE_FILE, so the next run that
# finds nothing changed repeats RC without redoing the work, or removes
# STATE_FILE when RC is 0 or an entry was deferred, so a deferred lookup is
# retried by the next run. Real runs only. Argument: exit code.
record_state() {
    (( DRY_RUN )) && return 0
    if (( $1 == 0 || DEFERRED_LOOKUP > 0 )); then
        rm -f -- "$STATE_FILE"
    else
        printf '%s %s\n' "$1" "$(state_signature)" > "$STATE_FILE"
    fi
    return 0
}

# Ends the run: publishes the review text, records the state and exits with RC.
# Real runs only reach it with a non-zero RC, apart from the nothing-to-ingest
# and clean-finish exits. Argument: exit code.
stop_run() {
    finish_review
    record_state "$1"
    exit "$1"
}

# Ends the run for a person to look at: the review text is DESCRIPTION followed
# by the captured output in FILE. Real runs only. Arguments: exit code,
# description, output file.
stop_for_review() {
    local rc="$1" description="$2" output_file="$3"
    add_review "$description"
    REVIEW_TEXT+="$(<"$output_file")"$'\n'
    stop_run "$rc"
}

# Prints the top-level entries of the source directory, NUL-delimited and sorted.
list_entries() {
    find "$SOURCE_DIR" -mindepth 1 -maxdepth 1 -print0 | LC_ALL=C sort -z
}

# Returns 0 when the path is a video file or a directory holding one, by the
# extension list in video_exts.sh. Argument: path.
entry_has_video() {
    local found
    found="$(find "$1" -type f -regextype posix-extended -iregex ".*\.(${VIDEO_EXTS})$" -print -quit)" || true
    [[ -n "$found" ]]
}

# Subtitle extensions the encoder can pair with a video (subtitle_mux.sh,
# SUBTITLE_SIDECAR_EXTS).
SIDECAR_SUB_EXTS="srt|vtt|ass|ssa|idx|sub|sup|smi"
# Files that are safe to remove from an entry that holds a video: release notes,
# checksums, links and pictures the encoder never reads. A file on neither this
# list nor the video and subtitle lists makes the whole entry assessed-out.
DISPOSABLE_EXTS="nfo|txt|sfv|url|md5|sha1|diz|jpg|jpeg|png|gif|webp"
# Exact file names (lower case), for a disposable file whose extension is not
# safe to list on its own.
DISPOSABLE_NAMES="rarbg_do_not_mirror.exe"
PURGED=0
STRAY_SUBTITLES=0

# Returns 0 when the file name is on the disposable list (DISPOSABLE_EXTS,
# DISPOSABLE_NAMES), compared in lower case. Argument: file base name.
is_disposable() {
    local lower="${1,,}" ext=""
    [[ "$lower" == *.* ]] && ext="${lower##*.}"
    [[ " ${DISPOSABLE_NAMES} " == *" ${lower} "* ]] && return 0
    [[ -n "$ext" && "$ext" =~ ^(${DISPOSABLE_EXTS})$ ]]
}

# Checks one top-level entry before any rename. Returns 0 when it is fit for the
# rest of the run, 1 with ASSESS_REASON set when it is not: it holds a file that
# is neither a video, a subtitle sidecar nor disposable, or a video file in which
# ffprobe finds no video stream (a picture attached to an audio file does not
# count). An entry with no video file at all fails too: its subtitle-extension
# files (a data file called .sub, say) would otherwise be read by the rename as
# subtitles with no video and stop every other entry. Argument: entry path.
assess_entry() {
    local entry="$1" file base ext lower probe
    local -a unknown=()
    local -A seen=()
    ASSESS_REASON=""
    while IFS= read -r -d '' file; do
        base="${file##*/}"
        lower="${base,,}"
        ext=""
        [[ "$lower" == *.* ]] && ext="${lower##*.}"
        if [[ -n "$ext" && "$ext" =~ ^(${VIDEO_EXTS}|${SIDECAR_SUB_EXTS})$ ]] || is_disposable "$base"; then
            continue
        fi
        [[ -n "$ext" ]] || ext="(no extension)"
        [[ -n "${seen[$ext]+set}" ]] && continue
        seen["$ext"]=1
        if [[ "$ext" == "(no extension)" ]]; then unknown+=("$ext"); else unknown+=(".$ext"); fi
    done < <(find "$entry" -type f -print0)
    if (( ${#unknown[@]} )); then
        ASSESS_REASON="files the pipeline does not handle: ${unknown[*]:0:8}"
        return 1
    fi
    if ! entry_has_video "$entry"; then
        ASSESS_REASON="no video file inside"
        return 1
    fi
    while IFS= read -r -d '' file; do
        probe="$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_type:stream_disposition=attached_pic -of csv=p=0 -i "$file" 2>/dev/null)" || probe=""
        if [[ "$probe" != "video,0" ]]; then
            ASSESS_REASON="no video stream in ${file##*/}"
            return 1
        fi
    done < <(find "$entry" -type f -regextype posix-extended -iregex ".*\.(${VIDEO_EXTS})$" -print0 | LC_ALL=C sort -z)
    return 0
}

# Assesses every top-level entry. Fills ASSESS_HELD (name -> 1), reports each
# entry that fails, and builds EXCLUDE_ARGS, the media_rename.sh -E options that
# keep the rename away from them. Counts ASSESS_HELD_COUNT.
assess_entries() {
    local entry name
    while IFS= read -r -d '' entry; do
        name="$(basename -- "$entry")"
        if ! assess_entry "$entry"; then
            ASSESS_HELD["$name"]=1
            EXCLUDE_ARGS+=(-E "$name")
            report_assess_hold "$name" "$ASSESS_REASON"
        fi
    done < <(list_entries)
}

# Prints the top-level entries of the source directory that passed the
# assessment, NUL-delimited and sorted.
list_ready_entries() {
    local entry name
    while IFS= read -r -d '' entry; do
        name="${entry##*/}"
        [[ -n "${ASSESS_HELD[$name]+set}" ]] || printf '%s\0' "$entry"
    done < <(list_entries)
}

# Returns 0 when a video under ENTRY has the subtitle's name, ignoring case and a
# trailing language tag (".en", ".en.cc", ".eng.forced"): the subtitle has a video
# to belong to, wherever its folder is. Arguments: entry path, subtitle base name.
subtitle_has_video() {
    local entry="$1" stem="${2%.*}" bare video vstem
    bare="$stem"
    case "${bare,,}" in *.cc|*.sdh|*.forced) bare="${bare%.*}" ;; esac
    if [[ "$bare" =~ ^(.+)\.[A-Za-z]{2,3}$ ]]; then
        bare="${BASH_REMATCH[1]}"
    fi
    stem="${stem,,}"; bare="${bare,,}"
    while IFS= read -r -d '' video; do
        vstem="${video##*/}"
        vstem="${vstem%.*}"
        vstem="${vstem,,}"
        [[ "$vstem" == "$stem" || "$vstem" == "$bare" ]] && return 0
    done < <(find "$entry" -type f -regextype posix-extended -iregex ".*\.(${VIDEO_EXTS})$" -print0)
    return 1
}

# Reports a subtitle that has a video in its entry but sits in a folder with no
# video, where the encoder never reads it: prints, logs and adds it to the review
# text. The file stays in its entry and moves with it. Counts STRAY_SUBTITLES.
# Argument: file path.
report_stray_subtitle() {
    local rel="${1#"$SOURCE_DIR"/}"
    echo "NEEDS A DECISION (subtitle not beside its video; moves with its entry): $rel"
    log "STRAY SUBTITLE (not beside its video): $1"
    add_review "NEEDS A DECISION (subtitle not beside its video; moves with its entry): $rel. Move it beside the video as <video name>.<language>[.cc].<ext>, or delete it."
    STRAY_SUBTITLES=$(( STRAY_SUBTITLES + 1 ))
}

# Moves the files of one classified entry that the encoder never reads to
# TRASH_DIR/TRASH_STAMP/, keeping their path under the source directory, then
# removes the folders that leaves empty. A file is unused when it is on the
# disposable list, or when it is a subtitle in a folder that holds no video and
# no video of the entry carries its name: the encoder reads a subtitle only beside
# its video, by the video's name. A subtitle that does have a video but sits
# elsewhere is reported (report_stray_subtitle) and stays in its entry. Every other
# file is left alone, so what the assessment did not expect is never lost.
# In a dry run nothing is moved and subtitles are not judged, because the rename
# has not yet moved them. Counts PURGED (in a dry run, the files that would be
# moved) and FAILED. Argument: entry path.
purge_entry() {
    local entry="$1" file base ext dir rel target unused
    while IFS= read -r -d '' file; do
        base="${file##*/}"
        ext=""
        [[ "$base" == *.* ]] && ext="${base##*.}"
        ext="${ext,,}"
        unused=0
        if [[ -n "$ext" && "$ext" =~ ^(${VIDEO_EXTS})$ ]]; then
            :
        elif [[ -n "$ext" && "$ext" =~ ^(${SIDECAR_SUB_EXTS})$ ]]; then
            dir="${file%/*}"
            if (( ! DRY_RUN )) && [[ -z "$(find "$dir" -maxdepth 1 -type f -regextype posix-extended -iregex ".*\.(${VIDEO_EXTS})$" -print -quit)" ]]; then
                if subtitle_has_video "$entry" "$base"; then
                    report_stray_subtitle "$file"
                else
                    unused=1
                fi
            fi
        elif is_disposable "$base"; then
            unused=1
        fi
        (( unused )) || continue
        if (( DRY_RUN )); then
            echo "  [DRY RUN] Would move to Trash: $file"
            PURGED=$(( PURGED + 1 ))
            continue
        fi
        rel="${file#"$SOURCE_DIR"/}"
        target="${TRASH_DIR}/${TRASH_STAMP}/${rel}"
        if mkdir -p -- "$(dirname -- "$target")" && mv -n -- "$file" "$target" && [[ ! -e "$file" ]]; then
            echo "Moved to Trash: $file"
            log "TRASHED (unused file): $file -> $target"
            PURGED=$(( PURGED + 1 ))
        else
            echo "FAILED to move to Trash: $file" >&2
            log "FAILED (trash unused file): $file"
            FAILED=$(( FAILED + 1 ))
        fi
    done < <(find "$entry" -type f -print0)
    (( DRY_RUN )) || find "$entry" -mindepth 1 -type d -empty -printf 'Removed empty folder: %p\n' -delete
}

# Asks media_classify.py for the category of one entry. Sets CLASS_CATEGORY and
# CLASS_REASON. The classifier prints "<first field><TAB><reason>" and exits 0
# for a chosen category, 2 when it needs a person (HOLD), 3 when a lookup could
# not complete (DEFER) and 1 on an error (ERROR). Returns 0 for a chosen
# category that is listed in media_categories.sh, 2 or 3 as the classifier did,
# and 1 for any other exit or an unlisted category. Reads ENTRY_NUM and
# ENTRY_TOTAL for the progress label. Argument: entry path.
classify_entry() {
    local entry="$1" out="" rc=0 label
    label="Classifying [${ENTRY_NUM}/${ENTRY_TOTAL}] $(basename -- "$entry")"
    local -a args=(-E "$VIDEO_EXTS" -C "$OVERRIDES_FILE")
    CLASS_CATEGORY=""
    CLASS_REASON=""
    [[ -z "$FOLDERS_FILE" ]] || args+=(-L "$FOLDERS_FILE")
    out="$(progress_run "$label" python3 "$CLASSIFY_PY" "${args[@]}" -- "$entry")" || rc=$?
    IFS=$'\t' read -r CLASS_CATEGORY CLASS_REASON <<< "$out"
    case "$rc" in
        0)
            if is_category "$CLASS_CATEGORY"; then
                return 0
            fi
            CLASS_REASON="unlisted category '${CLASS_CATEGORY}'"
            return 1
            ;;
        2|3) return "$rc" ;;
        *)
            CLASS_REASON="${CLASS_REASON:-exit $rc}"
            return 1
            ;;
    esac
}

# Merges the directory SRC into the existing directory DEST at file level: each file
# under SRC moves to the same relative path under DEST, and nothing is overwritten. A
# file whose destination exists stays in SRC and is reported (same name and size, same
# name and a different size, or a directory with the name); a move that fails is a
# failure. The folders in SRC emptied by the moves are removed, SRC itself too when
# nothing is left. Checks the dry-run flag itself. Counts MERGED when every file moved,
# COLLIDED when any stayed because of a collision, and FAILED per failed move.
# Arguments: SRC, DEST, entry name, category folder, why it was classified.
merge_entry() {
    local src="$1" dest="$2" name="$3" category_dir="$4" reason="$5"
    local file rel target moved=0 collided=0 s_size d_size why
    while IFS= read -r -d '' file; do
        rel="${file#"$src"/}"
        target="${dest}/${rel}"
        if [[ -e "$target" || -L "$target" ]]; then
            if [[ -d "$target" ]]; then
                why="a folder with this name exists in $category_dir"
            else
                s_size="$(stat -c '%s' -- "$file" 2>/dev/null)" || s_size="unknown"
                d_size="$(stat -c '%s' -- "$target" 2>/dev/null)" || d_size="unknown"
                if [[ "$s_size" == "$d_size" ]]; then
                    why="same name and size already in $category_dir"
                else
                    why="same name, different size in $category_dir"
                fi
            fi
            report_file_collision "$name/$rel" "$why"
            collided=$(( collided + 1 ))
            continue
        fi
        if (( DRY_RUN )); then
            echo "  [DRY RUN] Would move: $name/$rel"
            moved=$(( moved + 1 ))
            continue
        fi
        mkdir -p -- "$(dirname -- "$target")" || { report_failure "$name/$rel (mkdir)"; continue; }
        # mv -n exits 0 without moving when the destination appeared in the meantime,
        # so a source that is still there is the failure signal.
        if mv -n -- "$file" "$target" && [[ ! -e "$file" && ( -e "$target" || -L "$target" ) ]]; then
            moved=$(( moved + 1 ))
        else
            report_failure "$name/$rel (mv error)"
        fi
    done < <(find "$src" -mindepth 1 ! -type d -print0 | sort -z)

    if (( DRY_RUN )); then
        echo "  [DRY RUN] Would merge: $name -> $category_dir ($moved to move, $collided collision(s); $reason)"
        return 0
    fi
    # Emptied folders, children first, SRC last (-delete implies -depth).
    find "$src" -type d -empty -delete 2>/dev/null || true
    if (( collided > 0 )); then
        COLLIDED=$(( COLLIDED + 1 ))
        echo "PARTLY MERGED: $name -> $category_dir ($moved moved, $collided stayed as collisions)"
        log "PARTLY MERGED: $src -> $dest ($moved moved, $collided collisions)"
    elif [[ ! -e "$src" ]]; then
        MERGED=$(( MERGED + 1 ))
        PROMOTED=$(( PROMOTED + 1 ))
        echo "MERGED: $name -> $category_dir ($moved file(s) into the existing folder; $reason)"
        log "MERGED: $src -> $dest ($moved files)"
    fi
}

# Moves one top-level entry to its category folder in the holding directory, or
# reports why it stays: gone since the listing (a failure), no video inside
# (held), no category chosen (a decision, or deferred to the next run), or its
# name already in the category folder: a folder is merged into the existing one
# (merge_entry), anything else is a collision. A classified entry is tidied
# first (purge_entry). Checks the dry-run flag
# itself. Counts PROMOTED, MERGED, HELD, UNCLASSIFIED, DEFERRED_LOOKUP, COLLIDED or
# FAILED. Sets nothing else. Argument: entry path.
ingest_entry() {
    local entry="$1" name dest class_rc=0
    name="$(basename -- "$entry")"
    if [[ ! -e "$entry" && ! -L "$entry" ]]; then
        report_failure "$name (gone since the listing)"
        return 0
    fi
    if ! entry_has_video "$entry"; then
        report_held "$name"
        return 0
    fi
    classify_entry "$entry" || class_rc=$?
    case "$class_rc" in
        0) ;;
        2) report_unclassified "$name" "$CLASS_REASON"; return 0 ;;
        3) report_deferred "$name" "$CLASS_REASON"; return 0 ;;
        *) report_failure "$name (classifier: $CLASS_REASON)"; return 0 ;;
    esac
    # Only an entry the classifier placed is tidied, so one that stays for a
    # person keeps every file.
    purge_entry "$entry"
    dest="${HOLD_DIR}/${CLASS_CATEGORY}/${name}"
    if [[ -e "$dest" || -L "$dest" ]]; then
        if [[ -d "$entry" && ! -L "$entry" && -d "$dest" ]]; then
            merge_entry "$entry" "$dest" "$name" "${HOLD_DIR}/${CLASS_CATEGORY}" "$CLASS_REASON"
        else
            report_collision "$name" "${HOLD_DIR}/${CLASS_CATEGORY}"
        fi
        return 0
    fi
    if (( DRY_RUN )); then
        echo "  [DRY RUN] Would move: $name -> $dest ($CLASS_REASON)"
        return 0
    fi
    mkdir -p -- "${HOLD_DIR}/${CLASS_CATEGORY}" || {
        report_failure "$name (mkdir ${CLASS_CATEGORY})"
        return 0
    }
    # -T keeps mv from nesting the entry inside a directory that appeared at
    # DEST after the check above; -n keeps it from overwriting a file that did.
    if mv -nT -- "$entry" "$dest" && [[ ! -e "$entry" && -e "$dest" ]]; then
        echo "MOVED: $name -> $CLASS_CATEGORY ($CLASS_REASON)"
        log "MOVED: $entry -> $dest ($CLASS_REASON)"
        PROMOTED=$(( PROMOTED + 1 ))
    else
        report_failure "$name (mv error)"
    fi
}

declare -a ENTRIES=()
mapfile -d '' ENTRIES < <(list_entries)
if (( ${#ENTRIES[@]} == 0 )); then
    echo "Nothing to ingest in $SOURCE_DIR."
    stop_run 0
fi

# A real run that finds both directories as the last non-zero run left them has
# nothing new to decide: it repeats that exit code before any wait or rename.
if (( ! DRY_RUN )) && [[ -f "$STATE_FILE" ]]; then
    STATE_RC=""; STATE_HASH=""
    read -r STATE_RC STATE_HASH < "$STATE_FILE" || true
    if [[ "$STATE_HASH" == "$(state_signature)" && "$STATE_RC" =~ ^[0-9]+$ ]]; then
        echo "UNCHANGED since the last run, which stopped with exit $STATE_RC; nothing done. Details: $REVIEW_FILE"
        exit "$STATE_RC"
    fi
fi

echo "Starting ingest: $SOURCE_DIR -> $HOLD_DIR"
echo "----------------------------------------------------------------"

# 0. ASSESS
echo "=== Assess ==="
assess_entries

# 1. SNAPSHOT
SIG_START="$(tree_signature "$SOURCE_DIR")"

# 2. PREVIEW
echo "=== Preview: media_rename.sh -n -x ==="
PREVIEW_RC=0
if (( DRY_RUN )); then
    "$RENAME_SH" -n -x -O "$OPERATIONAL_DIR" ${EXCLUDE_ARGS[@]+"${EXCLUDE_ARGS[@]}"} "$SOURCE_DIR" || PREVIEW_RC=$?
else
    PREVIEW_FILE="${WORK_DIR}/preview.txt"
    progress_run "Previewing the rename" "$RENAME_SH" -n -x -O "$OPERATIONAL_DIR" ${EXCLUDE_ARGS[@]+"${EXCLUDE_ARGS[@]}"} "$SOURCE_DIR" > "$PREVIEW_FILE" 2>&1 || PREVIEW_RC=$?
    cat -- "$PREVIEW_FILE"
fi
if (( PREVIEW_RC != 0 )); then
    if (( PREVIEW_RC == 2 )); then
        echo "NEEDS A DECISION: the preview skipped, left unmatched or would delete files. A real run still renames every file that can be renamed, then stops before the move."
    else
        echo "FAILED: the preview exited $PREVIEW_RC; nothing was changed." >&2
    fi
    (( DRY_RUN )) && exit "$PREVIEW_RC"
    log "PREVIEW exit $PREVIEW_RC: $SOURCE_DIR"
    if (( PREVIEW_RC != 2 )); then
        stop_for_review "$PREVIEW_RC" \
            "media_rename.sh -n -x exited $PREVIEW_RC on $SOURCE_DIR. Resolve the items below, or run media_rename.sh -n on it to see them again." \
            "$PREVIEW_FILE"
    fi
fi
if (( DRY_RUN )); then
    while IFS= read -r -d '' ENTRY; do
        entry_has_video "$ENTRY" && purge_entry "$ENTRY"
    done < <(list_ready_entries)
    echo "  [DRY RUN] Subtitles left behind by the rename are not previewed."
    echo "[DRY RUN] The preview is clean. A real run renames, then sorts every entry of $SOURCE_DIR that holds a video into a category folder under $HOLD_DIR. Categories are chosen from the renamed names, so they are not previewed."
    if (( ASSESS_HELD_COUNT > 0 )); then
        echo "NEEDS A DECISION: $ASSESS_HELD_COUNT assessed-out entr$( (( ASSESS_HELD_COUNT == 1 )) && echo y || echo ies ) above stay untouched in a real run, which then exits 2."
        exit 2
    fi
    exit 0
fi

# 3. RENAME
echo "=== Rename: media_rename.sh -x ==="
log "Rename started: $SOURCE_DIR"
RENAME_RC=0
RENAME_FILE="${WORK_DIR}/rename.txt"
progress_run "Renaming" "$RENAME_SH" -x -O "$OPERATIONAL_DIR" ${EXCLUDE_ARGS[@]+"${EXCLUDE_ARGS[@]}"} "$SOURCE_DIR" < /dev/null > "$RENAME_FILE" 2>&1 || RENAME_RC=$?
cat -- "$RENAME_FILE"
if (( RENAME_RC != 0 && RENAME_RC != 2 )); then
    echo "STOPPED: media_rename.sh exited $RENAME_RC; nothing was moved." >&2
    log "RENAME exit $RENAME_RC: $SOURCE_DIR"
    stop_for_review "$RENAME_RC" \
        "media_rename.sh -x exited $RENAME_RC on $SOURCE_DIR after a clean preview. Nothing was moved." \
        "$RENAME_FILE"
fi

# The rename moves files without changing their size or modification time, so a
# different signature means something arrived or changed while it ran.
if [[ "$(tree_signature "$SOURCE_DIR")" != "$SIG_START" ]]; then
    echo "DEFERRED: files under $SOURCE_DIR changed during the rename; nothing was moved, the next run retries."
    log "DEFERRED: $SOURCE_DIR changed during the rename"
    exit 0
fi

# Exit 2 means every file that could be renamed was renamed and some file was
# skipped or left unmatched: nothing is moved until a person resolves it.
if (( RENAME_RC == 2 )); then
    echo "NEEDS A DECISION: every file that could be renamed was renamed; a skipped or unmatched file remains; nothing was moved."
    log "RENAME exit 2: $SOURCE_DIR"
    stop_for_review 2 \
        "media_rename.sh -x exited 2 on $SOURCE_DIR. Every file that could be renamed was renamed and nothing was moved. Resolve the items below." \
        "$RENAME_FILE"
fi

# Files the encoder never reads would keep an entry from being moved to the backup
# after the encode. They are tidied per entry in ingest_entry, after the entry has
# been classified.

# 4. CLASSIFY AND MOVE
echo "=== Classify and move to $HOLD_DIR ==="
mapfile -d '' ENTRIES < <(list_ready_entries)
ENTRY_TOTAL=${#ENTRIES[@]}
for ENTRY in ${ENTRIES[@]+"${ENTRIES[@]}"}; do
    ENTRY_NUM=$(( ENTRY_NUM + 1 ))
    ingest_entry "$ENTRY"
done

# Summary
echo ""
echo "------------------------------------------"
echo " Ingest complete"
echo "  Moved:      $PROMOTED"
echo "  Assessed:   $ASSESS_HELD_COUNT  (files the pipeline does not handle, or no video stream; left untouched in $SOURCE_DIR)"
echo "  Tidied:     $PURGED  (files the encoder never reads, moved to $TRASH_DIR/$TRASH_STAMP from classified entries)"
echo "  Stray subs: $STRAY_SUBTITLES  (a subtitle with a video in its entry but not beside it; moves with its entry, see the review file)"
echo "  Held:       $HELD  (no video file inside; left in $SOURCE_DIR)"
echo "  Unplaced:   $UNCLASSIFIED  (no category chosen; left in $SOURCE_DIR, see the review file)"
echo "  Deferred:   $DEFERRED_LOOKUP  (a lookup could not complete; the next run retries)"
echo "  Merged:     $MERGED  (folders merged into one already in its category folder; counted in Moved)"
echo "  Collisions: $COLLIDED  (a file already exists in its category folder, or an entry cannot be merged; left in $SOURCE_DIR)"
echo "  Failed:     $FAILED"
echo "  Runtime:    $(format_runtime "$SECONDS")"
echo "------------------------------------------"
log "Ingest complete: Moved=$PROMOTED Held=$HELD Unplaced=$UNCLASSIFIED Deferred=$DEFERRED_LOOKUP Collisions=$COLLIDED Assessed=$ASSESS_HELD_COUNT Tidied=$PURGED StraySubtitles=$STRAY_SUBTITLES Failed=$FAILED Runtime=$(format_runtime "$SECONDS")"
echo "Log saved to: $LOG_FILE"
FINAL_RC=0
if (( FAILED > 0 )); then
    FINAL_RC=1
elif [[ -n "$REVIEW_TEXT" ]]; then
    FINAL_RC=2
fi
stop_run "$FINAL_RC"