"""Subset the bundled Alibaba PuHuiTi fonts to the characters EchoRead needs.

Charset = ASCII printable + Latin-1 supplement + General/CJK punctuation +
Fullwidth forms + every valid GB2312 character + all characters found in
assets/translations/*.json.  Rare CJK characters outside GB2312 fall back to
the system font (same behavior as before for emoji).

Usage (from the project root):
  python tool/subset_fonts.py [--check]

--check only reports glyph counts / sizes and does not rewrite the fonts.
"""

import argparse
import hashlib
import json
import sys
from pathlib import Path

from fontTools import subset
from fontTools.ttLib import TTFont

FONTS = [
    "assets/fonts/AlibabaPuHuiTi-regular.ttf",
    "assets/fonts/AlibabaPuHuiTi-media.ttf",
    "assets/fonts/AlibabaPuHuiTi-bold.ttf",
]

SAMPLE_CHARS = "读书第章节播放A1…？！①②·"


def gb2312_chars() -> set:
    chars = set()
    for hi in range(0xA1, 0xFF):
        for lo in range(0xA1, 0xFF):
            try:
                chars.add(bytes([hi, lo]).decode("gb2312"))
            except UnicodeDecodeError:
                continue
    return chars


def translation_chars(root: Path) -> set:
    chars = set()
    for path in (root / "assets" / "translations").glob("*.json"):
        raw = path.read_text(encoding="utf-8")
        for ch in raw:
            chars.add(ch)
        try:
            data = json.loads(raw)
        except json.JSONDecodeError:
            continue
        if isinstance(data, dict):
            for value in data.values():
                if isinstance(value, str):
                    chars.update(value)
    return chars


def build_charset(root: Path) -> set:
    chars = set()
    for cp in list(range(0x20, 0x7F)) + list(range(0xA0, 0x100)):
        chars.add(chr(cp))
    for start, end in ((0x2000, 0x206F), (0x3000, 0x303F), (0xFF00, 0xFFEF)):
        chars.update(chr(cp) for cp in range(start, end + 1))
    chars.update(gb2312_chars())
    chars.update(translation_chars(root))
    return chars


def font_cmap(path: Path) -> set:
    with TTFont(path, lazy=True) as font:
        return set(font.getBestCmap().keys())


def subset_font(path: Path, codepoints: set, out_path: Path) -> None:
    options = subset.Options()
    options.name_IDs = ["*"]
    options.name_legacy = True
    options.name_languages = ["*"]
    options.layout_features = ["*"]
    options.notdef_outline = True
    options.recalc_bounds = False
    options.drop_tables = []
    font = subset.load_font(str(path), options)
    subsetter = subset.Subsetter(options=options)
    subsetter.populate(unicodes=codepoints)
    subsetter.subset(font)
    subset.save_font(font, str(out_path), options)
    font.close()


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()

    root = Path(__file__).resolve().parents[1]
    charset = build_charset(root)
    wanted = {ord(ch) for ch in charset if ord(ch) > 0x1F}
    missing_sample = [ch for ch in SAMPLE_CHARS if ord(ch) not in wanted]
    if missing_sample:
        print(f"charset missing sample chars: {''.join(missing_sample)}")
        return 1

    print(f"charset size: {len(wanted)} codepoints")
    total_before = 0
    total_after = 0
    for rel in FONTS:
        path = root / rel
        before = path.stat().st_size
        total_before += before
        available = font_cmap(path)
        covered = wanted & available
        print(f"{rel}: {before / 1e6:.2f} MB, cmap {len(available)}, covered {len(covered)}")
        if args.check:
            total_after += before
            continue
        tmp = path.with_suffix(".subset.ttf")
        subset_font(path, covered, tmp)
        after = tmp.stat().st_size
        total_after += after
        print(f"  -> {after / 1e6:.2f} MB  sha256(before)={sha256(path)[:16]} sha256(after)={sha256(tmp)[:16]}")
        tmp.replace(path)

    print(f"total: {total_before / 1e6:.2f} MB -> {total_after / 1e6:.2f} MB")
    return 0


if __name__ == "__main__":
    sys.exit(main())
