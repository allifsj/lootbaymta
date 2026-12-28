"""Group native textures by their co-occurrence across Loot Bay models."""
from collections import defaultdict
from heapq import heappop, heappush


def texture_batches(root, models):
    # Each texture must appear exactly once. Prefer grouping textures which
    # occur together to save imports, without binding every image to every ID.
    users = defaultdict(set)
    for name, values in models.items():
        for tid in values[3].values():
            users[tid].add(name)
    groups = []
    model_groups = defaultdict(set)
    queue = []

    def add(ids, names, size):
        index = len(groups)
        groups.append((ids, names, size))
        candidates = set()
        for name in names:
            candidates.update(model_groups[name])
            model_groups[name].add(index)
        for other in candidates:
            other_ids, other_names, other_size = groups[other]
            count = len(ids) + len(other_ids)
            if count > 30 or size + other_size + 40 > 2 * 1024 * 1024:
                continue
            saved = len(names & other_names)
            extra_refs = ((len(other_names) - saved) * len(ids)
                          + (len(names) - saved) * len(other_ids))
            # Accept at most 16 extra texture references per saved import.
            gain = 16 * saved - extra_refs
            if gain >= 0:
                heappush(queue, (-gain / count, -gain, other, index))

    for tid in sorted(users):
        add([tid], users[tid], (root / "textures" / f"tex{tid:05d}.tx").stat().st_size)
    while queue:
        _, _, a, b = heappop(queue)
        if groups[a] is None or groups[b] is None:
            continue
        ids_a, names_a, size_a = groups[a]
        ids_b, names_b, size_b = groups[b]
        for name in names_a:
            model_groups[name].remove(a)
        for name in names_b:
            model_groups[name].remove(b)
        groups[a] = groups[b] = None
        add(ids_a + ids_b, names_a | names_b, size_a + size_b)
    batches = sorted(sorted(g[0]) for g in groups if g is not None)
    if sorted(tid for group in batches for tid in group) != sorted(users):
        raise ValueError("Missing or duplicate texture ID in batches")
    lines = ["-- Each native texture appears in just one TXD.", "customMapTextureBatches = {"]
    lines.extend("    {" + ",".join(map(str, group)) + "}," for group in batches)
    return "\n".join([*lines, "}", ""])
