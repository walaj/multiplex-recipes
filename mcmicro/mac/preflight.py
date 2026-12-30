"""Check an image and its markers before a long run; write the markers.csv the run will use.

Usage: preflight.py IMAGE MARKERS OUT_MARKERS PARAMS [--pad-markers]
Prints one line about the image. Exits 1 with a reason if the run could not succeed.
"""
import csv, logging, re, sys
import ome_types, tifffile

logging.disable(logging.CRITICAL)
image, markers, out, params = sys.argv[1:5]
pad = "--pad-markers" in sys.argv[5:]
params = re.sub(r"(^|\s)#.*", "", open(params).read(), flags=re.M)

with tifffile.TiffFile(image) as t:
    s = t.series[0]
    if s.ndim not in (2, 3):
        sys.exit(f"expected a channel x height x width image, got shape {s.shape}")
    n, (h, w) = (s.shape[0] if s.ndim == 3 else 1), s.shape[-2:]
    try:
        px = ome_types.from_xml(t.ome_metadata).images[0].pixels.physical_size_x_quantity
        px = px.to("micron").m if px is not None else None
    except Exception:
        px = None
if px is None and "--pixel-size" not in params:
    sys.exit("the image has no pixel size: copy params_mac.yml, add --pixel-size <microns> to the mccellpose options, and pass it with --params")
m = re.search(r"^\s*segmentation-channel:\s*(\d+)", params, re.M)
if m and not 1 <= int(m[1]) <= n:
    sys.exit(f"segmentation-channel {m[1]} does not exist: the image has {n} channels")

# Like MCQuant: a table with a marker_name column, or one name per line. Names are kept as they
# are, including trailing spaces, which tell some published columns apart.
rows = [r for r in csv.reader(open(markers, newline="", encoding="utf-8-sig")) if any(c.strip() for c in r)]
if not rows:
    sys.exit(f"{markers} is empty")
if "marker_name" in rows[0]:
    i = rows[0].index("marker_name"); names = [r[i] for r in rows[1:]]
elif all(len(r) == 1 for r in rows):
    names = [r[0] for r in rows]
else:
    sys.exit(f"{markers} has several columns but none is called marker_name")
if len(names) < n and pad:
    print(f"note: {len(names)} marker names for {n} channels; the rest are called channel_{len(names) + 1} to channel_{n}")
    names += [f"channel_{k}" for k in range(len(names) + 1, n + 1)]
if len(names) != n:
    sys.exit(f"{markers} has {len(names)} names but the image has {n} channels" +
             ("; complete it, or use --pad-markers to call the rest channel_N" if len(names) < n else ""))
with open(out, "w", newline="") as f:
    csv.writer(f, lineterminator="\n").writerows([["marker_name"]] + [[x] for x in names])
print(f"image: {n} channels, {w} x {h} px ({w * h / 1e9:.2f} gigapixels), {px or 'pixel size from params'}{' um/px' if px else ''}")
