"""Read OpenSkyDiver's grouped affine weights without dequantizing the matrices."""
import json

import mlx.core as mx


def unpack(folder):
    index = json.loads((folder / "model.safetensors.index.json").read_text())
    names = index["weight_map"]
    tensors = {}
    for filename in sorted(set(names.values())):
        path = folder / filename
        if path.parent != folder or path.suffix != ".safetensors":
            raise ValueError("Invalid shard path")
        shard = mx.load(str(path))
        if any(names.get(key) != filename for key in shard):
            raise ValueError(f"Unexpected tensors in {filename}")
        tensors.update(shard)
    if tensors.keys() != names.keys():
        raise ValueError("Incomplete MLX checkpoint")
    # Reassemble tensors split into row chunks for smaller downloads.
    for part0 in [k for k in tensors if k.endswith(".part0")]:
        name = part0.removesuffix(".part0")
        parts = []
        while f"{name}.part{len(parts)}" in tensors:
            parts.append(tensors.pop(f"{name}.part{len(parts)}"))
        tensors[name] = mx.concatenate(parts)
    for key in list(tensors):
        if key.endswith(".packed"):
            name = key.removesuffix(".packed")
            tensors[name] = tuple(tensors.pop(name + suffix) for suffix in (".packed", ".scales", ".biases"))
    return tensors
