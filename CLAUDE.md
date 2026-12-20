# multiplex-recipes — pointers for Claude

Public repo (github.com/walaj/multiplex-recipes). Do not put credentials, keys
or patient-identifying data in it.

- **Layout:** one folder per tool, each with a `README.md` (for people) and, where
  useful, a `CLAUDE.md` (for a Claude session). Run reports go in `notes/`, named
  `YYYY-MM-DD_<what>.md`. Update the table in the top `README.md` when a folder is added.
- **Cloud:** Google Cloud project `osteosarc`, zone `us-central1-a`. Results bucket
  `gs://osteosarc-private/mcmicro-spot/<run-id>/`. The billing API is off on the
  project, so prices quoted in notes are estimates.
- **Data:** prostate CyCIF slides are public on Backblaze:
  `https://f005.backblazeb2.com/file/prostate-spatial/neoadjuvant_prostate/mcmicro_p201/<slide>/`
  (`registration/<slide>.ome.tif`, `markers.csv`, `quantification/`, `segmentation/`, `qc/params.yml`).
- **Rules:** ask before starting cloud VMs or anything else that costs money. After
  a run, `mcmicro/mcmicro_spot.sh ls` must show no VMs and no disks.
- **Planned:** `qc/` for CyLinter and other QC tools; more tools under `tools/`.
