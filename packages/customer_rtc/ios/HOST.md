# iOS 混合宿主接入

宿主保留单个 FlutterEngine，使用 `GeneratedPluginRegistrant.register(with: engine)` 注册插件。Flutter 侧控制器选择 `CallLifecycleSource.nativeHost`。原生页面可以使用组件提供的导航控制器，并从同一个 Engine 取得已注册的插件实例。

```swift
import customer_rtc

let rtc = engine.valuePublished(byPlugin: "CustomerRtcPlugin") as? CustomerRtcPlugin
let nativeNavigationController = CustomerRtcNavigationController(rootViewController: businessPage)
nativeNavigationController.modalPresentationStyle = .fullScreen
present(nativeNavigationController, animated: true) { [weak nativeNavigationController] in
    guard let navigation = nativeNavigationController else { return }
    rtc?.attachPresentation(to: navigation.view) { [weak navigation] fullScreen in
        navigation?.showsFullScreenCall = fullScreen
    }
}
```

在宿主原生导航入口挂载一次。传入该导航栈最上层、随栈一起调整尺寸的容器，例如 UINavigationController.view。栈内 push 原生控制器和 WKWebView 时可以共用该窗口。若新模态页面位于这个容器之上，在宿主统一的模态切换处将展示移至模态容器；对应的回调使用原容器作为参数，不会移除后续接管的窗口。

视频和等待背景会铺满这个容器，顶部按钮、底部操作区及悬浮小窗按容器的安全区布局。全屏通话期间，`CustomerRtcNavigationController` 使用浅色状态栏图标，保持状态栏和 Home 指示条可见。缩小、结束或移除全屏通话后，控制器恢复宿主原有的外观策略。

已有导航控制器可以继续使用 `attachPresentation(to:onFullScreenChanged:)`，在回调里根据 `fullScreen` 更新自己的状态栏和 Home 指示条策略，并调用 `setNeedsStatusBarAppearanceUpdate()`、`setNeedsUpdateOfHomeIndicatorAutoHidden()`。回调会立即告知当前状态，随后在全屏状态改变时通知；闭包弱引用导航控制器即可。仅使用 `attachPresentation(to:)` 会沿用宿主当前的系统栏配置。

```swift
// 关闭覆盖 Flutter 的原生导航栈时
if rtc?.handlePresentationBack() == true { return }  // 全屏返回先缩小
rtc?.detachPresentation(from: nativeNavigationController.view)
nativeNavigationController.dismiss(animated: true)
```

所有这些 API 在主线程调用。窗口复用当前 SDK 会话和视频流，原生窗口内提供画面、弱网提示、缩放、拖动和挂断。真实通话全屏还支持静音、开关与切换摄像头、音频输出、标清/高清，并在画布失败时展示“恢复画面”。媒体就绪后由同一 Flutter 控制器执行这些操作，横屏或窄宽度可横向滚动控制栏。全屏时 VoiceOver 的导航范围限制在通话浮层内。小窗外的点击和读屏导航由业务页处理。宿主提供 tokenProvider 后，续期失败时可在原生全屏窗口点「重试」。移除原生窗口会将画布切回当前 Flutter PlatformView。Flutter 侧 `VideoServiceHost` 持续挂在根节点。

宿主判定整个 App 已进入后台时调用 `rtc?.hostDidEnterBackground()`，回到前台时调用 `rtc?.hostDidEnterForeground()`。单 Scene Demo 在对应 SceneDelegate 中调用。多 Scene 宿主先聚合可见 Scene。

如需在切应用或锁屏后继续通话，宿主需启用 Background Modes 中的 Audio（`UIBackgroundModes` 包含 `audio`），并为 `VideoServiceController` 设置 `keepAudioInBackground: true`。业务接听且 RTC 已成功入房后，插件会在进入后台时暂停本地摄像头，保留原频道和麦克风静音设置。宿主回到前台并激活后，插件按用户先前的开关恢复摄像头并重新绑定画布。若恢复摄像头失败，插件在前台最多再尝试两次，仍失败时可在全屏点「恢复画面」。整个过程复用 App 内的全屏或小窗，状态变化通过 `hostAudioBackground` 和 `hostAudioForeground` 通知控制器。

### 等待接听期间切到后台

仅需要接听后保留语音的宿主可以继续使用上面的配置。对于等待期间也要保留语音的宿主，必须在用户主动发起或接受邀请、已获媒体权限、业务侧已确认等待并且当前窗口可操作以后，对同一个 session 调用 `controller.prepareWaitingAudio(sessionId: id)`。全屏等待页只显示排队信息或等待接听文案，等待小窗统一显示「等待接听」。麦克风开启时，系统会显示使用标识。宿主应在准入前明确告知用户这一行为。未进入可见等待的页面、仅展示加载提示的页面和测试窗口都不会启动采集。

1. `updatePresentation` 在 `phase=waiting` 时传来 `waitingAudio=true`。仅在 App 前台激活、麦克风已有权限、当前会话正在监听系统电话且没有资源冲突时，插件才启动系统音频输入。此时未创建声网引擎，输入回调只检查采集状态并丢弃数据。插件不录音、不保存内容、不订阅远端。此时宿主仍可播放业务回铃音。停止回铃时不要停用共享的 `AVAudioSession`。
2. 已启动输入的授权会话切到后台后，插件发送 `hostAudioBackground`。同一会话回前台时发送 `hostAudioForeground`。宿主可对收到保留事件的同一会话跳过后台期间的可见窗口检测。不能仅凭已申请等待采集就放行隐藏窗口。全屏或小窗只保留在 App 内。
3. 业务确认接听后，`joining` 快照应保持 `waitingAudio=true` 并携带 `businessState=accepted`，`join` 同时携带 `waitingAudio=true`。后台只允许已在前台启动且仍持有该会话的输入继续入房。在后台或进入后台的过渡期，声网关闭内置麦克风，自定义音轨关闭本地回放，开启回声消除和降噪。收到同一代会话的声网入房成功回调后，才允许采集时间晚于该回调的音频发送。早到、迟到的旧音频和静音期间的输入都会丢弃。持续处于激活前台且无中断时，等待输入在即将入房时释放，沿用声网内置麦克风、回声处理与音频路由。若已请求入房而尚未收到确认时退后台，仍沿用同一会话的等待授权。进入正常通话后使用 `backgroundAudio=true`。
4. 后台首次入房不开摄像头、不启动预览，回前台激活后再应用摄像头朝向、清晰度、发布设置，重新订阅并绑定坐席视频。已在前台接通的会话沿用原来的临时关闭、按用户选择恢复摄像头逻辑。电话响铃会暂停输入，拒接后尝试按用户的静音状态恢复，接听系统电话会结束客服会话。
5. 入房前取消时，`ending`、`endSystemCallObservation`、`leave` 或 Engine 解绑均会释放输入。入房后结束时先停止输入，再释放自定义音轨和声网引擎。新会话不会接收旧会话的回调或音频。后台未取得授权、未能启动输入或无法停止摄像头时走原有 `hostBackground` 终止流程。Flutter 未订阅时，插件会在恢复订阅时补发结束事件。

iOS 17 及以上使用内置设备等待外放时，插件在启动麦克风前开启系统语音处理，将其他音频的压低程度设置为最低，减少对宿主回铃音的影响。插件不会修改系统音量。iOS 15 和 16、外接音频设备或语音处理启动失败时，沿用普通采集。后台接听时，插件保持现有采集不中断，请求系统旁路麦克风上行处理，声网自定义音轨继续负责回声消除和降噪。自定义音轨建立后如需重建采集，使用普通输入。验收时应保持音量不变，比较等待、取消重拨和中断恢复的响度，同时检查前后台接听时双方的收音和回声。

持续录屏时用扬声器挂断再重拨，系统可能仍保留默认外放配置，实际输出却已切回听筒。插件在配置等待音频时核对一次，在前台使用声网内置麦克风接通或恢复后延迟 300 毫秒复查。用户手动切换时沿用原有的 300 毫秒路由确认。仅在录屏中、目标为外放、系统已设置默认外放且实际为内置麦克风和听筒时，临时移除再恢复 `defaultToSpeaker`，保留其他选项。按实际端口回报结果。验收时开启录屏，在外放状态挂断，保持录屏连续重拨两次，核对每次接通后的实际出声位置、听筒和扬声器双向切换及按钮是否回退。另测手动选择听筒、连接耳机和系统来电中断。

等待采集依赖 iOS 继续允许后台录音输入。权限被撤销、系统打断后无法恢复或进程被杀时不能保证继续等待。正式验收应覆盖真实坐席、锁屏、来电、蓝牙耳机、音量及回声、快速切换、静音和取消后再次拨打。

RTC 引擎在后台串行队列销毁，重复的挂断请求等待同一次销毁完成。退出账号或主动销毁 Engine 前，由 owner 等待 `controller.shutdown()`。插件同时注册 Engine 解绑回调以处理异常销毁。

原生侧在入房参数中关闭全部自动订阅；有 expectedPeerUid 时只订阅该 UID，无指定值时订阅首个选中成员。失败时回退订阅、报告会话错误并释放。SD 目标为 640×360、HD 为 1280×720，帧率均为 15 fps，实际传输与渲染受 SDK、网络及设备能力影响。画布绑定失败会上报角色与 SDK 数字错误码，宿主可调用控制器的重绑命令。

Demo 的原生入口和真实 Scene 回调见 完整 Demo 中的 `ios/Runner/AppDelegate.swift`。由 Flutter 发起探针或通话并缩小后，打开 Demo 原生页、进入原生 H5、返回，观察窗口状态及响应；真机媒体验收另核对声音、首帧、切页连续性和最终资源释放。
