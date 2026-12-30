"""Join per-compartment MCQuant tables into one row per cell, matched by CellID.

Usage: merge_compartments.py QUANT_DIR SAMPLE
Marker columns get a _nucleus, _ring or _cell suffix; cells with no room for a ring have empty _ring values. Position and shape come from the cell mask.
"""
import pathlib, sys
import pandas as pd

FILES = {"nucleus": "nucleiRing", "ring": "cytoRing", "cell": "cellRing"}
d, sample = pathlib.Path(sys.argv[1]), sys.argv[2]
SHAPE = ["X_centroid", "Y_centroid", "Area", "MajorAxisLength", "MinorAxisLength",
         "Eccentricity", "Solidity", "Extent", "Orientation"]
t = {k: pd.read_csv(d / f"{sample}--mccellpose_{FILES[k]}.csv").set_index("CellID") for k in FILES}
for k, v in t.items():
    assert v.index.is_unique, k
markers = [c for c in t["cell"].columns if c not in SHAPE]
out = t["cell"][SHAPE].join(t["nucleus"]["Area"].rename("Area_nucleus")).join(t["ring"]["Area"].rename("Area_ring"))
out = out.join([t[k][markers].add_suffix(f"_{k}") for k in ("nucleus", "ring", "cell")])
out.to_csv(d / f"{sample}--mccellpose_compartments.csv")
print(f"{len(out)} cells x {len(markers)} markers x 3 compartments; missing nucleus: {out.Area_nucleus.isna().sum()}, missing ring: {out.Area_ring.isna().sum()}")
# The cell mean must equal the area-weighted mean of its two parts
f = out.dropna(); m = markers[0]
e = ((f[m+"_nucleus"]*f.Area_nucleus + f[m+"_ring"]*f.Area_ring)/(f.Area_nucleus+f.Area_ring) - f[m+"_cell"]).abs() / f[m+"_cell"].clip(lower=1)
print(f"consistency check on {m}: median error {e.median():.2e}, cells off by >1%: {(e > .01).mean():.3%}")
