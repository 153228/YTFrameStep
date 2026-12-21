# YTFrameStep

[简体中文](#简体中文) · [English](#english)

## 简体中文

YTFrameStep 是为 iOS 版 YouTube 开发的逐帧视频观察与片段管理插件，主要用于羽毛球等运动技术的分析和学习。

**当前版本：0.3.35**

### 功能

- 逐帧向前、向后观察视频，查看当前视频帧率。
- 标记、更新片段起止端点，跳转到片段起点并暂停，按区间播放或循环片段。
- 将片段保存到本地片段库，支持名称、选手、标签、收藏与视频备注。
- 按视频、标签、选手和收藏分类，支持搜索、筛选及排序；视频卡片使用原生 SwiftUI DisclosureGroup 原地展开。
- 从播放器中的片段列表切换当前视频的片段，也可从片段库打开对应视频。
- 支持将当前画面保存到相册（受系统照片权限与播放画面状态限制）。
- 液态玻璃贴边操作面板，支持上下拖动、左右换边及手动收起。

### 安装与使用

1. 下载 Releases 中的 `YTFrameStep.dylib`，或自行编译。
2. 将插件加载到你合法取得的 iOS YouTube 应用中；具体注入、签名和侧载方式取决于设备环境。
3. 点击播放器控制区的时钟图标打开操作面板；使用逐帧按钮分析视频，标记起止位置后保存片段。
4. 从 YouTube「我的」中的片段库入口浏览、搜索和管理已保存片段。

新版液态玻璃贴边面板面向 iOS 26 及以上。编译部署目标为 iOS 17.0，但并不代表所有较早系统和 YouTube 版本都经过验证。0.3.35 是已在开发者设备测试确认的稳定基线；没有完整设备/版本兼容矩阵。

### 构建

需要 macOS、Xcode 26 或更新版本及对应的 iOS SDK。

```bash
bash build.sh
```

生成 arm64 的 `YTFrameStep.dylib`。也可以在 GitHub Actions 运行 **Build YTFrameStep**，从 Artifacts 下载构建结果。动态库临时签名不是用于任意设备直接安装的签名；需要使用与自己的注入环境相匹配的方式。

### 数据与隐私

片段、备注、标签及收藏等存储在设备本地，插件不提供自己的云端账号服务。视频封面可能通过 YouTube 图片 URL（如 `i.ytimg.com`）加载。诊断日志可通过系统分享表单手动导出，发布问题前请检查日志是否包含视频 ID、标题等个人使用信息。照片保存使用系统权限。请在重新安装宿主应用前妥善保留自己的数据。

### 已知限制

- 依赖 YouTube 内部播放器接口及视图结构，宿主更新可能导致部分功能失效。
- 原生 SwiftUI 左滑操作同时呈现含输入框的弹窗时可能短暂卡顿；此行为已在独立 SwiftUI 应用中复现，当前版本不引入人为延时或自定义动画规避。
- 视频逐帧和端点定位受媒体编码、播放器和设备行为影响，不保证适用于每一种视频。

## English

YTFrameStep is an iOS YouTube tweak for frame-by-frame video study and saved-clip organization, especially for learning sports technique.

**Current version: 0.3.35**

- Step forwards/backwards through video and inspect the frame rate.
- Mark or update clip boundaries, jump to a clip start, play a selected interval or loop it.
- Organize saved clips by video, tags, athlete and favorites; search, sort, rename and add video notes.
- Expand video groups in place with native SwiftUI DisclosureGroup.
- Access saved clips from the player or the library in YouTube's You tab.
- Save a current frame to Photos, subject to system permission and playback state.
- Use an edge-docked, draggable modular control panel.

Install by loading `YTFrameStep.dylib` into your lawfully obtained YouTube app through a compatible injection/sideloading setup. The new panel targets iOS 26 and later. Build on macOS with Xcode 26 or newer using `bash build.sh`, or download the GitHub Actions build artifact. The arm64 deployment target is iOS 17.0, not a complete compatibility claim.

Clip data is stored locally. Video thumbnails may be fetched from YouTube image URLs; diagnostic files are manually shared through the system share sheet. Check them for private details before posting. YouTube updates and media encoding differences may affect frame accuracy and feature availability. A brief native swipe-dismiss animation stutter while presenting a text-input alert has been reproduced outside the tweak; no custom workaround is included.

## Issues / 问题反馈

请注明插件版本、YouTube 版本、iOS 版本和复现步骤。请勿直接公开未经检查的完整诊断日志。 Include the affected video type and reproducible steps; redact personal information.

## License / 许可证

MIT — see [LICENSE](LICENSE). Copyright (c) 2026 153228.

Independent project; not affiliated with YouTube or Google. No YouTube IPA, signing credential, or injection tool is distributed with this repository.
