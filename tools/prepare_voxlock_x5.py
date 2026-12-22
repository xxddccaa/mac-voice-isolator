import hashlib
import sys
from pathlib import Path


def field(tag, payload):
    if len(payload) >= 128:
        raise ValueError("Expected a single-byte protobuf length")
    return bytes([tag, len(payload)]) + payload


def prepare(source, destination, role, digest):
    data = source.read_bytes()
    if hashlib.sha256(data).hexdigest() != digest:
        raise ValueError(f"Unexpected VoxLock x5 weights: {source}")
    metadata = dict(model_type="voxlock", model_role=role, version=2, sample_rate=16000,
                    n_fft=512, window_type="hann", window_length=512, hop_length=128,
                    voice_sample_seconds=3, num_freq_bins=257)
    if role == "chunk":
        metadata.update(state_shape="4,32,128", frames_per_chunk=100, output_gain=-0.5)
    entries = [field(0x72, field(0x0A, key.encode()) + field(0x12, str(value).encode()))
               for key, value in metadata.items()]
    temporary = destination.with_suffix(".part")
    temporary.write_bytes(data + b"".join(entries))
    temporary.replace(destination)


if __name__ == "__main__":
    inputs, outputs = map(Path, sys.argv[1:])
    prepare(inputs / "enroll_fp16.onnx", outputs / "enroll_fp16.onnx", "enroll",
            "ad665314a5f983aec833155b9f4415de61e44a4c70f4d51f56402b52620147a6")
    prepare(inputs / "chunk_q8_mask.onnx", outputs / "chunk_q8_mask.onnx", "chunk",
            "8716e9cfe89d92f57398c7b7fc1590f675dce67c676efca11bfd3736650698d3")
