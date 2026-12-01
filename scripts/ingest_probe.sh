#!/usr/bin/env bash
# ingest_probe.sh: Runs the real media_ingest.sh against throwaway fixtures that
# imitate invalid downloads and junk-carrying downloads, and reports where each
# fixture file ended up: untouched, moved, trashed or lost.
#
# Usage: ./ingest_probe.sh [scripts_dir]
#   scripts_dir  Directory holding media_ingest.sh (default: this script's own)
#
# Everything it creates is under one new mktemp directory, which is kept for
# inspection. The source, holding and operational directories are all inside it.
# Needs ffmpeg: the video fixtures are real one-second clips, because the
# assessment reads their streams. Each fixture carries its own relative path
# (file content, or a metadata comment in a clip), so it is traceable after a
# rename. TMDB_API_KEY is a dummy: the movie fixtures are placed by an override
# file, so the probe makes no TMDB request.
set -euo pipefail

if [[ $EUID -eq 0 ]]; then
    echo "ERROR: do not run this with sudo." >&2
    exit 1
fi
command -v ffmpeg &>/dev/null || { echo "ERROR: 'ffmpeg' not found on PATH" >&2; exit 1; }

SCRIPTS="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
INGEST="${SCRIPTS}/media_ingest.sh"
[[ -x "$INGEST" ]] || { echo "ERROR: not found or not executable: $INGEST" >&2; exit 1; }

ROOT="$(mktemp -d -t ingest_probe.XXXXXX)"
OVERRIDES="${ROOT}/overrides.tsv"
printf '%s\tMovies\n' "Probe Good (2001)" "Probe Junk (2002)" "Probe Album (2020)" "Probe App (2024)" > "$OVERRIDES"

# Writes one fixture. Arguments: file path, relative name it must be traced by.
# A file in a video extension becomes a real clip; any other file holds its name.
make_fixture() {
    local path="$1" rel="$2" ext
    ext="${path##*.}"
    mkdir -p -- "$(dirname -- "$path")"
    if [[ "${ext,,}" =~ ^(mp4|mkv|avi)$ && "$path" != *"/fake_"* ]]; then
        ffmpeg -loglevel error -f lavfi -i color=c=black:s=32x32:d=1 -c:v mpeg4 \
            -metadata comment="$rel" -y "$path"
    else
        printf '%s\n' "$rel" > "$path"
    fi
}

# Runs one case. Arguments: case name, then fixture paths relative to the source.
# A file whose name starts with fake_ is written as text, not as a clip.
run_case() {
    local name="$1" rel rc=0 dir
    shift
    dir="${ROOT}/${name}"
    mkdir -p -- "$dir/src" "$dir/hold" "$dir/op"
    for rel in "$@"; do
        make_fixture "$dir/src/$rel" "$rel"
    done
    TMDB_API_KEY=probe-dummy "$INGEST" -C "$OVERRIDES" -L "$dir/no_library.csv" \
        -O "$dir/op" "$dir/src" "$dir/hold" < /dev/null > "$dir/output.txt" 2>&1 || rc=$?
    echo "=== $name: exit $rc"
    for rel in "$@"; do
        if grep -rqaF -- "$rel" "$dir/src" 2>/dev/null; then
            echo "  kept in source: $rel"
        elif grep -rqaF -- "$rel" "$dir/hold" 2>/dev/null; then
            echo "  moved on:       $rel"
        elif [[ -d "$dir/op/Trash" ]] && grep -rqaF -- "$rel" "$dir/op/Trash" 2>/dev/null; then
            echo "  in Trash:       $rel"
        else
            echo "  LOST:           $rel"
        fi
    done
}

good="Probe Good (2001)/Probe Good (2001).mkv"
run_case music    "Probe Music/track01.flac"
run_case book     "Probe Book.epub"
run_case fakevid  "Probe Clip/fake_clip.mp4" "$good"
run_case subfile  "Probe Tool/data.sub" "$good"
run_case album    "Probe Album 2020/intro.mp4" "Probe Album 2020/track01.flac" "Probe Album 2020/cover.jpg"
run_case app      "Probe App 2024/intro.mp4" "Probe App 2024/setup.exe" "Probe App 2024/data.zip"
run_case course   "Probe Course/Probe Course - 01.mp4" "Probe Course/Probe Course - 02.mp4" "Probe Course/notes.pdf"
run_case junk     "Probe Junk (2002)/Probe Junk (2002).mkv" "Probe Junk (2002)/RARBG.txt" "Probe Junk (2002)/poster.jpg"

echo ""
echo "Full output per case: ${ROOT}/<case>/output.txt"
