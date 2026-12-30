#!/usr/bin/env bash
# mcmicro_spot.sh -- from a link to a registered OME-TIFF to MCMICRO results in a
# bucket, on a Spot VM, with nothing left running or stored afterwards.
#
#   mcmicro_spot.sh run <image> [options]       one command: disk + Spot VM + run + upload + delete everything
#                         <image> is an https:// or gs:// link, or a file on this computer: that is first uploaded
#                         to <out>/<run-id>/input/ (no VM runs meanwhile) and deleted there when the run succeeds
#       --markers M       markers.csv, link or file (default: ../markers.csv next to registration/, else beside the image)
#       --params FILE     MCMICRO params.yml (default: params_registered.yml; LSP slides: params_p201.yml)
#       --out gs://...    results go to <out>/<run-id>/results/ (default: $MCMICRO_SPOT_OUT or gs://wala-lab-private/mcmicro-spot)
#       --machine A[,B..] machine types, smallest first; a run that runs out of memory moves to the next one
#                         (default n2-standard-32,n2-highmem-32 = 128, then 256 GB; a 299 GB slide peaked at 107 GB)
#       --on-demand       no Spot;  --keep-disk  do not delete the data disk on success
#       --id NAME         run id (default: from the file name)
#       --mac             run on this Mac instead, with Cellpose on the Apple GPU (no cloud; see mcmicro_mac.sh for its options)
#       --batch NAME      group label shown by the dashboard (dashboard/serve.py)
#   mcmicro_spot.sh batch <list.txt> [options]  `run` once per line (link or file; blank lines and # comments skipped);
#                                               same options as run (not --id); batch label = file name
#       --max-downloads N   slides downloading from Backblaze at once (default 2, 0 = no limit); the rest wait
#                           on this computer, with no VM, so keep it on until all are launched
#   mcmicro_spot.sh status <run-id|config> [n]  events, log tail, live resources
#   mcmicro_spot.sh ls                          every live mcmicro VM, disk, group and template (what you are paying for)
#   mcmicro_spot.sh teardown <run-id|config> [--disk]   delete group + templates (--disk: also the disk and an uploaded input)
#   mcmicro_spot.sh image                       rebuild the VM image (pinned Nextflow + MCMICRO + containers)
#   mcmicro_spot.sh plan|launch <config>        the two halves of `run`, from a hand-written config (see p201.conf)
#
# What happens after `run`: a data disk sized to the image is created; a Spot VM
# downloads the image and runs MCMICRO from segmentation to quantification;
# after a preemption Google recreates the VM and Nextflow -resume skips finished
# steps (after 3 preemptions without progress it switches to on-demand); out of
# memory, it is recreated as the next --machine type in the same way; results
# are uploaded; the VM and the disk are deleted. On failure the VM is deleted
# and the disk is kept so a relaunch can resume; `ls` shows it.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
cmd=${1:-}; conf=${2:-}; opt=${3:-}
usage() { sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
G="gcloud --quiet"

if [[ $cmd == run || $cmd == batch ]]; then   # --mac: on this computer instead of a VM (mcmicro_mac.sh)
  args=(); mac=0
  for a in "$@"; do if [[ $a == --mac ]]; then mac=1; else args+=("$a"); fi; done
  if (( mac )); then exec "$HERE/mcmicro_mac.sh" "${args[@]}"; fi
fi

# ---- pinned software for `image` (change deliberately, then rebuild) -----------
NXF_VER=${NXF_VER:-25.10.3}
MCMICRO_REV=${MCMICRO_REV:-65d528e9407f6e32f8d7e7cc3252026a381edf1c}
EXTRA_CONTAINERS=${EXTRA_CONTAINERS:-labsyspharm/s3segmenter:1.5.1-large}
IMAGE_FAMILY=${IMAGE_FAMILY:-mcmicro}
ZONE=${ZONE:-us-central1-a}

if [[ $cmd == image ]]; then
  RESULT=${IMAGE_BUILD_BUCKET:-gs://wala-lab-private/mcmicro-spot/image-build}/$(date -u +%Y%m%dT%H%M%SZ).result
  B=mcmicro-image-builder; name=mcmicro-${MCMICRO_REV:0:7}-nf${NXF_VER//./-}-$(date -u +%Y%m%d)
  $G compute instances create "$B" --zone "$ZONE" --machine-type e2-standard-8 \
    --image-family debian-12 --image-project debian-cloud --boot-disk-size 50GB --boot-disk-type pd-balanced \
    --scopes cloud-platform \
    --metadata "nxf-ver=$NXF_VER,mcmicro-rev=$MCMICRO_REV,extra-containers=$EXTRA_CONTAINERS,result-url=$RESULT" \
    --metadata-from-file "startup-script=$HERE/build_image.sh"
  echo "building (about 15 min); waiting for the builder to power off"
  until [[ $($G compute instances describe "$B" --zone "$ZONE" --format='value(status)') == TERMINATED ]]; do sleep 30; done
  out=$(gcloud storage cat "$RESULT" 2>/dev/null || true)   # the serial console is not readable once the VM has stopped
  echo "$out"
  [[ $out == *MCMICRO_IMAGE_BUILD_OK* ]] || { echo "build failed; builder VM $B kept (stopped) for inspection"; exit 1; }
  $G compute instances remove-metadata "$B" --zone "$ZONE" --keys startup-script
  $G compute images create "$name" --source-disk "$B" --source-disk-zone "$ZONE" --family "$IMAGE_FAMILY" \
    --description "MCMICRO $MCMICRO_REV, Nextflow $NXF_VER, containers pre-pulled"
  $G compute instances delete "$B" --zone "$ZONE"
  echo "image $name (family $IMAGE_FAMILY) ready"
  exit 0
fi

if [[ $cmd == ls ]]; then
  echo "== VMs";    $G compute instances list --filter 'name~^mcmicro-' --format 'table(name,zone.basename(),machineType.basename(),status,scheduling.provisioningModel,creationTimestamp)'
  echo "== disks (billed while they exist)"; $G compute disks list --filter 'name~^mcmicro-' --format 'table(name,sizeGb,type.basename(),users.basename(),creationTimestamp)'
  echo "== groups"; $G compute instance-groups managed list --filter 'name~^mcmicro-' --format 'table(name,zone.basename(),targetSize)' 2>/dev/null
  echo "== templates (free)"; $G compute instance-templates list --filter 'name~^mcmicro-' --format 'value(name)' 2>/dev/null
  exit 0
fi

# Backblaze refuses an account that downloads too much at once (7 slides did, 2 were fine), so
# `batch` holds a slide back while B2_MAX others are still downloading from there.
b2_downloads() {  # b2_downloads <out>: live runs still downloading from Backblaze; fails if the cloud cannot be asked
  local groups g n=0 conf since
  groups=$($G compute instance-groups managed list --filter 'name~^mcmicro-' --format 'value(name)' 2>/dev/null) || return 1
  for g in $groups; do
    conf=$(gcloud storage cat "$1/${g#mcmicro-}/bundle/run.conf" 2>/dev/null) || continue     # not under this prefix
    [[ $conf == *IMAGE_URL=*backblazeb2.com/* ]] || continue
    since=$(sed -n 's/^LAUNCHED=//p' <<< "$conf")
    # downloading from launch until FETCH_DONE, or until a boot that finds the image on the disk ("run:...")
    n=$(( n + $( { gcloud storage cat "$1/${g#mcmicro-}/events/*" 2>/dev/null || true; } | sort |
      awk -v t="$since" 'BEGIN{d=1} $1<t{next} $5=="BOOT"{d=($6 !~ /^run:/)} $5=="FETCH_DONE"{d=0} END{print d}') ))
  done
  echo "$n"
}

if [[ $cmd == batch ]]; then
  list=${2:-}; [[ -f $list ]] || usage
  shift 2; label=$(basename "${list%.*}"); label=${label%.remaining}; out=${MCMICRO_SPOT_OUT:-gs://wala-lab-private/mcmicro-spot}; max=2; args=()
  while (( $# )); do
    case $1 in
      --max-downloads) max=${2:-}; [[ $max =~ ^[0-9]+$ ]] || { echo "--max-downloads needs a number (0 = no limit)"; exit 1; }; shift 2; continue ;;
      --batch) label=${2:-} ;;  --out) out=${2:-}; out=${out%/} ;;
    esac
    args+=("$1"); shift
  done
  todo=()
  while IFS= read -r u || [[ -n $u ]]; do
    u=${u%$'\r'}; u=${u#"${u%%[![:space:]]*}"}          # Windows line end, leading spaces
    [[ -z $u || $u == \#* ]] && continue
    case $u in
      http*://*|gs://*) u=${u%%[[:space:]]*} ;;         # anything after a link is a note
      *) u=${u%%[[:space:]]#*}; u=${u%"${u##*[![:space:]]}"} ;;   # a path may contain spaces; " # note" is cut
    esac
    todo+=("$u")
  done < "$list"
  n=${#todo[@]}; bad=0; mkdir -p "$HERE/runs"; rest=$HERE/runs/$label.remaining.txt
  (( n > 0 )) || { echo "nothing to run in $list"; exit 1; }
  trap 'echo; echo "stopped. Slides not launched yet are in $rest (check the first one with: $0 ls); continue with the same options:"; echo "  $0 batch $rest ..."; exit 130' INT TERM
  for ((k = 0; k < n; k++)); do
    u=${todo[k]}; printf '%s\n' "${todo[@]:k}" > "$rest"
    if [[ $u == http*://*backblazeb2.com/* ]] && (( max > 0 )); then
      told=0
      until d=$(b2_downloads "$out") && (( d < max )); do
        (( told )) || echo "[$((k + 1)) of $n] waiting: ${d:-unknown number of} Backblaze downloads running, limit $max. Keep this computer on; it goes on by itself."
        told=1; $(command -v caffeinate >/dev/null && echo caffeinate -i) sleep "${WAIT_S:-60}"
      done
    fi
    echo "== [$((k + 1)) of $n] $u"
    "$0" run "$u" --batch "$label" ${args[@]+"${args[@]}"} < /dev/null || { bad=$((bad + 1)); echo "!! run failed for $u"; }
  done
  rm -f "$rest"
  echo "batch $label: $((n - bad)) of $n launched, $bad failed to launch. Watch: $HERE/dashboard/serve.py   (live resources: $0 ls)"
  exit $(( bad > 0 ))
fi

if [[ $cmd == run ]]; then
  url=${2:-}; [[ -n $url && $url != -* ]] || usage
  shift 2
  is_link() { [[ $1 == http*://* || $1 == gs://* ]]; }
  [[ $url == "~/"* ]] && url=$HOME/${url#"~/"}          # in a list file the shell does not expand ~
  is_link "$url" || [[ -f $url && -s $url ]] || { echo "no such file (or empty): $url"; exit 1; }
  is_link "$url" || url=$(cd "$(dirname "$url")" && pwd)/$(basename "$url")
  r_markers=; r_params=$HERE/params_registered.yml; r_out=${MCMICRO_SPOT_OUT:-gs://wala-lab-private/mcmicro-spot}
  r_machine=n2-standard-32,n2-highmem-32; r_spot=1; r_del=1; r_id=; r_batch=
  while (( $# )); do
    case $1 in
      --markers) r_markers=$2; shift 2 ;;   --params) r_params=$(realpath "$2"); shift 2 ;;
      --out) r_out=${2%/}; shift 2 ;;       --machine) r_machine=$2; shift 2 ;;
      --id) r_id=$2; shift 2 ;;             --on-demand) r_spot=0; shift ;;
      --keep-disk) r_del=0; shift ;;        --batch) r_batch=$2; shift 2 ;;
      *) echo "unknown option $1"; usage ;;
    esac
  done
  file=$(basename "${url%%\?*}"); sample=${file%.ome.tif*}; sample=${sample%.tif*}
  # run id -> GCE resource names: lowercase letters, digits, dashes, short
  [[ -n $r_id ]] || r_id=$(echo "$sample" | tr 'A-Z_.' 'a-z--' | tr -cd 'a-z0-9-' | cut -c1-36 | sed 's/-*$//')
  [[ $r_id =~ ^[a-z0-9][a-z0-9-]{0,39}$ ]] || { echo "bad run id '$r_id' (use --id with lowercase letters, digits, dashes)"; exit 1; }
  if [[ -z $r_markers ]]; then
    case $url in */registration/*) r_markers=${url%/registration/*}/markers.csv ;; *) r_markers=$(dirname "$url")/markers.csv ;; esac
  fi
  [[ -f $r_params ]] || { echo "no params file $r_params"; exit 1; }
  r_up=0; src=$url; src_markers=$r_markers
  if ! is_link "$url"; then
    [[ $sample =~ ^[A-Za-z0-9._-]+$ ]] || { echo "rename the image first: only letters, digits, . _ - in its file name ($file)"; exit 1; }
    [[ ! -f $r_markers && -f $(dirname "$url")/markers.csv ]] && r_markers=$(dirname "$url")/markers.csv
    src_markers=$r_markers; r_up=1
    url=$r_out/$r_id/input/registration/$file
  fi
  if ! is_link "$src_markers"; then
    [[ -s $src_markers ]] || { echo "no markers file $src_markers (give --markers FILE or URL)"; exit 1; }
    r_up=1; r_markers=$r_out/$r_id/input/markers.csv
  fi
  [[ $r_machine =~ ^[a-z0-9-]+(,[a-z0-9-]+)*$ ]] || { echo "bad --machine '$r_machine' (comma-separated machine types, no spaces)"; exit 1; }
  mkdir -p "$HERE/runs"; conf=$HERE/runs/$r_id.conf
  cat > "$conf" <<CONF
# written by: mcmicro_spot.sh run $url  ($(date -u +%FT%TZ))
RUN_ID=$r_id
SAMPLE=$sample
BUCKET=$r_out/$r_id
IMAGE_URL=$url
MARKERS_URL=$r_markers
PARAMS=$r_params
MACHINE=$r_machine
SPOT=$r_spot
DELETE_DISK_ON_SUCCESS=$r_del
BATCH=$r_batch
UPLOADED=$r_up
CONF
  echo "config: $conf"
  put() {  # put <file> <gs://object>
    echo "uploading $1 ($(wc -c < "$1" | awk '{printf "%.1f", $1/1e9}') GB) -> $2"
    $(command -v caffeinate >/dev/null && echo caffeinate -i) gcloud storage cp "$1" "$2"
  }
  put_image() {  # skipped if this very file (path, size, time) was uploaded before and the copy is still there
    local size note=$HERE/runs/$r_id.uploaded id
    size=$(wc -c < "$1" | tr -d ' '); id="$1 $size $(date -u -r "$1" +%FT%TZ) $2"
    if [[ -f $note && $(< "$note") == "$id" && $( { gcloud storage ls -l "$2" 2>/dev/null || true; } | awk 'NR==1{print $1}') == "$size" ]]; then
      echo "already uploaded: $2"; return 0
    fi
    rm -f "$note"; put "$1" "$2" && echo "$id" > "$note"
  }
  if [[ $r_up == 1 ]]; then
    { is_link "$src_markers" || put "$src_markers" "$r_markers"; } && { is_link "$src" || put_image "$src" "$url"; } ||
      { echo "not launched: upload failed for $src (the same command tries again; partial uploads are normally continued)"; exit 1; }
  fi
  "$0" plan "$conf" || { echo "not launched: plan failed for $url"; exit 1; }
  "$0" launch "$conf" || { echo "launch failed for $url; check for leftovers with: $0 ls"; exit 1; }
  echo "results will be in $r_out/$r_id/results/ ; check with: $0 status $r_id ; everything live: $0 ls"
  exit 0
fi

[[ -n $conf && ! -f $conf && -f $HERE/runs/$conf.conf ]] && conf=$HERE/runs/$conf.conf
[[ -n $cmd && -f $conf ]] || usage
# ---- defaults ------------------------------------------------------------------
DISK_TYPE=pd-balanced; HEADROOM_PCT=40; DISK_GB=   # P201 used image + 21%
MACHINE=n2-standard-32,n2-highmem-32; SPOT=1; MAX_SPOT_BOOTS=3
PARAMS=$HERE/params_registered.yml; MARKERS_URL=
UPLOAD="quantification segmentation qc"       # add probability-maps to keep those too
NF_PROFILE=; DELETE_DISK_ON_SUCCESS=0; FETCH_STREAMS=16; BATCH=; UPLOADED=0
source "$conf"
: "${RUN_ID:?}" "${BUCKET:?}" "${SAMPLE:?}" "${IMAGE_URL:?}" "${MARKERS_URL:?}"
BUCKET=${BUCKET%/}
N=mcmicro-$RUN_ID; DISK=${DISK:-$N-data}; GROUP=$N
IFS=, read -ra MACHINES <<< "$MACHINE"
for m in "${MACHINES[@]}"; do [[ $m =~ ^[a-z0-9]+(-[a-z0-9]+)+$ ]] || { echo "bad machine type '$m' in '$MACHINE' (comma-separated, no spaces)"; exit 1; }; done
PROJECT=$(gcloud config get-value project 2>/dev/null)

url_size() {  # bytes, or 0 if the object cannot be read (a 404 page has a content-length too, so check the status)
  case $1 in
    gs://*) { gcloud storage ls -l "$1" || true; } | awk 'NR==1{s=$1} END{printf "%.0f\n", s}' ;;
    http*)  { curl -sIL --retry 5 "$1" || true; } | tr -d '\r' |
              awk '/^HTTP\//{ok=($2==200); s=0} tolower($1)=="content-length:"{s=$2} END{printf "%.0f\n", ok?s:0}' ;;
  esac
}
disk_gb() {  # image + headroom for probability maps, masks and the work dir; gcloud "GB" = GiB
  [[ -n $DISK_GB ]] && { echo "$DISK_GB"; return; }
  local b; b=$(url_size "$IMAGE_URL"); [[ $b -gt 0 ]] || { echo "cannot size $IMAGE_URL" >&2; exit 1; }
  echo $(( (b * (100 + HEADROOM_PCT) / 100 + 1073741823) / 1073741824 + 10 ))
}

case $cmd in
plan)
  b=$(url_size "$IMAGE_URL"); m=$(url_size "$MARKERS_URL")
  [[ ${b:-0} -gt 0 ]] || { echo "cannot read image $IMAGE_URL"; exit 1; }
  [[ ${m:-0} -gt 0 ]] || { echo "cannot read markers $MARKERS_URL (give --markers URL)"; exit 1; }
  awk -v b="$b" -v u="$IMAGE_URL" 'BEGIN{printf "image %.1f GB  %s\n", b/1e9, u}'
  echo "run $RUN_ID: data disk $DISK = $(disk_gb) GB $DISK_TYPE (image +${HEADROOM_PCT}%), zone $ZONE"
  echo "VM ${MACHINE//,/, then if out of memory }, spot=$SPOT (on-demand after $MAX_SPOT_BOOTS stalled spot boots), image family $IMAGE_FAMILY"
  echo "params: $PARAMS; results -> $BUCKET/results/ ($UPLOAD)"
  ;;
launch)
  $G compute images describe-from-family "$IMAGE_FAMILY" >/dev/null 2>&1 || { echo "no image in family $IMAGE_FAMILY; run '$0 image' first"; exit 1; }
  [[ -f $PARAMS ]] || { echo "no params file $PARAMS"; exit 1; }
  gcloud storage cp -q "$HERE/job.sh" "$BUCKET/bundle/job.sh"
  gcloud storage cp -q "$HERE/nextflow.config" "$BUCKET/bundle/nextflow.config"
  gcloud storage cp -q "$PARAMS" "$BUCKET/bundle/params.yml"
  # run description for the dashboard (no secrets in it)
  printf 'RUN_ID=%s\nSAMPLE=%s\nBATCH=%s\nIMAGE_URL=%s\nMACHINE=%s\nSPOT=%s\nPARAMS=%s\nLAUNCHED=%s\nUPLOADED=%s\n' \
    "$RUN_ID" "$SAMPLE" "$BATCH" "$IMAGE_URL" "$MACHINE" "$SPOT" "$(basename "$PARAMS")" "$(date -u +%FT%TZ)" "$UPLOADED" |
    gcloud storage cp -q - "$BUCKET/bundle/run.conf"
  cfg=$(mktemp)
  cat > "$cfg" <<CFG
RUN_ID=$RUN_ID
BUCKET=$BUCKET
DISK=$DISK
SAMPLE=$SAMPLE
IMAGE_URL=$IMAGE_URL
MARKERS_URL=$MARKERS_URL
UPLOAD="$UPLOAD"
NF_PROFILE=$NF_PROFILE
FETCH_STREAMS=$FETCH_STREAMS
MAX_SPOT_BOOTS=$MAX_SPOT_BOOTS
GROUP=$GROUP
MACHINES="${MACHINES[*]}"
DELETE_DISK_ON_SUCCESS=$DELETE_DISK_ON_SUCCESS
UPLOADED=$UPLOADED
CFG
  if ! $G compute disks describe "$DISK" --zone "$ZONE" >/dev/null 2>&1; then
    gb=$(disk_gb); echo "creating disk $DISK: ${gb} GB $DISK_TYPE"
    $G compute disks create "$DISK" --zone "$ZONE" --size "${gb}GB" --type "$DISK_TYPE" --labels "mcmicro-run=$RUN_ID"
  else echo "disk $DISK exists; reusing (fetch and finished pipeline steps are kept)"; fi
  mk_tpl() {  # name machine [spot flag]
    $G compute instance-templates describe "$1" >/dev/null 2>&1 && $G compute instance-templates delete "$1"
    $G compute instance-templates create "$1" --machine-type "$2" "${@:3}" \
      --image-family "$IMAGE_FAMILY" --image-project "$PROJECT" --boot-disk-size 50GB --boot-disk-type pd-balanced \
      --scopes cloud-platform --labels "mcmicro-run=$RUN_ID" \
      --metadata "startup-script-url=$BUCKET/bundle/job.sh" --metadata-from-file "mcmicro-config=$cfg"
  }
  # one template per machine type, Spot (-tpl, -tpl2, ..) and on-demand (-od-tpl, -od-tpl2, ..); job.sh relies on the names
  for i in "${!MACHINES[@]}"; do
    n=$((i + 1)); [[ $n == 1 ]] && n=
    if [[ $SPOT == 1 ]]; then mk_tpl "$N-tpl$n" "${MACHINES[i]}" --provisioning-model=SPOT; fi
    mk_tpl "$N-od-tpl$n" "${MACHINES[i]}"
  done
  if [[ $SPOT == 1 ]]; then TPL=$N-tpl; else TPL=$N-od-tpl; fi
  $G compute instance-groups managed create "$GROUP" --zone "$ZONE" --template "$TPL" --size 1 --base-instance-name "$GROUP"
  echo "launched. follow with: $0 status $conf"
  ;;
status)
  echo "== events"; gcloud storage cat "$BUCKET/events/*" 2>/dev/null | sort | tail -n "${opt:-15}"
  echo "== log tail"; gcloud storage cat "$BUCKET/logs/*" 2>/dev/null | sort | tail -n 8
  echo "== live resources"
  $G compute instances list --filter "labels.mcmicro-run=$RUN_ID" --format 'table(name,machineType.basename(),status,scheduling.provisioningModel,creationTimestamp)'
  $G compute disks list --filter "name=$DISK" --format 'table(name,sizeGb,type.basename(),users.basename())'
  ;;
teardown)
  $G compute instance-groups managed delete "$GROUP" --zone "$ZONE" 2>/dev/null || true
  for t in $($G compute instance-templates list --filter "name~^$N-(od-)?tpl[0-9]*\$" --format 'value(name)'); do $G compute instance-templates delete "$t" 2>/dev/null || true; done
  [[ $opt == --disk && $UPLOADED == 1 ]] && { gcloud storage rm -r -q "$BUCKET/input" 2>/dev/null || true; }
  [[ $opt == --disk ]] && $G compute disks delete "$DISK" --zone "$ZONE"
  echo "remaining:"; $G compute disks list --filter "name=$DISK" --format 'table(name,sizeGb,users.basename())'
  ;;
*) usage ;;
esac
