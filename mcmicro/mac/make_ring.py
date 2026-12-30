"""Build a ring mask (expanded cell minus nucleus) from mccellpose masks.

Usage: make_ring.py SEGMENTATION_DIR   (reads nucleiRing.ome.tif, cellRing.ome.tif; writes cytoRing.ome.tif)
Works tile by tile, so memory use does not depend on slide size.
"""
import pathlib, sys
import numpy as np, tifffile, zarr

d = pathlib.Path(sys.argv[1])
T = 2048
nuc, cell = (zarr.open(tifffile.imread(d / f, aszarr=True, level=0), mode="r")
             for f in ("nucleiRing.ome.tif", "cellRing.ome.tif"))
assert nuc.shape == cell.shape, (nuc.shape, cell.shape)
H, W = cell.shape
size = {k: np.zeros(1, np.int64) for k in ("nucleus", "ring", "cell")}
mismatch = 0

def add(k, a):
    c = np.bincount(a.ravel())
    if len(c) > len(size[k]):
        size[k] = np.pad(size[k], (0, len(c) - len(size[k])))
    size[k][:len(c)] += c

def tiles():
    global mismatch
    for y in range(0, H, T):
        for x in range(0, W, T):
            n, c = nuc[y:y+T, x:x+T], cell[y:y+T, x:x+T]
            r = np.where(n == 0, c, 0).astype(np.uint32)
            mismatch += int(((n > 0) & (n != c)).sum())
            add("nucleus", n); add("cell", c); add("ring", r)
            yield np.pad(r, ((0, T - r.shape[0]), (0, T - r.shape[1])))

tmp = d / "cytoRing.partial"
tifffile.imwrite(tmp, tiles(), shape=(H, W), dtype=np.uint32, tile=(T, T), compression="zlib",
                 predictor=True, maxworkers=1, bigtiff=True)
tmp.rename(d / "cytoRing.ome.tif")

n = max(map(len, size.values()))
s = {k: np.pad(v, (0, n - len(v)))[1:] for k, v in size.items()}
have = s["cell"] > 0
print(f"cells: {have.sum()}  nuclei: {(s['nucleus'] > 0).sum()}  rings: {(s['ring'] > 0).sum()}")
print(f"cells without any ring pixels: {(have & (s['ring'] == 0)).sum()}")
print(f"nucleus pixels labelled as another cell in the cell mask: {mismatch} ({mismatch / s['nucleus'].sum():.4%})")
print("median area (px): " + "  ".join(f"{k} {np.median(v[v > 0]):.0f}" for k, v in s.items()))
