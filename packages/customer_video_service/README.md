# customer_video_service

可复用的视频客服 Flutter 组件，宿主只依赖此包。底层 `customer_rtc` 自封装 Android、iOS、HarmonyOS 声网原生 SDK；Flutter 管理会话，独立原生页面可接管窗口呈现，视频帧留在原生侧。

当前为内部组件 0.4.0，两个包须同步升级。验证工具链为项目固定的 Flutter OHOS 3.27.5-ohos-1.0.8 / Dart 3.6.2；底层包含 OHOS 平台类型，**未声明标准 Flutter SDK 兼容**。复制或引用时须保留两个包的相对位置。原生实现只支持一个活动 FlutterEngine / 一个活动会话，不支持多 Engine 同时接入。

## 宿主接入

```yaml
dependencies:
  customer_video_service:
    git:
      url: git@github.com:wowbby/flutter-customer-video-service.git
      ref: v0.4.0
      path: packages/customer_video_service
```

```dart
import 'package:customer_video_service/customer_video_service.dart';

// 在 App/FlutterEngine 生命周期创建一次，不能随业务页面反复创建。
final controller = VideoServiceController(
  lifecycleSource: CallLifecycleSource.nativeHost,
  mediaOptions: const CallMediaOptions(cameraFacing: CameraFacing.rear,
      videoQuality: VideoQuality.hd, primaryVideo: VideoRole.local),
  credentialsProvider: (context) async {
    // 由宿主的已登录服务获取短期参数；不要在 H5 或客户端生成 Token。
    return await credentialService.fetchCallCredentials(context);
  },
  tokenProvider: (context, identity) async {
    return await credentialService.refreshToken(context, identity);
  },
);
MaterialApp(
  navigatorKey: navigatorKey,
  builder: (_, child) => VideoServiceHost(
    controller: controller,
    options: const CallWindowOptions(miniSize: Size(190, 250)),
    child: child!,
  ),
  home: VideoServiceBackScope(controller: controller, child: HomePage()),
);
```

上例的凭据服务与路由由宿主实现。爱家现有 WebView 和 JSBridge 可直接调用 App 级控制器；接听、准入和凭据续期由宿主业务层驱动。`CallCredentials` 包含 `appId/channel/uid/token`；`CallIdentity` 仅供宿主续期回调识别当前通话，不传给 H5。宿主负责原生摄像头/麦克风权限声明、用途说明和构建签名，参考根工程三端配置。只在根级挂载一个 `VideoServiceHost`，每个会收到返回操作的业务路由包裹 `VideoServiceBackScope`：全屏先缩小，小窗允许正常返回。

## 混合宿主接入

产品要求覆盖所有 App 业务页。宿主在 Flutter 根节点和独立原生导航容器的顶层各接一次，将当前可见容器交给同一组件。原生容器中的 H5 随其容器覆盖。另起 Activity、模态窗口或独立导航栈时，在宿主统一路由入口交接展示。普通页面无需维护白名单。宿主继续使用现有横竖屏策略。

| 当前顶层容器 | 接入方式 |
| --- | --- |
| Flutter 路由及其内嵌 WebView | 根节点挂载 `VideoServiceHost`，路由返回接 `VideoServiceBackScope`。 |
| Android 独立原生容器 | 挂载当前可见根布局并转发返回、App 前后台。[Android 接线示例](../customer_rtc/android/HOST.md) |
| iOS 原生导航及 WKWebView | 将呈现交给导航或模态容器，转发所属宿主前后台。[iOS 接线示例](../customer_rtc/ios/HOST.md) |
| 鸿蒙 ArkUI 及 ArkWeb | 顶层 Stack 挂载 CustomerRtcOverlay，注册应用前后台回调。[鸿蒙接线示例](../customer_rtc/ohos/HOST.md) |

全屏通话和等待接听时，背景铺到状态栏和底部导航区域后方，系统时间、信号和手势指示保持可见。缩小、清晰度菜单及底部操作按钮按当前窗口的安全区布局，键盘打开时控件随可用空间上移。缩小或挂断后，业务页重新使用自己的系统栏样式，小窗也会避开系统栏与键盘。Flutter 全屏通话暂时隔离业务页的输入焦点和读屏导航；缩小后可继续操作原页面。

请将 `VideoServiceHost` 放在 `MaterialApp.builder` 的根级，业务页的 `SafeArea` 放在它内部。独立原生宿主需提供覆盖完整窗口的容器。Android 宿主保留业务根节点原有的 Insets 处理；iOS 原生导航使用全屏状态回调切换系统栏外观；鸿蒙的 FlutterPage 入口按通话状态扩展系统安全区。对应接线见上表。

上例启用 `nativeHost`，适用于以上混合宿主。切换容器只交接画布，真实 App 进入后台由宿主上报。纯 Flutter 宿主可沿用默认 `CallLifecycleSource.flutter`。

### 退后台继续等待和通话

混合宿主完成上表的平台接线后，在创建控制器时同时传入 `lifecycleSource: CallLifecycleSource.nativeHost` 和 `keepAudioInBackground: true`。Android 在前台启动麦克风服务，iOS 宿主需启用后台音频，鸿蒙需声明 VoIP 长时任务并接入通话媒体会话。该选项默认关闭。

已接听且已入房的通话可直接保留语音。若还要支持等待时切换应用，请按以下顺序接入。

1. 在前台完成授权，确认业务已受理本次呼叫且原生等待窗口可见。对等待准入的会话调用 `controller.prepareWaitingAudio(sessionId: id)`。返回 `true` 表示已向原生请求准备音频。进入后台后，以当前会话的 `state.media.backgroundAudioActive` 判断是否成功保留。
2. Android 启动前台服务，等待期间不开麦。iOS 和鸿蒙提前开启系统麦克风，采集帧立即丢弃。三端全屏等待页只显示排队信息或等待接听文案。三端接听前均不入房、不发流、不保存音频。宿主继续处理回铃、业务信令、排队超时和取消。
3. 确认同一会话已接听后停止回铃，使用 `CallBusinessState.accepted` 和有效凭据准入。后台首次入房仅开语音，入房成功后沿用已接通通话的后台策略。权限流程未完成、业务未确认、尚未准备或原生无法保留音频时，退后台仍会结束呼叫。取消、超时、退出账号均需走组件结束流程释放资源。

切换应用或锁屏后，原生暂停本机摄像头，保留麦克风的静音选择和当前频道。窗口仅在 App 内显示。返回前台后恢复原来的全屏或小窗，用户先前已关闭的摄像头保持关闭。宿主应及时补查错过的业务信令。系统中断、进程被终止或网络不可用时，无法保证持续接通。

宿主可通过 `state.media.backgroundAudioActive` 观察后台语音模式。`cameraEnabled` 记录用户选择，实际采集状态见 `trackStates`。后台期间保持续期、坐席挂断和系统电话处理，媒体控件暂不可操作。不要因页面隐藏或摄像头暂停向业务侧发送挂断。

### 系统电话和视频客服

`startCall` 在取凭据前查询系统电话状态，原生端在启动音视频前复查。已知占线时抛出 `CallErrorCode.systemCallBusy`，组件提示「当前正在通话，请结束后再试」。宿主可通过 `CallException.code` 识别该错误。Android 在首次需要时申请可选的 `READ_PHONE_STATE` 权限；用户拒绝或系统不能读取状态时继续按音视频权限发起，电话冲突识别能力受限。

宿主处理新的来电邀请时可以先 `await controller.checkSystemCallAvailable()`，对已有组件会话的本地接听使用 `await controller.acceptCall(sessionId: id)`，成功后再通知业务端接听。远端坐席的既有接听信令继续使用 `updateBusinessState`。占线时由宿主向业务服务回忙。

已建立的会话遇到响铃时，宿主通过 `state.systemCallRinging` 观察临时中断。拒接或未接保留会话，组件恢复此前的麦克风和输出设置。用户接起系统电话时，组件释放音视频。宿主从 `ended` 获取 `CallEndReason.systemCall` 并同步坐席。该原因也可出现在入房前被拦截的摘要中，此时 `error.code` 为 `systemCallBusy`。鸿蒙宿主在所属 Ability 销毁时调用 `CustomerRtcHost.shared.destroy()`。

`CallMediaOptions` 可独立配置主画面、初始摄像头与清晰度。上例按本 Demo 选择本地主画面、后摄、高清。省略时，组件沿用远端主画面及 SDK 采集和编码默认值。标清目标 640×360，高清目标 1280×720，均为 15 fps。

由服务端确定坐席 UID 时，由凭据 provider 填入 `CallCredentials.expectedPeerUid`。三个原生插件都关闭自动音视频订阅，只订阅指定成员；未指定时选取第一个对端。频道准入和坐席身份仍由宿主服务提供。

`state.media.controlsReady` 表示原生已接受入房、可执行媒体命令。等待授权或凭据期间，控件禁用。用 `setVideoQuality` 切换编码目标，画布故障可调用 `retryVideoBinding()`。释放结果要求重启时由窗口提示用户重启 App。Flutter 控制区和提示区分别可由 `CallWindowOptions.controlsBuilder`、`noticeBuilder` 扩展，builder 收到控制器及默认控件。独立原生页面由各端原生窗口渲染。

`media.audioRoute` 是实际观察到的输出，`speaker` 是最后一次成功的扬声器设置。自定义按钮可调用 `toggleSpeaker()`。按钮的图标和开关文字跟随 `speakerDisplayActive`，点击立即更新，连续点击时以最后一次选择为准。系统输出以 `speakerActive` 和 `media.audioRoute` 为准。请求失败或超时后，按钮恢复到已确认的输出状态。有线耳机和蓝牙设备保留设备名称。静音和摄像头仍可操作。

`media.trackStates` 保存 SDK 的本端录音、主相机、当前对端视频状态和数字原因；尚无对应回调时该键缺省。远端停止/失败会清除可见视频状态。弱网提示分别读取 `media.localWeak` 和 `remoteWeak`，任一收发质量等级为 3–6 时提示。宿主可按需监听 `controller.diagnostics`，获取原会话、阶段、单调耗时、画布角色或 SDK 数字码，适合定位取凭据、入房、首帧、重绑、续期和释放。

## 控制和生命周期

- `controller.state` 为不可变快照；通过 `addListener` / `AnimatedBuilder` 观察。`phase` 保留兼容的窗口展示投影；`connectionState` 独立表达 RTC 连接，`businessState` 独立表达业务呼叫，`media` 表达媒体状态。
- `startCall(request: const CallRequest(...))` 返回 `CallStartResult(sessionId, status)`。`accepted` 仅表示 SDK 接受入房请求，**不表示业务接听或已收到媒体**；`cancelled` 表示该次发起已取消。结果始终携带原始 sessionId，即使等待期间已结束并重拨。异常仍为 `CallException`。
- `CallRequest` 的可选 `businessId/scene` 必须非空且至多 128 字符。取凭据前生成 `CallContext(sessionId, request, startedAt)`，同一对象传给凭据与续期 provider；业务元数据不自动传入原生或 H5。
- 宿主信令通过 `updateBusinessState(sessionId: ..., state: ...)` 推进 ringing/accepted，允许跳过 ringing，重复同状态幂等，拒绝倒退或旧会话。RTC 加入、首帧和恢复不会推断业务接听。`endCall(sessionId: ..., reason: ...)` 校验会话身份，同一会话释放未确认时可安全重试；结束原因新增 remote/rejected/noAnswer。`hangup()` 保留当前会话操作。
- `controller.ended` 在每次确认释放后发送一次 `CallSummary`；重试、重复挂断不会重复通知。`state.lastSummary` 保留最近摘要供重新订阅查询。摘要包含 context、acceptedAt、endedAt、reason、releaseStatus、error；duration 在未业务接听时为 null，已接听时用单调计时计算。清理未确认时不发送结束摘要，保留会话并阻止新呼叫。
- 单活动会话。等待 credentialsProvider 时已经占有会话；重复发起返回 `busy`。取消、关闭后的迟到参数不会入房。
- 默认凭据等待 30 秒；原生命令等待 45 秒；命令成功后的实际入房等待默认 45 秒，可通过 `credentialsTimeout/joinTimeout` 配置对应阶段。
- `hangup()`、`minimize()`、`restore()`、`setMuted()`、`setCameraEnabled()`、`setSpeaker()`、`switchCamera()` 提供宿主控制。异步失败为 `CallException`，提供安全 code、operation、vendorCode、recovery，不携带原始平台错误文本。`sdk_<number>` 和 `agora_<number>` 统一为 sdkError。
- 本批保留 SDK 异步 error 的保守挂断策略；尚未按三端 SDK 错误表区分可恢复和致命事件。单次控制命令失败可报告给宿主，不等同于 SDK 异步 error 事件。
- Token 事件自动调用 tokenProvider，续期过程中不显示提示。同一会话并发续期合并，迟到结果不会续到下一通话。续期失败后暂停自动重试，Flutter 和独立原生全屏通话页显示「通话连接异常」和「重试」按钮。自定义控件可根据 `canRefreshToken` 调用 `refreshToken()`。无 tokenProvider 时由宿主观察 needsToken。
- 默认 Flutter 生命周期模式在 paused/detached 时挂断，inactive 继续保持；混合模式使用原生宿主通知。系统中断和媒体连续性仍需真机验收。
- 退出登录或销毁 FlutterEngine **先 `await controller.shutdown()`**，成功后释放宿主订阅并调用 `controller.dispose()`。shutdown 后 controller 不再接受新通话，重新接入需新建实例。清理失败保留 ending 状态且抛错，可重试 shutdown；不得在失败时销毁唯一控制器。SDK 销毁失败可能需要重启 App。
- Widget.dispose 不能等待异步清理，controller.dispose 只提供尽力释放；不替代上述显式 shutdown 流程。
- 无媒体模式默认禁用。只有预研宿主设置 `allowProbe: true` 才允许 startProbe；探针不表示真实音视频。

## 从业务排队到 RTC 入房

宿主调用业务接口，将返回结果转成组件数据。使用同一控制器管理等待窗口、全屏通话和小窗。保留每个业务请求对应的本地会话 ID，异步回调使用该 ID，防止旧回调影响下一通。

```dart
// 建立等待窗口，此时不取 RTC 凭据、不开摄，不计入凭据或入房超时。
final id = await controller.beginWaiting(
  request: CallRequest(businessId: orderId, localAvatarPath: avatarFilePath),
);
controller.updateQueue(sessionId: id, peopleAhead: 2);

// 业务允许入房后，将服务器返回值转换为 CallCredentials。
await controller.admit(sessionId: id, credentials: credentials);
// 收到业务接听通知时开始计时。接听与准入可以分别到达。
controller.updateBusinessState(sessionId: id, state: CallBusinessState.accepted);
// 收到业务结束事件时释放本地资源。
await controller.endCall(sessionId: id, reason: CallEndReason.remote);
```

- 注册 `controller.userActions` 可即时收到用户的取消或挂断，使用 `event.sessionId` 和 `event.kind` 调用对应业务接口。重复按键、重试释放和宿主调用 `endCall` 不会再次产生用户操作。`controller.ended` 在组件确认释放资源后发送结束摘要。两个订阅都由宿主管理。
- 等待支持缩小、恢复和取消。重复准入只发起一次入房，取消后的旧 ID 无法重新开摄。已有直连入口可继续使用 `startCall()`。
- 等待期间才收到初始镜头配置时，可以在 `admit()` 中传入 `initialCameraFacing`。该值仅在本次入房的首次预览前生效，省略时沿用等待请求的镜头设置。重复准入不会改变用户已切换的镜头。
- 宿主收到坐席接听通知即可调用 `updateBusinessState`。如业务侧提供了共同接听时刻，可选传 `acceptedAt`。`acceptCall` 处理本地接听时也支持 `acceptedAt`。两端系统时钟同步时，即使事件送达时间不同，也会显示同一通话时长。未传有效时间时按本机收到接听的时间起算，首个有效时间可以补正。随后由单调时钟推进，重复通知不会重启计时。活动会话和结束摘要均可读取 `acceptedAt`。
- `state.queue` 区分人数未知（unknown）、无需排队（none）与正在排队（queued）。人数大于零且未传预计时长时按每人 5 分钟估算。宿主从 `estimatedWait` 读取时长，接听后队列清空。
- 每次呼叫可通过 `CallRequest.mediaOptions` 覆盖初始镜头、清晰度及主画面。`localAvatarPath` 接收宿主已缓存的本机绝对文件路径。开关摄像头时保留主副画面位置，点副画面可手动互换。关摄一方在原位显示头像：用户使用个人头像，加载失败时使用默认人像，坐席使用客服头像。全屏通话中，主画面使用深色背景，右上角头像卡使用青绿色背景，头像居中。计时只在全屏顶部显示。摄像头关闭时，点按灰色的翻转按钮会提示「摄像头已关闭，无法翻转」。通话中头像缓存写入完成后，可调用 `controller.updateLocalAvatar(sessionId: id, path: avatarFilePath)` 刷新当前会话的头像，传入 `null` 可恢复默认人像。头像路径仅供本地渲染使用。

## 视频客服界面

全屏等待页显示客服头像、等待文案及「取消」。默认由业务接听信令决定何时展示通话操作并开始计时。直连声网调试可显式设置 `mediaOnlyPreview: true`，让对端入房触发预览。分步排队始终按业务接听信令展示。排队或振铃期间继续展示等待页。

等待时缩小窗口，右上角会显示客服头像和「等待接听」。点按卡片恢复全屏，拖动卡片可以换边。坐席接听后，卡片保持原来的位置和大小，底栏从接听时刻开始计时，一小时内显示 MM:SS，达到一小时显示 HH:MM:SS。收到坐席视频首帧后显示实时画面，坐席关闭摄像头或尚未出画时显示青绿色背景和客服头像。点按卡片恢复全屏后可以挂断。真实双端 RTC 调试从对端入房开始单独计算卡片时长，业务状态和结束摘要仍由宿主信令决定。只有整个通话缩小后，卡片才显示底栏和时长。恢复全屏时，右上角副画面隐藏底栏，顶部计时继续。弱网或重连时保留卡片和时长。全屏和小窗均会短暂提示本端、对端或双方弱网；同一状态不重复提示，恢复后清除。无媒体演练显示「无媒体测试」。

```dart
// 从业务回调取本次呼叫绑定的 sessionId。两个排队字段均可省略。
controller.updateQueue(sessionId: sessionId, peopleAhead: peopleAhead,
    estimatedWait: estimatedWait);
controller.updateBusinessState(sessionId: sessionId, state: CallBusinessState.accepted);
```

`peopleAhead` 为前方人数，`estimatedWait` 为预计等待时长（Duration）。两者都省略时回到普通等待文案。确认接听后自动清除排队提示。全屏通话页显示主副画面、通话时长、清晰度菜单和媒体开关。标清/高清使用现有编码能力；副画面等待坐席视频时显示头像。横竖屏按钮切换当前窗口的布局，缩小后恢复宿主方向。结束操作在接听前显示「取消」，接听后显示「挂断」。

在 iOS、Android 和鸿蒙的原生通话窗口中，本机预览保持镜头取景方向。全屏时，对方视频和占位头像随实际持机方向正向显示，交换主副画面不改变这条规则。竖拿时点击横屏，操作区立即进入横屏，对方仍然正向显示。进入横屏后，机顶朝左或朝右时，操作区、顶部栏和副画面位置跟随翻转。平放时沿用最近一次稳定方向，初次没有有效读数时以竖拿为准。旋转只作用于显示层，不改动上行编码或宿主屏幕方向。

在 Flutter、独立原生页及其承载的 H5 上恢复全屏后，点右上角清晰度会展开同款白色圆角菜单。两档之间有一条浅灰色分割线，当前档位用青绿色加粗标出。选择另一档会更新本机上行视频的编码目标。点击空白处或当前档位均可收起菜单，缩小窗口后再次恢复全屏时菜单保持收起。

全屏通话时，点右上角副画面可交换自己和对方的画面，再点一次即可换回。缩小窗口后始终显示对方，恢复全屏会沿用本次通话选择的布局。每次新通话都从调用方配置的 `CallMediaOptions.primaryVideo` 开始。

## 从 0.3.0 迁移到 0.4.0

1. 将两个组件包一起升级。原先直接调用 `VideoServiceController` 的宿主沿用原接线。
2. 使用过 `CustomerServiceWebView`、`CustomerH5Bridge` 或 `H5Binding` 的宿主改用自己的 WebView 和 JSBridge。在现有「视频客服」处理函数中调用 `beginWaiting()`，使用返回的会话 ID 处理该次业务请求的异步结果。原先调用模型 `toBridgeMap()` 的位置，改为从 `controller.state`、`userActions`、`ended` 中选取宿主网页所需的字段。页面刷新时重新读取状态，App 级控制器继续持有通话。
3. 底层插件已移除网页平台视图、网页消息通道和 `NativeWebClient`。使用原生页面的宿主继续接入顶层通话窗口，以便跨页面复用同一会话。

## 从 0.1 迁移到 0.2

1. 同步引用两个 0.2.0 内部包，将 `credentialsProvider: ()` 改为 `(context)`，`tokenProvider: (identity)` 改为 `(context, identity)`。参数服务可以按 context.sessionId 和 context.request 关联宿主业务请求。
2. 将依赖 `Future<void>` 的 startCall 调用改为接收 `Future<CallStartResult>`。成功后检查 status；需要仅等待的调用可继续 `await controller.startCall()`。不能把 accepted 当作坐席接听。
3. 通过宿主真实信令推进业务状态和调用 endCall；没有业务信令的调试端通话保持 requested，即使已收到双向媒体。结束订阅和页面恢复分别读取 ended、state.lastSummary。
4. 自定义 `RtcTransport.invoke` 返回类型升级为 `Future<Object?>`。leave 返回 `{releaseStatus:"released"|"releasedWithWarnings"}`；兼容旧适配器返回 null 为 released，其他格式按释放未确认处理。其他操作保留原返回值。

releasedWithWarnings 表示停止/解绑/离房步骤有警告但最终 SDK 销毁已完成，可以释放会话所有权；销毁未完成或失败返回 cleanupFailed 并阻止重拨。iOS destroy 为 void，以同步 API 返回作为销毁完成边界。此次未升级原生 SDK、增加远程 URL 权限或增加多 Engine 支持。

## 验证入口

在 `packages/customer_video_service` 下使用约定的 Flutter OHOS SDK 运行 `flutter analyze` 和 `flutter test`。业务宿主依赖包的公共入口。参见 [最小宿主](../../examples/minimal_host/README.md) 的使用说明。
