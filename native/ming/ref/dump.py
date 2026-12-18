#!/usr/bin/env python3
"""Ming-3.0-tts-0.5B 推理参考数据导出（原生实现的逐层对齐用；这是模型推理参考，允许用 Python）。

用官方推理代码与权重（fp32，关掉官方的 bf16 autocast，做法同上一轮测速脚本）对给定几句文字做一次完整推理，
把从词元到 44.1 kHz 波形的每个中间量存成 .npy，外加一份 manifest.json（每句话一个子目录，写明每个张量的
含义、形状与生成参数）。实现者按这些数据逐层核对自己的实现：分词 → 提示嵌入 → 主干每层 → 流匹配头每一步 →
聚合器 → 停止判断 → 潜变量 → VAE 解码各层 → 波形。

导出的是内置音色（IP 任务，默认「灵心恬_中性」），每句话整句一次生成（官方 `raw_text=True` 的做法），
不做官方的文本规范化，只做官方不规范化时也会做的清理（去 Markdown、折叠空白、句末补句号）。
`--split` 改为按官方默认约 24 字在标点处切段、逐段导出。

随机数：温度为 0 时每步照官方先抽一份起点噪声 (1,1,64) 与一份随机项 (10,1,1,64)（后者乘 0，不影响结果），
都原样存下，原生版可以注入同样的噪声做逐层比对。

用法：
  python dump.py 输出目录 --src 官方代码目录 --model 权重目录 [--texts 句子.json] [--seed 1234]
         [--voice 灵心恬_中性] [--split] [--max-steps N] [--deep 步号,步号] [--no-selfcheck]
  句子.json：[{"id": "s1", "text": "…"}, …]；不给时用内置的三句（短句、约 40 字的新闻句、带逗号的长句）。
  在显卡机器上跑，工作目录随意；要 HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1（脚本自己也会设）。
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import sys
import time

os.environ.setdefault("HF_HUB_OFFLINE", "1")
os.environ.setdefault("TRANSFORMERS_OFFLINE", "1")
os.environ.setdefault("HF_HUB_DISABLE_TELEMETRY", "1")
os.environ.setdefault("TQDM_DISABLE", "1")  # 官方循环的进度条

import numpy as np
import torch
import torch.nn.functional as F

MAX_CACHE_LEN = 512  # 官方 modeling_bailingmm.MAX_CACHE_LEN
ODE_STEPS = 10
CFG = 2.0
SIGMA = 0.25
TEMPERATURE = 0.0
MAX_DECODE_STEPS = 1000

DEFAULT_TEXTS = [
    {"id": "short", "text": "今天的新闻就到这里。"},
    {"id": "news40", "text": "日本政府今天公布医疗费分担方案，七十至七十四岁老人的自付比例将从两成提高到三成。"},
    {"id": "long", "text": "报道说，反对党批评称，物价持续上涨、老年人的生活负担已经很重；政府“不应在这个时候”"
                           "增加他们的开支——这项调整将于明年四月起实施，涉及约三千五百万人。"},
]


# ---------------------------------------------------------------- 关掉官方的 bf16 autocast（fp32 运行）

REAL_AUTOCAST = torch.autocast


def disable_autocast():
    """官方 generate()/sample() 整个套在 torch.autocast(bfloat16) 里；fp32 运行时把它关掉，库里本来就关着的不动。"""

    class Patched(REAL_AUTOCAST):
        def __init__(self, device_type, dtype=None, enabled=True, cache_enabled=None):
            if device_type == "cuda" and enabled:
                enabled = False
            super().__init__(device_type, dtype=dtype, enabled=enabled, cache_enabled=cache_enabled)

    torch.autocast = Patched


# ---------------------------------------------------------------- 存盘

class Dumper:
    """一个子目录：save(名字, 张量, 含义, 维度说明) 存 .npy 并记进 manifest。"""

    def __init__(self, root):
        self.root = root
        os.makedirs(root, exist_ok=True)
        self.tensors = {}

    def save(self, name, tensor, meaning, dims=None, dtype=np.float32):
        if isinstance(tensor, torch.Tensor):
            tensor = tensor.detach().cpu().numpy()
        arr = np.ascontiguousarray(tensor).astype(dtype)
        np.save(os.path.join(self.root, name + ".npy"), arr)
        entry = {"shape": list(arr.shape), "dtype": str(arr.dtype), "meaning": meaning}
        if dims:
            entry["dims"] = dims
        self.tensors[name] = entry
        return arr

    def write_json(self, name, obj):
        with open(os.path.join(self.root, name), "w", encoding="utf-8") as f:
            json.dump(obj, f, ensure_ascii=False, indent=1)

    def finish(self, manifest):
        manifest["tensors"] = self.tensors
        self.write_json("manifest.json", manifest)


# ---------------------------------------------------------------- 主干单层的细目（只在深层步导出）

def llm_layer_detail(layer, h, cos, sin, K, V):
    """按官方 Qwen2SdpaAttention/Qwen2DecoderLayer 的顺序算一层，多返回中间量。

    h (1,1,896)：这一层的输入；cos、sin (1,1,64)：当前位置的旋转表；K、V (1,2,pos,64)：这一层已缓存的位置。
    官方在解码步不传掩码（全部可见），这里也一样。返回 (q, k, v, attn_out, attn_proj, out)。
    """
    a = layer.self_attn
    x = layer.input_layernorm(h)
    q = a.q_proj(x).view(1, 1, 14, 64).transpose(1, 2)
    k = a.k_proj(x).view(1, 1, 2, 64).transpose(1, 2)
    v = a.v_proj(x).view(1, 1, 2, 64).transpose(1, 2)
    cos4 = cos.unsqueeze(1)  # (1,1,1,64)
    sin4 = sin.unsqueeze(1)
    q, k = apply_rope(q, k, cos4, sin4)
    kk = torch.cat([K, k], dim=2)
    vv = torch.cat([V, v], dim=2)
    kr = repeat_kv(kk, 7)
    vr = repeat_kv(vv, 7)
    o = F.scaled_dot_product_attention(q, kr, vr)
    o = o.transpose(1, 2).reshape(1, 1, 896)
    attn_proj = a.o_proj(o)
    h1 = h + attn_proj
    out = h1 + layer.mlp(layer.post_attention_layernorm(h1))
    return q[0], k[0], v[0], o[0], attn_proj[0, 0], out


def rotate_half(x):
    return torch.cat((-x[..., x.shape[-1] // 2:], x[..., : x.shape[-1] // 2]), dim=-1)


def apply_rope(q, k, cos, sin):
    return (q * cos) + (rotate_half(q) * sin), (k * cos) + (rotate_half(k) * sin)


def repeat_kv(hidden_states, n_rep):
    batch, num_key_value_heads, slen, head_dim = hidden_states.shape
    hidden_states = hidden_states[:, :, None, :, :].expand(batch, num_key_value_heads, n_rep, slen, head_dim)
    return hidden_states.reshape(batch, num_key_value_heads * n_rep, slen, head_dim)


# ---------------------------------------------------------------- 导出一句话

def run_one(bm, tok, item, args, out_root, versions):
    import prompt_contract
    import tts_tasks
    from fm.CFM import get_epss_timesteps
    from frontend.text_processing import prepare_text, split_text

    text = item["text"].strip()
    req = tts_tasks.build_task_generation_kwargs("IP", text=text, controls={"ip": args.voice})
    prepared = prepare_text(text, task="IP", language=None, normalizer=None)
    fragments = split_text(prepared, 24) if args.split else [prepared]
    results = []
    for index, fragment in enumerate(fragments):
        sub_id = item["id"] if len(fragments) == 1 else f"{item['id']}-{index + 1}"
        results.append(run_fragment(bm, tok, dict(item, id=sub_id, text=fragment), req, args, out_root, versions,
                                    fragment_index=index, fragments=fragments))
    return results


def run_fragment(bm, tok, item, req, args, out_root, versions, fragment_index, fragments):
    import prompt_contract
    from fm.CFM import get_epss_timesteps
    from frontend.audio_processing import trim_trailing_silence

    dev = "cuda:0"
    text = item["text"]
    d = Dumper(os.path.join(out_root, item["id"]))
    t_start = time.time()
    llm = bm.model.model  # 内层 Qwen2Model
    layers = llm.layers
    dit = bm.flowloss.cfm.model
    agg = bm.linear_proj_audio

    # ---- 1. 分词与提示嵌入（官方 prompt_contract.build_input_ids，逐段编码后拼接）
    encode = lambda value: tok.encode(value, add_special_tokens=False)
    instruction = req["instruction"]
    parts = [
        ("system", prompt_contract.DENSE_SYSTEM_PREFIX),
        ("user", prompt_contract.DENSE_USER_PREFIX),
        ("prompt", req["prompt"]),
        ("text_prefix", prompt_contract.TEXT_INPUT_PREFIX),
        ("text", text),
        ("turn_end", prompt_contract.DENSE_USER_SUFFIX + prompt_contract.DENSE_ASSISTANT_PREFIX),
        ("instruction", instruction),
        ("instruction_eos", prompt_contract.DENSE_INSTRUCTION_EOS),
        ("audio_start", prompt_contract.AUDIO_START),
    ]
    # 回合结束是两段分开编码的（官方如此），这里保持分开
    parts[5] = ("turn_end", prompt_contract.DENSE_USER_SUFFIX)
    parts.insert(6, ("assistant", prompt_contract.DENSE_ASSISTANT_PREFIX))
    tokens = {"parts": []}
    ids_all = []
    for name, value in parts:
        ids = encode(value)
        tokens["parts"].append({"name": name, "text": value, "ids": ids,
                                "tokens": tok.convert_ids_to_tokens(ids)})
        ids_all.extend(ids)
    input_ids, inputs_embeds = bm.prepare_input_embed(
        prompt=req["prompt"], text=text, spk_emb=None, instruction=instruction,
        prompt_latent=None, prompt_text=None, use_zero_spk_emb=False)
    assert input_ids[0].tolist() == ids_all, "逐段编码与官方 build_input_ids 的结果不一致"
    L = int(input_ids.shape[1])
    decode_budget = min(MAX_DECODE_STEPS, (MAX_CACHE_LEN - L) // bm.patch_size)
    tokens["input_ids"] = ids_all
    tokens["length"] = L
    tokens["decode_budget"] = decode_budget
    d.save("input_ids", input_ids[0], "主干的输入词元编号（已过官方 build_input_ids 校验）", ["位置"], np.int64)
    d.save("prompt_embeds", inputs_embeds[0], "主干预填充的输入嵌入：embed_tokens[input_ids]（内置音色不覆盖任何行）",
           ["位置", "896"])
    d.write_json("tokens.json", tokens)

    # ---- 2. 预填充 = 生成循环的第 0 步（官方如此：第一次前向吃整段提示，之后每步一个位置）
    cos_tab, sin_tab = None, None

    with torch.inference_mode():
        mask = torch.ones(input_ids.shape, device=dev)
        pid = (mask.cumsum(-1) - 1).masked_fill_((mask == 0), 1)  # 官方的位置编号：0…L−1
        out = llm(attention_mask=mask, position_ids=pid, inputs_embeds=inputs_embeds, use_cache=True,
                  return_dict=True, output_hidden_states=True)
        cache = out.past_key_values
        if isinstance(cache, tuple):  # 传 None 时 transformers 返回旧式元组，转成 DynamicCache 再逐步用
            from transformers.cache_utils import DynamicCache
            cache = DynamicCache.from_legacy_cache(cache)
        prefill_hs = [h[0] for h in out.hidden_states]  # 25 个 (L,896)：嵌入、第 1～24 层输出（最后一个已过最后的 RMSNorm）
        prefill_K = torch.cat([cache.key_cache[i][0] for i in range(len(layers))], 0)
        prefill_V = torch.cat([cache.value_cache[i][0] for i in range(len(layers))], 0)
        cos_tab, sin_tab = llm.rotary_emb(inputs_embeds, torch.arange(MAX_CACHE_LEN, device=dev)[None])
    d.save("prefill_hidden", torch.stack(prefill_hs), "预填充：嵌入与主干每层输出（最后一项已过最后的 RMSNorm）",
           ["25（嵌入 + 24 层）", "位置", "896"])
    d.save("prefill_K", prefill_K, "预填充后各层的 K 缓存（已旋转）", ["层", "KV 头（2）", "位置", "64"])
    d.save("prefill_V", prefill_V, "预填充后各层的 V 缓存", ["层", "KV 头（2）", "位置", "64"])
    d.save("rope_cos", cos_tab[0], "主干与 VAE 解码器共用的旋转表 cos（位置 × inv_freq）", ["位置（512）", "64（前 32 与后 32 相同）"])
    d.save("rope_sin", sin_tab[0], "同上，sin", ["位置（512）", "64"])
    d.save("llm_inv_freq", llm.rotary_emb.inv_freq, "主干与 VAE 解码器的旋转频率 1e6^(-k/32)", ["32"])
    # ---- 3. 逐步生成（第 0 步就是上面的预填充，不再前向）
    steps = []
    pending = None
    pos = L - 1  # 第 0 步就是预填充，末位置是 L−1；每步末尾加 1，所以第 1 步的位置是 L
    latent_history = None
    stopped = False
    deep = set(int(x) for x in args.deep.split(",") if x.strip() != "")

    def block_hook(store):
        """forward hook：记下模块的输出（Qwen2 的解码层返回元组，取第一项）。"""

        def hook(module, inp, out_):
            store.append((out_[0] if isinstance(out_, tuple) else out_).detach())

        return hook

    def compute_detail(rec, emb_in, cache_now):
        """主干在这一步每一层的细目：自写单层前向（与官方同权重、同顺序），最后与官方输出比对。"""
        p = rec["pos"]
        if isinstance(cache_now, tuple):
            from transformers.cache_utils import DynamicCache
            cache_now = DynamicCache.from_legacy_cache(cache_now)
        Ks = [cache_now.key_cache[i][:, :, :p].clone() for i in range(len(layers))]  # 不含当前位置
        Vs = [cache_now.value_cache[i][:, :, :p].clone() for i in range(len(layers))]
        cos1 = cos_tab[0, p].view(1, 1, 64)
        sin1 = sin_tab[0, p].view(1, 1, 64)
        h = emb_in
        det = []
        for layer in layers:
            q, k, v, o, ap, out_h = llm_layer_detail(layer, h, cos1, sin1, Ks[len(det)], Vs[len(det)])
            det.append((q, k, v, o, ap, out_h))
            h = out_h
        final = llm.norm(h)[0, 0]
        official = rec["z"]
        rec["detail_ok"] = bool(torch.equal(final, official))
        rec["detail_maxdiff"] = float((final - official).abs().max())
        rec["detail"] = det

    with torch.inference_mode():
        for step in range(decode_budget):
            if step == 0:
                emb_in, out, m_in, p_in = inputs_embeds, out, None, None
            else:
                emb_in = agg_out
                m_in = torch.ones(1, 1, device=dev)
                p_in = torch.tensor([[pos]], device=dev)
                out = llm(attention_mask=m_in, position_ids=p_in, inputs_embeds=emb_in, past_key_values=cache,
                          use_cache=True, return_dict=True, output_hidden_states=True)
                cache = out.past_key_values
                if isinstance(cache, tuple):
                    from transformers.cache_utils import DynamicCache
                    cache = DynamicCache.from_legacy_cache(cache)
            z = out.hidden_states[-1][:, -1:, :]  # (1,1,896) 条件
            cache = out.past_key_values
            if step == 0:
                latent_history = torch.zeros(1, bm.history_patch_size, bm.latent_dim, device=dev)
            rec = {"pos": pos, "step": step, "emb_in": emb_in[0, 0].clone(),
                   "hidden_last": torch.stack([h[0, -1] for h in out.hidden_states]).clone(),  # (25,896)
                   "z": z[0, 0].clone(), "hist": latent_history[0, 0].clone()}
            # 停止判断（官方：softmax(停止头)[1] > 0.5 且 step > 3）
            stop_logits = bm.stop_head(z)[0, 0]
            rec["stop_logits"] = stop_logits.clone()
            rec["stop_prob"] = stop_logits.softmax(-1)[1].item()
            # 流匹配头（照官方 FlowLoss.sample + CFM.sample 的顺序）
            noise = torch.randn((z.shape[0], bm.patch_size, bm.latent_dim), device=dev, dtype=z.dtype)
            sde_noise = torch.randn((ODE_STEPS, *noise.shape), device=dev, dtype=z.dtype)
            rec["noise"] = noise[0, 0].clone()
            rec["sde_noise"] = sde_noise[:, 0, 0].clone()
            t = get_epss_timesteps(ODE_STEPS, dev, noise.dtype)
            if step == 0:
                d.save("epss_t_raw", t.clone(), "get_epss_timesteps(10)：1/32 × [0,2,4,6,8,12,16,20,24,28,32]", ["11"])
            t = t + (-1.0) * (torch.cos(torch.pi / 2 * t) - 1 + t)
            if step == 0:
                d.save("ode_t", t.clone(), "摆动之后的时间步：t − cos(πt/2) + 1 − t", ["11"])
                d.save("ode_dt", (t[1:] - t[:-1]).clone(), "每一小步的 dt", ["10"])
            dit_store, dit_in_store, temb_store = [], [], []
            want_deep = step in deep or -1 in deep  # -1：最后一步（事先不知道是哪步，每步先记着，事后只留最后一步）

            def in_hook(module, args):
                dit_in_store.append(args[0].detach().clone())

            hooks_now = []
            if want_deep:
                for blk in dit.blocks:
                    hooks_now.append(blk.register_forward_hook(block_hook(dit_store)))
                hooks_now.append(dit.blocks[0].register_forward_pre_hook(in_hook))
            hooks_now.append(dit.t_embedder.register_forward_hook(block_hook(temb_store)))
            ys = [noise]
            vs = []
            for s_ in range(ODE_STEPS):
                dt = t[s_ + 1] - t[s_]
                pred_cfg = dit.forward_with_cfg(x=ys[-1], t=t[s_], c=z, latent_history=latent_history,
                                                patch_size=bm.patch_size)
                pred, null_pred = torch.chunk(pred_cfg, 2, dim=0)
                v = pred + (pred - null_pred) * CFG
                y = ys[-1] + v * dt
                y = y + SIGMA * (TEMPERATURE ** 0.5) * (dt.abs() ** 0.5) * sde_noise[s_]
                ys.append(y)
                vs.append(pred_cfg[0, 0].clone())
                vs.append(pred_cfg[1, 0].clone())
            for h_ in hooks_now:
                h_.remove()
            rec["y"] = torch.stack(ys)[:, 0, 0].clone()          # (11,64)
            rec["v"] = torch.stack(vs).view(ODE_STEPS, 2, -1).clone()  # (10,2,64)：条件、无条件
            rec["t_emb"] = torch.stack(temb_store).clone()      # (10,2,1024)
            sampled = ys[-1]
            agg_store, agg_in_store = [], []

            def agg_in_hook(module, args):
                agg_in_store.append(args[0].detach().clone())

            hooks_now = []
            if want_deep:
                for blk in agg.blocks:
                    hooks_now.append(blk.register_forward_hook(block_hook(agg_store)))
                hooks_now.append(agg.blocks[0].register_forward_pre_hook(agg_in_hook))
            agg_out = agg(sampled)  # (1,1,896)
            for h_ in hooks_now:
                h_.remove()
            rec["agg_out"] = agg_out[0, 0].clone()
            if want_deep:
                rec["dit_in"] = torch.stack(dit_in_store).cpu()  # (10,2,3,1024)
                rec["dit_layers"] = torch.stack([torch.stack(dit_store[i * 8:(i + 1) * 8], 0) for i in range(ODE_STEPS)]).cpu()  # (10,8,2,3,1024)
                rec["agg_in"] = agg_in_store[0][0].cpu()         # (2,1024)
                rec["agg_layers"] = torch.stack([x[0] for x in agg_store], 0).cpu()  # (8,2,1024)
            steps.append(rec)
            if step in deep:
                compute_detail(rec, emb_in, cache)
            elif -1 in deep:
                pending = rec
            pos += 1
            latent_history = sampled.clone()
            if rec["stop_prob"] > 0.5 and step > 3:
                stopped = True
                break
            if step + 1 >= args.max_steps:
                break
    S = len(steps)
    if -1 in deep and S - 1 not in deep:
        with torch.inference_mode():
            for key in ("dit_in", "dit_layers", "agg_in", "agg_layers"):
                steps[-1][key] = pending[key]
            compute_detail(steps[-1], steps[-1]["emb_in"][None, None], cache)
        deep.discard(-1)
        deep.add(S - 1)
    S = len(steps)

    def stack(key):
        return torch.stack([s[key] for s in steps])

    d.save("step_z", stack("z"), "每步流匹配头的条件：主干最后一层（已过 RMSNorm）在当前位置的输出", ["步", "896"])
    d.save("step_hidden_last", stack("hidden_last"), "每步主干全部 25 个隐状态在当前位置的值（嵌入、第 1～24 层）", ["步", "25", "896"])
    d.save("step_stop_logits", stack("stop_logits"), "每步停止头的输出（两项 logits）", ["步", "2"])
    d.save("step_stop_prob", np.array([s["stop_prob"] for s in steps], dtype=np.float32), "softmax 后的停止概率（> 0.5 且步号 > 3 时停止）", ["步"])
    d.save("step_noise", stack("noise"), "每步的起点噪声：torch.randn(1,1,64)，fp32，按官方顺序抽取", ["步", "64"])
    d.save("step_sde_noise", stack("sde_noise"), "每步的随机项 torch.randn(10,1,1,64)（温度 0 时乘 0，不影响结果）", ["步", "10", "64"])
    d.save("step_latent_history", stack("hist"), "每步送进流匹配头的历史潜变量（上一步的输出；第 0 步为零）", ["步", "64"])
    d.save("ode_y", stack("y"), "每步 ODE 的状态：y0 = 起点噪声，…，y10 = 输出潜变量", ["步", "11", "64"])
    d.save("ode_v", stack("v"), "每一小步 DiT 的输出（裁到最后 1 个词元）：[条件, 无条件]；速度 = cond + (cond − uncond) × 2", ["步", "10", "2", "64"])
    d.save("ode_t_emb", stack("t_emb"), "每一小步的时间嵌入 time_mlp(sinusoid(t))（条件、无条件两路相同）", ["步", "10", "2", "1024"])
    d.save("step_agg_out", stack("agg_out"), "每步聚合器的输出 = 下一步主干的输入嵌入", ["步", "896"])
    d.save("step_pos", np.array([s["pos"] for s in steps], dtype=np.int64), "每步条件所在的位置编号（第 0 步是提示的最后一个位置 L−1，之后逐步加 1）", ["步"])
    latents = stack("y")[:, -1]
    d.save("latents", latents, "每步输出的潜变量（64 维，对应 80 毫秒音频）", ["步（帧）", "64"])
    for step in sorted(deep):
        if step >= S:
            continue
        rec = steps[step]
        pre = f"deep_step{step}_"
        d.save(pre + "dit_in", rec["dit_in"], f"第 {step} 步每个 ODE 小步送进 DiT 第 1 个块的序列（时间嵌入 + 条件嵌入、历史、当前状态）",
               ["小步", "CFG 路（条件、无条件）", "词元（3）", "1024"])
        d.save(pre + "dit_layers", rec["dit_layers"].reshape(ODE_STEPS, 8, 2, 3, 1024),
               f"第 {step} 步每个 ODE 小步里 DiT 8 个块的输出（序列 3：条件向量、历史、当前噪声）",
               ["小步", "块（输出）", "CFG 路（条件、无条件）", "词元（3）", "1024"])
        d.save(pre + "agg_in", rec["agg_in"], f"第 {step} 步送进聚合器第 1 个块的序列（类别向量、潜变量嵌入）", ["词元（2）", "1024"])
        d.save(pre + "agg_layers", rec["agg_layers"], f"第 {step} 步聚合器 8 个块的输出（序列 2：类别向量、潜变量）", ["块（输出）", "词元（2）", "1024"])
        q = torch.stack([x[0] for x in rec["detail"]]); k = torch.stack([x[1] for x in rec["detail"]])
        v = torch.stack([x[2] for x in rec["detail"]]); o = torch.stack([x[3] for x in rec["detail"]])
        ap = torch.stack([x[4] for x in rec["detail"]]); hh = torch.stack([x[5] for x in rec["detail"]])
        d.save(pre + "llm_q", q, f"第 {step} 步每层的查询向量（已旋转）", ["层", "查询头（14）", "64"])
        d.save(pre + "llm_k", k, f"第 {step} 步每层新写入缓存的键（已旋转）", ["层", "KV 头（2）", "64"])
        d.save(pre + "llm_v", v, f"第 {step} 步每层新写入缓存的值", ["层", "KV 头（2）", "64"])
        d.save(pre + "llm_attn_out", o, f"第 {step} 步每层注意力加权结果（o_proj 之前）", ["层", "头（14）", "64"])
        d.save(pre + "llm_attn_proj", ap, f"第 {step} 步每层 o_proj 的输出（残差相加之前）", ["层", "896"])
        d.save(pre + "llm_layer_out", hh, f"第 {step} 步每层的输出（下一层的输入，未过最后的 RMSNorm）", ["层", "896"])
        d.save(pre + "llm_norm", llm.norm(hh[-1:])[0, 0], f"第 {step} 步最后一层输出过最后的 RMSNorm（应等于 step_z[{step}]）", ["896"])

    # ---- 4. VAE 解码
    vae_hooks = []
    layer_store, fc1_store, up_store, head_store = [], [], [], []
    dec = bm.audio.decoder
    for layer in dec.decoder.layers:
        vae_hooks.append(layer.register_forward_hook(block_hook(layer_store)))
    vae_hooks.append(dec.fc1.register_forward_hook(block_hook(fc1_store)))
    vae_hooks.append(dec.upsampling.upsampler.register_forward_hook(block_hook(up_store)))
    vae_hooks.append(dec.head.out.register_forward_hook(block_hook(head_store)))
    with torch.inference_mode():
        speech = bm.audio.decode(latents[None], past_key_values=None, use_cache=False, last_chunk=True)[0][0]
    for h in vae_hooks:
        h.remove()
    N = int(latents.shape[0])
    samples = N * 3528
    assert speech.shape[-1] == samples, (speech.shape, samples)
    d.save("vae_fc1", fc1_store[0][0], "fc1：64 → 896（带偏置）", ["帧", "896"])
    d.save("vae_up", up_store[0].transpose(1, 2)[0], "线性上采样 ×4（align_corners=False）：每帧变 4 个位置", ["位置（4×帧）", "896"])
    d.save("vae_hidden", torch.stack([up_store[0].transpose(1, 2)[0]] + [x[0] for x in layer_store]
                                     + [dec.decoder.norm(layer_store[-1][0])]),
           "解码器 Qwen2 的嵌入（上采样结果，索引 0）、第 1～24 层输出（索引 1～24）、最后的 RMSNorm 之后（索引 25，即 ISTFT 头的输入）",
           ["26（嵌入 + 24 层 + 归一化）", "位置（4×帧）", "896"])
    x_pred = head_store[0][0].transpose(0, 1)  # (3530, 位置)
    d.save("vae_head_out", x_pred.T, "ISTFT 头的线性输出 896 → 3530：前 1765 是对数幅度，后 1765 是相位", ["位置（4×帧）", "3530"])
    mag, phase = x_pred.chunk(2, dim=0)
    mag = torch.clip(torch.exp(mag), max=1e2)
    d.save("vae_mag", mag.T, "幅度 exp(对数幅度)，上限 100", ["位置", "1765"])
    d.save("vae_phase", phase.T, "相位（弧度）", ["位置", "1765"])
    spec = mag * (torch.cos(phase) + 1j * torch.sin(phase))  # (1765, 位置) 复数
    window = dec.head.istft.window
    d.save("hann_window", window, "汉宁窗（权重里的 bf16 值转 fp32，不是重新算的）", ["3528"])
    # ISTFT 的中间量（照官方 istft.py 的“same”填充复现，并与官方输出比对）
    ifft = torch.fft.irfft(spec, 3528, dim=0, norm="backward") * window[None, :, None]
    T = ifft.shape[-1]
    output_size = (T - 1) * 882 + 3528
    y = F.fold(ifft, output_size=(1, output_size), kernel_size=(1, 3528), stride=(1, 882))[:, 0, 0]  # (1, 采样)
    pad = (3528 - 882) // 2
    y = y[:, pad:-pad]
    wsq = window.square().expand(T, -1).transpose(0, 1)
    env = F.fold(wsq.reshape(1, -1, T), output_size=(1, output_size), kernel_size=(1, 3528), stride=(1, 882))[:, 0, 0][:, pad:-pad]
    d.save("vae_ola", y[0], "ISTFT：逆变换帧 × 窗后重叠相加（已去掉两端各 1323 个采样）", ["采样（3528×帧）"])
    d.save("vae_window_env", env[0], "窗平方的重叠相加（逐采样归一化用）", ["采样（3528×帧）"])
    ola_wave = y[0] / env[0]
    istft_ok = bool(torch.allclose(ola_wave, speech, atol=1e-5, rtol=1e-5))
    trimmed = trim_trailing_silence(speech, 44100)[0]
    d.save("wave", speech, "VAE 解码出的波形，44100 Hz，单声道，fp32（未裁尾部静音）", ["采样（3528×帧）"])
    d.save("wave_trimmed", trimmed, "按官方 trim_trailing_silence 裁掉尾部静音后的波形", ["采样"])

    # ---- 5. 自检：官方 generate 同种子重跑一遍，潜变量应逐位相同，波形相差在浮点舍入之内
    selfcheck = None
    if not args.no_selfcheck:
        official_lat = []
        orig_sample = bm.flowloss.sample

        def spy(z, hist, *a, **k):
            out = orig_sample(z, hist, *a, **k)
            official_lat.append(out.detach().clone())
            return out

        bm.flowloss.sample = spy
        with torch.inference_mode():
            torch.manual_seed(args.seed)
            torch.cuda.manual_seed_all(args.seed)
            official = bm.generate(prompt=req["prompt"], text=text, spk_emb=None, instruction=req["instruction"],
                                   cfg=CFG, sigma=SIGMA, temperature=TEMPERATURE, max_decode_steps=MAX_DECODE_STEPS)
        bm.flowloss.sample = orig_sample
        sp = speech.cpu()
        official_lat = torch.cat(official_lat, dim=1)[0].cpu()
        same_steps = official_lat.shape[0] == S
        selfcheck = {"official_steps": int(official_lat.shape[0]), "official_samples": int(official.shape[-1]),
                     "latents_equal": bool(same_steps and torch.equal(official_lat, latents.cpu())),
                     "latents_maxdiff": float((official_lat[:S] - latents.cpu()[:official_lat.shape[0]]).abs().max()) if same_steps else None,
                     "wave_maxdiff": float((official - sp).abs().max()) if official.shape[-1] == samples else None,
                     "ok": bool(same_steps and torch.equal(official_lat, latents.cpu())
                                and official.shape[-1] == samples and (official - sp).abs().max() < 1e-5)}

    manifest = {
        "id": item["id"], "text": item["text"], "request_text": req["text"], "voice": args.voice,
        "task": "IP", "fragments": fragments, "fragment_index": fragment_index, "split": args.split,
        "seed": args.seed, "cfg": CFG, "sigma": SIGMA, "temperature": TEMPERATURE, "ode_steps": ODE_STEPS,
        "patch_size": bm.patch_size, "history_patch_size": bm.history_patch_size, "latent_dim": bm.latent_dim,
        "prompt_length": L, "decode_budget": decode_budget, "steps": S, "stopped": stopped,
        "stop_step": S - 1 if stopped else None, "hit_max_steps": (not stopped and S >= decode_budget),
        "frames": N, "samples": samples, "seconds": samples / 44100, "trimmed_samples": int(trimmed.shape[-1]),
        "deep_steps": sorted(x for x in deep if x < S),
        "detail_ok": [steps[x].get("detail_ok") for x in sorted(deep) if x < S],
        "detail_maxdiff": [steps[x].get("detail_maxdiff") for x in sorted(deep) if x < S],
        "istft_repro_ok": istft_ok, "istft_repro_maxdiff": float((ola_wave - speech).abs().max()),
        "selfcheck": selfcheck, "seconds_wall": round(time.time() - t_start, 1), "versions": versions,
    }
    d.finish(manifest)
    return manifest


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("out", help="输出目录（每句一个子目录）")
    ap.add_argument("--src", required=True, help="官方推理代码目录")
    ap.add_argument("--model", required=True, help="权重目录")
    ap.add_argument("--texts", help="句子 json：[{id, text}]；不给用内置三句")
    ap.add_argument("--only", help="只导这些 id（逗号分隔）")
    ap.add_argument("--seed", type=int, default=1234)
    ap.add_argument("--voice", default="灵心恬_中性")
    ap.add_argument("--split", action="store_true", help="按官方默认约 24 字在标点处切段，逐段导出")
    ap.add_argument("--max-steps", type=int, default=10**9, help="每段最多生成这么多步（只导前几步时用）")
    ap.add_argument("--deep", default="1,-1", help="在这些步上额外导出每层细目（逗号分隔的步号，最后一步可写 -1）")
    ap.add_argument("--no-selfcheck", action="store_true", help="不用官方 generate 重跑一遍做逐位自检")
    args = ap.parse_args()
    args.deep = "1,-1" if args.deep is None else args.deep

    src, model = os.path.abspath(args.src), os.path.abspath(args.model)
    os.chdir(src)
    sys.path.insert(0, src)
    disable_autocast()
    import subprocess
    try:
        rev = subprocess.run(["git", "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    except OSError:
        rev = None
    import transformers
    versions = {"torch": torch.__version__, "transformers": transformers.__version__, "src_commit": rev,
                "device": torch.cuda.get_device_name(0), "capability": list(torch.cuda.get_device_capability(0)),
                "dtype": "float32", "autocast": False}
    # 权重指纹：几个小张量的散列，确认实现者用的是同一份权重
    import struct
    st_path = os.path.join(model, "model.safetensors")
    with open(st_path, "rb") as f:
        n = struct.unpack("<Q", f.read(8))[0]
        head = json.loads(f.read(n))
        data_start = 8 + n
        fp = {}
        for name in ("stop_head.weight", "model.model.norm.weight", "audio.decoder.head.istft.window",
                     "flowloss.cfm.model.rotary_embed.inv_freq"):
            meta = head[name]
            s, e = meta["data_offsets"]
            with open(st_path, "rb") as f:
                f.seek(data_start + s)
                fp[name] = hashlib.sha256(f.read(e - s)).hexdigest()[:16]
    versions["weight_fingerprints"] = fp
    versions["tensor_count"] = len(head)

    from transformers import AutoTokenizer
    from modeling_bailingmm import BailingMMNativeForConditionalGeneration
    t0 = time.time()
    tok = AutoTokenizer.from_pretrained(model, trust_remote_code=True)
    bm = BailingMMNativeForConditionalGeneration.from_pretrained(
        model, torch_dtype=torch.float32, low_cpu_mem_usage=True).eval().float().to("cuda:0")
    bm.tokenizer = tok
    # 内置音色用不到 VAE 的编码器，不放上显卡（显存放得下也可以留着，不影响解码）
    bm.audio.encoder = None
    if getattr(bm.audio.decoder, "semantic_model", None) is not None:
        bm.audio.decoder.semantic_model = None
    print(f"加载 {time.time() - t0:.1f} 秒", file=sys.stderr, flush=True)
    items = json.load(open(args.texts, encoding="utf-8")) if args.texts else DEFAULT_TEXTS
    if args.only:
        keep = set(args.only.split(","))
        items = [i for i in items if i["id"] in keep]
    os.makedirs(args.out, exist_ok=True)
    # 预热：跑一句短的（内核首次加载、pynini 等都不计），正式导出前再设种子
    with torch.inference_mode():
        torch.manual_seed(args.seed)
        bm.generate(prompt="请", text="预热。", spk_emb=None, instruction=None, cfg=2.0, sigma=0.25, temperature=0.0,
                    max_decode_steps=8)
    summary = []
    for item in items:
        torch.manual_seed(args.seed)
        torch.cuda.manual_seed_all(args.seed)
        t1 = time.time()
        res = run_one(bm, tok, item, args, args.out, versions)
        for r in res:
            r.pop("tensors", None)
            summary.append(r)
            print(json.dumps({k: r[k] for k in ("id", "prompt_length", "steps", "stopped", "frames", "seconds",
                                                 "detail_ok", "istft_repro_ok", "selfcheck")}, ensure_ascii=False),
                  file=sys.stderr, flush=True)
        print(f"{item['id']} 导出完成，{time.time() - t1:.1f} 秒", file=sys.stderr, flush=True)
    with open(os.path.join(args.out, "summary.json"), "w", encoding="utf-8") as f:
        json.dump({"args": {k: v for k, v in vars(args).items()}, "versions": versions, "items": summary},
                  f, ensure_ascii=False, indent=1)


if __name__ == "__main__":
    main()
