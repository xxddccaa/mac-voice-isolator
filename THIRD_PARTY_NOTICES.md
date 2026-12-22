# Third-party notices

Mac Voice Isolator's own code is MIT licensed (see [LICENSE](LICENSE)). The build
downloads, and release builds include, the following third-party components.

| Component | Used for | License |
|---|---|---|
| [libASPL](https://github.com/gavv/libASPL) v3.1.2 | Virtual microphone driver framework | MIT, Copyright (c) Victor Gaydov and contributors |
| [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) v2.0.3 | Streaming model runtime (C API, static libraries) | Apache-2.0 |
| [ONNX Runtime](https://github.com/microsoft/onnxruntime) (bundled in sherpa-onnx) | Neural network inference | MIT, Copyright (c) Microsoft Corporation |
| [DPDFNet](https://github.com/ceva-ip/DPDFNet) (`dpdfnet2_48khz_hr.onnx`) | Background noise removal model | Apache-2.0 |
| [VoxLock](https://github.com/arbazsiddiqui/voxlock) (`enroll.onnx`, `chunk_int8.onnx`) | Target-speaker voice isolation model | Apache-2.0 |
| [3D-Speaker CAM++](https://www.modelscope.cn/models/iic/speech_campplus_sv_zh_en_16k-common_advanced) (`speaker-campplus.onnx`, distributed by sherpa-onnx) | Local speaker verification | Apache-2.0 |
| `sherpa-onnx-c-api.h` (vendored in `App/Sources/CSherpaOnnx`) | C API header | Apache-2.0 |

The optional `--with-lite` build also includes:

| Component | Used for | License |
|---|---|---|
| [GTCRN](https://github.com/Xiaobin-Rong/gtcrn) (`gtcrn_simple.onnx`, distributed by sherpa-onnx) | 16 kHz noise suppression | MIT, Copyright (c) 2024 Rong Xiaobin |
| [VoxLock Distill x5](https://huggingface.co/YamiSukkehirho/voxlock-distill/tree/5fe7d0f22e05d0dea42c1283dcecd426d847d497/x5-fd64x4-h128) (`enroll_fp16.onnx`, `chunk_q8_mask.onnx`) | Distilled VoxLock target-speaker extraction. This project appends sherpa-onnx metadata to both files, without changing the graph or weights. | Apache-2.0; see VoxLock attribution below |
| [CAM++ zh+en FP16](https://huggingface.co/ldov/campplus-zh-en-onnx/tree/caddac1b1c1abfbd7471b801162919a692a67b76) (`campplus_zh_en_fp16.onnx`) | 3D-Speaker CAM++ converted by ldov | Apache-2.0 |

## VoxLock NOTICE

```
VoxLock
Copyright 2026 Arbaz Siddiqui

The VoxLock model weights are fine-tuned from the REAL-TSE tfmap_context_causal_100 baseline checkpoint, trained by
Ke Zhang and released through the REAL-TSE WeSep project (https://github.com/REAL-TSE/wesep-real-tse). Ke Zhang has
confirmed that the inference code he wrote and the parameters he trained are available under Apache-2.0. This
notice is attribution only and does not imply endorsement by the REAL-TSE organizers.
```

Full license texts: [MIT](https://opensource.org/license/mit),
[Apache-2.0](https://www.apache.org/licenses/LICENSE-2.0).

## GTCRN license

```
MIT License

Copyright (c) 2024 Rong Xiaobin

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
