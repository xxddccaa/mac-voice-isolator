# 模型怎么选：Mac 上只把自己的声音送给微信输入法

**建议先在日常工位试轻量方案，保留标准方案作对照。** 轻量方案主要省计算，不保证每次更准。风扇声很重、远离麦克风或发现尾字变少时，先切回标准比较。两套方案都不负责转文字，微信输入法仍接收连续音频。

| 方案 | 环境降噪 | 目标人声提取 | 声纹核验 | 权重总量 |
| --- | --- | --- | --- | ---: |
| 标准（默认） | DPDFNet2 48 kHz | VoxLock 1.1.1 INT8 | CAM++ FP32 | 117.96 MB |
| 轻量 | GTCRN 16 kHz | VoxLock Distill x5 Mask | CAM++ FP16 | 31.24 MB |

按十进制 MB 统计四个 ONNX 文件。人声提取包含注册和流式两个文件。轻量权重少约 73.5%，但供切换的安装包同时带有两套权重，共 149.21 MB，另有可执行文件等。这个数字不是内存或耗电量。

**实验记录**：[2026-12-21 · 目标人声提取、降噪、声纹、误触发和实时处理链](experiments/2026-12-21/README.md)。包含不如基线和无法加载的候选、逐条指标、原生复测脚本与已知限制。该轮 20 组普通话办公室混音中，标准方案错 77/257 字，轻量错 64/257 字；仍有 4 句变差，且不是微信实测。

**先选环节，再选模型。** 三个开关决定音频经过哪几步，三项模型决定每一步用哪套权重。只核验时不加载 VoxLock；只提取时不加载 CAM++。相同的 14 秒合成输入，轻量全开首次有声 890 ms，只核验为 620 ms，但后者不能分离同时开口的两个人。这里测的是输出音频，不是微信出字，详见[八种链路的原生回放](experiments/2026-12-21/chains.csv)。

## 怎样在自己的工位比较

1. 使用 `scripts/build.sh --with-lite` 构建，按[安装说明](../README.md#安装和升级)安装。常规构建不下载、不打包轻量权重。现有 `deps-2026.12` 备份只对应标准版，不会作为自动下载源。
2. 结束手动收音，关闭「免按键听写」。菜单栏选择同一支 USB 麦克风，打开人声提取和声纹核验，固定系统模式和软件降噪。建议先用门槛 0.35、降噪分块 40 ms，保持输出增益和说话距离一致。不要每换一套模型就重录声纹。
3. 打开「本机试音或重新录入…」→「本机试音」，切换「模型方案」。模型要先加载，待上次音量消退再说。先独说，再安静 3 秒重复；然后在对方知情同意下试旁人独说、两人同时开口。观察核验状态和过滤后音量。这里不保存录音，也不向虚拟麦克风输出。
4. 结束试音，用「听写对比测试…」读“七点出发，八点到站，九点开会。”先用「首尾时间」排除松键过早；再用「链路对比」依次试全开、关降噪、再关提取，每行只改一个环节。想比较系统降噪时改用「降噪对比」，同一轮不换人声方案，按每行记录的实际模式判断，提示中途发生切换的行要重测。
5. 最后再开免按键，在普通输入框里试短句、停顿和长句。每套方案至少重复几轮，交换先后顺序。记录漏首、漏尾、本人整句被挡、旁人误触发及等待时间，不要提交真实语音或输入框内容。切换时先关免按键，选完再手动打开。

## 哪个模型在做什么

```text
物理麦克风 → 系统麦克风模式 → 48 kHz 单声道 → 可选软件降噪
    ├─ 提取 + 核验：VoxLock → CAM++ → 不匹配则静音
    ├─ 仅核验：连续转为 16 kHz → CAM++ → 不匹配则静音
    ├─ 仅提取：VoxLock → 不核验
    └─ 都关闭：不区分说话人
四条路径 → 48 kHz 输出、增益与限幅 → 虚拟麦克风 → 微信输入法转文字
```

- **自动降噪**看的是本应用收音时 `AVCaptureDevice.activeMicrophoneMode` 的实际值，不是偏好值。系统语音突显生效时绕过软件降噪，其他模式仍用软件降噪。应用不切换系统设置。苹果离线音频单元的[对照数据](experiments/2026-12-21/office-routes.csv)支持优先避免叠加，但没有验证它和控制中心的实时处理相同。
- **降噪**估计并压低空调、键盘等环境声。它不知道哪个人是你。标准方案直接在 48 kHz 工作；轻量版先连续降采样到 16 kHz，在这个采样率上做 GTCRN 和原声补偿，再连续升回 48 kHz。后者会损失高频，不适合拿来评估高保真录音。
- **提取**使用注册声音作为条件，从重叠声音中尽量保留目标。它不是给每段话标上说话人名字。只做声纹判断就像开关：一旦本人和同事同时讲话且判断通过，两个人都会被放行。
- **核验**把完整参考样本和待核验的音频片段分别编码为 192 维向量，计算余弦相似度。数值不是本人概率。首次开门要两个错开 80 ms 的 1.12 秒窗口都通过；之后每 160 ms 更新，连续安静约 320 ms 后重新确认。开启核验时，模型未就绪、核验失败或人声处理过载就静音，不把未核验音频交给微信。
- **实时调度**让提取下一块和核验上一块重叠执行。每个环节只跑一个选中的模型。降噪默认 40 ms，人声提取至少 80 ms，仅核验至少 40 ms，声纹门另保留约 480 ms。免按键模式安静约 1.6 秒后暂停提取和核验，仍做音量检测及已开启的降噪。微信开始收音、送完尾音和结束停顿另计。

## 训练、来源与未入选的模型

**录入是注册，不是重新训练。** 应用保留一份本机 48 kHz 样本，每套方案用自己的模型重新提取特征。切换不会改变原样本，日常听写也不会调整权重。原始样本的存放方式和删除入口见[隐私说明](../README.md#隐私及限制)。

| 方向 | 调研结果和上游资料 |
| --- | --- |
| 原版目标人声提取 | [VoxLock 训练说明](https://github.com/arbazsiddiqui/voxlock#training)：从 [REAL-TSE](https://github.com/REAL-TSE/wesep-real-tse) 的因果模型出发，用模拟通话、AMI 会议、长句和不同距离的录音微调。[V2](https://huggingface.co/arbazsiddiqui/voxlock/tree/main/onnx/v2) 将固定声纹相关的注意力计算移到注册阶段，减少每块重复工作，详见[变更记录](https://github.com/arbazsiddiqui/voxlock/blob/main/CHANGELOG.md)。 |
| 更小的提取模型 | [VoxLock Distill](https://huggingface.co/YamiSukkehirho/voxlock-distill/tree/5fe7d0f22e05d0dea42c1283dcecd426d847d497) 用 LibriSpeech 和 AMI 等数据，让较小的学生模型学习大模型的输出。实测 Teacher、x5 两种量化版本、x7 LongCall 和 x11。作者的英语 Krisp 基准提示小模型可能漏出更多背景话语，不应只看速度。x7 值得后续跟进，但当前运行库不兼容。 |
| 其他提取方案 | [Scicom 10M / Agent 10M](https://huggingface.co/Scicom-intl/voice-isolator-cpu)、[Open VoiceFilter Lite 0.2.0](https://pypi.org/project/open-voicefilter-lite/0.2.0/)、[DOOM Edge](https://huggingface.co/saynaai/doom-v1) 已测。部分结果旁人出字少，但本人也被挡得更多。DOOM 的模型卡另列混合许可，未随应用分发。 |
| 声纹核验 | [3D-Speaker](https://github.com/modelscope/3D-Speaker) 的[中英文 CAM++](https://www.modelscope.cn/models/iic/speech_campplus_sv_zh_en_16k-common_advanced) 为预训练模型。[ldov 的 FP16、INT8](https://huggingface.co/ldov/campplus-zh-en-onnx/tree/caddac1b1c1abfbd7471b801162919a692a67b76) 是精度转换，不是本项目重新训练。另测 [WeSpeaker](https://github.com/wenet-e2e/wespeaker) 中文 ResNet34 LM。ERes2Net、ERes2NetV2 和 [TitaNet-Small](https://catalog.ngc.nvidia.com/orgs/nvidia/teams/nemo/models/titanet_small) 只做资料调研，未列入实测排名。 |
| 环境降噪 | 实测 [DPDFNet2](https://github.com/ceva-ip/DPDFNet) 的 48/16 kHz 版和 [GTCRN](https://github.com/Xiaobin-Rong/gtcrn)。GTCRN 用分组时序卷积和循环网络压低计算量。另查了 [DeepFilterNet3](https://github.com/Rikorose/DeepFilterNet) 和 [RNNoise](https://github.com/xiph/rnnoise)，尚未用同一批音频测试。 |

## 接入新模型时先检查这些地方

- [下载脚本](../scripts/fetch-deps.sh) 固定文件、修订和 SHA-256。[x5 准备工具](../tools/prepare_voxlock_x5.py) 只为已知的两个 ONNX 文件追加 sherpa-onnx 要求的元数据；校验原件和成品，不改变计算图或权重。新文件先核实输入输出、状态形状、窗函数、步长和增益，不要靠改元数据伪装成兼容模型。分发前核对[许可和归属](../THIRD_PARTY_NOTICES.md)。
- [模型选择与缓存](../App/Sources/VoiceIsolator/Processor.swift) 同时区分声音样本、三个分项模型和人声开关。VoxLock 注册和流式提取必须配套，核验模型可独立更换。[降噪](../App/Sources/VoiceIsolator/Denoisers.swift) 要区分采样率、音频内容对齐与等数据的时间，不能假设每块输入和输出等长。
- [声纹门](../App/Sources/VoiceIsolator/VoiceGate.swift) 和[免按键状态机](../App/Sources/VoiceIsolator/HandsFreeDictation.swift) 各有时间参数。换权重、调门槛、缩短缓存请分轮测，否则无法判断是哪项影响首尾字。先用[原生基准脚本](../scripts/benchmark-profiles.sh)，再到真实输入法验证。

## 后续实验怎么记

每轮在 `docs/experiments/YYYY-MM-DD/` 留一份记录，并从本页链接。保留旧结果，不用新数字覆盖旧实验。可按以下顺序写：

1. **问题与基线**：要解决什么，基于哪个提交，改了哪个变量，哪些变量保持不变。
2. **运行条件**：芯片、系统、运行库、线程、模型修订及校验值；注册来源、抽样、混音比例、门槛、分块和是否预热。
3. **复测**：给出命令、指标定义、分母、重复次数、异常和失败候选。区分离线模拟、原生实时回放和真实输入法。
4. **决策**：哪些场景变好、哪些变差、有没有误放，为什么采用或不采用；写清未验证的猜测及下一轮应该测什么。
5. **数据**：只附允许公开的数值记录和数据源，不提交用户声音、声纹向量、私人文字、设备标识或带本机路径的日志。
