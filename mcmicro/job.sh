#!/bin/bash
# mcmicro_spot job script. Runs as the startup script of the VM that
# mcmicro_spot.sh creates (fetched from the bucket at boot, so it can be fixed
# without recreating anything). The VM is a managed instance group of size 1:
# when a Spot VM is preempted the group recreates it, this script runs again
# and Nextflow `-resume` skips every pipeline step that already finished.
# When a step runs out of memory, the VM is recreated as the next machine type
# in MACHINES in the same way.
# All state is on the data disk; small marker files are mirrored to the bucket.
#
#   attach + (first time) format the data disk
#   fetch   registered image, markers.csv, params.yml        (resumable)
#   run     nextflow run labsyspharm/mcmicro ... -resume     (pinned revision from the VM image)
#   upload  results, trace, memory samples -> BUCKET/results/
#   delete  the VM group (and, if asked, the disk)
#
# Config is the instance metadata attribute `mcmicro-config` (shell KEY=VALUE).
set -uo pipefail
exec >> /var/log/mcmicro_job.log 2>&1

MD=http://metadata.google.internal/computeMetadata/v1
md() { curl -sf -H Metadata-Flavor:Google "$MD/$1"; }
log() { echo "[$(date -u +%FT%TZ)] $*"; }

md instance/attributes/mcmicro-config > /run/mcmicro-config.env || { log "FATAL: no mcmicro-config metadata"; exit 1; }
set -a; source /run/mcmicro-config.env; source /opt/mcmicro_env; set +a
ME=$(md instance/name)
ZONE=$(md instance/zone | sed 's#.*/##')
MACHINE=$(md instance/machine-type | sed 's#.*/##')
MIG=$(md instance/attributes/created-by | sed 's#.*/##')
[[ $(md instance/scheduling/preemptible) == TRUE ]] && MODEL=SPOT || MODEL=ONDEMAND
MNT=/mnt/data
S=$MNT/$SAMPLE                # the MCMICRO project directory for this sample
G="gcloud --quiet"
echo -900 > /proc/$$/oom_score_adj   # when memory runs out, kill the pipeline step, not this script (children inherit it; containers do not)
log "=== $ME ($MACHINE, $MODEL, $ZONE) run=$RUN_ID sample=$SAMPLE group=$MIG boot; mcmicro $MCMICRO_REV, nextflow $NXF_VER ==="

# ---- log mirror + event markers in the bucket --------------------------------
push_log() { gcloud storage cp -q /var/log/mcmicro_job.log "$BUCKET/logs/$ME.log" >/dev/null 2>&1; }
steps_done() { find "$S/work" -mindepth 3 -maxdepth 3 -name .exitcode -exec grep -lx 0 {} + 2>/dev/null | wc -l; }
# Heartbeat for the dashboard: BUCKET/heartbeat.json every 60 s (phase, bytes fetched,
# finished steps, running containers, memory). The phase is set with `phase`.
PHASE_FILE=/run/mcmicro-phase
phase() { echo "$*" > "$PHASE_FILE"; }   # phase <name> [bytes wanted]
phase boot
heartbeat() {
  local ph want have=0 steps=0 ctr= mem dsk
  read -r ph want < "$PHASE_FILE"; want=${want:-0}
  [[ -d $S/registration ]] && have=$(du -sB1 "$S/registration" 2>/dev/null | cut -f1)
  [[ -d $S/work ]] && steps=$(steps_done)
  ctr=$(docker ps --format '{{.Image}}' 2>/dev/null | paste -sd' ')
  mem=$(free -m | awk '/^Mem:/{printf "%.1f", $3/1024}')
  dsk=$(df -B1 --output=used "$MNT" 2>/dev/null | tail -1 | tr -d ' ')
  printf '{"time":"%s","vm":"%s","machine":"%s","model":"%s","phase":"%s","want":%s,"have":%s,"steps_done":%s,"containers":"%s","mem_used_gb":%s,"disk_used":%s}\n' \
    "$(date -u +%FT%TZ)" "$ME" "$MACHINE" "$MODEL" "$ph" "$want" "${have:-0}" "$steps" "$ctr" "${mem:-0}" "${dsk:-0}" |
    gcloud storage cp -q - "$BUCKET/heartbeat.json" >/dev/null 2>&1
}
( i=0; while sleep 60; do heartbeat; (( ++i % 2 )) || push_log; done ) &
event() {  # event <name> [text]
  log "EVENT $1 ${2:-}"
  echo "$(date -u +%FT%TZ) $ME $MACHINE $MODEL $1 ${2:-}" | gcloud storage cp -q - "$BUCKET/events/$(date -u +%Y%m%dT%H%M%SZ).$1" >/dev/null 2>&1
}
shutting_down() {
  [[ $(md instance/preempted) == TRUE ]] && return 0
  case "$(systemctl is-system-running 2>/dev/null)" in stopping) return 0;; esac
  return 1
}
delete_group() {  # stop billing: delete the instance group this VM belongs to (deletes this VM)
  push_log
  if [[ -n "$MIG" ]]; then
    $G compute instance-groups managed delete "$MIG" --zone "$ZONE" || $G compute instances delete "$ME" --zone "$ZONE"
  else
    $G compute instances delete "$ME" --zone "$ZONE"
  fi
}
push_diag() {  # whatever exists of trace / memory samples / nextflow log, for a post-mortem
  [[ -d $S ]] || return 0
  local f; for f in "$S"/nf_trace*.txt "$S"/metrics.tsv "$S"/.nextflow.log "$S"/boots.log; do
    [[ -f $f ]] && gcloud storage cp -q "$f" "$BUCKET/results/run_info/" >/dev/null 2>&1
  done
}
fatal() {  # unrecoverable: record it, keep the disk, stop the VM group
  log "FATAL: $*"
  if shutting_down; then log "(VM is being shut down / preempted; not a failure)"; push_log; exit 0; fi
  event FAILED "$*"
  push_diag
  kill "${SAMPLER:-}" 2>/dev/null
  sync; cd /; umount "$MNT" 2>/dev/null
  delete_group
  exit 1
}
# ---- replace this VM by one from another template; the data disk carries over ----
template() {  # template <index in MACHINES> <SPOT|ONDEMAND>   (same names as in mcmicro_spot.sh)
  local n=$(( $1 + 1 )); (( n == 1 )) && n=
  [[ $2 == SPOT ]] && echo "$GROUP-tpl$n" || echo "$GROUP-od-tpl$n"
}
move_to() {  # move_to <template>; only returns if it failed
  sync; cd /; umount "$MNT"
  $G compute instance-groups managed set-instance-template "$MIG" --zone "$ZONE" --template "$1" &&
    $G compute instance-groups managed recreate-instances "$MIG" --zone "$ZONE" --instances "$ME" &&
    { push_log; exit 0; }
  mount -o noatime "$DEV" "$MNT"
  return 1
}
read -ra LADDER <<< "${MACHINES:-$MACHINE}"
TIER=0; for i in "${!LADDER[@]}"; do [[ ${LADDER[i]} == "$MACHINE" ]] && TIER=$i; done

# Preemption gives ~30 s: record it and flush.
trap 'log "SIGTERM (preempted=$(md instance/preempted))"; sync; push_log; exit 0' TERM

# ---- data disk: attach to this VM (when free), format once, mount --------------
DEV=/dev/disk/by-id/google-mcmicro-data
attach_disk() {
  local i users
  for i in $(seq 1 240); do
    [[ -b $DEV ]] && break
    users=$($G compute disks describe "$DISK" --zone "$ZONE" --format='value(users)' 2>/dev/null)
    if [[ -z "$users" ]]; then
      $G compute instances attach-disk "$ME" --zone "$ZONE" --disk "$DISK" --device-name mcmicro-data 2>&1 | tail -1
    elif [[ "$users" == */"$ME" ]]; then :
    else log "disk $DISK still attached to ${users##*/}; waiting"
    fi
    sleep 5
  done
  [[ -b $DEV ]] || return 1
  if ! blkid "$DEV" >/dev/null 2>&1; then
    log "formatting $DISK"
    mkfs.ext4 -q -m 0 -E lazy_itable_init=1,lazy_journal_init=1,nodiscard -L mcmicro-data "$DEV" || return 1
  fi
  mkdir -p "$MNT"
  mountpoint -q "$MNT" || mount -o noatime "$DEV" "$MNT" || { e2fsck -fy "$DEV"; mount -o noatime "$DEV" "$MNT"; }
}
attach_disk || fatal "cannot attach/mount data disk $DISK"
mkdir -p "$S/registration"
log "mounted: $(df -h --output=size,used,avail "$MNT" | tail -1)"

# ---- repeated preemption at the same point -> switch the group to on-demand ----
# "Same point" = same machine type and number of finished pipeline steps (or, while
# fetching, the same number of GB on disk) as the previous MAX_SPOT_BOOTS spot boots.
if [[ -f $S/.fetch_done ]]; then SIG="run:$(steps_done)@$MACHINE"; else SIG="fetch:$(du -s -BG "$S/registration" | cut -f1)@$MACHINE"; fi
if [[ $MODEL == SPOT && -n "$MIG" ]]; then
  same=$(tail -n "$MAX_SPOT_BOOTS" "$S/boots.log" 2>/dev/null | awk -v s="$SIG" '$3=="SPOT" && $4==s' | wc -l)
  if (( same >= MAX_SPOT_BOOTS )); then
    event SWITCH_ONDEMAND "$same spot boots without progress at $SIG"
    echo "$(date -u +%FT%TZ) $ME $MODEL $SIG switch" >> "$S/boots.log"
    move_to "$(template "$TIER" ONDEMAND)" || log "could not switch to on-demand; continuing on Spot"
  fi
fi
# A relaunch starts on the first machine type again: skip those already found too small.
TOO_SMALL=-1; for i in "${!LADDER[@]}"; do grep -qx "${LADDER[i]}" "$S/.too_small" 2>/dev/null && TOO_SMALL=$i; done
if (( TIER <= TOO_SMALL && TOO_SMALL + 1 < ${#LADDER[@]} )) && [[ -n "$MIG" ]]; then
  event STEP_UP "${LADDER[TOO_SMALL+1]} ($MACHINE ran out of memory in an earlier launch)"
  move_to "$(template $((TOO_SMALL + 1)) "$MODEL")" || fatal "cannot move to ${LADDER[TOO_SMALL+1]}"
fi
echo "$(date -u +%FT%TZ) $ME $MODEL $SIG" >> "$S/boots.log"
event BOOT "$SIG boot $(wc -l < "$S/boots.log")"

# ---- fetch: copy one object onto the disk unless a same-size copy is there -----
remote_size() {
  case "$1" in
    gs://*) gcloud storage ls -l "$1" 2>/dev/null | awk 'NR==1{print $1}' ;;
    http*)  curl -sIL --retry 5 "$1" | tr -d '\r' |   # an error page has a content-length too, so check the status
              awk '/^HTTP\//{ok=($2==200); s=0} tolower($1)=="content-length:"{s=$2} END{printf "%.0f\n", ok?s:0}' ;;
  esac
}
fetch() {  # fetch_one, but keep trying while the server is busy (Backblaze answers 429 when an account downloads too much at once)
  local url=$1 dest=$2 tries=0 have last=0 code wait
  until fetch_one "$url" "$dest"; do
    shutting_down && return 1
    code=$(curl -s -o /dev/null -w '%{http_code}' -r 0-0 "$url")
    [[ $url == gs://* || $code =~ ^(400|401|403|404|410)$ ]] && { log "not retrying: HTTP $code"; return 1; }
    have=$(du -sB1 "$dest.part" 2>/dev/null | cut -f1); have=${have:-0}
    (( have > last + 1000000000 )) && tries=0; last=$have      # it got further: start counting again
    (( ++tries > 10 )) && return 1                             # about an hour without progress
    wait=$(( 30 * 2 ** (tries - 1) )); (( wait > 600 )) && wait=600
    wait=$(( wait + RANDOM % 30 )); event FETCH_WAIT "server answered HTTP $code; trying again in $wait s"
    sleep $(( wait / ${FETCH_WAIT_DIV:-1} ))
  done
}
fetch_one() {  # fetch_one <url> <dest>
  local url=$1 dest=$2 want have t0 rc
  want=$(remote_size "$url"); [[ -n "$want" && "$want" != 0 ]] || return 2
  have=$(stat -c %s "$dest" 2>/dev/null || echo -1)
  [[ "$have" == "$want" ]] && { log "have $(basename "$dest") ($want bytes)"; return 0; }
  t0=$(date +%s); [[ $dest == */registration/* ]] && phase fetch "$want"
  case "$url" in
    gs://*) gcloud storage cp -q "$url" "$dest.part"; rc=$? ;;
    http*)  # parallel ranged download; -c continues a partial file after a preemption
            aria2c -q -c -x "${FETCH_STREAMS:-16}" -s "${FETCH_STREAMS:-16}" -k 64M --file-allocation=none \
                   --max-tries=0 --retry-wait=5 --summary-interval=0 --console-log-level=warn \
                   -d "$(dirname "$dest")" -o "$(basename "$dest").part" "$url"; rc=$? ;;
  esac
  [[ $rc == 0 && $(stat -c %s "$dest.part") == "$want" ]] || { log "fetch failed (rc=$rc): $url"; return 1; }
  rm -f "$dest.part.aria2"; mv "$dest.part" "$dest"
  local dt=$(( $(date +%s) - t0 + 1 ))
  log "fetched $(basename "$dest") $want bytes in ${dt}s ($(( want / dt / 1000000 )) MB/s)"
  echo -e "$(basename "$dest")\t$want\t$dt" >> "$S/fetch_times.tsv"
}
if [[ ! -f $S/.fetch_done ]]; then
  fetch "$IMAGE_URL" "$S/registration/$(basename "$IMAGE_URL")" || fatal "cannot fetch $IMAGE_URL"
  fetch "$MARKERS_URL" "$S/markers.csv" || fatal "cannot fetch markers $MARKERS_URL"
  gcloud storage cp -q "$BUCKET/bundle/params.yml" "$S/params.yml" || fatal "cannot fetch params.yml"
  touch "$S/.fetch_done"; event FETCH_DONE "$(du -sh "$S/registration" | cut -f1)"
fi
gcloud storage cp -q "$BUCKET/bundle/nextflow.config" "$S/spot.config" || fatal "cannot fetch nextflow.config"

# ---- out of memory? ------------------------------------------------------------
# Three signs: the kernel killed a process; almost no memory was left for 3 minutes (the
# VM then crawls instead of failing); or the failed step's own log reports an allocation error.
OOM_FLAG=/run/mcmicro-oom; rm -f "$OOM_FLAG"
oom_kills() { awk '$1=="oom_kill"{n=$2} END{print n+0}' "${VMSTAT:-/proc/vmstat}"; }
mem_free_pct() { awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END{printf "%d\n", 100*a/t}' "${MEMINFO:-/proc/meminfo}"; }
memory_guard() {  # beside nextflow: stop the containers when memory has run out, in case the step hangs
  local low=0
  while sleep "${GUARD_S:-10}"; do
    if (( $(oom_kills) > OOM_BASE )); then
      echo "the kernel killed a process" > "$OOM_FLAG"; sleep $(( ${GUARD_S:-10} * 6 ))   # normally the step fails by itself
    elif (( $(mem_free_pct) < 1 )); then
      (( ++low >= 18 )) || continue
      echo "under 1% of memory free for 3 minutes" > "$OOM_FLAG"
    else low=0; continue
    fi
    docker ps -q | xargs -r docker kill; return
  done
}
out_of_memory() {  # after a failed run: prints the reason, or returns 1
  local f d
  (( $(oom_kills) > OOM_BASE )) && { echo "the kernel killed a process"; return 0; }
  [[ -s $OOM_FLAG ]] && { cat "$OOM_FLAG"; return 0; }
  while read -r f; do
    d=$(dirname "$f"); [[ $(cat "$d/.exitcode" 2>/dev/null) == 0 ]] && continue
    grep -qE 'MemoryError|Unable to allocate|std::bad_alloc|Cannot allocate memory|OutOfMemoryError|OOM when allocating' "$f" &&
      { echo "the step could not allocate memory"; return 0; }
  done < <(find "$S/work" -mindepth 3 -maxdepth 3 -name .command.log -newer "$S/.run_started" 2>/dev/null)
  return 1
}

# ---- run -----------------------------------------------------------------------
# Memory samples every 15 s: time, used GB, available GB, images of the running containers.
( while sleep 15; do
    echo -e "$(date -u +%FT%TZ)\t$(free -m | awk '/^Mem:/{printf "%.1f\t%.1f", $3/1024, $7/1024}')\t$(docker ps --format '{{.Image}}' | paste -sd,)"
  done >> "$S/metrics.tsv" ) &
SAMPLER=$!
cd "$S" || fatal "no sample dir"
if [[ ! -f $S/.run_done ]]; then
  n=$(ls nf_trace.*.txt 2>/dev/null | wc -l); [[ -f nf_trace.txt ]] && mv nf_trace.txt "nf_trace.$n.txt"
  phase run; touch "$S/.run_started"; OOM_BASE=$(oom_kills)
  memory_guard & GUARD=$!
  log "starting nextflow (finished steps so far: $(steps_done))"
  nextflow run labsyspharm/mcmicro -r "$MCMICRO_REV" --in "$S" --publish_dir_mode link \
    -c "$S/spot.config" -w "$S/work" -resume -ansi-log false ${NF_PROFILE:+-profile "standard,$NF_PROFILE"} \
    >> "$S/nextflow.out" 2>&1
  rc=$?; kill "$GUARD" 2>/dev/null
  tail -n 25 "$S/nextflow.out"
  if [[ $rc != 0 ]] && ! shutting_down && why=$(out_of_memory); then
    push_diag; next=${LADDER[TIER+1]:-}
    [[ -n "$next" && -n "$MIG" ]] || fatal "out of memory on $MACHINE ($why), and no larger machine type to move to (relaunch with a larger MACHINE)"
    echo "$MACHINE" >> "$S/.too_small"
    event STEP_UP "$next ($MACHINE ran out of memory: $why)"
    kill "$SAMPLER" 2>/dev/null; sleep 1   # it holds metrics.tsv open, which keeps the disk busy
    move_to "$(template $((TIER + 1)) "$MODEL")" || fatal "out of memory on $MACHINE, and could not move to $next"
  fi
  [[ $rc == 0 ]] || fatal "nextflow exited $rc (see logs/ and results/run_info/; relaunch resumes after the last finished step)"
  ls "$S"/quantification/*.csv >/dev/null 2>&1 || fatal "nextflow succeeded but wrote no quantification table"
  touch "$S/.run_done"; event RUN_DONE "$(steps_done) steps"
fi

# ---- upload --------------------------------------------------------------------
phase upload; heartbeat
for d in $UPLOAD; do
  [[ -d $S/$d ]] || { log "no $d/ to upload"; continue; }
  gcloud storage rsync -r -q "$S/$d" "$BUCKET/results/$d" || fatal "upload of $d failed"
done
{
  echo "run_id=$RUN_ID sample=$SAMPLE machine=$MACHINE mcmicro=$MCMICRO_REV nextflow=$NXF_VER"
  echo "boots: $(wc -l < boots.log)  (spot: $(grep -c ' SPOT ' boots.log), on-demand: $(grep -c ' ONDEMAND ' boots.log))"
  echo "first boot: $(head -1 boots.log | cut -d' ' -f1)   finished: $(date -u +%FT%TZ)"
  echo "peak memory used (GB, whole VM): $(awk -F'\t' '$2>m{m=$2} END{print m+0}' metrics.tsv)"
  echo "disk: $(df -h --output=size,used "$MNT" | tail -1)"
  echo "--- fetch (file, bytes, seconds)"; cat fetch_times.tsv 2>/dev/null
  echo "--- steps (last nextflow invocation; CACHED = finished on an earlier boot)"; cat nf_trace.txt 2>/dev/null
} > summary.txt
gcloud storage cp -q summary.txt nf_trace*.txt nf_report.html metrics.tsv boots.log nextflow.out .nextflow.log params.yml markers.csv "$BUCKET/results/run_info/" ||
  fatal "upload of run info failed"
phase done; heartbeat
event DONE "$(ls quantification/*.csv | wc -l) quantification table(s)"

# ---- teardown ------------------------------------------------------------------
if [[ ${UPLOADED:-0} == 1 ]]; then   # the launcher's copy of a local image; the original is on the user's computer
  gcloud storage rm -r -q "$BUCKET/input" && event INPUT_DELETED
fi
kill "$SAMPLER" 2>/dev/null; sleep 1   # it holds metrics.tsv open, which keeps the disk busy
sync; cd /; umount "$MNT"
if [[ ${DELETE_DISK_ON_SUCCESS:-0} == 1 ]]; then
  $G compute instances detach-disk "$ME" --zone "$ZONE" --disk "$DISK" && $G compute disks delete "$DISK" --zone "$ZONE" && event DISK_DELETED
fi
delete_group
