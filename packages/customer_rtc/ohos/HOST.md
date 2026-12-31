# 鸿蒙 App 内跨页面通话窗

同一进程、同一 FlutterEngine 和同一个 customer_rtc 插件管理本次通话。在宿主的原生导航顶层挂载 CustomerRtcOverlay，将 Flutter 控制器的生命周期来源设为原生宿主。Flutter 页面继续使用 VideoServiceHost。原生业务页或内含 ArkWeb 的页面复用同一个通话引擎。挂载的 XComponent 准备就绪后会接管对应画布，移除后会恢复 Flutter 画布。SDK、UI、真实媒体分别验收。

```ts
import { CustomerRtcHost, CustomerRtcOverlay } from 'customer_rtc';

@Entry
@Component
struct BusinessRoot {
  onBackPress(): boolean { return CustomerRtcHost.shared.back(); }
  build() {
    Stack() {
      // 在此放置宿主原生导航容器，含 WebView 的业务页也放入同一容器。
      Column() { Text('业务首页') }.width('100%').height('100%')
      CustomerRtcOverlay()
    }.width('100%').height('100%')
  }
}
```

通话全屏时，等待背景和视频延伸到系统栏下方。ArkUI 通话控件按当前窗口的系统栏、挖孔和键盘避让区布局。状态栏和系统导航保持可见。切为小窗、结束通话或解绑 Ability 时，插件恢复进入全屏前的窗口布局与系统栏样式。宿主应保留系统状态栏和导航指示器，并将原生浮层放在可覆盖至窗口边缘的顶层 Stack。给业务内容单独设置所需的安全边距；如果父容器已经裁剪到安全区，浮层无法延伸到屏幕边缘。

使用 FlutterPage 的宿主（含纯 Flutter、Flutter 内嵌 H5 和混合导航）应将通话全屏状态传给 FlutterPage 及其顶层容器。以下示例适用于默认按系统安全区布局的页面。已有自定义安全区配置的宿主，在小窗和空闲状态使用原页面的配置。Flutter 引擎通过 MediaQuery 上报物理安全区和键盘高度。

```ts
import { window } from '@kit.ArkUI';
import { FlutterPage } from '@ohos/flutter_ohos';
import { CustomerRtcHost } from 'customer_rtc';

// Flutter 宿主页面的成员；viewId 沿用宿主现有的 Flutter 视图 ID。
@State private callFull: boolean = false;
private stopObserving?: () => void;
aboutToAppear(): void {
  this.stopObserving = CustomerRtcHost.shared.observeFullscreen((full: boolean, nativeWindow?: window.Window) => {
    this.callFull = full && !nativeWindow;
  });
}
aboutToDisappear(): void { this.stopObserving?.(); }
build() {
  Column() {
    FlutterPage({ viewId: this.viewId,
      safeAreaTypes: this.callFull ? [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT] : [],
      safeAreaEdges: this.callFull ? [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END] : []
    })
  }.width('100%').height('100%').expandSafeArea(
    this.callFull ? [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT] : [],
    this.callFull ? [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END] : [])
}
```

主窗口负责系统栏配色，实际承载全屏通话的窗口负责布局。组件通过自身 UIContext 定位所属窗口。将 CustomerRtcOverlay 放在独立子窗中时，组件记录并恢复子窗原有的全屏布局，将系统栏配色的保存与恢复交给主窗。

前台只挂载一个原生呈现入口。多窗口或多个独立原生容器的宿主，在当前可见的顶层容器挂载，切回 Flutter 后卸载。组件按会话和宿主实例过滤过期的动作与画布回调。挂载范围决定覆盖范围。小窗保留窗口外的页面点击、滚动和输入。

进程前后台回调应在宿主初始化时注册一次，在对应宿主销毁时解除。Demo 的 EntryAbility 含可编译示例。普通退后台时，插件默认取消当前原生入房或释放引擎，并通知 Flutter 挂断。系统来电覆盖已建立会话时保留连接。拒接或漏接后，已获得后台通话授权的会话在后台恢复音频，其余会话回到前台再恢复。接起系统电话时立即挂断客服。所属宿主 Ability 永久销毁时调用 `CustomerRtcHost.shared.destroy()` 清理。等待凭据、授权中和无媒体探针也按当前会话标识处理。事件监听晚于后台通知时，插件在监听建立后补发。同一后台周期和会话只投递一次。进入后台后，即使用户很快返回，原授权回调也无法重新入房。Ability 解绑时保留已创建的 RTC 引擎，作废尚在授权的入房请求。Engine 销毁时释放底层资源。进程级租约会持续到异步销毁完成，销毁失败后组件提示重启 App。

```ts
import { ApplicationStateChangeCallback } from '@kit.AbilityKit';
import { CustomerRtcHost } from 'customer_rtc';

// 放入宿主 Ability 的成员定义。初始化和销毁时分别订阅和退订。
private appLifecycle: ApplicationStateChangeCallback = {
  onApplicationForeground: () => CustomerRtcHost.shared.foreground(),
  onApplicationBackground: () => CustomerRtcHost.shared.background()
};
// this.context.getApplicationContext().on('applicationStateChange', this.appLifecycle);
// this.context.getApplicationContext().off('applicationStateChange', this.appLifecycle);
```

### 后台语音与等待时的麦克风使用

原生宿主可启用 `keepAudioInBackground`。本实现面向 HarmonyOS API 20 及以上，在 `module.json5` 中声明 `ohos.permission.KEEP_BACKGROUND_RUNNING`，并在通话所在 UIAbility 的 `backgroundModes` 中加入 `voip`。系统需要已授予的麦克风权限。未启用等待语音、尚未授权、窗口未确认、仅展示加载态或媒体探针时，等待阶段仍使用默认的退后台处理。

没有提前采集的普通通话在业务接听且 RTC 确认入房后，插件在前台创建 `voice_call` 类型的 AVSession，并申请 VoIP 长时任务。已有的通话长时任务可以复用，结束时只取消本次申请的任务。切换到其他应用或锁屏时，插件停止本地摄像头和预览，保留原频道、麦克风静音选择和窗口状态。返回时按用户选择恢复摄像头并重新绑定画布。系统撤销长时任务、无法取得后台运行条件或无法停止摄像头时，普通退后台仍按挂断处理。

#### 允许等待期间退后台

只有业务明确允许提前使用麦克风、用户已授予权限、宿主确认业务会话和原生窗口都有效后，Flutter 才可发送 `updatePresentation(waitingAudio: true)`。在同一会话的可见等待阶段，插件在前台检查已有权限、系统来电和进程级资源归属。全屏等待页只显示排队信息或等待接听文案。通话型 AVSession 在拨号时使用名称「等待接听」，接通后更新为「视频客服」并切换至通话中状态。插件另行申请或复用 VoIP 长时任务。回铃播放器由宿主管理，使用 `STREAM_USAGE_VOICE_COMMUNICATION`，接听后先停止回铃再入房。宿主自己的通话媒体租约应从冲突检查中排除。

- 等待时仅由 AudioKit 采集通话音频。未创建声网引擎、未入房，采集回调直接丢弃收到的帧，不保存、不缓存、不推送。用户可以从等待窗口或系统通话入口挂断。
- 收到同一个会话的业务接听确认后，`businessState` 为 `accepted`，等待标记一直保留到入房完成。调用 `join` 也须携带 `waitingAudio: true`。仅已获后台保留、有效且仍在采集的会话可在后台首次入房。不在后台弹权限框。入房成功回调前及其后 300 毫秒内继续丢弃音频缓冲，随后只为该会话发布新的实时帧。
- 复用同一系统采集器，通过声网 DIRECT 自定义音轨推送单声道 16 kHz PCM，关闭 SDK 麦克风与本机回放。已提前采集的通话即使始终在前台也采用此路径，避免双开麦克风和交接期间退后台导致无法重新启动采集。普通通话仍使用 SDK 内置采集。系统通话音源和自定义音轨的回声消除、降噪及蓝牙路由需独立真机验收。
- 入房且接听后，Flutter 改发 `backgroundAudio: true`。通过 `hostAudioBackground` 和 `hostAudioForeground` 同步同一会话的后台与前台状态。后台首次入房时关闭摄像头、预览和远端视频订阅，回前台按用户选择恢复。麦克风静音和系统震铃均停止向音轨推帧，系统电话接通则释放客服音视频。
- 结束快照、`endSystemCallObservation`、`leave`、系统挂断以及宿主销毁均需完成资源释放。清理期间禁止重拨占用同一引擎。后台保留依赖系统任务与进程持续存活。操作系统强杀时无法保证执行应用侧回调，重启后不自动重新采集或重新入房。

真机验收需让双方分别确认后台发声和收听，检查锁屏、快速切换、来电和后台对端挂断，并确认通话结束后通知、采集和后台任务均已释放。Node 测试只验证调用顺序和状态变化。

原生窗可拖动、小窗吸边、切换全屏、挂断，显示本端和对端弱网。全屏时可静音、开关/翻转摄像头、切换扬声器、标清和高清。画布绑定异常可重绑。等待凭据或原生命令进行中时控件根据可用状态禁用。需重启时显示相应指引。原生音视频初始关闭自动订阅，只订阅首个符合 expectedPeerUid 条件的成员。业务凭据明确坐席身份时应提供该 UID。所选成员离开时分别取消其音视频订阅并解除旧画布绑定。部分订阅失败会立即结束本次通话。主相机和选中对端视频的轨道状态来自 SDK。本地麦克风状态由实际使用的采集源提供。

声网 4.4.2 HAR 未提供路由变化回调。插件入房后监听系统输出设备和播放流变化，并通过 RTC 统计回调复核。优先读取语音或视频通话的实际播放设备。播放流尚未创建时，可用系统首选输出识别耳机，不能仅凭已连接设备清单判定当前路由。耳机接管时显示「蓝牙设备」或「有线耳机」，禁用扬声器切换。拔出后仅剩内置设备时默认外放，若播放流暂缺则先用 `other` 清除耳机状态。无耳机时先请求声网切换，实际内置端口仍不匹配时才尝试一次系统通信设备切换。来电、后台及外设接入时跳过此校正。

入房前启用音频播放。选中坐席后恢复 SDK 播放增益，不调整系统音量。使用 `remoteAudio` 上报该坐席的音频轨道状态。确认订阅丢失、本端停止订阅或解码失败时，等待 600 毫秒后对仍未恢复的同一坐席重试一次。不会因静音、零码率或网络拥塞反复订阅。系统来电时暂停恢复，离房和坐席退出时取消旧任务。

在引用本目录的宿主或 CI 中执行 `./tool/setup_sdk.sh`（从本目录运行）。脚本安装并校验固定版本 4.4.2 HAR。然后使用宿主现有签名流程构建。包版本 0.4.0。

验证命令为 `node tests/cleanup_policy_test.cjs` 和 `node tests/plugin_contract_test.cjs`，前者校验异步销毁，后者运行实际插件控制流程并替换平台与声网边界。混合宿主 Demo 的 `rtc_demo/mixed_host` 频道提供 `openNativePage`，可从 Flutter 切换到独立 ArkUI 页与其内的本地 WebView，再返回 Flutter。实际画面连续性、音频路由以及系统相机释放需在已签名设备上验证。

指定初始镜头时，鸿蒙组件在启用摄像头前请求 1280 × 720、15 fps 的采集格式。固定版声网 SDK 4.4.2 要求在开启本地视频前配置采集。通话中标清使用 640 × 360 编码，高清使用 1280 × 720 编码，切换时沿用当前镜头和采集会话。标清模式也请求 720p 采集，实际画面取决于设备、SDK 和网络。省略初始镜头时沿用 SDK 的自动采集配置。
