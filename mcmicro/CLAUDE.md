# mcmicro — notes for Claude

Read `README.md` first; it is the user-facing how-to and has the measured numbers.

- **Goal set by the user:** from a link to a registered OME-TIFF to results in a
  bucket with as few steps as possible, on Spot, with VM and disk destroyed
  afterwards. Start from registered images (segmentation -> quantification), not raw cycles.
- **One command:** `./mcmicro_spot.sh run <url> [--params params_p201.yml]`. It writes
  `runs/<run-id>.conf` (git-ignored) and calls `plan` + `launch`.
- **Batches + dashboard (2026-12-30):** `mcmicro_spot.sh batch <urls.txt>` = `run` per line
  with `--batch <label>`; `launch` writes `bundle/run.conf` (batch, image, machine, launch
  time). `job.sh` writes `heartbeat.json` every 60 s (`phase` boot/fetch/run/upload/done,
  bytes fetched, finished steps, `docker ps` images, RAM). `dashboard/serve.py` polls the
  GCS JSON API + Compute API with `gcloud auth print-access-token` and serves the page;
  `--dump` prints one snapshot, `--snapshot f.json` serves a saved one. Tested on a fake
  bucket covering every stage plus headless Chrome; first real run (LSP30866, 2026-12-30) seen up to the image download.
  Cost estimate = `cost()` in `serve.py`, list prices at the top of the file; preemption handling tested on made-up events only.
- **VM image:** family `mcmicro` in project `osteosarc`; first image
  `mcmicro-65d528e-nf25-10-3-20261216`. Pins are at the top of `mcmicro_spot.sh`
  (`NXF_VER`, `MCMICRO_REV`, `EXTRA_CONTAINERS`). `./mcmicro_spot.sh image` rebuilds
  and only makes an image if exemplar-001 passes on the builder.
- **Pitfalls already hit:**
  - MCMICRO before commit 65d528e (2026-12-11) fails on Nextflow 25.10
    (`Cannot invoke method optional() on null object`).
  - Published LSP runs need `labsyspharm/s3segmenter:1.5.1-large`; its options and
    `*Ring` mask names do not exist in the default S3segmenter.
  - `-with-trace` silently writes nothing if the trace file exists; `nextflow.config` sets `overwrite`.
  - `--publish_dir_mode link` fails unless Nextflow runs as root (container outputs are root-owned).
  - The serial console of a stopped VM is not readable; the image build reports through a bucket object.
  - `awk` prints large byte counts in scientific notation unless `printf "%.0f"`.
  - A background process with a file open on the data disk makes `umount` fail; `job.sh` kills its sampler first.
- **Tested:** full-size slide on-demand (see `../notes/2026-12-16_p201_run.md`); one-command
  Spot run of exemplar-001 with a forced preemption (recreated, finished, disk deleted).
- **Machine ladder (2026-12-30):** `MACHINE=A,B` in a config, smallest first. One template per type and
  model: `<group>-tpl`, `-tpl2`, .. (Spot) and `-od-tpl`, `-od-tpl2`, .. ; `job.sh` builds the names itself (`template`).
  Out of memory (`out_of_memory`, `memory_guard`) -> event `STEP_UP`, template swap, VM recreated; the type that was
  too small is noted in `.too_small` on the data disk. `job.sh` was run in a local container with stand-ins for
  gcloud and nextflow (11 cases, one with a real kernel kill); no step-up has happened on a real VM yet.
- **Local images (2026-12-30):** `run`/`batch` take paths; `UPLOADED=1` in the config means `$BUCKET/input/` is the
  launcher's copy, so `job.sh` deletes it after `DONE` and `teardown --disk` deletes it too. `runs/<id>.uploaded` notes what
  was uploaded. Tested with tiny files and real uploads, VMs faked; not yet with a real run.
- **Backblaze limit (2026-12-30):** 7 slides at 16 streams each got HTTP 429 for the whole account; 5 runs failed. Now
  `job.sh` retries (`fetch`), and `batch` holds slides back (`b2_downloads`, `--max-downloads`, default 2).
- **Mac runs (2026-12-30):** `run|batch --mac` hands over to `mcmicro_mac.sh`; `MCMICRO_REV` is read from `mcmicro_spot.sh`.
  mccellpose runs natively because `mac/mac.config` gives it a null container (containers cannot use the Apple GPU).
  Segmentation, `mac/make_ring.py`, quantification and `mac/merge_compartments.py` are separate steps; `run/.segmented` and
  `run/.quantified` mark finished ones. Keep `--jobs 1`: `--jobs 2` crashed the GPU driver once (segfault in AGXMetal, two
  threads on one Metal queue). MCMICRO is kept in `~/.cache/mcmicro_mac/<rev>`, since an old copy in `~/.nextflow` lacks the revision.
  Tested end to end on exemplar-001 (1 min 45 s, M3 Ultra), with reruns, corrected markers, a batch and bad inputs;
  then ring mask, quantification and merge on a 1.9-gigapixel slide, and `setup` as a clean install.
  Do not add a Docker mount for the image: Nextflow follows the link in `registration/` and mounts its folder itself
  (a second one fails with "Duplicate mount point", but only when image and results share no parent folder).
- **Not tested in the cloud:** the switch to on-demand after 3 stalled spot boots;
  skipping a finished step after a preemption (works locally); a GPU.
- **Known gaps:** no maximum-hours cutoff for a hung run; results go to GCS only
  (no Backblaze credentials on the VM); a failed run keeps its disk until `teardown --disk`.
- **Local test without the cloud:** `nextflow run labsyspharm/mcmicro/exemplar.nf --name exemplar-001 --path <dir>`
  downloads a 318 MB example that runs in about 5 minutes on 16 cores / 15 GB.
