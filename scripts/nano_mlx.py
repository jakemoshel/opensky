"""Apple Silicon inference for the pinned OpenDecider Nano ModernBERT encoder."""
import json
from pathlib import Path

import mlx.core as mx
import mlx.nn as nn
from opendecider import OpenDecider
from opendecider.prompt import nano_ids
from tokenizers import Tokenizer

REVISION = "1e1f0a7322e446c5ae9bbe840df11680f18a752a"
ROOT = Path(__file__).resolve().parents[1] / ".local-models"
SOURCE = ROOT / "hub/models--manjunathshiva--opendecider-nano/snapshots" / REVISION


class Tokens:
    def __init__(self, source):
        self.tokenizer = Tokenizer.from_file(str(source / "tokenizer.json"))
        self.tokenizer.encode_special_tokens = True
        self.tokenizer.no_padding()
        self.tokenizer.no_truncation()
        for name in ("cls", "mask", "sep", "pad"):
            setattr(self, name + "_token_id", self.tokenizer.token_to_id(f"[{name.upper()}]"))

    def encode(self, text, *, add_special_tokens, split_special_tokens):
        return self.tokenizer.encode(text, add_special_tokens=False).ids


class Nano:
    device = "mlx"

    def __init__(self, bits, source=SOURCE):
        self.bits = bits
        self.tokens = Tokens(source)
        self.config = json.loads((source / "config.json").read_text())
        self.weights = mx.load(str(source / "model.safetensors"))
        self.head = mx.load(str(source / "head.safetensors"))
        for key, weight in list(self.weights.items()):
            if not key.endswith(".weight"):
                continue
            prefix = key.removesuffix(".weight")
            if prefix + ".scales" in self.weights:
                self.weights[key] = (weight, self.weights.pop(prefix + ".scales"),
                                     self.weights.pop(prefix + ".biases"))
            elif weight.ndim == 2 and key.startswith("layers.") and bits < 16:
                self.weights[key] = mx.quantize(weight, group_size=64, bits=bits)
        if bits == 32:
            for key, weight in self.weights.items():
                self.weights[key] = weight.astype(mx.float32)
        mx.eval(self.weights, self.head)
        mx.clear_cache()

    def linear(self, x, key):
        w = self.weights[key + ".weight"]
        if isinstance(w, (tuple, list)):
            return mx.quantized_matmul(x, *w, group_size=64, bits=self.bits)
        return x @ w.T

    def encode(self, ids, lengths):
        batch, width = ids.shape
        config = self.config
        positions = mx.arange(width)
        valid = positions[None, :] < mx.array(lengths)[:, None]
        masks = {"full_attention": valid[:, None, None, :]}
        local = mx.abs(positions[:, None] - positions[None, :]) <= config["local_attention"] // 2
        masks["sliding_attention"] = masks["full_attention"] & local

        def norm(x, name):
            return mx.fast.layer_norm(x, self.weights[name + ".weight"], None, config["norm_eps"])

        hidden = norm(self.weights["embeddings.tok_embeddings.weight"][ids], "embeddings.norm")
        for index, kind in enumerate(config["layer_types"]):
            prefix = f"layers.{index}."
            x = norm(hidden, prefix + "attn_norm") if index else hidden
            qkv = self.linear(x, prefix + "attn.Wqkv").reshape(batch, width, 3, 16, 64)
            q, k, v = qkv.transpose(2, 0, 3, 1, 4)
            theta = config["rope_parameters"][kind]["rope_theta"]
            q, k = [mx.fast.rope(t, 64, traditional=False, base=theta, scale=1, offset=0) for t in (q, k)]
            out = mx.fast.scaled_dot_product_attention(q, k, v, scale=0.125, mask=masks[kind])
            hidden = hidden + self.linear(out.transpose(0, 2, 1, 3).reshape(batch, width, -1), prefix + "attn.Wo")
            x = self.linear(norm(hidden, prefix + "mlp_norm"), prefix + "mlp.Wi")
            value, gate = mx.split(x, 2, axis=-1)
            hidden = hidden + self.linear(nn.gelu(value) * gate, prefix + "mlp.Wo")
        return norm(hidden, "final_norm")

    def decide_many(self, items, info=None):
        built = [nano_ids(self.tokens, *item, 2048) for item in items]
        lengths = [len(row) for row, _ in built]
        if info is not None:
            info.extend({"input_tokens": len(row), "truncated": trunc} for row, trunc in built)
        width = max(lengths)
        ids = mx.array([row + [self.tokens.pad_token_id] * (width - len(row)) for row, _ in built])
        hidden = self.encode(ids, lengths)
        result = []
        for index, (row, _) in enumerate(built):
            positions = [i for i, token in enumerate(row) if token == self.tokens.mask_token_id]
            opts = items[index][2]
            if len(positions) != len(opts):
                raise ValueError("Option marker count mismatch")
            x = hidden[index, mx.array(positions)].astype(mx.float32)
            head = self.head
            x = nn.gelu(x @ head["0.weight"].T + head["0.bias"])
            x = mx.fast.layer_norm(x, head["2.weight"], head["2.bias"], 1e-5)
            logits = (x @ head["3.weight"].T + head["3.bias"]).flatten()
            result.append(dict(zip(opts, mx.softmax(logits).tolist())))
        return result


def load(bits, source=SOURCE):
    mx.set_cache_limit(32 << 20)
    meta = json.loads((source / "opendecider.json").read_text())
    return OpenDecider(Nano(meta.get("quantization_bits", bits), source), meta)


if __name__ == "__main__":
    import argparse
    import uvicorn
    from opendecider.serve import Settings, create_app

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=8000)
    parser.add_argument("--weights", type=Path, default=SOURCE)
    args = parser.parse_args()
    settings = Settings.from_env(model="manjunathshiva/opendecider-nano", revision=REVISION,
                                 host="127.0.0.1", port=args.port)
    app = create_app(model=load(8, args.weights), settings=settings)
    uvicorn.run(app, host=settings.host, port=settings.port, log_level=settings.log_level)
