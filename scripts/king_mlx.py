"""D1-2B language stack for System One scoring with the local Kinglet adapter."""
import math

import mlx.core as mx
import numpy as np
import torch
from transformers.modeling_outputs import BaseModelOutputWithPast


def array(tensor):
    return mx.array(tensor.detach().float().cpu().numpy()).astype(mx.bfloat16)


def rotate(x, cos, sin):
    a, b = mx.split(x.astype(mx.float32), 2, axis=-1)
    return (x * cos + mx.concatenate([-b, a], axis=-1) * sin).astype(x.dtype)


class Decoder(torch.nn.Module):
    def __init__(self, original, bits):
        super().__init__()
        self.config = original.config
        self.embed_tokens = original.embed_tokens
        self.rotary_emb = original.rotary_emb
        self.embedding_norm = original.embedding_norm
        self.bits = bits
        self.blocks = []
        for layer in original.layers:
            weights = {}
            for name, module in layer.named_modules():
                if not name or ".lora_" in name or name.endswith(".base_layer"):
                    continue
                if hasattr(module, "base_layer"):
                    weight = array(module.base_layer.weight)
                    delta = array(module.lora_B.default.weight) @ array(module.lora_A.default.weight)
                    weight = weight + delta * module.scaling["default"]
                elif hasattr(module, "weight"):
                    weight = array(module.weight)
                else:
                    continue
                if weight.ndim == 2 and bits < 16 and weight.shape[0] >= 64:
                    weight = mx.quantize(weight, group_size=64, bits=bits)
                weights[name] = weight
            mx.eval(weights)
            self.blocks.append(weights)

    def get_input_embeddings(self):
        return self.embed_tokens


    def forward(self, inputs_embeds=None, attention_mask=None, position_ids=None, **kwargs):
        batch, length, width = inputs_embeds.shape
        pos = mx.arange(length)
        offset = pos[:, None] - pos[None, :]
        slide = (offset >= 0) & (offset < self.config.sliding_window)
        pad = None
        if isinstance(attention_mask, dict):
            sees = attention_mask["full_attention"]
            full = mx.array(sees.rows(0, length, "cpu").numpy())
            pad = attention_mask["conv"]
        else:
            full = offset >= 0
            pad = attention_mask
        if pad is not None:
            valid = mx.array(pad.bool().cpu().numpy())
            full = full & valid[:, None, None, :]
            slide = slide & valid[:, None, None, :]
        if position_ids is None:
            position_ids = torch.arange(length, device=inputs_embeds.device)[None]
        angles = {}
        for kind in ("full_attention", "sliding_attention"):
            pair = self.rotary_emb(inputs_embeds, position_ids=position_ids, layer_type=kind)
            angles[kind] = [mx.array(t.float().cpu().numpy())[:, None] for t in pair]

        hidden = array(inputs_embeds)
        for kind, weights in zip(self.config.layer_types, self.blocks):
            def norm(x, name):
                return mx.fast.rms_norm(x, weights[name], self.config.norm_eps)

            def linear(x, name):
                w = weights[name]
                if isinstance(w, mx.array):
                    return x @ w.T
                return mx.quantized_matmul(x, *w, group_size=64, bits=self.bits)

            x = norm(hidden, "operator_norm")
            if kind == "conv":
                if pad is not None:
                    x = x * valid[:, :, None]
                b, c, value = mx.split(linear(x, "conv.in_proj"), 3, axis=-1)
                kernel = weights["conv.conv"].transpose(0, 2, 1)
                data = mx.pad(b * value, [(0, 0), (kernel.shape[1] - 1, 0), (0, 0)])
                x = linear(c * mx.conv1d(data, kernel, groups=width), "conv.out_proj")
            else:
                def heads(name):
                    return linear(x, "self_attn." + name).reshape(batch, length, -1, 128).transpose(0, 2, 1, 3)
                q = rotate(norm(heads("q_proj"), "self_attn.q_norm"), *angles[kind])
                k = rotate(norm(heads("k_proj"), "self_attn.k_norm"), *angles[kind])
                v = heads("v_proj")
                result = mx.fast.scaled_dot_product_attention(q, k, v, scale=1 / math.sqrt(128),
                            mask=slide if kind == "sliding_attention" else full)
                gate = mx.sigmoid(linear(x, "self_attn.gate_proj"))[..., None]
                x = linear((result.transpose(0, 2, 1, 3) * gate).reshape(batch, length, width), "self_attn.o_proj")
            hidden = hidden + norm(x, "post_operator_norm")
            x = norm(hidden, "ffn_norm")
            up = linear(x, "feed_forward.w1")
            x = linear(up * mx.sigmoid(up) * linear(x, "feed_forward.w3"), "feed_forward.w2")
            hidden = hidden + norm(x, "post_ffn_norm")
        output = torch.from_numpy(np.asarray(hidden.astype(mx.float32))).to(inputs_embeds)
        return BaseModelOutputWithPast(last_hidden_state=self.embedding_norm(output))


def convert(model, bits):
    mx.set_cache_limit(32 << 20)
    model.model.language_model = Decoder(model.model.language_model, bits).eval()
    mx.clear_cache()
