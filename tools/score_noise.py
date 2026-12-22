import csv
import io
from pathlib import Path
import re
import subprocess
import sys
import tarfile
import tempfile

import numpy as np
from rapidfuzz.distance import Levenshtein
from scipy.signal import resample_poly
import sherpa_onnx
import soundfile as sf


RATE = 16000
SPEAKERS = [f"S{number:04d}" for number in [2, 3, 4, 5, 6, 97, 98, 99, 100, 101]]


def rms(samples):
    return np.sqrt(np.mean(samples ** 2))


def clips(archive, labels):
    items = []
    with tarfile.open(archive, mode="r|gz") as source:
        for item in source:
            key = Path(item.name).stem
            if not item.isfile() or key not in labels:
                continue
            samples, rate = sf.read(io.BytesIO(source.extractfile(item).read()), dtype="float32")
            assert rate == RATE and samples.ndim == 1
            samples *= min(0.04 / rms(samples), 0.46 / np.max(np.abs(samples)))
            items.append((key, samples))
            if len(items) == 9:
                return items
    raise ValueError(f"Not enough labeled clips in {archive}")


def prepare(data, work):
    labels = {}
    for line in (data / "transcript.txt").read_text().splitlines():
        if line.strip():
            key, *words = line.split()
            labels[key] = "".join(words)
    office, rate = sf.read(data / "office.wav", dtype="float32")
    assert rate == RATE and office.ndim == 1
    corpus = {name: clips(data / f"{name}.tgz", labels) for name in SPEAKERS}
    tests = {}
    for index, speaker in enumerate(SPEAKERS):
        reference = np.concatenate([audio for key, audio in corpus[speaker][:5]])[:12 * RATE]
        assert len(reference) == 12 * RATE
        resample_poly(reference, 3, 1).astype("<f4").tofile(work / f"{speaker}-ref.f32")
        for trial, offset in enumerate((1, 5)):
            partner = SPEAKERS[(index + offset) % len(SPEAKERS)]
            target_id, target = corpus[speaker][5 + trial]
            other_id, other = corpus[partner][7 + trial]
            assert labels[target_id] != labels[other_id]
            size = max(len(target), len(other))
            target, other = (np.pad(wave, (0, size - len(wave))) for wave in (target, other))
            other *= 0.5 * rms(target) / rms(other)
            start = (2 * index + trial) * 13 * RATE
            noise = office[start:start + size]
            noise = noise * (rms(target) / rms(noise) * 10 ** (-10 / 20))
            for scene, audio in [("solo", target), ("mix", target + other), ("other", other)]:
                name = f"{speaker}-{trial}-{scene}"
                resample_poly(audio + noise, 3, 1).astype("<f4").tofile(work / f"{name}.f32")
                truth = labels[target_id] if scene != "other" else ""
                tests[name] = target_id, other_id, scene, truth
    return tests


def score(data, work):
    tests = prepare(data, work)
    runner = Path(__file__).resolve().parents[1] / "scripts/benchmark-profiles.sh"
    results = subprocess.check_output([runner, "--office", work], text=True)
    model = data / "sherpa-onnx-streaming-zipformer-small-ctc-zh-int8-2025-04-01"
    recognizer = sherpa_onnx.OnlineRecognizer.from_zipformer2_ctc(
        tokens=str(model / "tokens.txt"), model=str(model / "model.int8.onnx"), num_threads=1)
    writer = csv.writer(sys.stdout, lineterminator="\n")
    writer.writerow("target,other,scene,front,threshold,trigger,reference_chars,output_chars,errors,deletions,first_ok,last_ok".split(","))
    seen = set()
    for name, front, threshold, trigger in csv.reader(results.splitlines()):
        target, other, scene, truth = tests[name]
        samples = np.fromfile(work / f"{name}-{front}-{threshold}.out", dtype="<f4")
        stream = recognizer.create_stream()
        stream.accept_waveform(RATE, samples)
        stream.input_finished()
        while recognizer.is_ready(stream):
            recognizer.decode_stream(stream)
        text = re.sub(r"\s+", "", recognizer.get_result(stream))
        edits = Levenshtein.editops(truth, text)
        writer.writerow([target, other, scene, front, threshold, trigger, len(truth), len(text),
                         len(edits) if truth else "", sum(edit.tag == "delete" for edit in edits) if truth else "",
                         int(truth[:1] == text[:1]) if truth else "", int(truth[-1:] == text[-1:]) if truth else ""])
        assert (name, front, threshold) not in seen
        seen.add((name, front, threshold))
    assert seen == {(name, front, threshold) for name in tests for front in ("raw", "au", "gt", "au_gt", "verify", "gt_verify")
                    for threshold in ("0.25", "0.35")}


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as folder:
        score(Path(sys.argv[1]), Path(folder))
