#!/bin/zsh
#
# Scripts/guide-clips.sh: record the sketch each Guide chapter builds, so the
# website can play it where the markdown shows a still.
#
#   Scripts/guide-clips.sh                       # every chapter
#   Scripts/guide-clips.sh 01 05                 # named chapters, by number
#   Scripts/guide-clips.sh --no-upload 01        # render only, keep the file
#
# The committed still stays exactly where it is. It is what a clone, GitHub and
# `ollin docs` show, and it becomes the video's poster on the site, so a reader
# who blocks video or has asked for less motion sees the picture the markdown
# promised. A chapter with no row recorded yet renders as it always did, which
# is why the site half of this can ship before the clips do.
#
# The clip comes from the chapter's own hook figure, found by reading the first
# image in the chapter and mapping it back to Guide/Figures. A figure that
# declares `loopDuration` records exactly one lap and loops seamlessly;
# everything else records ten seconds. No clip runs past thirty seconds, the
# limit every clip on the site is held to: a longer lap shows its first thirty.
#
# A figure that holds still gets no clip. Ten seconds of one picture is the
# picture again at a hundred times the bytes, so the chapter keeps its still,
# and a row left from a time when its hook moved is taken out. The measure is
# the one Scripts/media.sh uses: the largest change between samples a second
# apart, which has to reach `MOTION_FLOOR`.
#
# A row is keyed by the chapter's stem and names the picture the chapter opens
# on, and the site plays the clip only where both still hold. Scripts/guide-
# renumber.sh moves the rows with the chapters, and Scripts/check-links.sh
# fails on a row that matches no chapter.
#
# Upload reads ~/.config/ollin/r2.env and pushes with rclone, exactly as
# Scripts/media.sh does; `--no-upload` renders and stops.
#
# The address in the manifest carries `?v=<digest of the clip>`, because the
# files are served immutable for a year: without it a re-recorded chapter is
# never seen again by anybody whose browser or the CDN already has the old one.
# Same reason and same shape as the examples' rows.

set -e
cd "$(dirname "$0")/.." || exit 1
ROOT=$(pwd)
OUT=${TMPDIR:-/tmp}/ollin-guide-clips
MANIFEST=$ROOT/Media/media.json
FPS=30
SECONDS_DEFAULT=10
CLIP_LIMIT=30     # seconds: no clip on the site runs longer
MOTION_FLOOR=1.0  # below this the figure holds still, and keeps its still alone
BUDGET=5000000    # bytes; what the two shipping heroes already weigh

# The largest change between samples a second apart (as Scripts/media.sh reads it).
motion_of() {
  ffmpeg -v error -i "$1" \
    -vf "fps=1,scale=128:-2,format=gray,tblend=all_mode=difference,signalstats,metadata=print:key=lavfi.signalstats.YAVG:file=-" \
    -f null /dev/null 2>/dev/null \
  | awk -F'=' '/YAVG/{ if ($2 > mx) mx = $2 } END { printf "%.3f", mx + 0 }'
}

# Take a chapter's row out of the manifest, when it has one.
drop_row() {
  python3 - "$MANIFEST" "$1" <<'PY'
import json, sys
manifest, stem = sys.argv[1:3]
d = json.load(open(manifest))
if d.get("chapters", {}).pop(stem, None) is not None:
    open(manifest, "w").write(json.dumps(d, indent=2) + "\n")
    print(f"    its row is taken out of the manifest")
PY
}

upload=1
wanted=()
for arg in "$@"; do
  case $arg in
    --no-upload) upload=0 ;;
    *) wanted+=("$arg") ;;
  esac
done

if (( upload )); then
  [[ -f ~/.config/ollin/r2.env ]] || { echo "no ~/.config/ollin/r2.env; pass --no-upload to render only" >&2; exit 2; }
  set -a; source ~/.config/ollin/r2.env; set +a
  export RCLONE_CONFIG_R2_TYPE=s3 RCLONE_CONFIG_R2_PROVIDER=Cloudflare \
         RCLONE_CONFIG_R2_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID" \
         RCLONE_CONFIG_R2_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY" \
         RCLONE_CONFIG_R2_ENDPOINT="$R2_ENDPOINT" \
         RCLONE_CONFIG_R2_NO_CHECK_BUCKET=true
fi

mkdir -p $OUT
echo "guide-clips: building the host once"
swift build -c release --product OllinLive >/dev/null

for chapter in Guide/[0-9]*.md; do
  stem=$(basename $chapter .md)
  number=${stem%%-*}
  if (( ${#wanted} )) && [[ ! " ${wanted[@]} " =~ " ${number} " ]]; then continue; fi

  # The hook is the chapter's first image, and its figure is the sketch.
  hook=$(grep -m1 -oE '<img src="Images/[^"]+"' $chapter | sed 's/.*src="//;s/"//') || true
  [[ -z $hook ]] && { echo "  $stem: no hook image"; continue; }
  name=$(basename $hook); name=${name%.*}
  figure=Guide/Figures/$stem/$name.swift
  [[ -f $figure ]] || { echo "  $stem: no figure at $figure"; continue; }

  master=$OUT/$stem.mov
  clip=$OUT/$stem.mp4
  rm -f $master $clip
  # A lap written as a number is read here, so one past the limit is filmed
  # for the limit alone and never rendered whole.
  lap=$(grep -oE 'loopDuration: *Double\? *\{ *[0-9.]+ *\}' $figure | grep -oE '[0-9.]+ *\}' | tr -d ' }') || true
  if [[ -n $lap ]] && (( lap > CLIP_LIMIT )); then
    echo "  $stem: the first ${CLIP_LIMIT}s of $name, whose lap is ${lap}s"
    swift run -c release OllinLive $figure --export-video $master --seconds $CLIP_LIMIT --fps $FPS --codec proRes422 >/dev/null 2>&1 || true
  elif grep -q 'loopDuration' $figure; then
    echo "  $stem: one lap of $name"
    swift run -c release OllinLive $figure --export-loop $master --codec proRes422 --fps $FPS >/dev/null 2>&1 || true
  else
    echo "  $stem: ${SECONDS_DEFAULT}s of $name"
    swift run -c release OllinLive $figure --export-video $master --seconds $SECONDS_DEFAULT --fps $FPS --codec proRes422 >/dev/null 2>&1 || true
  fi

  size=$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0 $master 2>/dev/null) || true
  if [[ -z $size ]]; then echo "    no film came back, leaving the still alone"; rm -f $master; continue; fi
  w=${size%,*}; h=${size#*,}

  motion=$(motion_of $master)
  if [[ $(echo "$motion < $MOTION_FLOOR" | bc -l) == 1 ]]; then
    echo "    holds still ($motion), so the chapter keeps its picture and no clip"
    rm -f $master
    drop_row $stem
    continue
  fi

  # A chapter hero autoplays the moment the page opens, so it answers to a
  # budget the way an example clip on a page you chose to visit does not. The
  # two heroes already shipping are 2.5 and 4.9 MB, so that is the shape of it.
  # Noise fields and particle clouds blow past it at any fixed quality, so the
  # quality steps down until the clip fits rather than the size being guessed.
  encode() { ffmpeg -y -loglevel error -i $master -t $CLIP_LIMIT -vf "scale='min(1080,iw)':-2" \
               -c:v libx264 -profile:v high -preset slow -pix_fmt yuv420p \
               -crf $1 -movflags +faststart $clip; }
  quality=21
  encode $quality
  while (( $(stat -f%z $clip) > BUDGET && quality < 34 )); do
    quality=$(( quality + 4 ))
    encode $quality
  done
  rm -f $master
  note=""
  (( quality > 21 )) && note=" (quality $quality to fit the budget)"
  echo "    $(du -h $clip | cut -f1) at ${w}x${h}$note"

  if (( upload )); then
    rclone copyto $clip "r2:$R2_BUCKET/guide/$stem.mp4" \
      --header-upload "Cache-Control: public, max-age=31536000, immutable" 2>/dev/null
  fi

  version=$(shasum -a 256 $clip | cut -c1-8)
  python3 - "$MANIFEST" "$stem" "guide/$stem.mp4?v=$version" "$hook" "$w" "$h" <<'PY'
import json, sys
manifest, stem, clip, still, w, h = sys.argv[1:7]
d = json.load(open(manifest))
rows = d.setdefault("chapters", {})
rows[stem] = {"clip": clip, "still": still, "width": int(w), "height": int(h)}
# The file keeps the order its other writers give it; only the chapters' own
# rows are put in order, so a recorded chapter lands where a reader looks.
d["chapters"] = dict(sorted(rows.items()))
open(manifest, "w").write(json.dumps(d, indent=2) + "\n")
PY
done

echo "guide-clips: done. The site plays a chapter's hook wherever a row exists;"
echo "             everywhere else the committed still is shown as before."
