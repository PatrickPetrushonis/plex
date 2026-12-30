#!/usr/bin/env bash
# media.sh: Runs a pipeline stage with the settings in config.sh.
#
# Usage: ./media.sh <encode|rename|ingest|release|stage|prod|inventory|magnet> [-n] [release, inventory and magnet arguments]
#   encode   Runs media_encode.sh on $INPUT_DIR.
#   rename   Runs media_rename.sh on $DOWNLOADS_INPUT_DIR, renaming the files into Plex naming.
#   ingest   Runs media_ingest.sh: previews the rename of $DOWNLOADS_INPUT_DIR,
#            renames for real only when the preview is clean, then sorts each renamed
#            entry into a category folder under $UNENCODED_DIR. Exits 2 and writes a review
#            file when the preview or the sort needs a decision.
#   release  Runs media_release.sh: moves held entries (Category/Entry) from $UNENCODED_DIR to
#            $INPUT_DIR, keeping the category folder. Everything after "release" goes to
#            media_release.sh: -a (all), items, and -- to end the options. With neither -a
#            nor an item, it lists the held entries.
#   stage    Runs media_stage.sh: moves the encoded files in $ARCHIVE_DIR to $NAS_STAGE_DIR,
#            category by category, merging into the folders already there. Needs the share
#            mounted at $NAS_MOUNT. Exits 2 when a file collides or a top-level entry is not
#            a category folder on the NAS.
#   prod     Runs media_prod.sh: moves the finished files in $NAS_STAGE_DIR into the
#            category folders of $NAS_LIBRARY_DIR with a rename inside the share. Needs the
#            share mounted at $NAS_MOUNT. Exits 2 when a file collides or a top-level entry
#            is not a category folder in the library.
#   inventory  Runs media_inventory.py: compares the media in the NAS library,
#            $UNENCODED_DIR, $INPUT_DIR, $ARCHIVE_DIR, $BACKUP_DIR and $OVERFLOW_DIR with the magnet files
#            in $MAGNETS_DIR and writes a report to $OUTPUT_DIR/Logs: media with links, media
#            without links, links without media, library titles with no backup, sizes. It only reads, so -n is refused.
#            Everything after "inventory" goes to media_inventory.py: -t RATIO and
#            more -r roots. Needs the share mounted at $NAS_MOUNT, and
#            $NAS_LIBRARY_DIR equal to $NAS_MOUNT.
#   magnet   Runs media_magnet.py: writes the magnet link of an added torrent to
#            $MAGNETS_DIR/<Category>/<Title>.md, or $MAGNETS_DIR/#review/. Arguments:
#            -- NAME HASH_V1 [HASH_V2 [ID]]. qBittorrent "Run external program on
#            torrent added": media.sh magnet -- "%N" "%I" "%J" "%K"
#   -n      Dry run: preview only, writes nothing and renames nothing. Run this first.
#   -h       Show this help
#
# Prints [DRY RUN] or [LIVE] first, so a real run is never mistaken for a preview.
#
# Credentials (TMDB_API_KEY and the others) are read from ~/.config/plex_env when
# that file exists; PLEX_ENV_FILE names another path. Values in the file replace
# the same names already in the environment.
set -euo pipefail

if (( BASH_VERSINFO[0] < 4 )); then
    echo "ERROR: bash 4.0+ required (current: $BASH_VERSION)" >&2
    exit 1
fi

cd "$(dirname "${BASH_SOURCE[0]}")"
# shellcheck source=./config.sh
source ./config.sh
# shellcheck source=./video_exts.sh
source ./video_exts.sh
PLEX_ENV_FILE="${PLEX_ENV_FILE:-$HOME/.config/plex_env}"
if [[ -f "$PLEX_ENV_FILE" ]]; then
    # shellcheck source=/dev/null
    source "$PLEX_ENV_FILE"
fi

# Prints this script's header comment and exits 0.
usage() {
    grep '^#' "$0" | grep -v '#!/' | sed 's/^# \{0,2\}//' || true
    exit 0
}

COMMAND=""
DRY_ARGS=()
PASS_ARGS=()
MODE="LIVE"
END_OF_OPTIONS=0
while (( $# )); do
    arg="$1"; shift
    # After "release", "inventory" or "magnet", every argument except -n and -h belongs to that
    # command's script: an item name is never read as a command, and "--" ends option
    # parsing.
    if [[ "$COMMAND" == "release" || "$COMMAND" == "inventory" || "$COMMAND" == "magnet" ]]; then
        if (( END_OF_OPTIONS )); then
            PASS_ARGS+=("$arg")
            continue
        fi
        case "$arg" in
            -n) DRY_ARGS=(-n); MODE="DRY RUN" ;;
            -h|--help) usage ;;
            --) END_OF_OPTIONS=1; PASS_ARGS+=("$arg") ;;
            *) PASS_ARGS+=("$arg") ;;
        esac
        continue
    fi
    case "$arg" in
        -n) DRY_ARGS=(-n); MODE="DRY RUN" ;;
        -h|--help) usage ;;
        encode|rename|ingest|release|stage|prod|inventory|magnet)
            [[ -z "$COMMAND" ]] || { echo "ERROR: more than one command: $COMMAND, $arg" >&2; exit 1; }
            COMMAND="$arg" ;;
        *) echo "ERROR: unknown argument: $arg" >&2
           echo "Usage: $0 <encode|rename|ingest|release|stage|prod|inventory|magnet> [-n]" >&2
           exit 1 ;;
    esac
done
[[ -n "$COMMAND" ]] || { echo "Usage: $0 <encode|rename|ingest|release|stage|prod|inventory|magnet> [-n]" >&2; exit 1; }
if [[ "$COMMAND" == "inventory" && "$MODE" == "DRY RUN" ]]; then
    echo "ERROR: inventory only reads and writes a report; it has no -n." >&2
    exit 1
fi

echo "[$MODE] media.sh $COMMAND"

# The braces and exit make bash parse the dispatch whole and read nothing after it, so
# an edit to this file during a run has no effect on the run.
{
case "$COMMAND" in
    encode)
        ./media_encode.sh ${ENCODER_ARGS[@]+"${ENCODER_ARGS[@]}"} ${DRY_ARGS[@]+"${DRY_ARGS[@]}"} "$INPUT_DIR"
        ;;
    rename)
        # -O takes the base directory, not the log directory: media_rename.sh appends
        # /Logs and /.locks itself, giving $DOWNLOADS_BASE/Logs and $DOWNLOADS_BASE/.locks.
        ./media_rename.sh ${DRY_ARGS[@]+"${DRY_ARGS[@]}"} -O "$DOWNLOADS_BASE" "$DOWNLOADS_INPUT_DIR"
        ;;
    ingest)
        # Same -O as rename: media_ingest.sh keeps its lock, log and review file under
        # $DOWNLOADS_BASE, beside media_rename.sh's, never inside the directory it processes.
        ./media_ingest.sh ${DRY_ARGS[@]+"${DRY_ARGS[@]}"} -O "$DOWNLOADS_BASE" \
            "$DOWNLOADS_INPUT_DIR" "$UNENCODED_DIR"
        ;;
    release)
        # -O puts release logs beside media_encode.sh's in $OUTPUT_DIR/Logs.
        ./media_release.sh ${DRY_ARGS[@]+"${DRY_ARGS[@]}"} -S "$UNENCODED_DIR" -D "$INPUT_DIR" \
            -O "$OUTPUT_DIR" ${PASS_ARGS[@]+"${PASS_ARGS[@]}"}
        ;;
    stage)
        # -O puts stage logs beside media_encode.sh's and media_release.sh's in $OUTPUT_DIR/Logs.
        ./media_stage.sh ${DRY_ARGS[@]+"${DRY_ARGS[@]}"} -m "$NAS_MOUNT" -w "$STAGE_SETTLE_SECONDS" \
            -O "$OUTPUT_DIR" "$ARCHIVE_DIR" "$NAS_STAGE_DIR"
        ;;
    prod)
        # -O puts prod logs beside the stage logs in $OUTPUT_DIR/Logs.
        ./media_prod.sh ${DRY_ARGS[@]+"${DRY_ARGS[@]}"} -m "$NAS_MOUNT" \
            -O "$OUTPUT_DIR" "$NAS_STAGE_DIR" "$NAS_LIBRARY_DIR"
        ;;
    inventory)
        # The script reads the whole share, and -N checks that $NAS_MOUNT is a mounted,
        # non-empty share, so an unmounted library is never reported as all missing.
        [[ "$NAS_LIBRARY_DIR" == "$NAS_MOUNT" ]] || {
            echo "ERROR: inventory reads the whole share; NAS_LIBRARY_DIR must equal NAS_MOUNT." >&2
            exit 1
        }
        OVERFLOW_ARGS=()
        [[ ! -d "$OVERFLOW_DIR" ]] || OVERFLOW_ARGS=(-B "$OVERFLOW_DIR")
        # -O puts the report in $OUTPUT_DIR/Logs beside the stage and prod logs.
        VIDEO_EXTS="$VIDEO_EXTS" ./media_inventory.py -m "$MAGNETS_DIR" -O "$OUTPUT_DIR" \
            -N "$NAS_MOUNT" -r "$UNENCODED_DIR" -r "$INPUT_DIR" -r "$ARCHIVE_DIR" -b "$BACKUP_DIR" \
            ${OVERFLOW_ARGS[@]+"${OVERFLOW_ARGS[@]}"} ${PASS_ARGS[@]+"${PASS_ARGS[@]}"}
        ;;
    magnet)
        # -O puts Magnet.log and its lock beside the ingest's under $DOWNLOADS_BASE.
        ./media_magnet.py -m "$MAGNETS_DIR" -O "$DOWNLOADS_BASE" \
            ${DRY_ARGS[@]+"${DRY_ARGS[@]}"} ${PASS_ARGS[@]+"${PASS_ARGS[@]}"}
        ;;
esac
exit
}
