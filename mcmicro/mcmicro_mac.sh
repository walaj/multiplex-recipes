#!/usr/bin/env bash
# mcmicro_mac.sh -- run MCMICRO on this Mac, with Cellpose on the Apple GPU. No cloud, no cost.
# Also reached with `mcmicro_spot.sh run|batch ... --mac`.
#
#   mcmicro_mac.sh setup                      once: install mccellpose (with uv) and its model weights
#   mcmicro_mac.sh run <image> [options]      registered OME-TIFF on this computer or an attached drive
#       --markers FILE    markers.csv (default: ../markers.csv next to registration/, else beside the image)
#       --params FILE     MCMICRO params.yml (default: params_mac.yml; copy it to change options)
#       --out DIR         results go to <out>/<sample>/ (default: $MCMICRO_MAC_OUT or ~/data/mcmicro_mac)
#       --pad-markers     if markers.csv is too short, call the remaining channels channel_N
#   mcmicro_mac.sh batch <list.txt> [options] `run` for each line, one after the other (# comments allowed)
#   mcmicro_mac.sh status <sample> [--out DIR]
#
# Steps: Cellpose finds nuclei and expands them (native, GPU) -> ring mask = expanded cell minus
# nucleus -> MCquant on the three masks (Docker) -> one table with all three compartments.
# The image is only read. Repeat the same command after a failure: finished steps are skipped.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
usage() { sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
die() { echo "ERROR: $*" >&2; exit 1; }

MCCELLPOSE_VER=1.0.6     # the version in config/defaults.yml of MCMICRO_REV
MCMICRO_REV=$(sed -n 's/^MCMICRO_REV=\${MCMICRO_REV:-\([0-9a-f]*\)}$/\1/p' "$HERE/mcmicro_spot.sh")   # same as on the VMs
[[ -n $MCMICRO_REV ]] || die "cannot read MCMICRO_REV from mcmicro_spot.sh"
export PATH="$HOME/.local/bin:$PATH"     # where uv puts mccellpose
export NXF_ASSETS=$HOME/.cache/mcmicro_mac/${MCMICRO_REV:0:7}   # own copy of MCMICRO: an older one in ~/.nextflow may lack this revision
py() { "$(uv tool dir)/mccellpose/bin/python" "$@"; }
limit() { perl -e 'alarm shift; exec @ARGV or die' "$@"; }   # limit <seconds> <command>; macOS has no `timeout`

cmd=${1:-}; [[ -n $cmd ]] || usage; shift
[[ $(uname -sm) == "Darwin arm64" ]] || die "this needs a Mac with Apple silicon"

if [[ $cmd == setup ]]; then
  command -v uv >/dev/null || die "install uv first: https://docs.astral.sh/uv/"
  t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
  git -c advice.detachedHead=false clone -q --depth 1 --branch "v$MCCELLPOSE_VER" https://github.com/labsyspharm/mccellpose "$t/src"
  (cd "$t/src" && uv export -q --frozen --no-emit-project --no-hashes -o "$t/constraints.txt")   # library versions of that release
  uv tool install --python 3.12 --constraints "$t/constraints.txt" "git+https://github.com/labsyspharm/mccellpose@v$MCCELLPOSE_VER"
  py -c 'import torch, cellpose.models as m
assert torch.backends.mps.is_available(), "PyTorch cannot use the Apple GPU"
print("Cellpose ready on", m.CellposeModel(gpu=True).device)'
  mccellpose --version
  exit 0
fi

out=${MCMICRO_MAC_OUT:-$HOME/data/mcmicro_mac}; markers=; params=$HERE/params_mac.yml; pad=; target=${1:-}
[[ -n $target && $target != -* ]] || usage
shift; pass=("$@")
while (( $# )); do
  case $1 in
    --markers|--params|--out|--batch) [[ -n ${2:-} ]] || die "$1 needs a value" ;;
  esac
  case $1 in
    --markers) markers=$2; shift 2 ;;
    --params) params=$2; shift 2 ;;
    --out) out=${2%/}; shift 2 ;;
    --batch) shift 2 ;;                  # a dashboard label; only cloud runs have a dashboard
    --pad-markers) pad=--pad-markers; shift ;;
    *) die "unknown option for a run on this Mac: $1" ;;
  esac
done
[[ $out != gs://* ]] || die "--out must be a folder on this computer"

if [[ $cmd == status ]]; then
  P=$out/$target; [[ -d $P ]] || die "no run in $P"
  tail -n 5 "$P/run/run.log"
  log=$(ls -t "$P"/run/work/*/*/.command.log 2>/dev/null | head -1 || true)
  [[ -z $log ]] || { echo "-- current or last step:"; tr '\r' '\n' < "$log" | tail -n 3 | cut -c1-200; }
  ls -lh "$P"/quantification/*.csv 2>/dev/null || true
  exit 0
fi

if [[ $cmd == batch ]]; then
  [[ -f $target ]] || die "no such list: $target"
  [[ -z $markers ]] || die "--markers is for one image; in a batch each image needs its own markers.csv beside it"
  n=0; bad=0
  while IFS= read -r u <&3 || [[ -n $u ]]; do
    u=${u%$'\r'}; u=${u#"${u%%[![:space:]]*}"}; u=${u%%[[:space:]]#*}; u=${u%"${u##*[![:space:]]}"}
    [[ -z $u || $u == \#* ]] && continue
    n=$((n + 1)); echo "== [$n] $u"
    "$0" run "$u" ${pass[@]+"${pass[@]}"} < /dev/null || { bad=$((bad + 1)); echo "!! failed: $u"; }
  done 3< "$target"
  echo "batch: $((n - bad)) of $n finished, $bad failed"
  exit $(( bad > 0 ))
fi
[[ $cmd == run ]] || usage

# ---- check everything that could fail hours from now -----------------------------
case $target in
  http*://*|gs://*) die "a run on this Mac needs the image on this computer or an attached drive; download it first" ;;
  "~/"*) target=$HOME/${target#"~/"} ;;
esac
for c in nextflow docker uv perl; do command -v $c >/dev/null || die "$c is not installed"; done
[[ $(mccellpose --version 2>/dev/null) == "mccellpose $MCCELLPOSE_VER" ]] || die "mccellpose $MCCELLPOSE_VER is not installed; run: $0 setup"
limit 20 docker info >/dev/null 2>&1 || die "Docker does not answer; start Docker Desktop"
limit 20 head -c 1 "$target" >/dev/null 2>&1 || die "cannot read $target. If it exists, macOS may be waiting for permission: look for a
  prompt on the screen, or System Settings > Privacy & Security > Files & Folders > Removable Volumes for your terminal and Docker"
[[ -f $params ]] || die "no params file $params"
img=$(realpath "$target"); file=$(basename "$target"); sample=${file%.ome.tif*}; sample=${sample%.tif*}
[[ $sample =~ ^[A-Za-z0-9._-]+$ ]] || die "only letters, digits, . _ - in the image file name, please ($file)"
[[ $img != *[:\"\'\$\\]* ]] || die "the folder name of the image has a character that Docker cannot handle (: \" ' \$ \\)"
if [[ -z $markers ]]; then
  markers=$(dirname "$img")/markers.csv
  [[ $img == */registration/* && -f ${img%/registration/*}/markers.csv ]] && markers=${img%/registration/*}/markers.csv
fi
[[ -s $markers ]] || die "no markers file $markers (give --markers FILE)"

P=$out/$sample; R=$P/run
[[ $img != "$P"/* && $(dirname "$(dirname "$img")") != "$(realpath "$P" 2>/dev/null)" ]] || die "$P is the folder of the image itself; give another --out"
mkdir -p "$P/registration" "$R"; P=$(realpath "$P"); R=$P/run
if [[ -e $P/registration/$file && ! $P/registration/$file -ef $img ]]; then die "$P already holds results of another image called $file; give another --out"; fi
cp "$params" "$R/params.new"
[[ ! -f $P/params.yml ]] || cmp -s "$R/params.new" "$P/params.yml" || die "$P was run with other options; give another --out, or move that folder away"
MCQ=labsyspharm/quantification:1.6.0     # only for this check, and only if it is already here
if docker image inspect "$MCQ" >/dev/null 2>&1; then
  limit 60 docker run --rm --platform linux/amd64 --entrypoint "" -v "$(dirname "$img"):/i:ro" "$MCQ" test -r "/i/$(basename "$img")" 2>/dev/null ||
    die "Docker cannot read $(dirname "$img"); allow it under System Settings > Privacy & Security > Files & Folders > Docker"
fi
py "$HERE/mac/preflight.py" "$img" "$markers" "$R/markers.new" "$params" $pad || exit 1
[[ ! -f $P/markers.csv ]] || cmp -s "$R/markers.new" "$P/markers.csv" || rm -f "$R/.quantified"      # corrected names: quantify again
mv "$R/markers.new" "$P/markers.csv"; mv "$R/params.new" "$P/params.yml"
ln -sfn "$img" "$P/registration/$file"
# Nextflow follows the link and shows the image's folder to the containers by itself
cat "$HERE/nextflow.config" "$HERE/mac/mac.config" > "$R/nextflow.extra.config"

# ---- run -------------------------------------------------------------------------
log() { echo "[$(date '+%F %T')] $*" | tee -a "$R/run.log"; }
nf() {  # nf <step to run>
  (cd "$R" && caffeinate -i nextflow run labsyspharm/mcmicro -r "$MCMICRO_REV" --in "$P" --start-at "$1" --stop-at "$1" \
    -c nextflow.extra.config -w "$R/work" -resume -ansi-log false >> nextflow.out 2>&1) || {
    tail -n 25 "$R/nextflow.out"; log "FAILED: $1 (full log: $R/nextflow.out)"; exit 1; }
  mv "$R/nf_trace.txt" "$R/nf_trace.$1.txt" 2>/dev/null || true
}
M=$P/segmentation/mccellpose-$sample; Q=$P/quantification
log "$sample: MCMICRO ${MCMICRO_REV:0:7}, mccellpose $MCCELLPOSE_VER; follow with: $0 status $sample --out $out"
if [[ -f $M/cellRing.ome.tif && -f $M/nucleiRing.ome.tif && -f $R/.segmented ]]; then log "segmentation: already done"
else log "segmentation on the Apple GPU (about 50 min per gigapixel)"; rm -f "$R/.quantified" "$M/cytoRing.ome.tif"; nf segmentation
  [[ -f $M/cellRing.ome.tif && -f $M/nucleiRing.ome.tif ]] || { log "FAILED: no nucleiRing/cellRing masks in $M"; exit 1; }
  touch "$R/.segmented"
fi
if [[ ! -f $M/cytoRing.ome.tif ]]; then log "ring mask"; py "$HERE/mac/make_ring.py" "$M" | tee -a "$R/run.log"; fi
if [[ -f $R/.quantified ]]; then log "quantification: already done"
else log "quantification of nucleus, ring and cell"; nf quantification; touch "$R/.quantified"; fi
uv run -q --no-project --python 3.12 --with pandas==2.3.3 "$HERE/mac/merge_compartments.py" "$Q" "$sample" | tee -a "$R/run.log"
log "DONE: $Q/$sample--mccellpose_compartments.csv"
