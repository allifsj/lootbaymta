"""Compara candidatos de colisão no mesmo COL, com e sem os grupos do arquivo atual."""
import argparse
from pathlib import Path
import struct

import numpy as np
from prepare_map import parse_col


def measure(root, side):
    queries = baseline = boxes = candidates = 0
    for path in sorted((root / "models").glob("*.col")):
        data = path.read_bytes()
        faces, triangles, count, start = parse_col(data)
        n = len(faces)
        queries += n
        baseline += n * n
        boxes += n * count
        if not count:
            candidates += n * n
            continue
        groups = [struct.unpack_from("<6fHH", data, start + i * 28) for i in range(count)]
        lo, hi = np.asarray(groups)[:, :3], np.asarray(groups)[:, 3:6]
        sizes = np.array([last - first + 1 for *_, first, last in groups])
        # Uma consulta por centroide, em blocos para limitar o consumo de memória.
        centers = triangles.mean(axis=1, dtype=np.float64)
        for i in range(0, n, 1024):
            points = centers[i:i + 1024]
            hit = np.ones((len(points), count), dtype=bool)
            for axis in range(3):
                hit &= points[:, None, axis] >= lo[None, :, axis] - side / 2
                hit &= points[:, None, axis] <= hi[None, :, axis] + side / 2
            candidates += int(hit.sum(axis=0) @ sizes)

    if not queries:
        raise ValueError("Nenhum triângulo COL para medir")
    print(f"{queries} consultas com cubos de lado {side:g} m, no próprio COL")
    print(f"Média de triângulos candidatos: {baseline / queries:.2f} -> "
          f"{candidates / queries:.2f} ({100 * (1 - candidates / baseline):.2f}% a menos)")
    print(f"Média de testes adicionais de caixas: {boxes / queries:.2f}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path.cwd())
    parser.add_argument("--side", type=float, default=2, help="Lado do cubo em metros")
    args = parser.parse_args()
    if not np.isfinite(args.side) or args.side <= 0:
        parser.error("O lado precisa ser positivo e finito")
    measure(args.root, args.side)
