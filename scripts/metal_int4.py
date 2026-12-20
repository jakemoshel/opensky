"""Export groupwise INT4 linear weights and run them with PyTorch's Metal kernel."""
import argparse
from pathlib import Path

import torch
from safetensors import safe_open
from safetensors.torch import save_file

GROUP = 64


def pack(weight):
    blocks = weight.float().reshape(weight.shape[0], -1, GROUP)
    low, high = torch.aminmax(blocks, dim=-1)
    scale = ((high - low) / 15).clamp_min(1e-8)
    values = ((blocks - low.unsqueeze(-1)) / scale.unsqueeze(-1)).round_().clamp_(0, 15)
    codes = values.byte().reshape(weight.shape)
    packed = (codes[:, ::2] << 4) | codes[:, 1::2]
    params = torch.stack((scale, low + 8 * scale), dim=-1).transpose(0, 1).contiguous()
    return packed, params


def export(source, destination):
    tensors = {}
    with safe_open(source, framework="pt") as checkpoint:
        for name in checkpoint.keys():
            weight = checkpoint.get_tensor(name)
            if (name.startswith(("model.language_model.layers.", "layers."))
                    and name.endswith(".weight") and weight.ndim == 2
                    and weight.shape[0] % 8 == 0 and weight.shape[1] % GROUP == 0):
                stem = name.removesuffix(".weight")
                tensors[stem + ".int4"], tensors[stem + ".params"] = pack(weight)
            else:
                tensors[name] = weight
        count = sum(key.endswith(".int4") for key in tensors)
        if not count:
            raise ValueError("No compatible linear weights found")
        destination.parent.mkdir(parents=True, exist_ok=True)
        save_file(tensors, destination, metadata={
            "modification": "OpenSkyDiver converted eligible language linear weights to affine INT4, group size 64.",
            "group_size": str(GROUP),
        })
        print(destination, count, source.stat().st_size, destination.stat().st_size)


class MetalLinear(torch.nn.Module):
    def __init__(self, codes, params, original):
        super().__init__()
        self.in_features = original.in_features
        self.out_features = original.out_features
        self.bias = original.bias
        packed = torch._convert_weight_to_int4pack(codes.to("mps"), 2)
        self.register_buffer("packed", packed)
        self.register_buffer("params", params.to(device="mps", dtype=original.weight.dtype))

    def forward(self, x):
        flat = x.reshape(-1, self.in_features)
        y = torch._weight_int4pack_mm(flat, self.packed, GROUP, self.params)
        if self.bias is not None:
            y = y + self.bias
        return y.reshape(*x.shape[:-1], self.out_features)


def apply_int4(model, checkpoint):
    """Apply to a freshly loaded D1 backbone or Nano encoder, before first inference."""
    replacements = []
    with safe_open(checkpoint, framework="pt") as data:
        for key in data.keys():
            if not key.endswith(".int4"):
                continue
            name = key.removesuffix(".int4")
            original = model.get_submodule(name)
            if hasattr(original, "base_layer"):
                name += ".base_layer"
                original = original.base_layer
            codes = data.get_tensor(key)
            params = data.get_tensor(key.removesuffix(".int4") + ".params")
            out, width = codes.shape
            if (not isinstance(original, torch.nn.Linear) or original.weight.shape != (out, width * 2)
                    or params.shape != (width * 2 // GROUP, out, 2)):
                raise ValueError(f"Incompatible layer {name}")
            replacements.append((name, MetalLinear(codes, params, original)))
    if not replacements:
        raise ValueError("Expected a packed INT4 checkpoint")
    for name, layer in replacements:
        model.set_submodule(name, layer)
    torch.mps.empty_cache()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    if args.destination.exists():
        parser.error("Use a new destination")
    export(args.source, args.destination)
