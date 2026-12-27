# MacHelper and WindowsHelper host interfaces · 两端的宿主接口

[host-services.json](host-services.json) defines operations, required fields, optional values and limits once for both hosts.
[host-services.json](host-services.json) 统一定义两个宿主的操作、必需字段、可空值和限制。

The Swift and C# projects each compile their own generated declarations and native implementations.
Swift 与 C# 项目分别编译自动生成的接口声明和各自的系统实现。

| Interface / 接口 | macOS · Swift | Windows · C# |
| --- | --- | --- |
| SelectionService · 划词、复核、应用 | [SelectionMonitor](../MacHelper/Capabilities/SelectionServices.swift) | [WindowsSelection](../WindowsHelper/Selection/WindowsSelection.cs) |
| SelectionPresentation · 工具栏、预览 | [FloatingCapabilityPanels](../MacHelper/Capabilities/FloatingCapabilityPanels.swift) | [MainWindow](../WindowsHelper/Desktop/SelectionBar.cs) / [Preview](../WindowsHelper/Desktop/Preview.cs) |
| AnswerService · 请求与连接测试 | [MacAnswerService](../MacHelper/Runtime/AIProviderClient.swift) | [AIProviderClient](../WindowsHelper/AI/AIProviderClient.cs) |
| WorkerService · 工作进程调用 | [ScriptWorkerClient](../MacHelper/Runtime/ScriptWorkerClient.swift) | [WindowsWorkerSession](../WindowsHelper/Worker/ScriptWorker.cs) |
| ExtensionLifecycle · 扩展管理 | [SourceExtensionManager](../MacHelper/App/SourceExtensionManager.swift) | [Library](../WindowsHelper/Core/Library.cs) |
| ExtensionSettings · 扩展设置 | SourceExtensionManager | Library |
| ExtensionMarketplace · 市场预览与安装 | SourceExtensionManager | Library |
| ExtensionCommands · 手动和划词命令 | SourceExtensionManager | Library |
| CompanionCommands · 浏览器命令 | SourceExtensionManager | Library |

## Example · 划词示例

One entry in `SelectionService` defines a capture that can return no snapshot.
`SelectionService` 中的一条定义规定了读取选区的操作，读取失败时可以返回空值。

```json
{"name": "capture", "mode": "async", "params": [["_ request", "SelectionCaptureRequest"]], "returns": "SelectionSnapshot?"}
```

The generator writes these signatures into the [Swift protocol](../MacHelper/Capabilities/HostServices.generated.swift) and [C# interface](../WindowsHelper/Core/HostServices.g.cs).
生成器分别将以下签名写入 [Swift 协议](../MacHelper/Capabilities/HostServices.generated.swift)和 [C# 接口](../WindowsHelper/Core/HostServices.g.cs)。

```swift
func capture(_ request: SelectionCaptureRequest) async -> SelectionSnapshot?
```

```csharp
Task<SelectionSnapshot?> CaptureAsync(SelectionCaptureRequest request, CancellationToken ct);
```

Swift tasks carry cancellation implicitly. Windows passes a cancellation token explicitly.
Swift 任务本身携带取消状态。Windows 显式传入取消令牌。

Both snapshots expose selected text, an optional sentence and whether a replacement target is available.
两端的选区快照都提供所选文本、可选的整句上下文，以及是否具备替换条件。

macOS binds the selection to the original gesture and Accessibility evidence. Windows uses UI Automation, a focus check and a selection generation.
macOS 将选区与原始手势和辅助功能提供的证据关联。Windows 使用 UI Automation、焦点检查及选区版本号。

[Mac selection actions](../MacHelper/Capabilities/SelectionActionCapability.swift) and the [Windows toolbar](../WindowsHelper/Desktop/SelectionBar.cs) verify the selection before invoking a tool. Selecting text alone never sends an AI request.
[Mac 划词操作](../MacHelper/Capabilities/SelectionActionCapability.swift)和 [Windows 工具栏](../WindowsHelper/Desktop/SelectionBar.cs)在调用工具前复核选区。单独划词不会发起 AI 请求。

Translation stays read-only. Polish requires a preview, an explicit Apply click and a fresh target check before editing.
翻译始终只读。润色需要先预览，再由用户点击应用，写入前还要复核修改目标。

## Maintenance · 维护

1. Add shared operations to [host-services.json](host-services.json). Use `records` for shared fields and `opaque` for host-private types such as OS observation callbacks.
   在 [host-services.json](host-services.json) 中添加共享操作。`records` 定义公共字段，`opaque` 用于系统监听回调等宿主私有类型。
2. Update [ai.json](ai.json) for shared AI routes, limits, instructions and tool restrictions. The `macOnly` flag keeps unsupported account routes out of Windows.
   在 [ai.json](ai.json) 中维护共用的 AI 连接方式、限制、指令和工具禁用列表。`macOnly` 标记确保 Windows 不显示尚未支持的账号连接。
3. Run the generator, implement the new requirements in both hosts and check in the definitions, generated sources, implementations and tests together.
   运行生成器，在两个宿主中实现新增接口要求，并将定义、生成的代码、两端实现及测试一起提交。

```sh
python3 scripts/generate-host-services.py
python3 scripts/generate-host-services.py --check
python3 -m unittest discover -s test -p host_services_test.py
swift test --package-path MacHelper
dotnet restore WindowsHelper --locked-mode
dotnet build WindowsHelper -c Release -r win-arm64 --no-restore -warnaserror
dotnet build WindowsHelper -c Release -r win-x64 --no-restore -warnaserror
```

The Mac and Windows packaging scripts run the read-only check. Direct SwiftPM and .NET builds consume the checked-in output. See the [VM checks](../docs/WindowsHelper.md) for end-to-end tests and worker message comparison.
Mac 和 Windows 打包脚本会执行只读检查。直接使用 SwiftPM 或 .NET 编译时会使用仓库中的生成文件。端到端测试和工作进程消息对比见[虚拟机验证说明](../docs/WindowsHelper.md)。

These interfaces are internal to the hosts. The [extension protocol](../docs/Source-Extensions.md) remains independent of Python, host settings, OS handles and account credentials.
这些接口仅供宿主内部使用。[扩展协议](../docs/Source-Extensions.md)仍然独立于 Python、宿主设置、系统句柄及账号凭据。

Platform-specific features stay in local implementations. See [MacExtensionLibrary](../MacHelper/App/MacExtensionLibrary.swift) and [IWindowsExtensionLibrary](../WindowsHelper/Core/Library.cs) for the additional operations each host supports.
各系统独有的功能在各自代码中实现。额外支持的操作见 [MacExtensionLibrary](../MacHelper/App/MacExtensionLibrary.swift) 和 [IWindowsExtensionLibrary](../WindowsHelper/Core/Library.cs)。
