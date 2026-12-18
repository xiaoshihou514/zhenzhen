"""Ming-3.0-tts-0.5B 的同批推理引擎（配音服务的核心，服务本身见 server.py）。

官方 `sample()` 一次只生成一段：每一步主干 LLM 解码一个位置 → 流匹配头（10 步 ODE，每步一次带 CFG 的
DiT）出一帧声学隐变量（80 毫秒）→ 聚合器把它变回下一步的输入嵌入。批大小为 1 时显卡几乎只在等权重读入，
所以这里把很多段放进固定的 B 个槽位里一起生成（连续批处理）：

- 每个槽位有自己的 KV 缓存（512 个位置，与官方 MAX_CACHE_LEN 相同）、位置、步数、上限与噪声；
- 一步的全部计算（流匹配头、停止判断、聚合器、主干解码）录成一张 CUDA graph，形状固定为 B，
  空槽位照算不用；
- 每重放 `chunk` 步同步一次：收走结束的段、把预填充好的新段放进空出的槽位（连续批处理）；
- 预填充（主干对提示的一次前向）与 VAE 解码是单段的小活，放在另一个线程、另一条 CUDA 流上做，
  与解码的图重叠：预填充提前做好几段等着，结束的段交给它解码、去尾部静音、拼接。

一条请求（一句配音）按官方做法在标点处切成约 24 字的几段，各段独立生成、各自去尾部静音后拼接。

确定性：同一张卡、同样的 B、同一种子，同一段文字的输出逐位相同，与它和哪些段同批、落在哪个槽位无关
（每行只用自己的数据，矩阵乘的内核只随 B 变）。`exact=True`（B 固定为 1、注意力与随机数的用法照搬官方）
时与官方代码同卡同种子逐位相同，用来做回归。
"""

from __future__ import annotations

import collections
import os
import re
import sys
import threading
import time

import numpy as np
import torch
import torch.nn.functional as F

MAX_LEN = 512  # 官方 modeling_bailingmm.MAX_CACHE_LEN：提示加生成的总位置数
LATENT = 64
ODE_STEPS = 10  # 官方 FlowLoss.sample 的缺省
MAX_DECODE_STEPS = 1000  # 官方 synthesize 的缺省；实际受 512 − 提示长度 的限制


def memo(fn):
    """同样的参数只算一次：录图时不能有从主机到显卡的拷贝（官方的时间步表、旋转位置表每次都现建）。"""
    cache = {}

    def wrapper(*a, **kw):
        k = tuple(str(x) for x in a) + tuple((n, str(v)) for n, v in sorted(kw.items()))
        if k not in cache:
            cache[k] = fn(*a, **kw)
        return cache[k]

    return wrapper


class Job:
    """一条合成请求。各段的结果收齐后调用 `done(job)`；失败时 `error` 非空。"""

    def __init__(self, rid, text, voice, seed, request, fragments, done):
        self.id, self.text, self.voice, self.seed = rid, text, voice, seed
        self.request = request  # tts_tasks.build_task_generation_kwargs 的结果
        self.fragments = [Fragment(self, i, t) for i, t in enumerate(fragments)]
        self.pieces = [None] * len(fragments)
        self.left = len(fragments)
        self.done = done
        self.error = None
        self.cancelled = False
        self.steps = 0
        self.t0 = time.perf_counter()
        self.seconds = 0.0
        self.gen = None  # exact 模式：整条请求共用一个随机数发生器，与官方相同
        self.wav = None


class Fragment:
    def __init__(self, job, index, text):
        self.job, self.index, self.text = job, index, text
        self.gen_state = None
        self.prompt_len = 0


class Prepared:
    """在辅助流上预填充好的一段：KV、末位置的隐状态、噪声，等着放进槽位。"""

    __slots__ = ("frag", "K", "V", "z", "noise", "L", "budget", "event")


class Engine:
    def __init__(self, src, model, *, device="cuda:0", slots=16, chunk=4, exact=False, normalize=True,
                 max_length=24, log=None):
        self.src = os.path.abspath(src)
        self.model_dir = os.path.abspath(model)
        self.device = torch.device(device)
        self.exact = exact
        self.B = 1 if exact else max(1, int(slots))
        self.chunk = max(1, int(chunk))
        self.normalize = normalize
        self.max_length = max_length
        self.log = log or (lambda m: print(m, file=sys.stderr, flush=True))
        self.queue = collections.deque()  # 等预填充的段
        self.ready = collections.deque()  # 预填充好、等槽位的段
        self.vae_q = collections.deque()  # 生成完、等解码的段
        self.preparing = 0
        self.lookahead = max(2, min(8, self.B // 4))
        self.cv = threading.Condition()
        self.slot = [None] * self.B
        self.text_lock = threading.Lock()
        self.stopping = False
        self.stats = collections.Counter()
        self.timing = collections.defaultdict(float)

    # ------------------------------------------------------------ 加载

    def load(self):
        t0 = time.time()
        if self.src not in sys.path:
            sys.path.insert(0, self.src)
        # 官方代码按相对路径读文本规范化的资源。
        os.chdir(self.src)
        import fm.CFM as cfm_mod
        import tts_tasks
        from frontend.audio_processing import trim_trailing_silence
        from ming_tts import MingTTS
        from modeling_bailingmm import BailingMMNativeForConditionalGeneration
        from transformers import AutoTokenizer
        from transformers.models.qwen2.modeling_qwen2 import apply_rotary_pos_emb, repeat_kv

        self.tts_tasks = tts_tasks
        self.trim = trim_trailing_silence
        self.rope = apply_rotary_pos_emb
        self.repeat_kv = repeat_kv
        cfm_mod.get_epss_timesteps = memo(cfm_mod.get_epss_timesteps)

        bm = BailingMMNativeForConditionalGeneration.from_pretrained(
            self.model_dir, torch_dtype=torch.float32, low_cpu_mem_usage=True).eval().float()
        # 内置音色用不到 VAE 的编码器与语义模块（只在克隆声音时编码参考录音），不放上显卡。
        bm.audio.encoder = None
        if getattr(bm.audio.decoder, "semantic_model", None) is not None:
            bm.audio.decoder.semantic_model = None
        bm.to(self.device)
        bm.tokenizer = AutoTokenizer.from_pretrained(self.model_dir, trust_remote_code=True)
        if bm.patch_size != 1 or bm.history_patch_size != 1:
            raise RuntimeError(f"只支持 patch_size=1、history_patch_size=1 的权重（实为 {bm.patch_size}、{bm.history_patch_size}）")
        for mod in (bm.flowloss.cfm.model, bm.linear_proj_audio):
            rope = getattr(mod, "rotary_embed", None)
            if rope is not None and hasattr(rope, "forward_from_seq_len"):
                rope.forward_from_seq_len = memo(rope.forward_from_seq_len)

        # 官方 MingTTS 的文字处理（规范化、切段）；__init__ 写死 bf16，所以逐个设字段。
        tts = MingTTS.__new__(MingTTS)
        tts.device = str(self.device)
        tts.local_path = self.model_dir
        tts.model = bm
        tts.sample_rate = bm.config.audio_tokenizer_config.sample_rate
        tts.patch_size = bm.patch_size
        tts.spkemb_extractor = None
        tts.text_normalization = self.normalize
        tts._normalizer = None
        tts.cache_prompts = True
        tts._prompt_cache = {}
        self.tts, self.bm = tts, bm
        self.sample_rate = tts.sample_rate
        self.voices = self._voice_list()

        cfg = bm.model.config
        self.layers = bm.model.model.layers
        self.nh, self.nkv = cfg.num_attention_heads, cfg.num_key_value_heads
        self.hd = cfg.hidden_size // cfg.num_attention_heads
        B, dev = self.B, self.device
        f32 = torch.float32
        self.K = [torch.zeros(B, self.nkv, MAX_LEN, self.hd, device=dev) for _ in self.layers]
        self.V = [torch.zeros(B, self.nkv, MAX_LEN, self.hd, device=dev) for _ in self.layers]
        self.z = torch.zeros(B, 1, cfg.hidden_size, device=dev)
        self.hist = torch.zeros(B, 1, LATENT, device=dev)
        self.pos = torch.zeros(B, dtype=torch.long, device=dev)
        self.step = torch.zeros(B, dtype=torch.long, device=dev)
        self.budget = torch.ones(B, dtype=torch.long, device=dev)
        self.noise = torch.zeros(B, MAX_LEN, LATENT, device=dev)
        self.out = torch.zeros(B, MAX_LEN, LATENT, device=dev)
        self.done = torch.ones(B, dtype=torch.bool, device=dev)
        self.stopped = torch.zeros(B, dtype=torch.bool, device=dev)
        self.nout = torch.zeros(B, dtype=torch.long, device=dev)
        # 每轮读回的四行状态：拷进锁页内存、等事件。直接 .cpu() 会走同步拷贝，
        # 等待期间别的线程连内核都发不出去（实测把预填充拖慢上百倍）。
        self.info_host = torch.empty((4, B), dtype=torch.long, pin_memory=True)
        self.info_event = torch.cuda.Event()
        self.sde = torch.zeros(ODE_STEPS, B, 1, LATENT, device=dev)  # 温度为 0 时随机项乘 0，不影响结果
        self.arange = torch.arange(MAX_LEN, device=dev)
        cos, sin = bm.model.model.rotary_emb(self.z, self.arange[None])
        self.cos_tab, self.sin_tab = cos[0].to(f32).contiguous(), sin[0].to(f32).contiguous()
        self.min_value = torch.finfo(f32).min

        self.graph = None
        with torch.inference_mode():
            self._capture()
        torch.cuda.synchronize(dev)
        self.load_seconds = round(time.time() - t0, 2)
        return self

    def _voice_list(self):
        """官方说明里列的内置音色（`灵心恬_中性` 这样的完整调用名）。"""
        path = os.path.join(self.src, "cookbooks", "instructions.md")
        names = set()
        try:
            text = open(path, encoding="utf-8").read()
        except OSError:
            return []
        for m in re.finditer(r"`([^`\s]+)`", text):
            n = m.group(1)
            if n.startswith("灵") or n in self.tts_tasks.EN_IP_VOICES:
                names.add(n)
        return sorted(names)

    def device_name(self):
        return f"{self.device} {torch.cuda.get_device_name(self.device)}"

    # ------------------------------------------------------------ 一步（录成图）

    def _llm(self, emb):
        """主干 Qwen2 逐行解码一个位置：每行在自己的位置写 KV、只看自己写过的位置。"""
        B, nh, nkv, hd = self.B, self.nh, self.nkv, self.hd
        m = self.bm.model.model
        cos = self.cos_tab[self.pos].unsqueeze(1)
        sin = self.sin_tab[self.pos].unsqueeze(1)
        where = self.pos.view(B, 1, 1, 1).expand(B, nkv, 1, hd)
        valid = (self.arange.view(1, -1) <= self.pos.view(-1, 1)).view(B, 1, 1, MAX_LEN)
        if self.exact:
            # 与 transformers 的 StaticCache 路径相同：加性掩码、KV 头复制成 14 个。
            mask = torch.zeros(B, 1, 1, MAX_LEN, device=self.device).masked_fill(~valid, self.min_value)
        else:
            mask = valid
        h = emb
        for i, layer in enumerate(self.layers):
            a = layer.self_attn
            x = layer.input_layernorm(h)
            q = a.q_proj(x).view(B, 1, nh, hd).transpose(1, 2)
            k = a.k_proj(x).view(B, 1, nkv, hd).transpose(1, 2)
            v = a.v_proj(x).view(B, 1, nkv, hd).transpose(1, 2)
            q, k = self.rope(q, k, cos, sin)
            self.K[i].scatter_(2, where, k)
            self.V[i].scatter_(2, where, v)
            if self.exact:
                kk = self.repeat_kv(self.K[i], nh // nkv).contiguous()
                vv = self.repeat_kv(self.V[i], nh // nkv).contiguous()
                o = F.scaled_dot_product_attention(q.contiguous(), kk, vv, attn_mask=mask)
                o = o.transpose(1, 2).contiguous().view(B, 1, nh * hd)
            else:
                # 分组查询注意力：同组的 7 个查询头当作 7 个查询位置，直接对 2 个 KV 头算，不复制 KV。
                o = F.scaled_dot_product_attention(q.reshape(B, nkv, nh // nkv, hd), self.K[i], self.V[i],
                                                   attn_mask=mask)
                o = o.reshape(B, 1, nh * hd)
            h = h + a.o_proj(o)
            h = h + layer.mlp(layer.post_attention_layernorm(h))
        return m.norm(h)

    def _step(self):
        bm, B = self.bm, self.B
        at = self.step.clamp(max=MAX_LEN - 1).view(B, 1, 1).expand(B, 1, LATENT)
        x0 = torch.gather(self.noise, 1, at)
        lat = bm.flowloss.cfm.sample(noise=x0, c=self.z, latent_history=self.hist, sde_noise=self.sde,
                                     cfg_scale=2.0, patch_size=1, sigma=0.25, temperature=0.0)
        stop = (bm.stop_head(self.z).softmax(dim=-1)[:, 0, 1] > 0.5) & (self.step > 3)
        self.out.scatter_(1, at, lat)
        fresh = ~self.done & (stop | (self.step + 1 >= self.budget))
        self.stopped |= fresh & stop
        self.nout.copy_(torch.where(fresh, self.step + 1, self.nout))
        self.done |= fresh
        emb = bm.linear_proj_audio(lat)
        self.hist.copy_(lat)
        self.z.copy_(self._llm(emb))
        self.step += 1
        self.pos.copy_((self.pos + 1).clamp(max=MAX_LEN - 1))

    def _capture(self):
        side = torch.cuda.Stream(self.device)
        side.wait_stream(torch.cuda.current_stream(self.device))
        with torch.cuda.stream(side):
            for _ in range(3):
                self._step()
        torch.cuda.current_stream(self.device).wait_stream(side)
        g = torch.cuda.CUDAGraph()
        with torch.cuda.graph(g):
            self._step()
        self.graph = g
        self._reset_all()

    def _reset_all(self):
        for t in (self.z, self.hist, self.noise, self.out):
            t.zero_()
        for t in (self.pos, self.step, self.nout):
            t.zero_()
        self.budget.fill_(1)
        self.done.fill_(True)
        self.stopped.fill_(False)

    # ------------------------------------------------------------ 请求

    def prepare(self, text, voice):
        """官方 synthesize 的前半：拼任务说明、规范化文字、在标点处切段。"""
        req = self.tts_tasks.build_task_generation_kwargs("IP", text=text, controls={"ip": voice})
        with self.text_lock:
            frags = self.tts.prepare_text(req["text"], req["taskname"], req["text_language"], self.max_length)
        return req, frags

    def submit(self, job):
        with self.cv:
            self.queue.extend(job.fragments)
            self.stats["jobs"] += 1
            self.cv.notify_all()

    def cancel(self, pred):
        """取消排队中的请求（连接断开时）；已在生成的段做完丢掉。"""
        with self.cv:
            for f in list(self.queue) + [p.frag for p in self.ready]:
                if pred(f.job):
                    f.job.cancelled = True
            self.queue = collections.deque(f for f in self.queue if not f.job.cancelled)
            self.ready = collections.deque(p for p in self.ready if not p.frag.job.cancelled)

    def busy(self):
        with self.cv:
            return (len(self.queue) + len(self.ready) + len(self.vae_q) + self.preparing
                    + sum(s is not None for s in self.slot))

    def shutdown(self):
        with self.cv:
            self.stopping = True
            self.cv.notify_all()

    # ------------------------------------------------------------ 主循环（独占显卡的线程）

    def run(self):
        torch.cuda.set_device(self.device)
        if self.exact:
            return self._run_exact()
        aux = threading.Thread(target=self._aux_loop, daemon=True, name="aux")
        aux.start()
        try:
            with torch.inference_mode():
                while True:
                    with self.cv:
                        while not self.stopping and not self.ready and all(s is None for s in self.slot):
                            self.cv.wait()
                        if self.stopping:
                            return
                        admit = []
                        for r in range(self.B):
                            while self.slot[r] is None and self.ready:
                                p = self.ready.popleft()
                                if p.frag.job.cancelled or p.frag.job.error:
                                    continue
                                self.slot[r] = p.frag
                                admit.append((r, p))
                        self.cv.notify_all()  # 腾出了预填充的名额
                    for r, p in admit:
                        self._install(r, p)
                    if all(s is None for s in self.slot):
                        continue
                    t = time.perf_counter()
                    for _ in range(self.chunk):
                        self.graph.replay()
                    self.stats["replays"] += self.chunk
                    self.stats["row_steps"] += self.chunk * sum(s is not None for s in self.slot)
                    self._harvest(t)
        finally:
            with self.cv:
                self.stopping = True
                self.cv.notify_all()
            aux.join(60)

    def _run_exact(self):
        """逐位对齐官方：一次一段、同步做，随机数按官方的顺序接着用。"""
        with torch.inference_mode():
            while True:
                with self.cv:
                    while not self.stopping and not self.queue and self.slot[0] is None:
                        self.cv.wait()
                    if self.stopping:
                        return
                    f = None
                    if self.slot[0] is None and self.queue:
                        f = self.queue.popleft()
                        self.slot[0] = f
                if f is not None:
                    try:
                        t = time.perf_counter()
                        self._admit(0, f)
                        self.timing["prefill"] += time.perf_counter() - t
                    except Exception as e:  # noqa: BLE001
                        self.slot[0] = None
                        self._fail(f.job, f"第 {f.index + 1} 段准备失败：{_brief(e)}")
                        continue
                t = time.perf_counter()
                for _ in range(self.chunk):
                    self.graph.replay()
                self.stats["replays"] += self.chunk
                self.stats["row_steps"] += self.chunk
                self._harvest(t)

    # ------------------------------------------------------------ 辅助线程：预填充与 VAE 解码

    def _aux_loop(self):
        torch.cuda.set_device(self.device)
        # 高优先级的流：显卡被解码的图占满时，这里的内核也能在块与块之间插进去，不被饿着。
        stream = torch.cuda.Stream(self.device, priority=-1)
        with torch.inference_mode(), torch.cuda.stream(stream):
            while True:
                with self.cv:
                    while True:
                        if self.stopping:
                            return
                        free = sum(s is None for s in self.slot)
                        can_prep = self.queue and len(self.ready) + self.preparing < self.lookahead
                        # 槽位空着、又没有备好的段：先预填充；否则先解码（早点交回整句）。
                        if can_prep and len(self.ready) < max(1, free):
                            task = "prep"
                        elif self.vae_q:
                            task = "vae"
                        elif can_prep:
                            task = "prep"
                        else:
                            self.cv.wait()
                            continue
                        break
                    if task == "prep":
                        f = self.queue.popleft()
                        self.preparing += 1
                    else:
                        item = self.vae_q.popleft()
                if task == "prep":
                    p = None
                    t = time.perf_counter()
                    try:
                        if not (f.job.cancelled or f.job.error):
                            p = self._prepare(f, stream)
                    except Exception as e:  # noqa: BLE001
                        self._fail(f.job, f"第 {f.index + 1} 段准备失败：{_brief(e)}")
                    self.timing["prefill"] += time.perf_counter() - t
                    with self.cv:
                        self.preparing -= 1
                        if p is not None:
                            self.ready.append(p)
                        self.cv.notify_all()
                else:
                    f, lat, ev = item
                    stream.wait_event(ev)
                    lat.record_stream(stream)
                    self._finish(f, lat)

    def _prefill(self, f):
        """主干对整段提示的一次前向（与官方相同的调用），返回提示长度、各层 KV、末位置的隐状态。"""
        bm, dev = self.bm, self.device
        req = f.job.request
        ids, emb = bm.prepare_input_embed(prompt=req["prompt"], text=f.text, spk_emb=None,
                                          instruction=req["instruction"], prompt_latent=None, prompt_text=None,
                                          use_zero_spk_emb=False)
        L = emb.shape[1]
        budget = min(MAX_DECODE_STEPS, MAX_LEN - L)
        if budget < 8:
            raise ValueError(f"这一段太长（提示 {L} 个位置，上限 {MAX_LEN}）")
        mask = torch.ones(ids.shape, device=dev)
        pid = (mask.cumsum(-1) - 1).masked_fill_((mask == 0), 1)
        out = bm.model.model(attention_mask=mask, position_ids=pid, inputs_embeds=emb, use_cache=True,
                             return_dict=True)
        pkv = out.past_key_values
        K = [pkv[i][0][0] for i in range(len(self.layers))]
        V = [pkv[i][1][0] for i in range(len(self.layers))]
        return L, budget, K, V, out.last_hidden_state[0, -1:]

    def _prepare(self, f, stream):
        L, budget, K, V, z = self._prefill(f)
        g = torch.Generator(device=self.device)
        g.manual_seed(_fragment_seed(f.job.seed, f.index))
        p = Prepared()
        p.frag, p.K, p.V, p.z, p.L, p.budget = f, K, V, z, L, budget
        p.noise = torch.randn((budget, LATENT), generator=g, device=self.device)
        p.event = torch.cuda.Event()
        p.event.record(stream)
        f.prompt_len = L
        return p

    def _install(self, r, p):
        """把预填充好的段放进槽位 r（主流上，先等辅助流做完）。"""
        cur = torch.cuda.current_stream(self.device)
        cur.wait_event(p.event)
        L, budget = p.L, p.budget
        for i in range(len(self.layers)):
            self.K[i][r, :, :L].copy_(p.K[i])
            self.V[i][r, :, :L].copy_(p.V[i])
            p.K[i].record_stream(cur)
            p.V[i].record_stream(cur)
        self.z[r].copy_(p.z)
        self.noise[r, :budget].copy_(p.noise)
        p.z.record_stream(cur)
        p.noise.record_stream(cur)
        self.hist[r].zero_()
        self._arm(r, L, budget)

    def _arm(self, r, L, budget):
        self.pos[r] = L
        self.step[r] = 0
        self.budget[r] = budget
        self.nout[r] = 0
        self.stopped[r] = False
        self.done[r] = False
        self.stats["fragments"] += 1

    def _admit(self, r, f):
        """exact 模式：在主流上同步预填充，随机数按官方的顺序抽。"""
        dev = self.device
        job = f.job
        L, budget, K, V, z = self._prefill(f)
        for i in range(len(self.layers)):
            self.K[i][r, :, :L].copy_(K[i])
            self.V[i][r, :, :L].copy_(V[i])
        self.z[r].copy_(z)
        self.hist[r].zero_()
        # 官方每步先抽 (1,1,64) 的起点噪声，再抽 (10,1,1,64) 的随机项（温度 0 时不用，但照样消耗随机数）；
        # 整条请求共用一个发生器，所以先按上限抽够，做完后按实际步数重抽一遍，让下一段接得上。
        if job.gen is None:
            job.gen = torch.Generator(device=dev)
            job.gen.manual_seed(job.seed)
        f.gen_state = job.gen.get_state()
        rows = []
        for _ in range(budget):
            rows.append(torch.randn((1, 1, LATENT), generator=job.gen, device=dev))
            torch.randn((ODE_STEPS, 1, 1, LATENT), generator=job.gen, device=dev)
        self.noise[r, :budget].copy_(torch.cat(rows, 1)[0])
        f.prompt_len = L
        self._arm(r, L, budget)

    def _harvest(self, t_replay):
        info = self.info_host
        info.copy_(torch.stack((self.done.long(), self.stopped.long(), self.nout, self.budget)), non_blocking=True)
        self.info_event.record()
        self.info_event.synchronize()
        self.timing["decode"] += time.perf_counter() - t_replay
        finished = []
        for r in range(self.B):
            f = self.slot[r]
            if f is None or not info[0, r]:
                continue
            job = f.job
            n, stopped, budget = int(info[2, r]), bool(info[1, r]), int(info[3, r])
            job.steps += n
            if self.exact:
                job.gen.set_state(f.gen_state)
                for _ in range(n):
                    torch.randn((1, 1, LATENT), generator=job.gen, device=self.device)
                    torch.randn((ODE_STEPS, 1, 1, LATENT), generator=job.gen, device=self.device)
            if job.cancelled or job.error:
                self.slot[r] = None
                continue
            if not stopped:
                self.slot[r] = None
                self.stats["truncated"] += 1
                self._fail(job, f"第 {f.index + 1} 段生成到上限 {budget} 步（{budget * 0.08:.1f} 秒）仍没有结束，"
                                f"可能是这段文字太长或模型跑飞")
                continue
            lat = self.out[r:r + 1, :n].clone()
            self.slot[r] = None
            finished.append((f, lat))
        if not finished:
            return
        if self.exact:
            for f, lat in finished:
                self._finish(f, lat)
            return
        ev = torch.cuda.Event()
        ev.record(torch.cuda.current_stream(self.device))
        with self.cv:
            self.vae_q.extend((f, lat, ev) for f, lat in finished)
            self.cv.notify_all()

    def _finish(self, f, lat):
        """VAE 解码一段、去尾部静音；整句的段齐了就拼起来交回。"""
        job = f.job
        if job.cancelled or job.error:
            return
        t = time.perf_counter()
        try:
            speech = self.bm.audio.decode(lat, past_key_values=None, use_cache=False, last_chunk=True)[0]
            if not self.exact:
                done = torch.cuda.Event()
                done.record()
                done.synchronize()  # 先在这里等（不占锁），下面的拷贝就不会卡住主线程发图
            chunk = self.trim(speech.cpu().float()[0], self.sample_rate)
        except Exception as e:  # noqa: BLE001
            self._fail(job, f"第 {f.index + 1} 段解码失败：{_brief(e)}")
            return
        finally:
            self.timing["vae"] += time.perf_counter() - t
        with self.cv:
            job.pieces[f.index] = chunk
            job.left -= 1
            last = job.left == 0 and not job.error
        if last:
            wav = torch.cat(job.pieces, dim=-1) if len(job.pieces) > 1 else job.pieces[0]
            job.wav = wav.reshape(-1).numpy().astype(np.float32)
            job.seconds = time.perf_counter() - job.t0
            self.stats["done"] += 1
            self.stats["audio_samples"] += len(job.wav)
            job.done(job)

    def _fail(self, job, msg):
        with self.cv:
            if job.error or job.cancelled:
                return
            job.error = msg
            job.seconds = time.perf_counter() - job.t0
            self.stats["failed"] += 1
            self.queue = collections.deque(f for f in self.queue if f.job is not job)
            self.ready = collections.deque(p for p in self.ready if p.frag.job is not job)
        job.done(job)


def _fragment_seed(seed, index):
    """每段自己的种子：第一段就用请求的种子（与官方的第一段同一串随机数的开头），后面的段错开。"""
    return (int(seed) + 1_000_003 * index) % (2**63)


def _brief(e):
    msg = str(e).strip().splitlines()[0] if str(e).strip() else type(e).__name__
    if "out of memory" in msg.lower():
        msg = f"显存不足：{msg}"
    return msg
