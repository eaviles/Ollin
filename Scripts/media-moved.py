#!/usr/bin/env python3
"""Scripts/media-moved.py: whose picture on the site is out of date?

    Scripts/check-determinism.sh --seed 1 --stills DIR    # draws every example today
    Scripts/media-moved.py DIR                            # reads them against the site
    Scripts/media-moved.py DIR --list moved.txt           # and writes the list to film
    Scripts/media-moved.py DIR --sheet sheets/            # and lays the pairs side by side
    Scripts/media-moved.py --selftest                     # the measure can tell the two apart

Scripts/media.sh films an example again only when its own folder changed, so a
picture that moved because the framework's drawing changed still reads as
current. This reads the other half. The same-seed pass, run under the media's
seed, keeps the frame each example's still was taken at, drawn by the framework
as it is now; each is compared here with the still the site serves, and what
visibly moved is listed, one example to a line, ready for
`Scripts/media.sh --force $(cat moved.txt)`.

How two pictures are compared. The site's still is a JPEG no larger than 1,080
pixels on a side, and today's frame is a PNG at the canvas's size, so both are
brought to the same small size by area averaging, which takes out the JPEG's
ringing and a stroke edge's last half pixel, and the frame is laid over black
first when its canvas is partly clear, as the still was. Two numbers come back:
the mean difference in levels of 255, and the share of pixels more than 32
levels apart. A picture counts as moved past either limit (`--mean`, `--share`).
The limits were set by looking at pairs (2026-11-29, 649 pictures). The 562
that read the same have a median of 1.2 levels, which is the JPEG alone. A
broad drift of two or three levels with no local change cannot be seen beside
the original, and a share past 0.2% was each time something the eye finds:
glass that refracts differently, an outline redrawn, a line's weight.

A row with no `seed` predates the pin: its still was drawn under a seed nobody
wrote down, so a sketch that draws from the generator shows another picture
today whatever the framework did. Those are marked `no seed`, and filming one
again puts it under the pin.

What it does not read: an example held back from running alone has no frame to
compare, and neither does one on the held list (`Media/held.txt`); an example
that draws the world as it is when it runs (`WORLD`) differs on any day. Each
is counted, never listed to film. A clip is not compared at all: the
still and the clip are filmed together, so a still that moved is a clip that
moved.

Exit status: 0 when it ran, whatever it found; 1 when the self-test failed; 2 on
a usage error or a still that could not be fetched.
"""

import argparse
import json
import pathlib
import subprocess
import sys
import tempfile
import urllib.parse

import numpy as np

ROOT = pathlib.Path(__file__).resolve().parent.parent
# The examples that draw the world as it is at the moment they run. Their
# picture differs from the site's on any day, whatever the framework did, so
# they are counted apart and never listed to film.
WORLD = {
    "Data/Quakes": "draws the last day's earthquakes",
    "Installation/Hours": "draws the hour it is run at",
}
SIDE = 270            # the longer side both pictures are compared at
FAR = 32              # levels past which a pixel counts as moved
MEAN_LIMIT = 3.0      # mean levels; set by the calibration in the comment above
SHARE_LIMIT = 0.2     # percent of pixels past FAR


def run(*command):
    return subprocess.run(command, capture_output=True, check=True).stdout


def size_of(path):
    out = run("ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
              "stream=width,height", "-of", "csv=p=0", str(path)).decode().strip()
    w, h = (int(v) for v in out.split(",")[:2])
    return w, h


def small(path, shape):
    """`path` as RGB at `shape` (width, height), laid over black where it is clear."""
    w, h = shape
    raw = run("ffmpeg", "-v", "error", "-i", str(path), "-vf",
              f"format=rgba,premultiply=inplace=1,scale={w}:{h}:flags=area", "-f", "rawvideo",
              "-pix_fmt", "rgba", "-")
    return np.frombuffer(raw, dtype=np.uint8).reshape(h, w, 4)[:, :, :3].astype(np.int16)


def compare(frame, still):
    """(mean levels, percent of pixels past FAR) between two pictures of one shape."""
    w, h = size_of(still)
    scale = SIDE / max(w, h)
    shape = (max(1, round(w * scale)), max(1, round(h * scale)))
    fw, fh = size_of(frame)
    # A canvas of another shape altogether is a different picture, whatever it shows.
    if abs(fw / fh - w / h) > 0.01:
        return 255.0, 100.0
    a, b = small(frame, shape), small(still, shape)
    delta = np.abs(a - b).max(axis=2)
    return float(delta.mean()), 100.0 * float((delta > FAR).mean())


def fetch(base, address, cache):
    """The hosted still, kept under `cache` by its own versioned address."""
    parsed = urllib.parse.urlsplit(address)
    version = urllib.parse.parse_qs(parsed.query).get("v", ["0"])[0]
    stem = pathlib.Path(parsed.path)
    local = cache / stem.parent / f"{stem.stem}-{version}{stem.suffix}"
    if local.exists() and local.stat().st_size > 0:
        return local
    local.parent.mkdir(parents=True, exist_ok=True)
    result = subprocess.run(["curl", "-sS", "--fail", "--retry", "3", "-o", str(local),
                             f"{base}/{address}"], capture_output=True)
    if result.returncode != 0:
        local.unlink(missing_ok=True)
        return None
    return local


def sheet(frame, still, out, label):
    """The site's still beside today's frame, at one height, for the eye."""
    out.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(["ffmpeg", "-y", "-v", "error", "-i", str(still), "-i", str(frame),
                    "-filter_complex",
                    "[0:v]scale=-2:540[a];[1:v]format=rgba,premultiply=inplace=1,scale=-2:540,"
                    "format=rgb24[b];[a][b]hstack=inputs=2",
                    "-q:v", "3", str(out)], check=True)


def selftest():
    """A picture against itself as a JPEG reads as the same; one with a tenth of
    it redrawn, and one a few levels lighter all over, read as moved."""
    with tempfile.TemporaryDirectory() as folder:
        folder = pathlib.Path(folder)
        rng = np.random.default_rng(3)
        w = h = 1080
        ys, xs = np.mgrid[0:h, 0:w]
        base = np.zeros((h, w, 3), dtype=np.uint8)
        base[..., 0] = (xs * 255 // w).astype(np.uint8)
        base[..., 1] = (ys * 255 // h).astype(np.uint8)
        base[..., 2] = 96
        for _ in range(60):                       # thin dark strokes, the hard case for a JPEG
            x, y = rng.integers(40, w - 40), rng.integers(40, h - 40)
            base[y:y + 2, x - 30:x + 30] = 20
        redrawn = base.copy()
        redrawn[400:740, 400:740] = (240, 240, 235)      # a tenth of the picture
        lighter = np.clip(base.astype(np.int16) + 6, 0, 255).astype(np.uint8)

        def write(name, pixels, quality=None):
            path = folder / name
            args = ["ffmpeg", "-y", "-v", "error", "-f", "rawvideo", "-pix_fmt", "rgb24",
                    "-s", f"{w}x{h}", "-i", "-"]
            if quality is not None:
                args += ["-q:v", str(quality)]
            subprocess.run(args + [str(path)], input=pixels.tobytes(), check=True)
            return path

        still = write("still.jpg", base, quality=2)
        same = compare(write("same.png", base), still)
        part = compare(write("redrawn.png", redrawn), still)
        tone = compare(write("lighter.png", lighter), still)
        tall = np.zeros((h, w // 2, 3), dtype=np.uint8)
        subprocess.run(["ffmpeg", "-y", "-v", "error", "-f", "rawvideo", "-pix_fmt", "rgb24",
                        "-s", f"{w // 2}x{h}", "-i", "-", str(folder / "tall.png")],
                       input=tall.tobytes(), check=True)
        shape = compare(folder / "tall.png", still)

    def moved(pair):
        return pair[0] > MEAN_LIMIT or pair[1] > SHARE_LIMIT

    ok = not moved(same) and moved(part) and moved(tone) and moved(shape)
    print(f"selftest: itself as a JPEG {same[0]:.2f} levels and {same[1]:.2f}%, "
          f"a tenth redrawn {part[0]:.2f} and {part[1]:.2f}%, "
          f"six levels lighter {tone[0]:.2f} and {tone[1]:.2f}%, another shape {shape[0]:.0f}")
    if not ok:
        print("selftest: FAILED, the measure does not tell them apart", file=sys.stderr)
        return 1
    print("selftest: the same picture reads as the same, and each change reads as moved")
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("stills", nargs="?", help="the folder check-determinism.sh --stills wrote")
    parser.add_argument("--cache", default=str(ROOT / ".build/media-stills"),
                        help="where the hosted stills are kept between runs")
    parser.add_argument("--list", help="write the examples that moved, one to a line")
    parser.add_argument("--table", help="write every example's two numbers, tab separated")
    parser.add_argument("--sheet", help="write the site's still beside today's frame for each that moved")
    parser.add_argument("--mean", type=float, default=MEAN_LIMIT)
    parser.add_argument("--share", type=float, default=SHARE_LIMIT)
    parser.add_argument("--selftest", action="store_true")
    args = parser.parse_args()
    if args.selftest:
        return selftest()
    if not args.stills:
        parser.print_usage(sys.stderr)
        return 2

    stills = pathlib.Path(args.stills)
    cache = pathlib.Path(args.cache)
    manifest = json.loads((ROOT / "Media/media.json").read_text())
    base = manifest["base"].rstrip("/")
    held = set()
    held_file = ROOT / "Media/held.txt"
    if held_file.exists():
        for line in held_file.read_text().splitlines():
            line = line.strip()
            if line and not line.startswith("#"):
                held.add(line.split()[0])

    rows, unread, unfetched = [], [], []
    for example, row in sorted(manifest["examples"].items()):
        if example in held:
            unread.append((example, "on the held list"))
            continue
        if example in WORLD:
            unread.append((example, "draws the world as it is when it runs"))
            continue
        frame = stills / f"{example}.png"
        if not frame.exists():
            unread.append((example, "no frame from the pass"))
            continue
        still = fetch(base, row["still"], cache)
        if still is None:
            unfetched.append(example)
            continue
        mean, share = compare(frame, still)
        rows.append((example, mean, share, row.get("seed") is not None, row.get("rendered", ""),
                     frame, still))

    rows.sort(key=lambda r: -max(r[1] / args.mean, r[2] / args.share))
    moved = [r for r in rows if r[1] > args.mean or r[2] > args.share]
    for example, mean, share, pinned, rendered, _, _ in rows:
        mark = "MOVED" if (mean > args.mean or share > args.share) else "same "
        print(f"{mark} {mean:6.2f} levels {share:6.2f}%  {rendered}  "
              f"{'' if pinned else 'no seed  '}{example}")
    if args.table:
        with open(args.table, "w") as out:
            for example, mean, share, pinned, rendered, _, _ in rows:
                out.write(f"{example}\t{mean:.3f}\t{share:.3f}\t{'seed' if pinned else 'no seed'}\t{rendered}\n")
    if args.list:
        with open(args.list, "w") as out:
            for row in sorted(moved):
                out.write(row[0] + "\n")
    if args.sheet:
        for example, mean, share, _, _, frame, still in moved:
            sheet(frame, still, pathlib.Path(args.sheet) / (example.replace("/", "-") + ".jpg"), example)

    unpinned = sum(1 for r in moved if not r[3])
    print(f"media-moved: {len(rows)} read, {len(moved)} moved ({unpinned} of them filmed before the seed "
          f"was pinned), {len(rows) - len(moved)} the same, {len(unread)} not read")
    by_reason = {}
    for example, reason in unread:
        by_reason.setdefault(reason, []).append(example)
    for reason, names in by_reason.items():
        print(f"  {reason}: {len(names)}")
    if unfetched:
        print(f"media-moved: could not fetch the still of {', '.join(unfetched)}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
