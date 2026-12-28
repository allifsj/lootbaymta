"""Verifique fachadas HD na raiz do recurso. Requer numpy, shapely 2, lupa e meshoptimizer."""
from pathlib import Path

import numpy as np
import shapely
from lupa.lua51 import LuaRuntime

from optimize_dff import layout, require


def facades():
    lua = LuaRuntime()
    lua.execute(Path("map_data.lua").read_bytes())
    for row in lua.globals().customMapData.values():
        name = row[1]
        require(not row[5], f"Rotação não suportada em {name}")
        planes, faces, _, _ = layout(Path("models", name + ".dff").read_bytes())
        xyz = planes[2].view("<f4").reshape(-1, 3).astype(float)
        xyz += [row[2], row[3], row[4]]
        tri = xyz[faces[:, [1, 0, 3]]]
        normal = np.cross(tri[:, 1] - tri[:, 0], tri[:, 2] - tri[:, 0])
        length = np.linalg.norm(normal, axis=1)
        # Faces quase verticais, maiores que 0,08 m².
        keep = (length > 0.16) & (abs(normal[:, 2]) < 0.1 * length)
        yield tri[keep], normal[keep] / length[keep, None], [
            (name, int(i)) for i in np.flatnonzero(keep)
        ]


def conflicts(tri, normal):
    lo, hi = tri.min(axis=1), tri.max(axis=1)
    boxes = shapely.box(*(lo[:, :2] - 0.025).T, *(hi[:, :2] + 0.025).T)
    tree = shapely.STRtree(boxes)
    for start in range(0, len(tri), 5000):
        a, b = tree.query(boxes[start:start + 5000])
        a += start
        keep = (a < b) & (lo[a, 2] < hi[b, 2]) & (lo[b, 2] < hi[a, 2])
        a, b = a[keep], b[keep]
        # Faces de costas uma para a outra podem formar uma parede dupla.
        parallel = np.einsum("ij,ij->i", normal[a], normal[b]) > 0.999999
        a, b = a[parallel], b[parallel]
        distances = np.einsum("ijk,ik->ij", tri[b] - tri[a, :1], normal[a])
        gap = abs(distances.mean(axis=1))
        close = (abs(distances).max(axis=1) < 0.05) & (gap < 0.004)
        a, b, gap = a[close], b[close], gap[close]
        if not len(a):
            continue
        # Projeção comum no eixo horizontal da parede e no eixo Z.
        tangent = normal[a, 1::-1] * [1, -1]

        def project(indices):
            along = np.einsum("ijk,ik->ij", tri[indices, :, :2], tangent)
            return shapely.polygons(np.stack((along, tri[indices, :, 2]), axis=2))

        area = shapely.area(shapely.intersection(project(a), project(b)))
        for k in np.flatnonzero(area > 0.005):
            yield area[k], a[k], b[k], gap[k]


if __name__ == "__main__":
    triangles, normals, refs = zip(*facades())
    labels = [face for model in refs for face in model]
    hits = sorted(conflicts(np.concatenate(triangles), np.concatenate(normals)), reverse=True)
    print(f"{len(labels)} faces verificadas, {len(hits)} pares com distância média abaixo de 4 mm.")
    for area, a, b, gap in hits[:20]:
        print(f"{labels[a]} / {labels[b]}  {area:.3f} m²  {gap * 1000:.3f} mm")
    raise SystemExit(int(bool(hits)))
