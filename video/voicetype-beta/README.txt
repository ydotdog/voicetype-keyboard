VoiceType 公测招募视频｜长消息，懒得打？

成片：renders/VoiceType-beta-vertical.mp4
规格：1080×1920，30 fps，H.264 + AAC，约 33 秒。
字幕/叙事：中文重点字幕；完整可编辑旁白见 plan.json，另附 subtitles.srt。
封面：renders/VoiceType-cover.png
发布文案：publish-caption.txt

画面来源：build 27 原生 SwiftUI 在 iOS Simulator 截图测试环境渲染的首页、词汇界面，使用演示数据。取自 2026-10-02 恢复 build 27 后生成的素材。未使用用户真实 iPhone 的画面或个人数据。
场景示意为独立动画，不代表实测的语音识别速度或准确率。
声音：zh-CN-XiaoxiaoNeural 合成普通话；本项目 audio.py 原创合成音乐和音效。音乐、音效、旁白分轨保留。

复现（macOS）：
python3 -m venv .venv
.venv/bin/pip install pillow numpy edge-tts qrcode
.venv/bin/python audio.py
.venv/bin/python render.py --stills
.venv/bin/python render.py

需要本机 FFmpeg，以及系统 Hiragino Sans GB/Avenir Next 字体。保留现有音轨可离线重渲染。prepare.py 重新配音需网络，并从原工作区复制 Simulator 截图；当前 assets 已完整包含成片所需素材。

质量记录见 evidence；自动音频检查不等同于人工试听。
