# Train PieceNet on Modal

The Swift tool renders the training images. Modal trains the network on a GPU. The network and the `PieceNet.bin`
format do not change, so any result drops straight into `mac/Packages/BoardVision`.

Needs the `modal` CLI (logged in, with a payment method on the workspace for GPU runs) and a lila piece directory
(`public/piece` from https://github.com/lichess-org/lila). Piece sets are only read as data.

The first dataset was dumped from lila commit `7170e95cab984e2f91b3a439463797754fe1a515`. The dump writes the lila and
etude SHAs into `meta.json` when you set `LILA_GIT_SHA` and `ETUDE_GIT_SHA`, so a dataset can be reproduced.

## 1. Dump the dataset

```
cd mac/Tools/TrainBoardModel
swift build -c release
LILA_GIT_SHA=<lila sha> ETUDE_GIT_SHA=$(git rev-parse HEAD) \
  .build/release/TrainBoardModel dump <lila>/public/piece /tmp/etude-dump-XXXX 40000 4000
```

Arguments: `<lilaPieceDir> <outDir> <perClass> <shardPerClass> [seedBase=1000]`. This writes 10 shards of 4000 per class
(52,000 samples, 640 MB each), `heldout.*` and `seen.*` (same seeds and sets as `train-cnn`) and `meta.json`.
Shard `k` uses seed `seedBase + 1000*k`. It runs at about 1,250 samples/s, so the 520k dump takes about 7 minutes.
Dump into a `/tmp` directory, not the repo.

## 2. Upload

```
modal volume put etude-piecenet-data /tmp/etude-dump-XXXX /v1
```

## 3. Check the format and the baseline

```
cd modal
ETUDE_GPU=none modal run train_sweep.py::score --bin ../../../Packages/BoardVision/Sources/BoardVision/Resources/PieceNet.bin
```

This scores any PNET file on held-out and seen. `ETUDE_GPU=none` is only for scoring and parity (they run on CPU).
Training needs the default `L4`.

## 4. Sweep

```
modal run train_sweep.py::sweep --only smoke      # a few seconds, checks the pipeline
modal run train_sweep.py::sweep --only baseline   # the current Swift recipe
modal run train_sweep.py::sweep --name my-sweep   # 13 configs, prints a leaderboard
```

The 13 configs are the baseline (Adam without bias correction, as in the Swift trainer) plus label smoothing
0 / 0.05 / 0.1, GPU augmentation off / mild, and dataset small (2 shards, 10 epochs) / full (10 shards, 6 epochs), all
with AdamW and cosine decay. Each run writes `/<sweep>/<config>/{metrics.json,ckpt.pt,PieceNet.bin}` to the
`etude-piecenet-runs` volume. Accuracies are measured on the weights after a float16 round trip, which is what the app
loads. Held-out is synthetic (piece set chessnut) and is not a substitute for real screenshots.

## 5. Pick and ship

```
modal volume get etude-piecenet-runs /<sweep>/<config>/PieceNet.bin /tmp/PieceNet.bin
cp /tmp/PieceNet.bin mac/Packages/BoardVision/Sources/BoardVision/Resources/PieceNet.bin
```

Then regenerate the parity fixtures from the new file, and run `swift test` in `mac/Packages/BoardVision`:

```
ETUDE_GPU=none modal run train_sweep.py::parity --bin <new PieceNet.bin> --out ../../../Packages/BoardVision/Tests/BoardVisionTests/Fixtures/Parity
```

`testPieceNetParity` compares the Swift network to PyTorch on 32 crops (max difference must be under 1e-3). The
committed fixtures match the shipped weights.

When done, delete the local dump and lila checkout.
