# WindowsHelper preview · Windows 预览版

WindowsHelper 0.2.0-preview.2 is a portable Windows 11 host for MacHelper JavaScript source extensions.\
WindowsHelper 0.2.0-preview.2 是适用于 Windows 11 的便携版宿主程序，可以运行 MacHelper 的 JavaScript 源码扩展。

## Try it · 使用步骤

1. Extract the complete ZIP for your processor, keep the files together and launch `WindowsHelper.exe`.\
   根据处理器架构选择 ZIP，完整解压后保留同一目录下的全部文件，打开 `WindowsHelper.exe`。
2. In **AI Connection**, choose a provider, click **Test Connection** to send a sample, then **Save**.\
   在**AI 连接**中选择服务，点击**测试连接**发送示例，成功后点击**保存**。
   - For ChatGPT, install a supported signed Windows Codex executable and choose **Sign in with ChatGPT** in WindowsHelper. Complete the browser flow inside Windows.\
     如使用 ChatGPT，请安装受支持、具有有效签名的 Windows 版 Codex，在 WindowsHelper 中点击**使用 ChatGPT 登录**，在 Windows 浏览器中完成授权。
   - For Ollama or LM Studio, start the server inside Windows and enter a loaded model ID.\
     如使用 Ollama 或 LM Studio，请在 Windows 内启动服务，填写已加载的模型 ID。
   - For an API service, provide the developer key and model ID. Requests may incur charges.\
     如使用 API 服务，请填写开发者密钥和模型 ID。请求可能产生费用。
3. Open **Extensions → Marketplace**, choose a tool, review the requested permissions and install it. New tools start disabled. Choose **Enable** after review.\
   在**扩展 → 扩展市场**中选择工具，核对所需权限后安装。新工具默认停用。确认后点击**启用**。
4. In **General**, enter “Does this computer come with a keyboard?”, select “come with” and click the translation tool.\
   在**通用**页面输入“Does this computer come with a keyboard?”，选中“come with”，再点击翻译工具。
   For other applications, keep WindowsHelper running, select text and choose a tool in the automatic toolbar. If a selection gesture is missed, **Ctrl + Alt + T** is an optional shortcut.\
   在其他应用中使用时，请保持 WindowsHelper 运行，选中文字后直接点击自动弹出的工具栏。偶尔未识别到划词时，可按 **Ctrl + Alt + T**。
5. Translation is read-only and can include a full sentence when the source exposes enough context.\
   翻译是只读操作，原应用能提供足够上下文时，结果可包含整句翻译。
   Polish shows a preview and requires **Apply** to change text. Use **Copy** if Windows cannot verify the original selection.\
   润色会先显示预览，只有点击**应用**才会修改文字。如果 Windows 无法核实原选区，请使用**复制**。

**OnlineSubtitle** requires a compatible, separately installed Chrome or Edge companion. Review the listed browser and extension ID before clicking **Allow Browser Companion**.\
**OnlineSubtitle** 需要另行安装兼容的 Chrome 或 Edge 浏览器扩展。点击**允许浏览器配套扩展**前，请核对显示的浏览器和扩展 ID。

This registers a native messaging host for the current Windows user. Revoke that permission before moving or removing the portable program.\
授权后程序将为当前 Windows 用户注册本机消息服务。移动或删除便携版前，请先撤销该权限。

The toolbar supports dragging, double-clicking, Shift-clicking, Shift with navigation keys, and Ctrl+A in compatible controls. It samples gesture states without collecting typed characters. Very short gestures may be missed. Press Ctrl or Escape to dismiss the idle toolbar. A stale selection blocks the tool click.\
在兼容控件中可拖选、双击、按住 Shift 点击、按 Shift 加导航键或按 Ctrl+A 全选。程序只检测手势状态，不收集输入字符。极短的手势可能漏检。按 Ctrl 或 Esc 可隐藏待选工具栏。若原选区已变化，点击工具不会发送请求。

## Local data and limits · 本地数据与限制

- The data folder is `%LOCALAPPDATA%\LocalAIBaseTools\WindowsHelper`. Provider and model preferences go in `connection.json`, approvals and tool settings in `approvals.json`, and editable source in `Extensions`.\
  数据目录为 `%LOCALAPPDATA%\LocalAIBaseTools\WindowsHelper`。服务和模型偏好保存在 `connection.json`，授权和工具设置保存在 `approvals.json`，可编辑的源码保存在 `Extensions`。
- Entered API keys stay in memory for the session. Windows needs its own AI connection and does not inherit Mac logins.\
  输入的 API 密钥仅在当前进程的内存中保留。Windows 需要独立配置 AI 连接，无法自动沿用 Mac 登录状态。
- Use **Reload** after editing a package. A changed source digest invalidates the prior approval. Removing an extension retains a source backup in the data folder.\
  编辑扩展包后请点击**重新加载**。源码摘要变化后旧授权失效。移除扩展时，数据目录会保留一份源码备份。
- Cross-app selection uses Windows UI Automation. Direct replacement is limited to verified Unicode Win32 EDIT controls and the built-in text box. There is no automatic clipboard capture or simulated paste.\
  跨应用划词使用 Windows UI Automation。直接替换仅支持可核实的 Unicode Win32 EDIT 控件及内置输入框。程序不会自动读取剪贴板或模拟粘贴。
- This unsigned preview excludes macOS Swift workers, website discovery and dedicated Poe, GitHub Copilot and DeepSeek account login flows. Poe and DeepSeek have API routes.\
  此预览版尚未签名，未移植 macOS Swift 工作进程、网站本机发现以及 Poe、GitHub Copilot 和 DeepSeek 的专用账号登录流程。Poe 和 DeepSeek 可通过 API 连接。

## Interface boundaries · 接口边界

Both hosts use the services, records, enums and callbacks generated from `Shared/host-services.json`. Native permission checks and editor state stay in each host. Shared AI routes and limits come from `Shared/ai.json`. The JavaScript package format and worker messages stay compatible with the existing extensions.
两个宿主都使用同一份 `Shared/host-services.json` 生成的服务接口、数据结构、枚举和回调。各系统分别管理原生权限检查和编辑器状态。共用的 AI 连接方式和限制来自 `Shared/ai.json`。现有 JavaScript 扩展包格式和工作进程消息保持兼容。

- `IExtensionLifecycle`, `IExtensionSettings` and `IExtensionMarketplace` cover installation, review and changes to tools. `IExtensionCommands` and `ICompanionCommands` separate user actions from authorized browser requests. Both use `IWorkerService` after permission checks.
  `IExtensionLifecycle`、`IExtensionSettings` 和 `IExtensionMarketplace` 负责扩展安装、审核与管理。`IExtensionCommands` 和 `ICompanionCommands` 分别处理用户操作和已授权的浏览器请求。两者都在权限校验后调用 `IWorkerService`。
- `Worker` runs Jint in a subprocess with execution and message limits. A separate process alone does not guarantee sandboxing. The generated bootstrap preserves `MacHelper.define`, `readText`, `settings`, `ai.transform` and progress callbacks.\
  `Worker` 在子进程中运行 Jint，限制执行和消息大小。单独的进程本身无法保证沙盒隔离。生成的初始化脚本保留原有的扩展注册、资源读取、设置、AI 调用及进度回调接口。
- `ISelectionService` keeps window handles and edit validation inside Windows. `ISelectionPresentation` presents the toolbar and preview. `IAnswerService` provides connection testing and answer-only text processing.
  `ISelectionService` 将窗口句柄和编辑校验保留在 Windows 内部。`ISelectionPresentation` 负责工具栏和预览。`IAnswerService` 负责连接测试和仅返回文本的 AI 请求。

## Reproduce the checks · 复现检查

From the repository root, use the .NET 9 SDK and a running Parallels VM named Windows 11 with Parallels Tools.\
在仓库根目录使用 .NET 9 SDK，并启动名为 Windows 11、装有 Parallels Tools 的虚拟机。

```sh
python3 scripts/generate-host-services.py --check
dotnet restore WindowsHelper --locked-mode
python3 scripts/generate-worker-bootstrap.py --check
python3 scripts/check-windows-providers.py
python3 scripts/test-windows-vm.py --rid win-arm64 --online
python3 scripts/test-windows-vm.py --rid win-x64 --online
```

Use `--build-only` to produce an archive in `dist/` without starting guest tests. A VM run creates a fresh folder under `%LOCALAPPDATA%\LocalAIBaseTools\TestRuns` and prints its path.\
使用 `--build-only` 可仅在 `dist/` 生成压缩包。虚拟机测试会在 `%LOCALAPPDATA%\LocalAIBaseTools\TestRuns` 内新建独立目录并输出路径。

Run `python3 scripts/test-worker-contract.py <run-id> --marketplace` with the printed 32-character directory name to compare 21 decoded protocol messages against the installed MacHelper worker. Delete only that test folder after comparison.\
用输出的 32 位目录名替换 `<run-id>`，运行 `python3 scripts/test-worker-contract.py <run-id> --marketplace`，即可与本机安装的 MacHelper 工作进程对比 21 条解码后的协议消息。比较结束后可单独删除该测试目录。

The suite uses disposable editors, simulated AI responses and synthetic browser messages. The online option additionally downloads the published sources inside the VM and checks their hashes. Account sign-in and live browser playback require separate tests.\
测试使用临时编辑框、模拟 AI 响应和合成的浏览器消息。在线选项还会在虚拟机内下载并校验线上源码。真实账号登录及浏览器视频播放需要另行验证。

### Interactive checks · 交互测试

Run the ARM64 preview from `%USERPROFILE%\Downloads\WindowsHelper-0.2.0-preview.2-arm64` in the guest. Enable Translation, Polish-input and OnlineSubtitle, with Simplified Chinese as the translation target. Use the commands below from the Mac.\
在虚拟机中从 `%USERPROFILE%\Downloads\WindowsHelper-0.2.0-preview.2-arm64` 运行 ARM64 预览版，启用 Translation、Polish-input 和 OnlineSubtitle，把翻译目标设为简体中文。以下命令在 Mac 上执行。

- `python3 scripts/test-windows-toolbar.py toolbar` checks the automatic toolbar in a temporary Windows editor. Keep the VM desktop idle during the test. After testing your Windows ChatGPT connection, replace `toolbar` with `live` to test phrase translation, sentence context, a polishing preview and Apply on synthetic samples.\
  `python3 scripts/test-windows-toolbar.py toolbar` 会在临时 Windows 编辑器中检查自动工具栏。测试期间请勿操作虚拟机桌面。确认 Windows 的 ChatGPT 连接正常后，将 `toolbar` 换成 `live` 可用示例文字测试短语和整句翻译、润色预览以及应用修改。
- `python3 scripts/test-windows-browser.py` needs ffmpeg on the Mac, Edge in Windows and the approved Edge companion registration. The test loads the pinned companion in a disposable Edge profile, plays a generated video and checks status and settings. Add `--live` to send one caption and one word query through ChatGPT and verify that both results appear. This test does not use streaming accounts.\
  `python3 scripts/test-windows-browser.py` 需要 Mac 上的 ffmpeg、Windows 上的 Edge 和已授权的 Edge 本机通信注册。测试会在临时 Edge 配置中加载指定版本的配套扩展，播放合成视频并检查连接状态和设置。加上 `--live` 会通过 ChatGPT 翻译一条字幕并查询一个单词，核对两项结果都能显示。测试不使用流媒体账号。
