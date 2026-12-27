"""PieceNet training sweep on Modal. See README.md in this folder.

    modal run train_sweep.py::score      --bin <path/to/PieceNet.bin>        # score any PNET file
    modal run train_sweep.py::parity     --bin <PieceNet.bin> --out <dir>    # write the Swift parity fixtures
    modal run train_sweep.py::score_real --bin <PieceNet.bin>                # real screenshots (volume /real-v1)
    modal run train_sweep.py::score_real --sweep <sweep-name>                # every PieceNet.bin of a sweep
    modal run train_sweep.py::sweep      --only baseline                     # one config
    modal run train_sweep.py::sweep                                          # full sweep
"""
import json
import math
import os
import time
from pathlib import Path

import modal

app = modal.App("etude-piecenet")

data_vol = modal.Volume.from_name("etude-piecenet-data", create_if_missing=True)
runs_vol = modal.Volume.from_name("etude-piecenet-runs", create_if_missing=True)

image = (
    modal.Image.debian_slim(python_version="3.11")
    .pip_install("torch==2.5.1", "numpy<2")
    .add_local_python_source("piecenet")
)

# GPU for training. Set ETUDE_GPU=none to run score/parity only (e.g. on a workspace without GPU billing).
GPU = None if os.environ.get("ETUDE_GPU", "L4").lower() == "none" else os.environ.get("ETUDE_GPU", "L4")

REAL_DIR = "/data/real-v1"  # real-screenshot crops dumped by `swift test` (see README); local-only groups included
DATA_DIR = "/data/v1"  # where `modal volume put etude-piecenet-data <dump> /v1` puts the dump
SHARD_SAMPLES = 52_000  # 4000 per class x 13; the real count comes from meta.json
SPLIT = {"tiny": 1, "small": 2, "full": 10}  # shards used
EPOCHS = {"tiny": 1, "small": 10, "full": 6}  # passes over the chosen shards

BASE_CFG = {
    "sweep": "",
    "data_dir": DATA_DIR,
    "size": "small",
    "epochs": None,  # default from EPOCHS[size]
    "batch": 128,
    "lr": 0.0015,
    "lr_floor": 0.00008,  # added on top of the cosine, like the Swift trainer
    "optim": "adamw",  # "adamw" or "adam_legacy" (Adam without bias correction, eps 1e-7, as in the Swift trainer)
    "weight_decay": 0.01,
    "label_smoothing": 0.0,
    "aug": "off",  # "off" or "mild" (GPU-side brightness/contrast/shift)
    "dropout": 0.3,
    "seed": 42,
    "limit": None,  # truncate the training set (smoke tests)
}


def cfg_id(c):
    return c.get("id") or f"ls{c['label_smoothing']}-aug{c['aug']}-{c['size']}"


def _load_split(data_dir, n_shards, device="cuda", limit=None):
    import numpy as np
    import torch

    meta = json.loads(Path(f"{data_dir}/meta.json").read_text())
    per = meta["shard_samples"]
    x = torch.empty((n_shards * per, 64, 64, 3), dtype=torch.uint8, device=device)
    y = torch.empty(n_shards * per, dtype=torch.long, device=device)
    for k in range(n_shards):
        xa = np.fromfile(f"{data_dir}/shard-{k:03d}.u8", dtype=np.uint8).reshape(per, 64, 64, 3)
        ya = np.fromfile(f"{data_dir}/shard-{k:03d}.lbl", dtype=np.uint8)
        x[k * per : (k + 1) * per] = torch.from_numpy(xa).to(device)
        y[k * per : (k + 1) * per] = torch.from_numpy(ya).to(device).long()
    if limit:  # smoke tests only: a class-balanced prefix (labels cycle i % 13)
        x, y = x[:limit], y[:limit]
    return x, y


def _load_eval(data_dir, name, device="cuda"):
    import numpy as np
    import torch

    ya = np.fromfile(f"{data_dir}/{name}.lbl", dtype=np.uint8)
    xa = np.fromfile(f"{data_dir}/{name}.u8", dtype=np.uint8).reshape(len(ya), 64, 64, 3)
    return torch.from_numpy(xa).to(device), torch.from_numpy(ya).to(device).long()


def _augment_mild(x):
    """x: float [B,3,64,64] in v/255 - 0.5 units. Brightness/contrast jitter and a shift of up to 2 px."""
    import torch
    import torch.nn.functional as F

    B = x.shape[0]
    dev = x.device
    bright = (torch.rand(B, 1, 1, 1, device=dev) - 0.5) * 0.2  # +-0.1
    contrast = 1 + (torch.rand(B, 1, 1, 1, device=dev) - 0.5) * 0.3  # 0.85..1.15
    mean = x.mean(dim=(1, 2, 3), keepdim=True)
    x = (x - mean) * contrast + mean + bright
    shift = (torch.rand(B, 2, device=dev) * 2 - 1) * (2 * 2 / 64)  # +-2 px in normalised coords
    theta = torch.zeros(B, 2, 3, device=dev)
    theta[:, 0, 0] = 1
    theta[:, 1, 1] = 1
    theta[:, :, 2] = shift
    grid = F.affine_grid(theta, list(x.shape), align_corners=False)
    return F.grid_sample(x, grid, mode="bilinear", padding_mode="border", align_corners=False)


@app.function(
    image=image,
    gpu=GPU,
    cpu=None if GPU else 8,  # CPU fallback is for the smoke test only
    timeout=3600,
    volumes={"/data": data_vol.read_only() if hasattr(data_vol, "read_only") else data_vol, "/runs": runs_vol},
)
def train(cfg: dict) -> dict:
    import torch
    import torch.nn.functional as F

    from piecenet import PieceNet, evaluate, fp16_roundtrip, prepare, read_pnet, write_pnet

    c = {**BASE_CFG, **cfg}
    cid = cfg_id(c)
    epochs = c["epochs"] or EPOCHS[c["size"]]
    out_dir = f"/runs/{c['sweep']}/{cid}"
    os.makedirs(out_dir, exist_ok=True)
    torch.manual_seed(c["seed"])
    dev = "cuda" if torch.cuda.is_available() else "cpu"
    torch.backends.cudnn.benchmark = True

    t_load = time.time()
    x, y = _load_split(c["data_dir"], SPLIT[c["size"]], dev, c["limit"])
    held_x, held_y = _load_eval(c["data_dir"], "heldout", dev)
    seen_x, seen_y = _load_eval(c["data_dir"], "seen", dev)
    load_s = time.time() - t_load
    N = len(y)
    steps_per_epoch = N // c["batch"]
    total_steps = steps_per_epoch * epochs

    model = PieceNet(c["dropout"]).to(dev).to(memory_format=torch.channels_last)
    if c["optim"] == "adamw":
        decay = [p for p in model.parameters() if p.ndim > 1]
        no_decay = [p for p in model.parameters() if p.ndim <= 1]
        opt = torch.optim.AdamW(
            [{"params": decay, "weight_decay": c["weight_decay"]}, {"params": no_decay, "weight_decay": 0.0}],
            lr=c["lr"], betas=(0.9, 0.999),
        )
    else:
        params = list(model.parameters())
        m1 = [torch.zeros_like(p) for p in params]
        m2 = [torch.zeros_like(p) for p in params]

    def lr_at(step):
        progress = step / max(1, total_steps)
        return c["lr"] * 0.5 * (1 + math.cos(math.pi * progress)) + c["lr_floor"]

    history = []
    t0 = time.time()
    step = 0
    for epoch in range(epochs):
        model.train()
        perm = torch.randperm(N, device=dev)
        loss_sum = torch.zeros((), device=dev)
        for i in range(steps_per_epoch):
            idx = perm[i * c["batch"] : (i + 1) * c["batch"]]
            xb = prepare(x[idx]).contiguous(memory_format=torch.channels_last)
            if c["aug"] == "mild":
                xb = _augment_mild(xb)
            lr = lr_at(step)
            with torch.autocast(dev, dtype=torch.bfloat16):
                logits = model(xb)
            loss = F.cross_entropy(logits.float(), y[idx], label_smoothing=c["label_smoothing"])
            if c["optim"] == "adamw":
                for g in opt.param_groups:
                    g["lr"] = lr
                opt.zero_grad(set_to_none=True)
                loss.backward()
                opt.step()
            else:
                for p in params:
                    p.grad = None
                loss.backward()
                with torch.no_grad():
                    for p, m, s in zip(params, m1, m2, strict=False):
                        g = p.grad
                        m.mul_(0.9).add_(g, alpha=0.1)
                        s.mul_(0.999).addcmul_(g, g, value=0.001)
                        p.sub_(lr * m / (s.sqrt() + 1e-7))
            loss_sum += loss.detach()
            step += 1
        # scoring uses what the app would load: fp16 round-tripped weights, fp32 inference
        q = fp16_roundtrip(model).to(dev)
        h_acc, h_pc, h_conf = evaluate(q, held_x, held_y)
        s_acc, s_pc, s_conf = evaluate(q, seen_x, seen_y)
        rec = {"epoch": epoch + 1, "loss": (loss_sum / steps_per_epoch).item(), "heldout_acc": h_acc, "seen_acc": s_acc,
               "heldout_per_class": h_pc, "seen_per_class": s_pc, "heldout_confusion": h_conf, "seen_confusion": s_conf,
               "elapsed_s": time.time() - t0}
        history.append(rec)
        print(f"[{cid}] epoch {epoch + 1}/{epochs} loss {rec['loss']:.4f} held {h_acc:.4f} seen {s_acc:.4f} ({rec['elapsed_s']:.0f}s)", flush=True)
    train_s = time.time() - t0

    # export, then score the file itself
    blob = write_pnet(model)
    Path(f"{out_dir}/PieceNet.bin").write_bytes(blob)
    torch.save({"model": model.state_dict(), "cfg": c}, f"{out_dir}/ckpt.pt")
    q = read_pnet(blob).to(dev)
    h_acc, h_pc, h_conf = evaluate(q, held_x, held_y)
    s_acc, s_pc, s_conf = evaluate(q, seen_x, seen_y)
    metrics = {
        "id": cid, "cfg": c, "epochs": epochs, "samples": N, "steps": total_steps, "load_s": load_s, "train_s": train_s,
        "final": {"heldout_acc": h_acc, "seen_acc": s_acc, "heldout_per_class": h_pc, "seen_per_class": s_pc,
                  "heldout_confusion": h_conf, "seen_confusion": s_conf},
        "history": history,
    }
    Path(f"{out_dir}/metrics.json").write_text(json.dumps(metrics))
    runs_vol.commit()
    return {"id": cid, "heldout_acc": h_acc, "seen_acc": s_acc, "train_s": train_s, "load_s": load_s, "samples": N, "epochs": epochs,
            "path": out_dir}


# Scoring and parity export are tiny: they run on CPU, no GPU needed.
@app.function(image=image, cpu=8, timeout=1800, volumes={"/data": data_vol, "/runs": runs_vol})
def score_bin(data: bytes = b"", vol_path: str = "", data_dir: str = DATA_DIR) -> dict:
    """Score any PNET file (bytes, or a path inside the runs volume) on held-out and seen."""
    from piecenet import CLASS_LABELS, evaluate, read_pnet

    if not data:
        data = Path(vol_path).read_bytes()
    model = read_pnet(data)
    hx, hy = _load_eval(data_dir, "heldout", "cpu")
    sx, sy = _load_eval(data_dir, "seen", "cpu")
    h_acc, h_pc, h_conf = evaluate(model, hx, hy)
    s_acc, s_pc, _s_conf = evaluate(model, sx, sy)
    return {"heldout_acc": h_acc, "seen_acc": s_acc, "heldout_per_class": dict(zip(CLASS_LABELS, h_pc, strict=False)),
            "seen_per_class": dict(zip(CLASS_LABELS, s_pc, strict=False)), "heldout_confusion": h_conf}


@app.function(image=image, cpu=8, timeout=1800, volumes={"/data": data_vol})
def export_parity(data: bytes, data_dir: str = DATA_DIR, n: int = 32) -> tuple:
    """32 fixed held-out crops (every 61st sample, so classes are mixed) and PyTorch softmax from the given PNET file."""
    import torch

    from piecenet import prepare, read_pnet

    model = read_pnet(data).eval()
    hx, hy = _load_eval(data_dir, "heldout", "cpu")
    idx = torch.arange(n) * 61
    crops = hx[idx]
    with torch.no_grad():
        probs = torch.softmax(model(prepare(crops)).float(), dim=1)
    return crops.cpu().numpy().tobytes(), probs.cpu().numpy().astype("<f4").tobytes(), hy[idx].cpu().tolist()


def _score_real_model(model, real_dir=REAL_DIR):
    """Scores a model on the real-screenshot crops with the same aggregation as Swift's SquareClassifier: the softmax
    probabilities of the `crops_per_square` crops of a square are averaged, the prediction is the argmax of that mean.
    No position validator is applied (the Swift test reports the raw classifier count too). Returns {} when the crops
    are not uploaded."""
    import numpy as np
    import torch

    from piecenet import CLASS_LABELS, prepare

    if not os.path.exists(f"{real_dir}/meta.json"):
        return {}
    meta = json.loads(Path(f"{real_dir}/meta.json").read_text())
    assert meta["classes"] == CLASS_LABELS, "class order of the real crops differs from the model"
    k = meta["crops_per_square"]
    out = {}
    for group, info in sorted(meta["groups"].items()):
        ya = np.fromfile(f"{real_dir}/{group}.lbl", dtype=np.uint8)
        if len(ya) == 0:
            continue
        xa = np.fromfile(f"{real_dir}/{group}.u8", dtype=np.uint8).reshape(len(ya), 64, 64, 3)
        probs = []
        with torch.no_grad():
            for i in range(0, len(ya), 500):
                probs.append(torch.softmax(model(prepare(torch.from_numpy(xa[i : i + 500]))).float(), dim=1))
        probs = torch.cat(probs).view(-1, k, len(CLASS_LABELS)).mean(1)  # [squares, classes]
        pred = probs.argmax(1).numpy()
        exp = ya.reshape(-1, k)[:, 0]
        assert (ya.reshape(-1, k) == exp[:, None]).all(), "labels must repeat for every crop of a square"
        wrong = pred != exp
        per_class = {c: [int(wrong[exp == i].sum()), int((exp == i).sum())] for i, c in enumerate(CLASS_LABELS)}
        conf = {}
        for e, g in zip(exp[wrong], pred[wrong], strict=False):
            key = f"{CLASS_LABELS[e]}->{CLASS_LABELS[g]}"
            conf[key] = conf.get(key, 0) + 1
        out[group] = {"boards": len(info["images"]), "not_located": info["not_located"], "squares": len(exp),
                      "wrong": int(wrong.sum()), "per_class": per_class,
                      "confusions": dict(sorted(conf.items(), key=lambda kv: -kv[1])[:15])}
    return out


@app.function(image=image, cpu=8, timeout=1800, volumes={"/data": data_vol, "/runs": runs_vol})
def score_real_bin(data: bytes = b"", vol_path: str = "", sweep: str = "") -> dict:
    """Real-screenshot scores of one PNET file (bytes, or a path in the runs volume) or of every PieceNet.bin under
    /runs/<sweep>/ (keyed by config directory name). Empty groups when /real-v1 has not been uploaded."""
    import glob

    from piecenet import read_pnet

    if sweep:
        runs_vol.reload()
        return {os.path.basename(os.path.dirname(f)): _score_real_model(read_pnet(Path(f).read_bytes()))
                for f in sorted(glob.glob(f"/runs/{sweep}/*/PieceNet.bin"))}
    if not data:
        data = Path(vol_path).read_bytes()
    return {"": _score_real_model(read_pnet(data))}


def _print_real(scores):
    for group, r in scores.items():
        missed = f"; NOT LOCATED: {', '.join(r['not_located'])}" if r["not_located"] else ""
        print(f"\n{group}: {r['wrong']} wrong squares of {r['squares']} ({r['boards']} boards located{missed})")
        worst = [(c, w, n) for c, (w, n) in r["per_class"].items() if w]
        print("  per class (wrong/total): " + ", ".join(f"{c} {w}/{n}" for c, w, n in sorted(worst, key=lambda t: -t[1])))
        print("  confusions (expected->got): " + ", ".join(f"{k} x{v}" for k, v in r["confusions"].items()))


def make_configs(sweep):
    cfgs = [dict(BASE_CFG, sweep=sweep, id="baseline", optim="adam_legacy", size="small", aug="off", label_smoothing=0.0)]
    for size in ("small", "full"):
        for aug in ("off", "mild"):
            for ls in (0.0, 0.05, 0.1):
                cfgs.append(dict(BASE_CFG, sweep=sweep, size=size, aug=aug, label_smoothing=ls))
    return cfgs


@app.local_entrypoint()
def score(bin: str = "", vol_path: str = "", data_dir: str = DATA_DIR):
    data = Path(bin).read_bytes() if bin else b""
    r = score_bin.remote(data, vol_path, data_dir)
    print(json.dumps({k: v for k, v in r.items() if k != "heldout_confusion"}, indent=1))
    print(f"held-out accuracy {r['heldout_acc']:.4f}   seen accuracy {r['seen_acc']:.4f}")


@app.local_entrypoint()
def score_real(bin: str = "", vol_path: str = "", sweep: str = ""):
    """Wrong squares per group and per class on the real screenshots (volume etude-piecenet-data, /real-v1)."""
    if not (bin or vol_path or sweep):
        raise SystemExit("give --bin <PieceNet.bin>, --vol-path <path in the runs volume> or --sweep <sweep name>")
    r = score_real_bin.remote(Path(bin).read_bytes() if bin else b"", vol_path, sweep)
    if not r or not any(r.values()):
        raise SystemExit("no real-screenshot crops (or no PieceNet.bin found); upload crops with "
                         "`modal volume put etude-piecenet-data <dir> /real-v1`")
    for name, scores in r.items():
        print(f"\n=== {name or bin or vol_path} ===")
        _print_real(scores)


@app.local_entrypoint()
def parity(bin: str, out: str, data_dir: str = DATA_DIR):
    crops, probs, labels = export_parity.remote(Path(bin).read_bytes(), data_dir)
    os.makedirs(out, exist_ok=True)
    Path(f"{out}/parity.u8").write_bytes(crops)
    Path(f"{out}/parity_probs.f32").write_bytes(probs)
    print(f"wrote parity.u8 ({len(crops)} B) and parity_probs.f32 ({len(probs)} B) to {out}; labels {labels}")


@app.local_entrypoint()
def sweep(name: str = "", only: str = "", data_dir: str = DATA_DIR):
    name = name or time.strftime("sweep-%Y%m%d-%H%M")
    cfgs = [dict(c, data_dir=data_dir) for c in make_configs(name)]
    if only == "smoke":  # a few seconds of training to check the pipeline end to end (works on CPU too)
        cfgs = [dict(BASE_CFG, sweep=name, id="smoke", size="tiny", limit=2600, epochs=2, aug="mild",
                     label_smoothing=0.05, data_dir=data_dir)]
    elif only:
        cfgs = [c for c in cfgs if cfg_id(c) == only]
    print(f"sweep {name}: {len(cfgs)} configs")
    t0 = time.time()
    results = list(train.map(cfgs, order_outputs=True, return_exceptions=True))
    wall = time.time() - t0
    ok = [r for r in results if isinstance(r, dict)]
    for r in results:
        if not isinstance(r, dict):
            print("FAILED:", repr(r))
    real = score_real_bin.remote(b"", "", name) if ok else {}  # groups empty unless /real-v1 exists
    for r in ok:
        r["real"] = {g: v["wrong"] for g, v in real.get(r["id"], {}).items()}
    groups = sorted({g for r in ok for g in r["real"]})
    # real wrong squares (summed over groups) first, then held-out accuracy; held-out only without /real-v1
    ok.sort(key=lambda r: (sum(r["real"].values()), -r["heldout_acc"]))
    head = f"{'config':28s} {'held-out':>9s} {'seen':>8s} {'train s':>8s}" + "".join(f" {g[:14]:>14s}" for g in groups)
    print("\n" + head + ("   (real columns: wrong squares)" if groups else ""))
    for r in ok:
        print(f"{r['id']:28s} {r['heldout_acc']:9.4f} {r['seen_acc']:8.4f} {r['train_s']:8.0f}"
              + "".join(f" {r['real'].get(g, -1):14d}" for g in groups))
    gpu_s = sum(r["train_s"] + r["load_s"] for r in ok)
    print(f"\nwall clock {wall:.0f}s, GPU time about {gpu_s / 3600:.2f} h (train+load, L4)")
    if ok:
        print(f"best: {ok[0]['path']}/PieceNet.bin  (volume etude-piecenet-runs)")
