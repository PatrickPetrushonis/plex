#!/usr/bin/env python3
# media_magnet.py: Record the magnet link of a torrent just added to qBittorrent.
#
# Usage:  ./media_magnet.py -m MAGNETS_DIR -O DIR [-n] [--] NAME HASH_V1 [HASH_V2 [ID]]
#         qBittorrent "Run external program on torrent added", through media.sh:
#         media.sh magnet -- "%N" "%I" "%J" "%K"
#
# The title comes from NAME and is looked up on TMDB; the category follows
# media_classify.py (overrides, Animation genre, short runtime, series movie).
# The link goes into MAGNETS_DIR/<Category>/<Title>.md, one link per line. A title
# that cannot be placed goes into MAGNETS_DIR/#review/<NAME>.md, which
# media_inventory.py skips. A hash already in any magnet file is not added again.
# Trackers are read from qBittorrent's BT_backup/<ID>.fastresume when present.
# -n looks up and prints the target, and writes nothing.
#
# Writes DIR/Logs/Magnet.log and locks DIR/.locks/magnet.lock. Exit codes:
# 0 recorded or already recorded; 2 recorded in #review; 1 error.

import argparse
import datetime
import fcntl
import os
import re
import sys
import time
import urllib.parse
from pathlib import Path

import media_classify as mc
from media_inventory import normalize_title
from plex_labels_common import ApiError

if sys.version_info < (3, 10):
    sys.exit(f"ERROR: Python 3.10+ required (current: {sys.version.split()[0]})")

if hasattr(os, "geteuid") and os.geteuid() == 0:
    sys.exit("ERROR: do not run this with sudo, it creates files a normal user needs to own.")

DATA_DIR = Path(__file__).resolve().parent.parent / "data"
BT_BACKUP_DIRS = ("~/.local/share/qBittorrent/BT_backup",
                  "~/.local/share/data/qBittorrent/BT_backup")
RESUME_WAIT_SECONDS = 15
REVIEW_DIR = "#review"
HEX_V1 = re.compile(r"[0-9a-fA-F]{40}")
HEX_V2 = re.compile(r"[0-9a-fA-F]{64}")
SERIES_MARK = re.compile(
    r"\b(?:S\d{1,2}(?:\s?-\s?S?\d{1,2})?(?:E\d{1,4})?|Seasons?\s*\d+|\d+(?:st|nd|rd|th)\s+Season"
    r"|Complete\s+Series)\b|\s-\s\d{1,4}(?:v\d)?(?=\s*(?:[\[(]|$))", re.IGNORECASE)
RELEASE_MARK = re.compile(
    r"[\[\](){}]|\b(?:\d{3,4}[pi]|4K|UHD|BluRay|BDRip|BRRip|BD|WEB(?:-?DL|Rip)?|HDTV|DVDRip"
    r"|REMUX|REPACK|x26[45]|HEVC|XviD|Complete|Batch)\b", re.IGNORECASE)
YEAR = re.compile(r"(?<!\d)(?:19|20)\d{2}(?!\d)")


def parse_name(name: str):
    """Return (title, year or None, is_series) read from a torrent name."""
    text = re.sub(r"^\s*(?:\[[^\]]*\]\s*)+", "", name)
    if " " not in text.strip():
        text = text.replace(".", " ")
    text = text.replace("_", " ").replace("+", " ")
    cuts = []
    series = SERIES_MARK.search(text)
    if series:
        cuts.append(series.start())
    release = RELEASE_MARK.search(text, 1)
    if release:
        cuts.append(release.start())
    # The last year before the other marks; one at the start is part of the title.
    end = min(cuts, default=len(text))
    years = [m for m in YEAR.finditer(text) if 0 < m.start() <= end + 1]
    year = None
    if years:
        year = int(years[-1].group())
        cuts.append(years[-1].start())
    title = text[:min(cuts, default=len(text))]
    return title.strip(" -([."), year, bool(series)


def file_stem(title: str) -> str:
    """Return a title as a magnet file name, in the style of the existing files."""
    text = re.sub(r'[:!?."*<>|]', "", title)
    text = re.sub(r"[\\/\x00-\x1f]", " ", text)
    text = " ".join(text.split()).lstrip("#@")
    return text.encode()[:180].decode(errors="ignore")


def pick(results: list, title: str, year, allow_single: bool):
    """Return the one TMDB search result that fits, else None: an exact title match
    (in the year, then a year either side), or with allow_single the only result."""
    def year_of(r):
        return (r.get("release_date") or r.get("first_air_date") or "")[:4]
    want = normalize_title(title)
    keys = ("title", "name", "original_title", "original_name")
    exact = [r for r in results if want in (normalize_title(r.get(k) or "") for k in keys)]
    if year:
        for gap in (0, -1, 1):
            hits = [r for r in exact if year_of(r) == str(year + gap)]
            if hits:
                return hits[0] if len(hits) == 1 else None
        return None
    if exact:
        return exact[0] if len(exact) == 1 else None
    return results[0] if allow_single and len(results) == 1 else None


def lookup(classifier, title: str, year, is_series: bool):
    """Return (category, file stem, reason). Raises mc.Hold or ApiError."""
    hit, kind = None, "tv" if is_series else "movie"
    if is_series:
        results = mc.labels.tmdb_get("/search/tv", {"query": title}, classifier.key).get("results", [])
        # The year of a later season is not the first-air year, so retry without it.
        hit = pick(results, title, year, True) or pick(results, title, None, True)
    else:
        params = {"query": title, **({"year": year} if year else {})}
        results = mc.labels.tmdb_get("/search/movie", params, classifier.key).get("results", [])
        hit = pick(results, title, year, True)
        if not hit:  # a season batch with no season in its name
            shows = mc.labels.tmdb_get("/search/tv", {"query": title}, classifier.key).get("results", [])
            hit, kind = pick(shows, title, year, False), "tv"
    if not hit:
        raise mc.Hold(f"no single TMDB match for '{title}'" + (f" ({year})" if year else ""))
    name = hit.get("name") or hit.get("title")
    date = hit.get("first_air_date") or hit.get("release_date") or ""
    unit = mc.Unit("series" if kind == "tv" else "movie", name,
                   int(date[:4]) if date[:4].isdigit() else None, [])
    forced = classifier.override(unit)
    if forced:
        return forced, file_stem(name), f"override for {unit.name()}"
    facts = classifier.facts(kind, hit["id"])
    sides = mc.TV_RATING_SIDE if kind == "tv" else mc.MOVIE_RATING_SIDE
    animated, why = mc.verdict(facts, sides)
    prefix = mc.ANIME_PREFIX if animated else ""
    reason = f"TMDB {kind} {hit['id']}: {why}"
    if kind == "tv":
        return prefix + "Series", file_stem(name), reason
    parent = classifier.series_movie_of(unit)
    if facts.get("runtime") and facts["runtime"] * 60 < mc.SHORT_SECONDS:
        return prefix + "Shorts", file_stem(name), reason
    if parent:
        # Anime series-movie files are named for the show, live action for the movie.
        return prefix + "Series Movies", file_stem(parent if animated else name), reason
    return prefix + "Movies", file_stem(name), reason


def magnet_files(root: Path) -> list:
    """Return every magnet file under root, the review folder included."""
    return sorted(p for p in root.glob("*/*.md") if p.is_file() and not p.name.startswith("."))


def existing_file(root: Path, category, stem: str):
    """Return the magnet file whose name matches stem: in category, or, when category
    is None, the only one in any series folder; else None."""
    want = normalize_title(stem)
    hits = [p for p in magnet_files(root)
            if normalize_title(p.stem) == want
            and (p.parent.name == category if category else p.parent.name.endswith("Series"))]
    return hits[0] if len(hits) == 1 or (category and hits) else None


def bdecode(data: bytes, i: int = 0):
    """Return (value, next index) for the bencoded item at data[i]."""
    c = data[i:i + 1]
    if c == b"i":
        end = data.index(b"e", i)
        return int(data[i + 1:end]), end + 1
    if c in (b"l", b"d"):
        items, i = [], i + 1
        while data[i:i + 1] != b"e":
            value, i = bdecode(data, i)
            items.append(value)
        return (dict(zip(items[::2], items[1::2])) if c == b"d" else items), i + 1
    colon = data.index(b":", i)
    end = colon + 1 + int(data[i:colon])
    if end > len(data):
        raise ValueError("truncated")
    return data[colon + 1:end], end


def read_trackers(torrent_id: str, directories, wait: float) -> list:
    """Return the tracker URLs in the torrent's resume file, waiting up to `wait`
    seconds for one that lists any; [] when none does."""
    if not (HEX_V1.fullmatch(torrent_id) or HEX_V2.fullmatch(torrent_id)):
        return []
    deadline = time.monotonic() + wait
    while True:
        for directory in directories:
            path = Path(directory).expanduser() / f"{torrent_id.lower()}.fastresume"
            try:
                tiers = bdecode(path.read_bytes())[0].get(b"trackers", [])
                urls = [u.decode("utf-8", "replace") for tier in tiers for u in tier]
            except (OSError, ValueError, AttributeError, TypeError):
                continue
            if urls:
                return list(dict.fromkeys(urls))
        if time.monotonic() >= deadline:
            return []
        time.sleep(1)


def magnet_link(name: str, v1: str, v2: str, trackers: list):
    """Return (link, hashes) built from the hashes present; raises ValueError for none."""
    topics, hashes = [], []
    if HEX_V1.fullmatch(v1):
        topics.append(f"xt=urn:btih:{v1}")
        hashes.append(v1)
    if HEX_V2.fullmatch(v2):
        topics.append(f"xt=urn:btmh:1220{v2}")
        hashes.append(v2)
    if not topics:
        raise ValueError(f"no info hash in '{v1}' or '{v2}'")
    parts = topics + [f"dn={urllib.parse.quote(name, safe='')}"]
    parts += [f"tr={urllib.parse.quote(t, safe='')}" for t in trackers]
    return "magnet:?" + "&".join(parts), hashes


def record(root: Path, target: Path, link: str, hashes: list):
    """Append link to target unless a magnet file already holds one of the hashes.
    Return that file, else None after writing."""
    for path in magnet_files(root):
        body = path.read_text(encoding="utf-8", errors="replace").lower()
        if any(h.lower() in body for h in hashes):
            return path
    target.parent.mkdir(exist_ok=True)
    old = target.read_text(encoding="utf-8").rstrip("\n") if target.exists() else ""
    tmp = target.with_name(f".{os.getpid()}.tmp")
    tmp.write_text(f"{old}\n{link}" if old else link, encoding="utf-8")
    os.replace(tmp, target)
    return None


def main(argv: list) -> int:
    """Records the magnet link of one added torrent; returns the exit code."""
    parser = argparse.ArgumentParser(description="Record an added torrent's magnet link.")
    parser.add_argument("-m", dest="magnets", required=True)
    parser.add_argument("-O", dest="opdir", required=True)
    parser.add_argument("-n", dest="dry", action="store_true")
    parser.add_argument("-B", dest="backup", help="qBittorrent BT_backup directory")
    parser.add_argument("name")
    parser.add_argument("v1")
    parser.add_argument("v2", nargs="?", default="")
    parser.add_argument("torrent_id", nargs="?", default="")
    args = parser.parse_args(argv)
    root = Path(args.magnets)
    if not root.is_dir():
        print(f"ERROR: magnets directory does not exist: {root}", file=sys.stderr)
        return 1

    title, year, is_series = parse_name(args.name)
    try:
        key = os.environ.get(mc.labels.TMDB_KEY_ENV, "").strip()
        if not key:
            raise mc.Hold(f"{mc.labels.TMDB_KEY_ENV} is not set")
        if not title:
            raise mc.Hold("no title in the torrent name")
        rows, titles = mc.read_library(str(DATA_DIR / "plex_folders.csv"))
        classifier = mc.Classifier(key, mc.DEFAULT_CACHE,
                                   mc.read_overrides(str(DATA_DIR / "ingest_categories.tsv")),
                                   rows, titles)
        if args.dry:
            classifier._remember = classifier.cache.__setitem__
        category, stem, reason = lookup(classifier, title, year, is_series)
        if not stem:
            raise mc.Hold("the TMDB title leaves no file name")
        target = existing_file(root, category, stem) or root / category / f"{stem}.md"
    except (mc.Hold, mc.ClassifyError, ApiError, OSError) as exc:
        reason = " ".join(str(exc).split())
        target = existing_file(root, None, title) if is_series else None
        if target is None:
            target = root / REVIEW_DIR / f"{file_stem(args.name) or args.v1}.md"

    directories = [args.backup] if args.backup else BT_BACKUP_DIRS
    trackers = read_trackers(args.torrent_id or args.v1, directories,
                             0 if args.dry else RESUME_WAIT_SECONDS)
    try:
        link, hashes = magnet_link(args.name, args.v1, args.v2, trackers)
    except ValueError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    status = 2 if target.parent.name == REVIEW_DIR else 0
    line = f"{args.name} -> {target.relative_to(root)} ({reason}; {len(trackers)} trackers)"
    if args.dry:
        print(f"[DRY RUN] {line}")
        return status

    opdir = Path(args.opdir)
    (opdir / "Logs").mkdir(parents=True, exist_ok=True)
    (opdir / ".locks").mkdir(parents=True, exist_ok=True)
    with open(opdir / ".locks" / "magnet.lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            held = record(root, target, link, hashes)
        except (OSError, UnicodeError) as exc:
            line, status = f"FAILED to write: {line}: {exc}", 1
        else:
            if held:
                line, status = f"{args.name}: already in {held.relative_to(root)}", 0
        with open(opdir / "Logs" / "Magnet.log", "a", encoding="utf-8") as log:
            log.write(f"[{datetime.datetime.now():%Y-%m-%d %H:%M:%S}] {line}\n")
    print(line)
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
