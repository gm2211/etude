"""PieceNet in PyTorch plus reader/writer for the PNET weight file used by the BoardVision package.

File format (all little endian): "PNET", u32 version 1, u32 tensor count 12, 12 x u32 element counts,
then every tensor as float16 in order conv0w, conv0b, ..., conv3w, conv3b, fc1w, fc1b, fc2w, fc2b.
Conv weights are stored HWIO [3, 3, cin, cout]; dense weights as [in, out] row-major.
The dense input is flattened in (h, w, c) order, so the NCHW activations are permuted to NHWC before flatten.
"""
import struct

import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F

CHANNELS = [3, 48, 96, 128, 192]
FLAT = 4 * 4 * 192
HIDDEN = 256
CLASSES = 13
CLASS_LABELS = ["empty", "wP", "wN", "wB", "wR", "wQ", "wK", "bP", "bN", "bB", "bR", "bQ", "bK"]


class PieceNet(nn.Module):
    def __init__(self, dropout: float = 0.3):
        super().__init__()
        self.convs = nn.ModuleList([nn.Conv2d(CHANNELS[i], CHANNELS[i + 1], 3, padding=1) for i in range(4)])
        self.fc1 = nn.Linear(FLAT, HIDDEN)
        self.fc2 = nn.Linear(HIDDEN, CLASSES)
        self.dropout = nn.Dropout(dropout)
        self.reset_parameters()

    def reset_parameters(self):
        # He normal weights, zero biases: same as the Swift trainer.
        for m in list(self.convs) + [self.fc1, self.fc2]:
            nn.init.kaiming_normal_(m.weight, mode="fan_in", nonlinearity="relu")
            nn.init.zeros_(m.bias)

    def forward(self, x):
        """x: uint8-derived float tensor [B, 3, 64, 64] already scaled to v/255 - 0.5. Returns logits."""
        for conv in self.convs:
            x = F.max_pool2d(F.relu(conv(x)), 2)
        x = x.permute(0, 2, 3, 1).flatten(1)  # (h, w, c) order, matches the Swift flatten
        x = self.dropout(F.relu(self.fc1(x)))
        return self.fc2(x)


def ordered_tensors(model: PieceNet):
    """Tensors in file order, converted to the file layout (numpy float32)."""
    out = []
    for conv in model.convs:
        out.append(conv.weight.detach().float().cpu().permute(2, 3, 1, 0).contiguous().numpy())  # OIHW -> HWIO
        out.append(conv.bias.detach().float().cpu().numpy())
    out.append(model.fc1.weight.detach().float().cpu().t().contiguous().numpy())  # [out,in] -> [in,out]
    out.append(model.fc1.bias.detach().float().cpu().numpy())
    out.append(model.fc2.weight.detach().float().cpu().t().contiguous().numpy())
    out.append(model.fc2.bias.detach().float().cpu().numpy())
    return out


def expected_sizes():
    sizes = []
    for i in range(4):
        sizes += [9 * CHANNELS[i] * CHANNELS[i + 1], CHANNELS[i + 1]]
    return sizes + [FLAT * HIDDEN, HIDDEN, HIDDEN * CLASSES, CLASSES]


def write_pnet(model: PieceNet) -> bytes:
    tensors = ordered_tensors(model)
    data = bytearray(b"PNET")
    data += struct.pack("<II", 1, len(tensors))
    for t in tensors:
        data += struct.pack("<I", t.size)
    for t in tensors:
        data += t.astype("<f2").tobytes()
    return bytes(data)


def read_pnet(data: bytes) -> PieceNet:
    assert data[:4] == b"PNET", "bad magic"
    version, count = struct.unpack_from("<II", data, 4)
    assert version == 1 and count == 12, (version, count)
    sizes = list(struct.unpack_from("<12I", data, 12))
    assert sizes == expected_sizes(), sizes
    offset = 12 + 4 * count
    assert len(data) == offset + 2 * sum(sizes), "bad file length"
    arrays = []
    for n in sizes:
        arrays.append(np.frombuffer(data, dtype="<f2", count=n, offset=offset).astype(np.float32))
        offset += 2 * n
    model = PieceNet()
    with torch.no_grad():
        for i, conv in enumerate(model.convs):
            cin, cout = CHANNELS[i], CHANNELS[i + 1]
            w = torch.from_numpy(arrays[2 * i].reshape(3, 3, cin, cout)).permute(3, 2, 0, 1)  # HWIO -> OIHW
            conv.weight.copy_(w)
            conv.bias.copy_(torch.from_numpy(arrays[2 * i + 1]))
        model.fc1.weight.copy_(torch.from_numpy(arrays[8].reshape(FLAT, HIDDEN)).t())
        model.fc1.bias.copy_(torch.from_numpy(arrays[9]))
        model.fc2.weight.copy_(torch.from_numpy(arrays[10].reshape(HIDDEN, CLASSES)).t())
        model.fc2.bias.copy_(torch.from_numpy(arrays[11]))
    return model.eval()


def fp16_roundtrip(model: PieceNet) -> PieceNet:
    """What the app would load: the same weights after a trip through the float16 file."""
    return read_pnet(write_pnet(model))


def prepare(u8_nhwc):
    """uint8 [B, 64, 64, 3] tensor (any device) -> float [B, 3, 64, 64] scaled to v/255 - 0.5 (channels_last layout)."""
    return u8_nhwc.permute(0, 3, 1, 2).float() / 255.0 - 0.5


@torch.no_grad()
def evaluate(model: PieceNet, x_u8, y, batch: int = 500):
    """fp32 evaluation. Returns (accuracy, per_class_accuracy list, confusion [true][pred] list of lists)."""
    model.eval()
    conf = torch.zeros(CLASSES, CLASSES, dtype=torch.long, device=y.device)
    for i in range(0, len(y), batch):
        logits = model(prepare(x_u8[i : i + batch]))
        pred = logits.argmax(1)
        idx = y[i : i + batch] * CLASSES + pred
        conf += torch.bincount(idx, minlength=CLASSES * CLASSES).view(CLASSES, CLASSES)
    conf = conf.cpu()
    total = conf.sum().item()
    acc = conf.diag().sum().item() / total
    per_class = [conf[c, c].item() / max(1, conf[c].sum().item()) for c in range(CLASSES)]
    return acc, per_class, conf.tolist()
