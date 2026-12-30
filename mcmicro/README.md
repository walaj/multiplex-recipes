# mcmicro_spot — from a link to a registered OME-TIFF to MCMICRO results, on a Spot VM

## Quick start

```
cd multiplex-recipes/mcmicro
./mcmicro_spot.sh run https://.../<slide>/registration/<slide>.ome.tif --params params_p201.yml
./mcmicro_spot.sh status <run-id>     # run-id is printed by `run` (the file name, lowercased)
./mcmicro_spot.sh ls                  # everything live = everything you are paying for
```

That one `run` command creates a disk sized to the image, starts a Spot VM
from the pinned image, downloads the slide, runs MCMICRO from segmentation to
quantification, uploads the results to
`gs://wala-lab-private/mcmicro-spot/<run-id>/results/`, and deletes the VM and
the disk. Nothing has to stay running on your side.

- `markers.csv` is taken from `<slide>/markers.csv` (the MCMICRO layout); give
  `--markers URL-or-file` if it lives elsewhere.
- **Images on your computer**: give the path instead of a link, e.g.
  `./mcmicro_spot.sh run ~/slides/A1.ome.tif --params params_p201.yml`. The image and its
  `markers.csv` are uploaded to `<out>/<run-id>/input/`, and the VM starts when the upload
  is complete, so you pay for no VM meanwhile. Keep the computer awake until then (about 7 h
  for 300 GB at 100 Mbps). If the upload is interrupted, run the same command again. The
  uploaded copy is deleted when the run succeeds, or with `teardown <run-id> --disk`.
- `--params params_p201.yml` = the options of the published LSP prostate runs.
  Without `--params`, MCMICRO defaults are used (`params_registered.yml`).
- `--out gs://bucket/prefix` (or `MCMICRO_SPOT_OUT`) changes where results go.
- `--machine`, `--on-demand`, `--keep-disk`, `--id`: see `./mcmicro_spot.sh` with no arguments.
- Several slides: `./mcmicro_spot.sh batch urls.txt --params params_p201.yml`
  (one link or path per line; `#` comments allowed). It calls `run` once per line, so
  each slide gets its own VM and disk, all at the same time (local images are uploaded one
  after the other, and each slide starts when its own upload is done). Every run is labelled
  with the batch name (the file name, or `--batch NAME`).
  Backblaze refuses an account that downloads too much at once, so at most 2 slides download
  from there at a time (`--max-downloads N`, 0 = no limit). The others wait with no VM, and
  `batch` keeps running until the last one is launched: leave the computer on. If you stop it
  (Ctrl-C), the slides not launched yet are in `runs/<batch>.remaining.txt`; run `batch` on that file.
  `gs://` and local images are not limited.
  `prostate.txt` lists the 8 neoadjuvant prostate slides (P201 panel).

## On your own Mac instead: `--mac`

```
./mcmicro_mac.sh setup          # once; needs uv, Nextflow and Docker Desktop. Downloads about 1.2 GB of model weights
./mcmicro_spot.sh run /path/<slide>/registration/<slide>.ome.tif --mac
./mcmicro_mac.sh status <slide>
```

Runs everything on this computer (Apple silicon only) with the same MCMICRO revision as the
VMs, at no cost. Cellpose on the Apple GPU takes the place of UnMICST and S3segmenter, so cell
counts and outlines differ from the published runs: **do not mix the two in one study.**
Plan about 50 minutes per gigapixel for segmentation, then quantification.

- The image must be on this computer or an attached drive. It is only read; results go to
  `~/data/mcmicro_mac/<slide>/` (`--out DIR` or `MCMICRO_MAC_OUT` changes that).
- Three masks, named as in the published runs: `nucleiRing` (nucleus), `cellRing` (nucleus
  expanded by 2 um) and `cytoRing` (cell minus nucleus), with one table each.
  `<slide>--mccellpose_compartments.csv` joins them: `CD45_nucleus`, `CD45_ring`, `CD45_cell`.
  Use `_ring` for cytoplasmic and membrane markers. The ring is not the membrane itself, and it
  picks up some signal from neighbours. A cell enclosed by others may have no ring: its `_ring`
  values are empty, and it is missing from the `cytoRing` table.
- Options (DNA channel, nucleus diameter, ring width): copy `params_mac.yml`, edit it, and pass
  it with `--params`. `params_p201.yml` is for UnMICST and does not apply here.
- `markers.csv` must have one name per channel. `--pad-markers` calls missing ones `channel_N`.
- `batch list.txt --mac` runs slides one after the other. Run one slide at a time: there is one GPU.
- If it stops, repeat the command: finished steps are skipped, but segmentation itself starts over.
- "cannot read" for an image that exists: macOS is asking for permission. Look for the prompt, or see
  System Settings > Privacy & Security > Files & Folders > Removable Volumes.
- The dashboard shows cloud runs only.
- **Check bright structures.** Where saturated or autofluorescent material fills the DNA channel, Cellpose can outline
  the dark holes in it as nuclei. These cells have less DNA signal in the nucleus than in the ring
  (`<DNA>_nucleus < <DNA>_ring`): 0.6% of cells on the slide below, nearly all in a few spots. They are not removed.

Measured on a Mac Studio (M3 Ultra, 256 GB), 1.9-gigapixel CyCIF slide, 36 channels, image on an external drive
(2026-12-30). Segmentation was started by hand with the same Cellpose settings, the rest with `--mac`:

| step | wall | peak memory |
|---|---|---|
| Cellpose, GPU (226,757 cells) | 1 h 29 min | about 2 GB in use when checked |
| ring mask | under 1 min | |
| MCquant 1.6.0 (3 masks), Docker | 29 min | 30 GB |

## Watching a batch: the dashboard

```
./dashboard/serve.py                    # open http://localhost:8765
./dashboard/serve.py --batch urls       # only one batch (or pick it in the page)
```

The page shows one row per run, with where it is in Launched -> Download image -> UnMICST ->
S3segmenter -> MCquant -> Upload -> Done. It also shows download progress, the
running container and RAM in use, elapsed time, boots and preemptions, and failures
with the reason. A table at the bottom lists every live mcmicro VM and disk (what
you are paying for).

Under each run is the bucket folder its **output** goes to, with the number of files and total
size once they are there, and whether the VM and data disk are gone. Nothing is uploaded until
MCquant finishes; before that, output exists only on the run's data disk. Click a row to
see every output file, a download command for each, and the run's events.

**Est. cost** is the running total per run, split into VM (CPU and memory, which are
billed together for as long as the VM exists) and disk (data and boot disk). It is
list price times time, not a bill: it leaves out bucket storage.
Prices are at the top of `serve.py`; a machine type not listed there shows no price.
**Egress up to** is the most the image download can cost, and is not in the total. Google
does not charge for incoming data; Backblaze bills the bucket owner $0.01/GB, but only for
downloads beyond 3x the average stored that month.

`serve.py` uses only the Python standard library and your `gcloud` login. Every
30 s it reads the run folders in the bucket (`bundle/run.conf`, `events/`,
`heartbeat.json`) and the VM and disk lists from Compute Engine. All of these
calls are read-only. It listens on 127.0.0.1 only, so to watch from a laptop
while it runs on a VM, use `gcloud compute ssh <vm> -- -L 8765:localhost:8765`.
`job.sh` writes `heartbeat.json` every 60 s. Runs started before the heartbeat
was added show their stage from events alone.
Status shown: **no VM** = preempted and waiting for the group to recreate it (or
no Spot capacity); **no heartbeat** = the VM is running but has not reported for 5 min.

Needs: `gcloud` logged in to a project you can start VMs in (the lab uses `osteosarc`), and the image family
`mcmicro` (exists; rebuild with `./mcmicro_spot.sh image`, about 15 minutes).

Below the runs, **What to do with the results** has recipes for CyLinter (quality control)
and Minerva Story (a shareable view of the slide), with the commands filled in for the run you pick.

## If something goes wrong

- **Preemption**: nothing to do. The VM group recreates the VM, Nextflow
  `-resume` skips finished steps; the step in progress starts over. After 3
  spot boots with no new finished step the group switches to on-demand.
- **Out of memory**: nothing to do. Runs start on `n2-standard-32` (128 GB). If a step runs
  out of memory, the VM is recreated as `n2-highmem-32` (256 GB, same CPUs) with the same
  disk: the download and finished steps are kept, and the step that failed starts over. The
  dashboard shows the move. It counts as out of memory when the kernel kills a process, under
  1% of memory is free for 3 minutes, or the failed step's log has an allocation error. Out of
  memory on the last type is a failure. `--machine A,B,C` sets the list, smallest first; one
  type means no moving up. For a slide you expect to need over 120 GB (roughly 3.8 gigapixels
  or more with `params_p201.yml`), `--machine n2-highmem-32` avoids paying for a failed try.
- **Failure** (Nextflow error, bad URL, out of memory on the largest type): a `FAILED` event shows
  in `status`, the VM is deleted, **the disk is kept** (it is billed) so a
  relaunch can resume. Fix the cause, then `./mcmicro_spot.sh launch runs/<run-id>.conf`
  (edit `MACHINE` there for other machine types), or give up with
  `./mcmicro_spot.sh teardown <run-id> --disk`.
- Logs: `status` shows the tail; full logs are in `<out>/<run-id>/logs/`, and
  trace / memory samples in `<out>/<run-id>/results/run_info/`.
- Instance templates are left behind after a run. They cost nothing;
  `teardown <run-id>` removes them.

## Files

- `mcmicro_spot.sh` — launcher. `runs/<run-id>.conf` is written by `run`.
- `dashboard/serve.py`, `dashboard/index.html` — the batch dashboard.
- `mcmicro_mac.sh` — runs MCMICRO on a Mac (`--mac`); `params_mac.yml` has its options, `mac/` its helper scripts.
- `job.sh` — runs on the VM as its startup script (fetched from the bucket each boot).
- `build_image.sh` — startup script of the image-builder VM.
- `nextflow.config` — trace/report settings passed to Nextflow with `-c`.
- `params_registered.yml`, `params_p201.yml` — MCMICRO params.
- `p201.conf`, `smoke.conf` — hand-written configs for `plan` / `launch`.

## Things worth knowing

- **Versions are pinned in the image**, set at the top of `mcmicro_spot.sh`
  (`NXF_VER`, `MCMICRO_REV`, `EXTRA_CONTAINERS`). The build runs exemplar-001
  end to end and only makes an image if that passes. MCMICRO revisions older
  than 65d528e (2026-12-11) fail on Nextflow 25.10.
- **Published LSP runs use `labsyspharm/s3segmenter:1.5.1-large`**, whose options
  (`--area-max`, `--expand-size`, ...) and `*Ring` mask names do not exist in
  the default S3segmenter. `params_p201.yml` pins it; it is pre-pulled.
- **Outputs are hard-linked** from the work dir (`--publish_dir_mode link`), so
  they are not stored twice. This needs Nextflow to run as root (it does on the VM).
- **No Nextflow resource profile** is used: one VM, steps run one after
  another, each gets the whole machine. Memory per step is in `nf_trace.txt`
  (`peak_rss`); whole-VM memory every 15 s is in `metrics.tsv`.
- **Input URLs** can be `https://` (public, e.g. Backblaze friendly URLs) or `gs://`.
  Results go to GCS only (the VM has no Backblaze credentials).
- **GPU**: not set up in the image. UnMICST runs on CPU.

## Measured: LSP30858_P201 (2026-12-16)

299 GB registered image, 65 channels, about 61,500 x 55,600 px; on-demand
`n2-highmem-32` (32 vCPU, 256 GB), 600 GB pd-balanced, `params_p201.yml`.
Launch to VM deleted: 5 h 01 min, one boot.

| step | wall | peak RSS | CPU |
|---|---|---|---|
| fetch from Backblaze (aria2c, 16 streams) | 19 min (263 MB/s) | | |
| UnMICST 2.7.7, CPU | 2 h 35 min | 106 GB | ~16 cores |
| S3segmenter 1.5.1-large | 15 min | 47 GB | ~11 cores |
| MCquant 1.6.0 (3 masks) | 1 h 44 min | 55 GB | ~1 core |
| upload (74 GiB) | 6 min | | |

Disk used at the end: 362 GB (input 279 GiB + 21%). Whole-VM peak memory 107 GB.
Result vs the published table: 429,046 cells vs 429,014; 338,036 cells have a
published cell with identical centroid and area, and all but one of those have
identical intensities in all 64 channels.
