#!/usr/bin/env python3
# media_inventory.py: Compare the media on disk with the saved magnet links.
#
# Usage:  ./media_inventory.py -m MAGNETS_DIR -O DIR [-r ROOT]... [-N NAS_ROOT]... [-t RATIO] [-v]
#         VIDEO_EXTS="mp4|mkv|..." in the environment; ./media.sh inventory sets everything
#
# Every media root and the magnets directory share one layout: <Category>/<Entry>
# in a root, <Category>/<Name>.md in the magnets directory. An entry is a movie or
# series folder (or a loose video file); a magnet file holds one or more
# "magnet:?" links. A title is compared by its normalized name: case, accents,
# punctuation, a trailing "(YYYY)", "{...}" and "[...]" groups, "&" versus "and",
# and the number words one to twenty versus digits do not matter; "+" reads as "plus";
# so does a leading "the", "a" or "an" when more words follow.
#
# Report sections:
#   have        the title's name matches a magnet file that holds a link, or a link
#               of a magnet file already paired with another title names it too
#               (listed with "shared link")
#   missing     no magnet file matches; reassess the link
#   franchise   no exact match, but a magnet file with no title of its own covers the
#               title; review. A link name ("dn=") in the same category covers a title
#               when it starts with the title's name, or contains it and the title has at
#               least INNER_MATCH_MIN_TOKENS words. A magnet file whose name starts the
#               title's name and whose link name holds a collection word (collection,
#               trilogy, ...) covers it too. A magnet file already paired with its own
#               title covers another title only through a link that does not name that
#               own title, or through a longer title found inside a link; its collection
#               words cover nothing. A magnet file name alone never counts.
#   near        no exact match, but a magnet file name is similar (ratio of at
#               least -t, default 0.85); review
#   category    the same name exists as a magnet file in another category; review
#   orphan      a magnet file no title matches; review
#   no link     a magnet file that holds no "magnet:?" link; it matches nothing
#   duplicate   two magnet files in one category normalize to the same name
#
# Media roots (each read-only): -r names a local root and -N a root on a mounted NAS
# share, which must be a mount point holding at least one category folder, so an
# unmounted share is never read as an empty library. At least one root is required.
# Names that start with ".", "#" or "@" are skipped, so #archive, #staging and @eaDir
# never count. The script has no defaults: media.sh inventory passes the magnets
# directory, -O and the roots from config.sh, and VIDEO_EXTS from video_exts.sh in the
# environment. VIDEO_EXTS lists the extensions (pipe-delimited) of a loose video file,
# which is named without its extension.
#
# The script reads the roots and the magnets directory and writes one file,
# OPDIR/Logs/Media_inventory_<date>_<time>.txt (-O).
# It changes nothing else, so it takes no lock and has no dry run: two runs at once
# only write two reports. The terminal shows every section except "have", which -v adds.
#
# Exit codes: 0 no review item; 1 a missing option or VIDEO_EXTS, a missing or unmounted
# root, an empty NAS share or a failed write; 2 at least one missing, franchise, near, category,
# orphan, no link or duplicate item, or a path that could not be read. It refuses to run as root because the report
# belongs to the invoking user. Python 3.10+, standard library only.

import argparse
import datetime
import difflib
import os
import re
import sys
import unicodedata
import urllib.parse
from pathlib import Path
from typing import NamedTuple

if sys.version_info < (3, 10):
    sys.exit(f"ERROR: Python 3.10+ required (current: {sys.version.split()[0]})")

if hasattr(os, "geteuid") and os.geteuid() == 0:
    sys.exit("ERROR: do not run this with sudo, it creates a report a normal user needs to own.")

DEFAULT_NEAR_RATIO = 0.85
MAGNET_LINK_RE = re.compile(r"magnet:\?", re.IGNORECASE)
LINK_NAME_RE = re.compile(r"[?&]dn=([^&\s)\"'<>]*)")
# A link name with one of these words can cover several titles; the list is a choice, not measured.
# A title shorter than this is covered only by a link name that starts with it: a
# short title is often a word inside an unrelated link name. The value is a choice, not measured.
INNER_MATCH_MIN_TOKENS = 3
LEADING_ARTICLES = frozenset(("the", "a", "an"))
COLLECTION_WORDS = frozenset("collection trilogy duology quadrilogy pentalogy saga anthology franchise".split())
SKIP_PREFIXES = (".", "#", "@")
VIDEO_EXTS_VAR = "VIDEO_EXTS"
NUMBER_WORDS = {
    word: str(number)
    for number, word in enumerate(
        "zero one two three four five six seven eight nine ten eleven twelve "
        "thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty".split()
    )
}


class Media(NamedTuple):
    """One title on disk: its category, normalized name, display names and roots."""
    category: str
    norm: str
    names: tuple[str, ...]
    roots: tuple[str, ...]


class Magnet(NamedTuple):
    """One magnet file group: category, normalized name, stems, files, link count and
    the decoded link names (dn=) of its links."""
    category: str
    norm: str
    stems: tuple[str, ...]
    files: tuple[str, ...]
    links: int
    link_names: tuple[str, ...]


class Inventory(NamedTuple):
    """Result of matching. Each list is sorted; pairs are (Media, Magnet[, ratio])."""
    have: list
    missing: list
    franchise: list
    near: list
    category: list
    orphan: list
    no_link: list
    duplicate: list


class Root(NamedTuple):
    """A media root; require_mount and require_entries guard the NAS share."""
    path: Path
    require_mount: bool
    require_entries: bool


def normalize_title(name: str) -> str:
    """Return the comparison form of a title: folded, bracket groups, trailing year and
    punctuation removed, number words as digits, a leading article dropped when more words
    follow, single spaces. May return ''."""
    text = unicodedata.normalize("NFKD", name)
    text = "".join(ch for ch in text if not unicodedata.combining(ch)).casefold()
    text = re.sub(r"[\[{][^\]}]*[\]}]", " ", text).strip()
    text = re.sub(r"\(\s*(?:19|20)\d{2}\s*\)$", " ", text)
    text = text.replace("&", " and ").replace("+", " plus ")
    text = re.sub(r"['’`]", "", text)
    text = re.sub(r"[\W_]+", " ", text)
    tokens = [NUMBER_WORDS.get(token, token) for token in text.split()]
    if len(tokens) > 1 and tokens[0] in LEADING_ARTICLES:
        tokens = tokens[1:]
    return " ".join(tokens)


def parse_video_exts(text: str) -> frozenset:
    """Return the lower-case extensions in a pipe-delimited list such as "mp4|mkv"; empty
    when the text holds none."""
    return frozenset(part.strip().lower() for part in text.split("|") if part.strip())


def entry_title(name: str, is_file: bool, video_exts: frozenset) -> str:
    """Return an entry's name without the extension of a loose video file."""
    path = Path(name)
    if is_file and path.suffix[1:].lower() in video_exts:
        return path.stem
    return name


def visible(name: str) -> bool:
    """True when a directory entry counts as media or a category."""
    return not name.startswith(SKIP_PREFIXES) and not name.endswith(".tmp")


def scan_media(roots: list[Root], video_exts: frozenset) -> tuple[dict, list[str]]:
    """Return ({(category, norm): Media}, errors) for every entry of every root.
    An unreadable category directory is an error line and is skipped."""
    found: dict[tuple[str, str], dict] = {}
    errors: list[str] = []
    for root in roots:
        try:
            categories = sorted(p for p in root.path.iterdir() if p.is_dir() and visible(p.name))
        except OSError as exc:
            errors.append(f"cannot list {root.path}: {exc}")
            continue
        for category in categories:
            try:
                entries = sorted(category.iterdir())
            except OSError as exc:
                errors.append(f"cannot list {category}: {exc}")
                continue
            for entry in entries:
                if not visible(entry.name):
                    continue
                title = entry_title(entry.name, entry.is_file(), video_exts)
                norm = normalize_title(title)
                if not norm:
                    errors.append(f"no comparable name: {category.name}/{entry.name}")
                    continue
                slot = found.setdefault((category.name, norm), {"names": set(), "roots": set()})
                slot["names"].add(title)
                slot["roots"].add(str(root.path))
    media = {
        key: Media(key[0], key[1], tuple(sorted(slot["names"])), tuple(sorted(slot["roots"])))
        for key, slot in found.items()
    }
    return media, errors


def scan_magnets(magnets_dir: Path) -> tuple[dict, list, list, list[str]]:
    """Return (magnets, no_link, duplicate, errors). `magnets` maps (category, norm) to a
    Magnet for files holding a link; `no_link` lists (category, file) for files without
    one; `duplicate` lists Magnet groups built from more than one file. A link without
    a dn= parameter adds no link name."""
    groups: dict[tuple[str, str], dict] = {}
    no_link: list[tuple[str, str]] = []
    errors: list[str] = []
    try:
        categories = sorted(p for p in magnets_dir.iterdir() if p.is_dir() and visible(p.name))
    except OSError as exc:
        return {}, [], [], [f"cannot list {magnets_dir}: {exc}"]
    for category in categories:
        try:
            files = sorted(p for p in category.iterdir() if p.is_file() and visible(p.name))
        except OSError as exc:
            errors.append(f"cannot list {category}: {exc}")
            continue
        for path in files:
            try:
                body = path.read_text(encoding="utf-8", errors="replace")
            except OSError as exc:
                errors.append(f"cannot read {path}: {exc}")
                continue
            links = len(MAGNET_LINK_RE.findall(body))
            if links == 0:
                no_link.append((category.name, path.name))
                continue
            stem = path.stem
            norm = normalize_title(stem)
            if not norm:
                errors.append(f"no comparable name: {category.name}/{path.name}")
                continue
            slot = groups.setdefault((category.name, norm), {"stems": [], "files": [], "links": 0, "names": []})
            slot["stems"].append(stem)
            slot["files"].append(path.name)
            slot["links"] += links
            slot["names"].extend(urllib.parse.unquote_plus(m) for m in LINK_NAME_RE.findall(body))
    magnets = {
        key: Magnet(key[0], key[1], tuple(slot["stems"]), tuple(slot["files"]), slot["links"],
                    tuple(dict.fromkeys(slot["names"])))
        for key, slot in groups.items()
    }
    duplicate = sorted((m for m in magnets.values() if len(m.files) > 1), key=lambda m: (m.category, m.norm))
    return magnets, sorted(no_link), duplicate, errors


def near_pairs(media_left: dict, magnets_left: dict, ratio: float) -> list:
    """Return one-to-one (media_key, magnet_key, ratio) pairs inside each category, best
    ratio first, for names at least `ratio` similar."""
    candidates = []
    for magnet_key in magnets_left:
        matcher = difflib.SequenceMatcher(None)
        matcher.set_seq2(magnet_key[1])
        for media_key in media_left:
            if media_key[0] != magnet_key[0]:
                continue
            matcher.set_seq1(media_key[1])
            if matcher.real_quick_ratio() < ratio or matcher.quick_ratio() < ratio:
                continue
            score = matcher.ratio()
            if score >= ratio:
                candidates.append((score, media_key, magnet_key))
    candidates.sort(key=lambda c: (-c[0], c[1], c[2]))
    pairs, used_media, used_magnets = [], set(), set()
    for score, media_key, magnet_key in candidates:
        if media_key in used_media or magnet_key in used_magnets:
            continue
        used_media.add(media_key)
        used_magnets.add(magnet_key)
        pairs.append((media_key, magnet_key, score))
    return pairs


def link_names_title(title: str, link_norm: str) -> bool:
    """True when a normalized link name starts with the normalized title, or contains it
    and the title has at least INNER_MATCH_MIN_TOKENS words."""
    if link_norm == title or link_norm.startswith(title + " "):
        return True
    return len(title.split()) >= INNER_MATCH_MIN_TOKENS and f" {title} " in f" {link_norm} "


def covering_link(title: str, candidates: list, matched: set, link_norms: dict):
    """Return (Magnet, link name, reason, shared) when a candidate magnet (same category)
    covers a title with no exact match, else None. `matched` holds the (category, norm)
    keys of magnets already paired with a title of their own; `shared` is True for one of
    those. A link name that names the title (link_names_title) wins over a magnet whose file
    name starts the title's name and whose link name holds a collection word; only an
    unpaired magnet can cover by collection word. A paired magnet's link that names its
    own title covers another title only when that title is found inside the link name,
    not when the link merely starts with it. `link_norms` caches normalize_title."""
    for magnet in candidates:
        paired = (magnet.category, magnet.norm) in matched
        for raw in magnet.link_names:
            norm = link_norms.setdefault(raw, normalize_title(raw))
            if not link_names_title(title, norm):
                continue
            starts = norm == title or norm.startswith(title + " ")
            if paired and starts and link_names_title(magnet.norm, norm):
                continue
            return magnet, raw, "link names the title", paired
    starts = [m for m in candidates
              if title.startswith(m.norm + " ") and (m.category, m.norm) not in matched]
    for magnet in sorted(starts, key=lambda m: (-len(m.norm), m.norm)):
        for raw in magnet.link_names:
            norm = link_norms.setdefault(raw, normalize_title(raw))
            if COLLECTION_WORDS.intersection(norm.split()):
                return magnet, raw, "collection link", False
    return None


def match_inventory(media: dict, magnets: dict, no_link: list, duplicate: list, ratio: float) -> Inventory:
    """Match titles to magnet groups in this order: exact name in one category, the same
    name in another category, a magnet link that covers the title (covering_link), a
    similar name. A magnet that covers a title is not an orphan. The inputs are not
    changed. `have` holds (Media, Magnet, note) with an empty note for an exact match;
    `franchise` holds (Media, Magnet, link name, reason)."""
    media_left = dict(media)
    magnets_left = dict(magnets)
    have, category, near, franchise = [], [], [], []

    for key in sorted(set(media_left) & set(magnets_left)):
        have.append((media_left.pop(key), magnets_left.pop(key), ""))
    matched = {(m.category, m.norm) for _, m, _ in have}

    by_norm: dict[str, list] = {}
    for key in sorted(magnets_left):
        by_norm.setdefault(key[1], []).append(key)
    for key in sorted(media_left):
        other = [k for k in by_norm.get(key[1], []) if k in magnets_left]
        if other:
            category.append((media_left.pop(key), magnets_left.pop(other[0])))

    covering = set()
    link_norms: dict[str, str] = {}
    for key in sorted(media_left):
        candidates = sorted((m for m in magnets.values() if m.category == key[0]), key=lambda m: m.norm)
        found = covering_link(key[1], candidates, matched, link_norms)
        if not found:
            continue
        magnet, raw, reason, shared = found
        if shared:
            have.append((media_left.pop(key), magnet, f"shared link: {raw[:90]}"))
        else:
            franchise.append((media_left.pop(key), magnet, raw, reason))
            covering.add((magnet.category, magnet.norm))

    for media_key, magnet_key, score in near_pairs(media_left, magnets_left, ratio):
        near.append((media_left.pop(media_key), magnets_left.pop(magnet_key), score))

    orphan = [m for k, m in sorted(magnets_left.items()) if k not in covering]
    missing = [m for _, m in sorted(media_left.items())]
    return Inventory(have, missing, franchise, near, category, orphan, no_link, duplicate)


def label(category: str, names) -> str:
    """Return 'Category/Name' (several names joined with ' | ')."""
    return f"{category}/{' | '.join(names)}"


def render(inv: Inventory, magnets_dir: Path, roots: list[Root], errors: list[str],
           stamp: str, show_have: bool) -> list[str]:
    """Return the report lines. `have` lines are included only when show_have is set."""
    lines = [f"Media inventory {stamp}", f"Magnets: {magnets_dir}"]
    lines += [f"Root:    {r.path}" for r in roots]
    lines.append("")

    def section(title: str, items: list, fmt) -> None:
        lines.append(f"-- {title} ({len(items)})")
        lines.extend("   " + fmt(item) for item in items)
        lines.append("")

    if show_have:
        section("have: media with a magnet link", inv.have,
                lambda p: f"{label(p[0].category, p[0].names)}  [links: {p[1].links}]  [{', '.join(p[0].roots)}]"
                          + (f"  [{p[2]}]" if p[2] else ""))
    section("missing: media with no magnet link, reassess the link", inv.missing,
            lambda m: f"{label(m.category, m.names)}  [{', '.join(m.roots)}]")
    section("franchise: a magnet link covers the title, review", inv.franchise,
            lambda p: f"{label(p[0].category, p[0].names)}  <-  {label(p[1].category, p[1].stems)}"
                      f"  [{p[3]}: {p[2][:90]}]")
    section("near: similar names, review", inv.near,
            lambda p: f"{label(p[0].category, p[0].names)}  ~  {label(p[1].category, p[1].stems)}  ({p[2]:.2f})")
    section("category: the magnet file is in another category, review", inv.category,
            lambda p: f"{label(p[0].category, p[0].names)}  <-  {label(p[1].category, p[1].stems)}")
    section("orphan: magnet links with no media, review", inv.orphan,
            lambda m: f"{label(m.category, m.stems)}  [links: {m.links}]")
    section("no link: magnet files that hold no link", inv.no_link,
            lambda p: f"{p[0]}/{p[1]}")
    section("duplicate: magnet files with the same normalized name", inv.duplicate,
            lambda m: f"{m.category}: {' | '.join(m.files)}")
    section("errors", errors, lambda e: e)
    lines.append(
        "Summary: "
        f"have={len(inv.have)} missing={len(inv.missing)} franchise={len(inv.franchise)} "
        f"near={len(inv.near)} category={len(inv.category)} orphan={len(inv.orphan)} "
        f"no_link={len(inv.no_link)} duplicate={len(inv.duplicate)} errors={len(errors)}")
    return lines


def write_report(log_dir: Path, stamp: str, lines: list[str]) -> Path:
    """Create log_dir, write the lines to a new Media_inventory_<stamp>.txt and return its
    path. A name already taken by another run gets a -2, -3, ... suffix; no report is
    ever overwritten. Raises OSError when no name up to -99 is free or a write fails."""
    log_dir.mkdir(parents=True, exist_ok=True)
    for attempt in range(1, 100):
        suffix = "" if attempt == 1 else f"-{attempt}"
        path = log_dir / f"Media_inventory_{stamp}{suffix}.txt"
        try:
            with open(path, "x", encoding="utf-8") as handle:
                handle.write("\n".join(lines) + "\n")
            return path
        except FileExistsError:
            continue
    raise OSError(f"no free report name for {stamp}")


def check_roots(roots: list[Root]) -> list[str]:
    """Return one problem line per root that is missing, not a mount point or empty."""
    problems = []
    for root in roots:
        if not root.path.is_dir():
            problems.append(f"root does not exist: {root.path}")
        elif root.require_mount and not os.path.ismount(root.path):
            problems.append(f"root is not a mounted share: {root.path}")
        elif root.require_entries and not any(visible(p.name) for p in root.path.iterdir()):
            problems.append(f"root holds no category folder: {root.path}")
    return problems


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Compare media on disk with saved magnet links.")
    parser.add_argument("-m", dest="magnets", help="magnets directory (required)")
    parser.add_argument("-r", dest="roots", action="append", default=[],
                        help="media root with <Category>/<Entry> layout; repeatable")
    parser.add_argument("-N", dest="nas_roots", action="append", default=[],
                        help="media root that must be a mounted share holding entries; repeatable")
    parser.add_argument("-O", dest="opdir", help="operational directory (required)")
    parser.add_argument("-t", dest="ratio", type=float, default=DEFAULT_NEAR_RATIO,
                        help=f"near-name similarity from 0 to 1 (default {DEFAULT_NEAR_RATIO})")
    parser.add_argument("-v", dest="verbose", action="store_true", help="print the 'have' section too")
    return parser.parse_args(argv)


def main(argv: list[str]) -> int:
    args = parse_args(argv)
    if not 0.0 < args.ratio <= 1.0:
        print("ERROR: -t must be above 0 and at most 1.", file=sys.stderr)
        return 1
    video_exts = parse_video_exts(os.environ.get(VIDEO_EXTS_VAR, ""))
    roots = [Root(Path(r), True, True) for r in args.nas_roots] + [Root(Path(r), False, False) for r in args.roots]
    if not args.magnets or not args.opdir or not roots or not video_exts:
        print("ERROR: -m, -O, at least one -r or -N, and VIDEO_EXTS in the environment are required;"
              " ./media.sh inventory supplies them.", file=sys.stderr)
        return 1
    magnets_dir = Path(args.magnets)
    opdir = Path(args.opdir)

    problems = check_roots(roots)
    if not magnets_dir.is_dir():
        problems.append(f"magnets directory does not exist: {magnets_dir}")
    if problems:
        for line in problems:
            print(f"ERROR: {line}", file=sys.stderr)
        return 1

    media, media_errors = scan_media(roots, video_exts)
    magnets, no_link, duplicate, magnet_errors = scan_magnets(magnets_dir)
    errors = media_errors + magnet_errors
    inv = match_inventory(media, magnets, no_link, duplicate, args.ratio)

    now = datetime.datetime.now()
    report = render(inv, magnets_dir, roots, errors, now.strftime("%Y-%m-%d %H:%M:%S"), True)
    terminal = render(inv, magnets_dir, roots, errors, now.strftime("%Y-%m-%d %H:%M:%S"), args.verbose)
    log_dir = opdir / "Logs"
    try:
        log_path = write_report(log_dir, now.strftime("%Y-%m-%d_%H%M%S"), report)
    except OSError as exc:
        print(f"ERROR: cannot write a report under {log_dir}: {exc}", file=sys.stderr)
        return 1
    print("\n".join(terminal))
    print(f"Report: {log_path}")
    review = (len(inv.missing) + len(inv.franchise) + len(inv.near) + len(inv.category)
              + len(inv.orphan) + len(inv.no_link) + len(inv.duplicate) + len(errors))
    return 2 if review else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
