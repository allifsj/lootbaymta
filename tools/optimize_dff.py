"""Otimize DFFs opacos do Loot Bay em um diretório separado. Requer numpy e meshoptimizer."""
import argparse
import json
import re
from pathlib import Path
from struct import unpack_from

import meshoptimizer
import numpy as np


def require(test, reason):
    if not test:
        raise ValueError(reason)


def chunks(data, start, end):
    while start < end:
        kind, size, _ = unpack_from("<III", data, start)
        start += 12
        require(start + size <= end, "Chunk RenderWare truncado")
        yield kind, start, start + size
        start += size
    require(start == end, "Fim de chunk inválido")


def layout(data):
    """Somente DFF com uma geometria, uma UV, prelight, Bin Mesh e sem normais ou skin."""
    outer, = chunks(data, 0, len(data))
    _, _, geolist, _, _ = chunks(data, *outer[1:])
    _, geo = chunks(data, *geolist[1:])
    st, mats, ext = chunks(data, *geo[1:])
    mesh, = chunks(data, *ext[1:])
    require([i[0] for i in (outer, geolist, geo, st, mats, ext, mesh)] ==
            [16, 26, 15, 1, 8, 3, 0x50E], "Estrutura DFF incompatível")
    flags, nf, nv, morphs = unpack_from("<IIII", data, st[1])
    require(flags == 0x1004E and morphs == 1 and 0 < nv <= 65535, "Geometria incompatível")
    colors = st[1] + 16
    uv = colors + nv * 4
    triangles = uv + nv * 8
    xyz = triangles + nf * 8 + 24
    require(xyz + nv * 12 == st[2] and unpack_from("<II", data, xyz - 8) == (1, 0),
            "Dados de vértices incompatíveis")
    faces = np.frombuffer(data, "<u2", nf * 4, triangles).reshape(-1, 4)
    planes = tuple(np.frombuffer(data, f"V{width}", nv, offset)
                   for offset, width in ((colors, 4), (uv, 8), (xyz, 12)))
    mesh_type, count, nindices = unpack_from("<III", data, mesh[1])
    _, *materials = chunks(data, *mats[1:])
    require(mesh_type == 0 and len(materials) == count and nindices == nf * 3,
            "Bin Mesh incompatível")
    draws = []
    p = mesh[1] + 12
    for _ in range(count):
        n, material = unpack_from("<II", data, p)
        p += 8
        ix = np.frombuffer(data, "<u4", n, p)
        p += n * 4
        require(n > 0 and n % 3 == 0 and ix.max() < nv and material < count, "Índice inválido")
        ref = faces[faces[:, 2] == material][:, [1, 0, 3]]
        require(np.array_equal(ix.reshape(-1, 3), ref), "Bin Mesh diverge das faces")
        draws.append((material, ix))
    require(p == mesh[2] and sorted(m for m, _ in draws) == list(range(count))
            and sum(len(ix) for _, ix in draws) == nindices, "Materiais incompletos")
    return planes, faces, draws, materials


def is_opaque(data, planes, materials, opaque_textures):
    if not np.all(planes[0].view(np.uint8)[3::4] == 255):
        return False
    for kind, start, end in materials:
        require(kind == 7, "Material incompatível")
        header, *other = chunks(data, start, end)
        if data[header[1] + 7] != 255:
            return False
        if unpack_from("<I", data, header[1] + 12)[0]:
            tex = other[0]
            require(tex[0] == 6, "Textura inválida")
            _, name, *_ = chunks(data, *tex[1:])
            if data[name[1]:name[2]].rstrip(b"\0") not in opaque_textures:
                return False
    return True


def misses(indices, nv, capacity):
    # Simulação FIFO por material, sem reaproveitamento entre chamadas de desenho.
    stamp = [0] * nv
    time = capacity + 1
    for i in indices:
        if time - stamp[i] > capacity:
            stamp[i] = time
            time += 1
    return time - capacity - 1


def reorder(ix, nv):
    original = ix.tolist()
    before = misses(original, nv, 16)
    best, score = ix, before
    limits = {}
    for func, kwargs in (
        (meshoptimizer.optimize_vertex_cache, {}),
        (meshoptimizer.optimize_vertex_cache_fifo, {"cache_size": 16}),
        (meshoptimizer.optimize_vertex_cache_fifo, {"cache_size": 12}),
        (meshoptimizer.optimize_vertex_cache_strip, {}),
    ):
        candidate = np.empty_like(ix)
        func(candidate, ix, vertex_count=nv, **kwargs)
        values = candidate.tolist()
        cost = misses(values, nv, 16)
        if cost >= score:
            continue
        if not limits:
            limits = {k: misses(original, nv, k) for k in (8, 12, 24, 32)}
        if all(misses(values, nv, k) <= limit for k, limit in limits.items()):
            best, score = candidate, cost
    return best, before, score


def optimize(data, textures):
    planes, faces, draws, materials = layout(data)
    nv = len(planes[0])
    if not is_opaque(data, planes, materials, textures):
        return None
    orders = [reorder(ix, nv) for _, ix in draws]
    before = sum(a for _, a, _ in orders)
    after = sum(b for _, _, b in orders)
    # Evita alterar binários quase equivalentes.
    if before - after < max(16, before * 0.01):
        return None

    remap = np.empty(nv, dtype=np.uint32)
    used = meshoptimizer.optimize_vertex_fetch_remap(
        remap, np.concatenate([order for order, _, _ in orders]), vertex_count=nv)
    require(used == nv and np.array_equal(np.sort(remap), np.arange(nv)), "Remapeamento inválido")

    out = bytearray(data)
    new_planes, new_faces, new_draws, _ = layout(out)
    for src, dst in zip(planes, new_planes):
        dst[remap] = src
    for (mat, dest), (order, _, _) in zip(new_draws, orders):
        dest[:] = remap[order]
        rows = np.flatnonzero(faces[:, 2] == mat)
        new_faces[rows[:, None], [1, 0, 3]] = dest.reshape(-1, 3)

    # Releitura e checagem byte a byte dos atributos, da orientação e da multiplicidade
    # de cada triângulo em cada material, nas duas representações do RenderWare.
    result = bytes(out)
    actual, check, groups, _ = layout(result)
    for src, dst in zip(planes, actual):
        require(np.array_equal(src, dst[remap]), "Cor, UV ou posição alterada")
    require(np.array_equal(faces[:, 2], check[:, 2]), "Ordem de materiais alterada")
    for (mat, ix), (new_mat, new_ix) in zip(draws, groups):
        require(mat == new_mat and np.array_equal(np.sort(remap[ix].view("V12")),
                                                  np.sort(new_ix.view("V12"))), "Triângulos alterados")
    return result, {"triangles": len(faces), "vertices": nv, "before": before, "after": after}


def main(root, stage):
    stage.mkdir(parents=True, exist_ok=False)
    models = stage / "models"
    models.mkdir()
    textures = set()
    for path in (root / "textures").glob("*.tx"):
        with path.open("rb") as stream:
            h = stream.read(112)
        if h[100:104] == b"DXT1" and h[111] == 8:
            textures.add(h[32:64].rstrip(b"\0"))
    source = (root / "map_data.lua").read_text(encoding="utf-8")
    opaque = set(re.findall(r'\["(obj_\d+)"\]=\{false,', source))
    report = {}
    for path in sorted((root / "models").glob("*.dff")):
        if not path.stem.startswith("hlod_") and path.stem not in opaque:
            continue
        item = optimize(path.read_bytes(), textures)
        if item:
            data, report[path.name] = item
            (models / path.name).write_bytes(data)
    (stage / "cache.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
    for prefix in ("hlod_", "obj_"):
        rows = [v for k, v in report.items() if k.startswith(prefix)]
        if rows:
            f, a, b = (sum(r[k] for r in rows) for k in ("triangles", "before", "after"))
            print(f"{prefix} {len(rows)} DFF, {f} faces, FIFO16 {a} -> {b}, ACMR {a/f:.4f} -> {b/f:.4f}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("resource", type=Path)
    parser.add_argument("stage", type=Path, help="Diretório de saída novo, sem sobrescrever originais")
    args = parser.parse_args()
    main(args.resource, args.stage)
