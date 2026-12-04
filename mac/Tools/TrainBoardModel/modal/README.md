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

## 6. Score on real screenshots

`Packages/BoardVision/Tests/BoardVisionTests/Fixtures/RealBoards` (committed, openly licensed lichess piece sets) and
`RealBoardsLocal` (**local only and gitignored**: chess.com and non-open piece sets; never commit or publish it) hold real
browser screenshots with a `.json` sidecar each (`fen`, `bottom`). `testRealBoards` runs the full pipeline on them and
prints one line per image plus totals for the groups `lichess-open`, `lichess-unseen` and `chesscom`. Only
`lichess-open` is asserted; a missing `RealBoardsLocal` is skipped.

Re-dump the crops the network sees (same crop function and scales as `SquareClassifier`: 3 window scales per square) and
upload them:

```
cd mac/Packages/BoardVision
D=$(mktemp -d /tmp/etude-real-XXXX)
ETUDE_DUMP_REAL_CROPS=$D ~/.claude/bin/safe-run.sh -C $PWD --env ETUDE_DUMP_REAL_CROPS --allow-write $D -- swift test --filter testRealBoards
modal volume rm -r etude-piecenet-data /real-v1   # only when replacing an earlier upload
modal volume put etude-piecenet-data $D /real-v1
rm -rf $D
```

Each group is `<group>.u8` (uint8 NHWC 64x64x3) and `<group>.lbl` (one class id per crop, class order of `v1/meta.json`),
plus `meta.json` (image names, crops per square, aggregation, boards the locator missed). The crops of a square are
averaged as softmax probabilities and the argmax is the prediction, exactly as Swift does before the position validator.
The private volume may hold the local-only groups; do not copy them anywhere public.

```
ETUDE_GPU=none modal run train_sweep.py::score_real --bin <PieceNet.bin>        # one file
ETUDE_GPU=none modal run train_sweep.py::score_real --sweep <sweep name>        # every PieceNet.bin of a sweep
```

This prints wrong squares per group and per class and the top confusions. The sweep leaderboard adds one column per
group with real wrong squares when `/real-v1` exists and sorts by their sum first, then held-out accuracy. Re-dump and
re-upload whenever the fixtures or the crop code change; the crops depend on the board locator, so a locator change
needs a re-dump too.
