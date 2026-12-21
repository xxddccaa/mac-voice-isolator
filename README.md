<p align="center"><img src="docs/icon.png" width="112" height="112" alt="Mac Voice Isolator"></p>

# Mac Voice Isolator · 微信输入法免按键听写

在 Mac 上把普通麦克风变成一个带降噪和声纹过滤的虚拟麦克风。用微信输入法时，可以手动按住快捷键听写，也可以打开「免按键听写」：点进输入框，直接说话，停顿后自动结束。**不需要唤醒词。**

这是 [Ilir Hushi 的 Mac Voice Isolator](https://github.com/ilirhushi/mac-voice-isolator) 的非官方分支，增加了中文界面、CAM++ 声纹核验、听写首尾测试和微信输入法控制。与微信、腾讯及原作者无隶属关系。**上游发行包不包含这些改动**，请从本仓库源码构建。

This unofficial fork adds local speaker verification and optional hands-free WeType dictation to the upstream macOS virtual microphone. The interface is in Chinese. It filters audio locally; the receiving application performs transcription.

## 安装和升级

- Apple Silicon Mac，macOS 13 或更新版本；免按键听写需要 **macOS 14.2+**。
- 使用带 macOS 14.2 或更新 SDK 的 Xcode 或 Command Line Tools，Swift 5.9+。首次构建需要联网下载依赖和模型。
- 应用与上游共用名称、设备、设置和声音样本。安装会替换原有应用和驱动，并重启系统音频服务，请先结束通话。安装脚本用 `sudo` 写入系统音频驱动目录；运行前请先检查脚本。应用在本机临时签名，未经过 Apple 公证。

```bash
git clone https://github.com/xxddccaa/mac-voice-isolator.git
cd mac-voice-isolator
scripts/build.sh
scripts/install.sh
```

升级时在仓库目录依次运行 `git pull --ff-only`、`scripts/build.sh` 和 `scripts/install.sh`。重新构建后，macOS 可能要求重新授权。卸载用 `scripts/uninstall.sh`，它同时删除共享的声音样本和设置，并重启系统音频服务。

## 第一次听写

1. 允许麦克风访问。在菜单栏选择真实麦克风，例如 USB 麦克风。若 macOS 也开启了「语音突显」，先改为「标准」以免重复过滤。
2. 在「双重过滤」下录入 12 秒自己的声音。尽量使用日常说话的距离和音量。已有样本可直接试音，换麦克风后建议重录。
3. 在**微信输入法**的语音设置里把音源设为 **Voice Isolator Microphone**，而不是物理麦克风。先用手动听写确认连接。双重过滤有延迟，手动模式可先试说完等约 1 秒再松键。
4. 可选：将微信的「按住说话」设为单次按住左 Command（部分外接键盘为左 Win）。打开「免按键听写」，根据系统提示授予本应用「辅助功能」权限，再打开开关。切到微信输入法并点进普通可编辑输入框。
5. 检测到通过核验的语音后，应用模拟按住左 Command，等微信开始收音再送出缓存的句首。停顿时间可选 0.8、1.2（默认）、2 秒。计时包含对输出尾音的等待，**从实际停嘴到文字提交可能更久**。每次自动按键最长 55 秒。

免按键默认关闭，锁屏、休眠或重启后需手动重新开启。关闭后仍能用原来的按键听写。没有合适的微信输入框时，免按键模式停止采集；切换输入框会中断当前会话。某些编辑器不提供可用的辅助功能信息，请改用手动听写。

## 过滤方式和功耗

| 模式 | 处理过程 | 注意事项 |
| --- | --- | --- |
| 不筛人声 | 可选 DPDFNet 降噪 | 不区分说话人，不需要样本。 |
| 仅提取 | 可选降噪 → VoxLock 提取目标声音 | 需要样本。模型过载暂停时可能传出其他声音。 |
| 双重过滤 | 可选降噪 → VoxLock → CAM++ 声纹核验 | 需要样本。未通过核验、声纹模型不可用或过载时静音；声纹判断本身保留约 480 毫秒音频。 |

关闭应用的总开关会让虚拟麦克风**静音**，不会直通原声。声纹相似度不是概率；标准门槛 0.35，漏掉自己的话可试 0.25，容易混入旁人可试 0.45。降噪分块默认 40 毫秒，不等于整条链路的延迟。

免按键模式在合适的输入框中会持续使用麦克风。长时间安静时暂停人声提取和声纹核验，继续检测输入；噪声或其他人说话可能让模型保持工作。使用电池或不需要时可关掉免按键。普通模式按虚拟麦克风的使用情况启停，录入和本机试音除外。

## 隐私及限制

- 录入的 12 秒**音频本身**以未加密的 48 kHz 浮点样本保存在 `~/Library/Application Support/VoiceIsolator/voice-sample-48k.f32`。可从录入窗口删除。日常听写缓冲只保存在内存。不要将个人录音、输入法配置或包含隐私的日志附在 issue 中。
- 降噪、提取和声纹核验在本机运行。文字识别由微信输入法等接收方负责，其网络和数据处理方式不受本应用控制。
- 免按键会只读检查微信输入法的音源和快捷键设置，使用辅助功能判断焦点并模拟按键。按微信输入法 3.0.4 的设置格式实现，不是官方接口。无法确认配置时不启用；其他版本、快捷键或输入框可能不兼容。
- 声纹过滤不能判断你在对谁说话，也不是身份认证。多人重叠、回声、很短的词和轻声都可能造成误判。与人交谈前请关掉免按键，避免说话时同时操作组合键。
- 虚拟麦克风是共享音频设备。应用会检查是否有其他读取者，但无法提供驱动级独占保证。开会、直播或切换到其他录音程序前请关闭免按键。

## 代码和测试

`Driver/` 是基于 libASPL 的 CoreAudio 虚拟设备。`App/` 是 SwiftUI 菜单栏应用，使用 C 实时音频回调和 sherpa-onnx。`scripts/fetch-deps.sh` 下载构建依赖和模型；仓库不包含声音样本、模型权重或构建产物。

```bash
bash scripts/test.sh                    # 环形缓冲、声纹门、听写状态及模拟微信配置，无需麦克风
scripts/fetch-deps.sh
(cd App && swift test)                  # 需完整 Xcode，包含实时模型测试
```

## 许可

保留原项目的 [MIT 许可证及作者声明](LICENSE)。第三方库、模型和归属信息见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
