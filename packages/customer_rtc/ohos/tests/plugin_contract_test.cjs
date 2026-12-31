const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.CUSTOMER_RTC_TYPESCRIPT || '/Applications/DevEco-Studio.app/Contents/tools/arktsdoc/node_modules/typescript');

function load(name, dependencies = {}) {
  const file = path.resolve(__dirname, `../src/main/ets/components/plugin/${name}.ets`);
  const js = ts.transpileModule(fs.readFileSync(file, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS }
  }).outputText;
  const mod = { exports: {} };
  new Function('exports', 'module', 'require', js)(mod.exports, mod, key => {
    assert.ok(key in dependencies, `unexpected runtime dependency ${key}`);
    return dependencies[key];
  });
  return mod.exports;
}

// Replace only platform/SDK boundaries. The actual plugin owns lifecycle and result serialization.
let destroy = async () => {};
let create;
let requestPermissions = async () => ({ authResults: [0, 0] });
let grantMedia = true;
let testTime;
const hostTypes = load('HostPresentation', {
  '@kit.BasicServicesKit': { systemDateTime: { TimeType: { STARTUP: 0 }, getUptime: () => testTime ?? performance.now() } }
});
const phoneStates = {CALL_STATE_UNKNOWN:-1, CALL_STATE_IDLE:0, CALL_STATE_RINGING:1,
  CALL_STATE_OFFHOOK:2, CALL_STATE_ANSWERED:3};
let currentPhoneState = 0;
const slots = new Map();
const telephony = {
  call: {CallState:phoneStates, getCallStateSync: () => currentPhoneState},
  sim: {getMaxSimCount: () => 2},
  observer: {
    on: (_event, options, callback) => { slots.set(options.slotId, callback); },
    off: (_event, callback) => { for (const [slot, cb] of slots) if (cb === callback) slots.delete(slot); }
  }
};
let routeDevice = 2;
const renderers = (...devices) => devices.map(deviceType => ({rendererInfo:{usage:1}, deviceDescriptors:[{deviceType}]}));
let readRenderers = async () => renderers(routeDevice);
const audio = {CommunicationDeviceType:{SPEAKER:1},DeviceFlag:{OUTPUT_DEVICES_FLAG:1}, StreamUsage:{STREAM_USAGE_VOICE_COMMUNICATION:1,STREAM_USAGE_VIDEO_COMMUNICATION:17,STREAM_USAGE_MUSIC:3}, DeviceType:{SPEAKER:1, EARPIECE:2, BLUETOOTH_SCO:3, WIRED_HEADSET:4,BLUETOOTH_A2DP:5,USB_HEADSET:6,WIRED_HEADPHONES:7},
  InterruptHint:{INTERRUPT_HINT_RESUME:1,INTERRUPT_HINT_PAUSE:2,INTERRUPT_HINT_STOP:3,INTERRUPT_HINT_MUTE:6,INTERRUPT_HINT_UNMUTE:7},
  AudioState:{STATE_RUNNING:2,STATE_STOPPED:3,STATE_RELEASED:4,STATE_PAUSED:5},
  AudioChannel:{CHANNEL_1:1}, AudioSamplingRate:{SAMPLE_RATE_16000:16000},
  AudioEncodingType:{ENCODING_TYPE_RAW:0}, AudioSampleFormat:{SAMPLE_FORMAT_S16LE:1},
  SourceType:{SOURCE_TYPE_VOICE_COMMUNICATION:7},
  getAudioManager: () => ({getRoutingManager: () => ({getDevicesSync: () => [{deviceType:routeDevice}]}), getStreamManager: () => ({
    getCurrentAudioRendererInfoArraySync: () => renderers(routeDevice),
    getCurrentAudioRendererInfoArray: () => readRenderers()
  })})};
const native = {
  RtcEngine: { destroy: () => destroy(), create: config => create(config) },
  ChannelMediaOptions: class {}, LogConfig: class {}, RtcEngineConfig: class {}, AudioTrackConfig:class {},
  CameraCapturerConfiguration: class {}, CaptureFormat: class {}, VideoEncoderConfiguration: class {},
  VideoDimensions: class { constructor(width, height) { this.width = width; this.height = height; } },
  VideoCanvas: class { constructor(id) { this.id = id; } },
  Constants: {
    RemoteAudioStreamState:{STOPPED:0,STARTING:1,DECODING:2,FROZEN:3,FAILED:4},
    RemoteAudioStreamReason:{LOCAL_MUTED:3,REMOTE_MUTED:5,REMOTE_UNMUTED:6,REMOTE_OFFLINE:7},
    StreamSubscribeState:{NO_SUBSCRIBED:1,SUBSCRIBING:2,SUBSCRIBED:3},
    AudioTrackType:{DIRECT:1}, LocalAudioStreamState:{STOPPED:0,RECORDING:1,ENCODING:2,FAILED:3},
    LocalAudioStreamReason: {OK:0,DEVICE_NO_PERMISSION:2,INTERRUPTED:8, DEVICE_BUSY:3, CAPTURE_FAILURE:4}, LocalVideoStreamState: {FAILED:3},
    LocalVideoStreamReason: {FAILURE:1}, VideoSourceType: { CAMERA_PRIMARY: 0 },
    CameraDirection: { REAR: 0, FRONT: 1 }, LogLevel: { NONE: 0 }, ChannelProfile: { COMMUNICATION: 0 } }
};
const sessions = [], started = [], stopped = [], listeners = new Map();
let inventory = [], issueTask = async () => ({ continuousTaskId: started.length });
let readTasks = async () => inventory;
const tasks = {
  getAllContinuousTasks: async () => readTasks(),
  on: (name, callback) => { assert(!listeners.has(name)); listeners.set(name, callback); },
  off: (name, callback) => { assert.equal(listeners.get(name), callback); listeners.delete(name); },
  startBackgroundRunning: async (_context, modes, agent) => {
    started.push({ modes, agent });
    return issueTask();
  },
  stopBackgroundRunning: async (_context, id) => { stopped.push(id); }
};
const avSession = {
  CallState: { CALL_STATE_ACTIVE: 2, CALL_STATE_DIALING: 3 },
  createAVSession: async (_context, tag, type) => {
    const session = { tag, type, states: [], commands: {}, active: false, destroyed: false,
      on: (name, callback) => { session.commands[name] = callback; },
      setAVCallState: async state => { session.states.push(state); },
      setCallMetadata: async metadata => { session.metadata = metadata; },
      activate: async () => { session.active = true; },
      destroy: async () => { session.destroyed = true; }
    };
    sessions.push(session);
    return session;
  }
};
const wantAgent = { getWantAgent: async info => info, OperationType: { START_ABILITY: 1 },
  WantAgentFlags: { UPDATE_PRESENT_FLAG: 1 } };
const deviceInfo = { sdkApiVersion: 21 };
const { default: Plugin } = load('CustomerRtcPlugin', {
  './CallMicrophone': load('CallMicrophone', {'@kit.AudioKit': {audio},
    '@shengwang/rtc-full':native,'./HostPresentation':hostTypes}),
  './VoipAudioTask': load('VoipAudioTask', {
    '@kit.AbilityKit': { wantAgent }, '@kit.BackgroundTasksKit': { backgroundTaskManager: tasks },
    '@kit.AVSessionKit': { avSession }, '@kit.BasicServicesKit': { deviceInfo }
  }),
  '@ohos/flutter_ohos': { FlutterManager: { getInstance: () => ({getWindowStage: () => undefined}) } }, '@kit.AbilityKit': { abilityAccessCtrl: { createAtManager: () => ({requestPermissionsFromUser: requestPermissions,checkAccessTokenSync:()=>grantMedia ? 0 : -1}) } },
  './SystemCallMonitor': load('SystemCallMonitor', {'@kit.TelephonyKit':telephony}),
  './HostPresentation': hostTypes, '@kit.AudioKit': {audio}, '@shengwang/rtc-full': native,
  './CustomerViews': {}, '../../../../../BuildProfile': { DEBUG: false },
  './CallWindowBars': load('CallWindowBars', { '@kit.ArkUI': {} }),
  './RemotePlayout': load('RemotePlayout', {'@shengwang/rtc-full':native}),
  './CallAudioOutput': load('CallAudioOutput', {'@kit.AudioKit':{audio}}),
  './CleanupPolicy': load('CleanupPolicy')
});
function invoke(plugin, method, args) {
  return new Promise((resolve, reject) => plugin.onMethodCall({ method, argument: key => args[key] }, {
    success: value => resolve(value),
    error: (code, message, details) => reject({ code, message, details }),
    notImplemented: () => reject(new Error('unexpected missing implementation'))
  }));
}
function engine(overrides = {}) {
  return { enableAudio: () => 0, adjustPlaybackSignalVolume: () => 0, setEnableSpeakerphone: () => 0,
    stopPreview: () => 0, enableLocalVideo: () => 0, enableLocalAudio: () => 0,
    setupLocalVideo: () => 0, setupRemoteVideo: () => 0, leaveChannel: () => 0,
    muteLocalAudioStream: () => 0, ...overrides };
}
const mockAbility = {getAbility: () => ({context: {getApplicationContext: () => ({
  on: () => {}, off: () => {}
})}})};
function active(id, rtc = engine()) {
  const plugin = new Plugin(); plugin.session = id; plugin.engine = rtc;
  return plugin;
}
function safeError(error, code, operation, recovery, sdkCode) {
  assert.equal(error.code, code);
  assert.deepEqual(Object.fromEntries(error.details), {
    operation, recovery, ...(sdkCode === undefined ? {} : { sdkCode })
  });
  assert.equal(JSON.stringify([error.message, ...error.details]).includes('private'), false);
  return true;
}
async function testCaptureRecovery() {
  // No hardware or sound. Advance the same monotonic clock used by the plugin.
  const saveInterval = global.setInterval, saveClear = global.clearInterval;
  const timers = new Set(), flush = () => new Promise(resolve => setTimeout(resolve, 5));
  const tick = async ms => { testTime += ms; for (const fn of [...timers]) fn(); await flush(); };
  const originalFactory = audio.createAudioCapturer;
  testTime = 100;
  global.setInterval = fn => { timers.add(fn); return fn; };
  global.clearInterval = fn => timers.delete(fn);
  try {
    const id = 'capture-recovery', events = [], attempts = [];
    const mock = engine({
      enableLocalAudio: enabled => { attempts.push(enabled); return 0; },
      createCustomAudioTrack: () => 7, destroyCustomAudioTrack: () => 0,
      pushExternalAudioFrame: () => { pushes++; return 0; },
      adjustPlaybackSignalVolume: () => 0, setEnableSpeakerphone: () => 0
    });
    let pushes = 0, busy = false;
    const input = { state: 1, starts: 0, stops: 0, listeners: {},
      on(name, fn) { this.listeners[name] = fn; }, off(name) { delete this.listeners[name]; },
      async start() { this.starts++; if (busy) throw Error('busy'); this.state=2; },
      async stop() { this.stops++; this.state=3; this.listeners.stateChange?.(3); },
      async release() { this.state=4; }
    };
    audio.createAudioCapturer = async () => input;
    const p = new Plugin();
    p.context = {applicationInfo:{accessTokenId:1}};
    p.beginVoiceTask = () => {}; // Foreground only.
    p.sink = {success: e => events.push(Object.fromEntries(e))};
    p.prepareWaitingAudio({sessionId:id,waitingAudio:true,phase:'waiting'});
    assert.ok(await p.microphone.ready());
    await input.stop();
    await tick(1000);
    assert.equal(input.starts,2,'interruption before answer resumes the waiting capturer');
    await tick(4000);
    input.listeners.readData(new ArrayBuffer(320));
    assert.equal(pushes,0,'waiting recovery does not authorize publishing');
    assert.equal(timers.size,0);
    p.engine = mock;
    p.microphone.attach(mock,{});
    p.host.update({sessionId:id,phase:'connected',accepted:true});
    p.handlers(id,p.generation).onJoinChannelSuccess('test', 1);
    const frame = () => input.listeners.readData(new ArrayBuffer(320));
    const lastState = () => events.filter(e=>e.track==='localAudio').at(-1)?.state;
    await tick(500);
    assert.equal(lastState(), undefined, 'running alone does not prove that data flows');
    frame();
    await flush();
    assert.equal(lastState(), 1);
    for (let i=0; i<5; i++) { testTime+=1200; frame(); await tick(100); }
    assert.equal(input.starts,2,'silent frames are valid progress');
    await tick(4300);
    assert.equal(input.starts,3,'no callbacks while running requires a single serialized restart');
    assert.equal(input.stops,2);
    assert.equal(lastState(),3,'start success alone cannot clear capture failure');
    await tick(500);
    frame();
    await flush();
    assert.equal(lastState(),1);
    input.listeners.audioInterrupt({hintType:6});
    const before = pushes;
    await tick(9000); frame();
    assert.equal(pushes,before,'system mute prevents publishing');
    assert.equal(input.starts,3,'do not contest an explicit system hold');
    input.listeners.audioInterrupt({hintType:7});
    frame();
    assert.equal(pushes,before,'discard buffers crossing the interruption boundary');
    await tick(500); frame();
    assert.equal(pushes,before+1);
    input.listeners.audioInterrupt({hintType:2});
    input.listeners.audioInterrupt({hintType:6});
    input.listeners.audioInterrupt({hintType:7});
    await tick(9000); frame();
    assert.equal(input.starts,3,'RUNNING without RESUME cannot override a system pause');
    assert.equal(pushes,before+1);
    input.listeners.audioInterrupt({hintType:1});
    await tick(500); frame();
    assert.equal(pushes,before+2);
    busy=true;
    await input.stop();
    await tick(1000);
    const busyStarts=input.starts;
    for (let i=0; i<8; i++) { input.listeners.stateChange(3); await tick(100); }
    assert.equal(input.starts,busyStarts,'repeat interruptions do not reset backoff');
    await tick(9000);
    assert.equal(p.session,id,'a prolonged background recording must not hang up the foreground call');
    assert.ok(input.starts>busyStarts);
    await invoke(p,'setMuted',{sessionId:id,muted:true});
    const mutedStarts=input.starts;
    busy=false;
    await tick(20000);
    assert.equal(input.starts,mutedStarts,'honor mute during retry');
    await invoke(p,'setMuted',{sessionId:id,muted:false});
    await tick(10000);
    assert.equal(input.starts,mutedStarts+1);
    await tick(400); frame(); await flush();
    assert.equal(lastState(),1);
    await invoke(p,'setMuted',{sessionId:id,muted:true});
    await tick(15000);
    await invoke(p,'setMuted',{sessionId:id,muted:false});
    await tick(1000); frame();
    assert.equal(input.starts,mutedStarts+1,'time spent muted does not count as missing data');
    const staleInput = input.listeners.readData;
    const replacement={...input,state:1,listeners:{},starts:0};
    audio.createAudioCapturer = async () => replacement;
    input.state=4;
    input.listeners.stateChange(4);
    grantMedia=false;
    await tick(1000);
    assert.equal(replacement.starts,0,'check permission before creating a replacement');
    grantMedia=true;
    await tick(8000);
    assert.equal(replacement.starts,1,'foreground can replace a released capturer');
    await tick(400);
    const beforeReplacement=pushes;
    staleInput(new ArrayBuffer(320));
    assert.equal(pushes,beforeReplacement);
    replacement.listeners.readData(new ArrayBuffer(320));
    assert.equal(pushes,beforeReplacement+1);
    let finishStop;
    replacement.stop=()=>new Promise(done=>{finishStop=()=>{replacement.state=3; done();};});
    await tick(5000);
    const stale=[...timers];
    const cleanup=p.stopSession();
    finishStop();
    await cleanup;
    assert.equal(replacement.starts,1,'ending during asynchronous stop cannot reopen the input');
    assert.equal(timers.size,0);
    p.session=id; p.engine=mock;
    p.captureInterrupted=true;
    for (const fn of stale) fn();
    assert.ok(!attempts.includes(true),'old timer cannot touch a replacement call');
    attempts.length=0;
    const sdk=p.handlers(id,p.generation);
    sdk.onLocalAudioStateChanged(3,3);
    await tick(1200);
    assert.deepEqual(attempts,[true]);
    assert.equal(p.captureInterrupted,true,'SDK return code is not evidence of recording');
    sdk.onLocalAudioStateChanged(3,8);
    await tick(400);
    assert.deepEqual(attempts,[true]);
    p.audioLifecycle.onApplicationBackground();
    await tick(12000);
    assert.deepEqual(attempts,[true],'no unexpected background capture');
    p.audioLifecycle.onApplicationForeground();
    await tick(10000);
    assert.equal(attempts.at(-1),true);
    assert.ok(attempts.length>1);
    sdk.onLocalAudioStateChanged(1,0);
    await tick(7000); await tick(7000);
    assert.equal(attempts.filter(x=>!x).length,1,'cycle at most once during a prolonged conflict');
    assert.equal(p.captureInterrupted,true,'initial recording callback is not encoding');
    assert.equal(lastState(),3);
    sdk.onLocalAudioStats({sentBitrate:24});
    assert.equal(p.captureInterrupted,true,'the first stats may be stale');
    sdk.onLocalAudioStateChanged(3,3);
    sdk.onLocalAudioStats({sentBitrate:24});
    assert.equal(p.captureInterrupted,true,'a second interruption invalidates the partial interval');
    sdk.onLocalAudioStats({sentBitrate:0});
    assert.equal(p.captureInterrupted,true);
    sdk.onLocalAudioStats({sentBitrate:24});
    await flush();
    assert.equal(p.captureInterrupted,false);
    assert.equal(lastState(),1);
    assert.equal(timers.size,0);
    mock.enableLocalAudio = value => { attempts.push(value); return -1; };
    attempts.length=0;
    sdk.onLocalAudioStateChanged(3,4);
    await tick(1000);
    for (let i=0; i<8; i++) { sdk.onLocalAudioStateChanged(3,3); await tick(200); }
    assert.deepEqual(attempts,[true],'a denied command backs off without toggling capture');
    await tick(9000);
    assert.deepEqual(attempts,[true,true]);
    sdk.onLocalAudioStateChanged(2,0);
    assert.equal(p.captureInterrupted,false);
    const restored=attempts.length;
    await tick(20000);
    assert.equal(attempts.length,restored);
    await p.stopSession();
    assert.equal(timers.size,0);
    p.host.update({sessionId:null});
    console.log('PASS: interrupted, starved and held capture, bounded retries, confirmed recovery and stale timers');
  } finally {
    global.setInterval=saveInterval; global.clearInterval=saveClear;
    audio.createAudioCapturer=originalFactory; testTime=undefined;
  }
}
async function testRemotePlayout() {
  const subs = [], volume = [], events = [];
  const id = 'downlink';
  const p = active(id,engine({
    muteRemoteAudioStream: (uid,mute) => { subs.push([uid,mute]); return 0; },
    muteRemoteVideoStream: () => 0,
    adjustPlaybackSignalVolume: value => { volume.push(value); return 0; }
  }));
  p.expectedPeerUid = 13;
  p.sink = {success: e => { if (e.get('type') === 'mediaTrackState') events.push(Object.fromEntries(e)); }};
  const h = p.handlers(id,p.generation);
  const timers = new Set(), original = global.setTimeout, cancel = global.clearTimeout;
  global.setTimeout = (fn,ms,...args) => {
    if (ms < 300) return original(fn,ms,...args);
    timers.add(fn);
    return fn;
  };
  global.clearTimeout = task => { if (!timers.delete(task)) cancel(task); };
  const tick = () => { for (const fn of [...timers]) { timers.delete(fn); fn(); } };
  try {
    h.onUserJoined(12);
    assert.deepEqual(volume,[]);
    h.onUserJoined(13);
    assert.deepEqual(volume,[100],'restore SDK playout for the selected peer');
    h.onRemoteAudioStateChanged(12,4,0);
    h.onAudioSubscribeStateChanged('test',12,3,1,1);
    h.onRemoteAudioStateChanged(13,2,0);
    h.onRemoteAudioStats({uid:13,receivedBitrate:31});
    tick();
    await new Promise(resolve => original(resolve,10));
    assert.deepEqual(events.map(e=>[e.track,e.uid,e.state,e.reason]),[['remoteAudio',13,2,0]]);
    assert.deepEqual(subs,[[13,false]]);
    h.onRemoteAudioStateChanged(13,3,1);
    h.onRemoteAudioStats({uid:13,receivedBitrate:0});
    tick();
    assert.equal(subs.length,1,'congestion and silence do not prove a subscription failure');
    h.onRemoteAudioStateChanged(13,4,0);
    h.onAudioSubscribeStateChanged('test',13,3,1,1);
    tick();
    assert.deepEqual(subs,[[13,false],[13,false]],'repair only the active peer once');
    assert.deepEqual(volume,[100,100]);
    h.onRemoteAudioStateChanged(13,4,0);
    tick();
    assert.equal(subs.length,2,'no retry loop');
    h.onRemoteAudioStateChanged(13,2,0);
    h.onAudioSubscribeStateChanged('test',13,3,1,1);
    h.onAudioSubscribeStateChanged('test',13,2,3,1);
    tick();
    h.onRemoteAudioStateChanged(13,0,5);
    h.onAudioSubscribeStateChanged('test',13,3,1,1);
    tick();
    assert.equal(subs.length,2,'honour remote mute and natural recovery');
    h.onRemoteAudioStateChanged(13,2,6);
    h.onAudioSubscribeStateChanged('test',13,3,1,1);
    tick();
    assert.equal(subs.length,3,'recover confirmed subscription loss');
    h.onRemoteAudioStateChanged(13,2,0);
    h.onRemoteAudioStateChanged(13,0,3);
    p.phoneChanged(id,'ringing');
    h.onRemoteAudioStateChanged(13,4,0);
    tick();
    assert.equal(subs.length,3);
    assert.equal(volume.at(-1),0,'never override an incoming system call');
    p.phoneChanged(id,'idle');
    tick();
    assert.equal(volume.at(-1),100);
    assert.equal(subs.length,4,'a failure during ringing must not consume the retry');
    h.onRemoteAudioStateChanged(13,2,0);
    h.onRemoteAudioStateChanged(13,4,0);
    const stale = [...timers];
    assert.ok(stale.length);
    h.onUserOffline(13);
    h.onUserJoined(13);
    const count = subs.length;
    stale.forEach(fn=>fn());
    assert.equal(subs.length,count,'ignore previous peer even when the same UID rejoins');
    h.onRemoteAudioStateChanged(13,4,0);
    await invoke(p,'leave',{sessionId:id});
    h.onRemoteAudioStateChanged(13,4,0);
    assert.equal(timers.size,0);
  } finally {
    global.setTimeout = original;
    global.clearTimeout = cancel;
  }
}

async function testDelayedOutput() {
  const oldManager = audio.getAudioManager, sdk = [], system = [], routes = [];
  let sample = [], devices = [1,2];
  const sleep = ms => new Promise(resolve => setTimeout(resolve,ms));
  const stream = {getCurrentAudioRendererInfoArraySync:()=>sample, getCurrentAudioRendererInfoArray:async()=>sample};
  const routing = {
    getDevicesSync: () => devices.map(deviceType=>({deviceType})),
    getPreferredOutputDeviceForRendererInfoSync: ({usage}) => [{deviceType:usage===3 ? 5 : 2}],
    setCommunicationDevice: async (type,enable) => {
      assert.equal(type,audio.CommunicationDeviceType.SPEAKER);
      system.push(enable);
      sample=renderers(enable ? 1 : 2);
    }
  };
  audio.getAudioManager = () => ({getRoutingManager:()=>routing,getStreamManager:()=>stream});
  const id = 'late-output', p = active(id,engine({setEnableSpeakerphone: v=>{sdk.push(v);return 0;}}));
  const h = p.handlers(id,p.generation);
  const toggle = enabled => invoke(p,'setSpeaker',{sessionId:id,enabled});
  p.sink = {success: e => { if (e.get('type') === 'audioRoute') routes.push(e.get('route')); }};
  try {
    // Media preference is used only to detect a headset in the gap before RTC starts.
    assert.equal(p.output.read(),'bluetooth');
    routing.getPreferredOutputDeviceForRendererInfoSync = () => [{deviceType:2}];
    h.onJoinChannelSuccess('test',1);
    await sleep(360);
    assert.deepEqual(sdk,[true]);
    assert.deepEqual(system,[],'no confirmed mismatch before the communication renderer starts');
    sample=renderers(2);
    h.onRtcStats();
    await sleep(680);
    assert.deepEqual(system,[true],'late receiver despite a successful SDK call must be corrected');
    assert.deepEqual(routes,['earpiece','speaker']);
    await toggle(false);
    await sleep(680);
    assert.deepEqual(system,[true,false]);
    assert.equal(routes.at(-1),'earpiece');
    await toggle(true);
    devices=[1,2,3];
    await sleep(350);
    assert.deepEqual(system,[true,false],'never apply a delayed correction when an accessory is connecting');
    sample=renderers(3);
    h.onRtcStats();
    await sleep(10);
    assert.equal(routes.at(-1),'bluetooth');
    devices=[1,2];
    sample=renderers(2);
    p.engine.setEnableSpeakerphone = () => -11;
    h.onRtcStats();
    await sleep(680);
    assert.deepEqual(system,[true,false,true],'unplug can recover a rejected SDK default via AudioKit');
    assert.equal(routes.at(-1),'speaker');
    await invoke(p,'leave',{sessionId:id});
  } finally { audio.getAudioManager = oldManager; }
}

async function testCallOutput() {
  const previous = audio.getAudioManager, events = [], actions = [];
  const listeners = new Map();
  const stream = {
    getCurrentAudioRendererInfoArraySync: () => sample,
    getCurrentAudioRendererInfoArray: async () => sample,
    on: (key, fn) => listeners.set(key,fn),
    off: (key, fn) => { if (listeners.get(key) === fn) listeners.delete(key); }
  };
  let available = [1,2,3], sample = [], preferred = 3;
  const routing = {
    getDevicesSync: () => available.map(deviceType => ({deviceType})),
    getPreferredOutputDeviceForRendererInfoSync: () => [{deviceType:preferred}],
    on: (key, flag, fn) => listeners.set(key,fn),
    off: stream.off
  };
  audio.getAudioManager = () => ({getStreamManager:()=>stream,getRoutingManager:()=>routing});
  const id = 'headset', p = active(id,engine({ setEnableSpeakerphone: v => {actions.push(v);return 0;} }));
  p.sink = {success: e => { if (e.get('type') === 'audioRoute') events.push(e.get('route')); }};
  const h = p.handlers(id,p.generation);
  const wait = () => new Promise(resolve=>setTimeout(resolve,15));
  const toggle = enabled => invoke(p,'setSpeaker',{sessionId:id,enabled});
  try {
    h.onJoinChannelSuccess('test',1);
    await wait();
    assert.deepEqual(events,['bluetooth'],'preconnected headset before RTC stats, without communication renderer');
    await toggle(false);
    assert.deepEqual(actions,[],'never switch a headset behind the UI');
    preferred=4; available=[1,2,4]; sample=renderers(1,4);
    listeners.get('deviceChange')();
    await wait();
    assert.equal(events.at(-1),'wired','use corroborated preferred output during handoff');
    await toggle(true);
    assert.deepEqual(actions,[]);
    preferred=2; available=[1,2]; sample=[];
    listeners.get('deviceChange')();
    await wait();
    assert.deepEqual(actions,[true],'headset removal restores speaker');
    assert.equal(events.at(-1),'other','unplug without a renderer clears the stale headset label');
    sample=renderers(1);
    listeners.get('audioRendererChange')();
    await wait();
    assert.equal(events.at(-1),'speaker');
    await toggle(false);
    sample=renderers(2);
    h.onRtcStats();
    await wait();
    assert.deepEqual(actions,[true,false],'preserve an explicit receiver selection');
    assert.equal(events.at(-1),'earpiece');
    const late = listeners.get('deviceChange');
    await invoke(p,'leave',{sessionId:id});
    assert.equal(listeners.size,0,'remove only this session’s listeners');
    late();
    h.onRtcStats();
    await wait();
    assert.deepEqual(actions,[true,false]);
  } finally { audio.getAudioManager = previous; }
}

async function testSpeakerRoute() {
  const actions = [], routes = [], reads = [];
  const plugin = active('route', engine({
    setEnableSpeakerphone: enabled => { actions.push(enabled); return 0; },
    adjustPlaybackSignalVolume: () => 0
  }));
  const toggle = enabled => invoke(plugin, 'setSpeaker', {sessionId:'route', enabled});
  plugin.sink = {success: event => { if (event.get('type') === 'audioRoute') routes.push(event.get('route')); }};
  const initialRead = readRenderers;
  readRenderers = () => new Promise(resolve => reads.push(resolve));
  const wait = ms => new Promise(resolve => setTimeout(resolve, ms));
  try {
    plugin.lastAudioRoute = 'earpiece';
    await toggle(true);
    assert.equal(reads.length, 1, 'sample immediately without blocking the method result on AudioKit');
    reads.shift()(renderers(2));
    await wait(100);
    assert.deepEqual(routes, [], 'do not claim speaker success while AudioKit still reports earpiece');
    reads.shift()(renderers(1));
    await wait(10);
    assert.deepEqual(routes, ['speaker'], 'route confirmation need not wait for RTC stats');
    assert.deepEqual(actions, [true], 'no repeat after the device confirms the requested route');

    await toggle(false);
    const stale = reads.shift();
    await toggle(true);
    reads.shift()(renderers(3));
    stale(renderers(2));
    await wait(100);
    assert.deepEqual(routes, ['speaker','bluetooth'], 'a stale command must not overwrite headset output');
    assert.equal(reads.length, 0, 'do not poll a headset');

    await toggle(true);
    const beforeHeadset = reads.shift();
    routeDevice = audio.DeviceType.WIRED_HEADSET;
    plugin.handlers('route', plugin.generation).onRtcStats();
    routeDevice = audio.DeviceType.EARPIECE;
    beforeHeadset(renderers(1));
    await wait(10);
    assert.deepEqual(routes, ['speaker','bluetooth','earpiece','wired'], 'preserve the newer headset observation from stats');

    await toggle(true);
    const oldSession = reads.shift();
    ++plugin.generation;
    oldSession(renderers(1));
    await wait(10);
    assert.equal(plugin.lastAudioRoute, 'earpiece', 'ignore a prior generation of the same session id');
    await toggle(true);
    const interrupted = reads.shift();
    plugin.phoneChanged('route', 'ringing');
    const actionCount = actions.length;
    await toggle(false);
    interrupted(renderers(1));
    plugin.handlers('route', plugin.generation).onRtcStats();
    await wait(10);
    assert.equal(actions.length, actionCount, 'the dialer owns audio');
    assert.equal(reads.length, 0);
    assert.deepEqual(routes, ['speaker','bluetooth','earpiece','wired']);
    plugin.phoneRang = false;
    plugin.audioRestorePending = true;
    await toggle(true);
    assert.equal(actions.length, actionCount);
    assert.equal(reads.length, 0, 'deferred audio restoration also suppresses observation');
    plugin.audioRestorePending = false;

    let samples = 0;
    readRenderers = async () => [[], renderers(1, 2)][samples++] ?? renderers(2);
    await toggle(true);
    await wait(750);
    assert.equal(samples, 5, 'confirm the one retry through another observation');
    assert.deepEqual(routes, ['speaker','bluetooth','earpiece','wired'], 'missing output is not a route change');
    assert.equal(actions.length, actionCount + 2, 'one bounded retry for an observed built-in mismatch');
    routeDevice = audio.DeviceType.WIRED_HEADSET;
    await toggle(true);
    await wait(420);
    assert.equal(actions.length, actionCount + 2, 'do not send any command when a headset is already active');
    routeDevice = audio.DeviceType.EARPIECE;
    plugin.engine.setEnableSpeakerphone = () => -11;
    const beforeError = samples;
    await assert.rejects(toggle(false), error => safeError(error, 'sdkError', 'setSpeaker', 'retryOperation', -11));
    assert.equal(samples, beforeError, 'do not start observation on SDK failure');
    plugin.engine.setEnableSpeakerphone = () => 0;
    readRenderers = async () => { throw new Error('observation unavailable'); };
    await toggle(true);
    await wait(10);
    assert.equal(plugin.lastAudioRoute, 'earpiece', 'keep the last observation when AudioKit is unavailable');
  } finally {
    readRenderers = initialRead;
  }
}
// A dangling promise alone does not keep Node alive. Fail if a plugin method never replies.
const deadline = setTimeout(() => { console.error('RTC plugin test timed out'); process.exit(1); }, 10000);
(async () => {
  await testCaptureRecovery();
  await testRemotePlayout();
  await testCallOutput();
  await testDelayedOutput();
  await testSpeakerRoute();
  const {CallWindowBars} = load('CallWindowBars', {'@kit.ArkUI': {}});
  const barCalls = [], original = {statusBarColor: '#ff663322', statusBarContentColor: '#ff010203'};
  const hostWindow = {getWindowProperties: () => ({isLayoutFullScreen: false}), getWindowSystemBarProperties: () => original,
    setWindowSystemBarProperties: async properties => { barCalls.push(properties); },
    setWindowLayoutFullScreen: async full => { barCalls.push(full); }};
  const bars = new CallWindowBars();
  await bars.show(hostWindow);
  assert.equal(barCalls[0], true);
  assert.equal(barCalls[1].statusBarColor, '#00000000');
  await bars.show(hostWindow);
  assert.equal(barCalls.length, 2);
  await bars.show();
  assert.deepEqual(barCalls.slice(2), [original, false]);
  await Promise.all([bars.show(hostWindow), bars.show()]);
  assert.equal(barCalls.length, 4, 'stale full cannot overwrite restored bars');
  let remainingFailures = 2;
  const flaky = {...hostWindow, setWindowSystemBarProperties: async properties => {
    if (remainingFailures > 0) { remainingFailures--; throw new Error('transient'); }
    barCalls.push(properties);
  }};
  await bars.show(flaky);
  await bars.show(flaky);
  assert.equal(barCalls.at(-1).statusBarColor, '#00000000');
  remainingFailures = 2;
  await bars.show();
  await bars.show();
  assert.deepEqual(barCalls.slice(-2), [false, original], 'layout restores while color restoration retries');
  let windowDestroyed = false;
  const departing = {...hostWindow,
    getWindowProperties: () => { if (windowDestroyed) throw Error('destroyed'); return {isLayoutFullScreen: true}; },
    setWindowSystemBarProperties: async p => { if (windowDestroyed) throw Error('destroyed'); barCalls.push(p); }};
  await bars.show(departing);
  windowDestroyed = true;
  await bars.show(hostWindow);
  assert.equal(barCalls.at(-1).statusBarColor, '#00000000');
  assert.equal(barCalls.at(-2), true, 'the new Ability acquires its own window');
  await bars.show();

  const subCalls = [];
  const subWindow = {getWindowProperties: () => ({isLayoutFullScreen: false}),
    setWindowLayoutFullScreen: async flag => subCalls.push(flag)};
  barCalls.length = 0;
  await bars.show(hostWindow);
  await bars.show(hostWindow, subWindow);
  assert.deepEqual(subCalls, [true]);
  assert.equal(barCalls.length, 3);
  assert.equal(barCalls[0], true);
  assert.equal(barCalls[2], false);
  assert.equal(barCalls[1].statusBarColor, '#00000000');
  await bars.show();
  assert.deepEqual(subCalls, [true, false]);
  assert.equal(barCalls.at(-1), original);
  await bars.show(hostWindow, subWindow);
  await bars.show(hostWindow);
  assert.deepEqual(subCalls, [true, false, true, false]);
  assert.equal(barCalls.at(-1), true);
  await bars.show();

  const flutterOnly = new Plugin();
  const modes = [];
  const unsubscribe = flutterOnly.host.observeFullscreen(full => modes.push(full));
  await invoke(flutterOnly, 'setFlutterCallFullscreen', {fullscreen: true});
  await invoke(flutterOnly, 'setFlutterCallFullscreen', {fullscreen: false});
  unsubscribe();
  assert.deepEqual(modes, [false, true, false]);
  let confirm;
  let destroys = 0;
  destroy = () => { destroys++; return new Promise(resolve => { confirm = resolve; }); };
  const plugin = active('first', engine({ stopPreview: () => -9, leaveChannel: () => { throw new Error('private token'); } }));
  const first = invoke(plugin, 'leave', { sessionId: 'first' });
  const repeated = invoke(plugin, 'leave', { sessionId: 'first' });
  assert.equal(destroys, 1, 'concurrent leave destroys once');
  await assert.rejects(invoke(plugin, 'join', {}), error => error.code === 'busy');
  let settled = false; first.then(() => { settled = true; });
  await Promise.resolve(); assert.equal(settled, false, 'no confirmation before destruction');
  confirm();
  for (const result of await Promise.all([first, repeated])) {
    assert.equal(result.get('releaseStatus'), 'releasedWithWarnings');
  }
  assert.equal((await invoke(plugin, 'leave', { sessionId: 'first' })).get('releaseStatus'), 'releasedWithWarnings');
  plugin.session = 'next'; plugin.engine = engine();
  await invoke(plugin, 'leave', { sessionId: 'first' });
  assert.equal(plugin.session, 'next', 'stale repeat cannot close newer call');
  assert.equal(destroys, 1);

  destroy = async () => { throw new Error('private destruction details'); };
  const blocked = active('blocked');
  for (let i = 0; i < 2; i++) {
    await assert.rejects(invoke(blocked, 'leave', { sessionId: 'blocked' }),
      error => safeError(error, 'cleanup_failed', 'leave', 'restartRequired'));
  }
  await assert.rejects(invoke(blocked, 'join', {}), error => error.code === 'busy');

  const controls = active('controls', engine({ muteLocalAudioStream: () => -17 }));
  await assert.rejects(invoke(controls, 'setMuted', { sessionId: 'controls', muted: true }),
    error => safeError(error, 'sdkError', 'setMuted', 'retryOperation', -17));
  controls.engine.muteLocalAudioStream = () => { throw new Error('private raw SDK message'); };
  await assert.rejects(invoke(controls, 'setMuted', { sessionId: 'controls', muted: true }),
    error => safeError(error, 'rtc_operation_failed', 'setMuted', 'retryOperation'));
  const event = new Promise(resolve => { controls.sink = { success: resolve }; });
  controls.handlers('controls', controls.generation).onError(109);
  const payload = await event;
  assert.equal(payload.get('code'), 'sdkError');
  assert.deepEqual(Object.fromEntries(payload.get('details')), { sdkCode: 109, operation: 'event', recovery: 'retryCall' });
  assert.equal(payload.get('sessionId'), 'controls');

  // Exercise the real permission, join, subscription, render and teardown paths.
  const mixed = new Plugin(), subscriptions = [], canvases = [], events = [];
  let options, direction, dimensions, handlers, destroyed = 0;
  const captures = [];
  destroy = async () => { destroyed++; };
  const videoEngine = engine({
    enableVideo: () => 0, startPreview: () => 0, setDefaultAudioRoutetoSpeakerphone: () => 0,
    setVideoEncoderConfiguration: config => { dimensions = config.dimensions; assert.equal(config.frameRate, 15); return 0; },
    setCameraCapturerConfiguration: config => { direction = config.cameraDirection; captures.push(config.cameraFormat); return 0; },
    switchCamera: () => { direction = direction === 0 ? 1 : 0; return 0; },
    joinChannelWithOptions: (_token, _channel, _uid, value) => { options = value; return 0; },
    muteRemoteAudioStream: (uid, mute) => { subscriptions.push(['audio', uid, mute]); return 0; },
    muteRemoteVideoStream: (uid, mute) => { subscriptions.push(['video', uid, mute]); return 0; },
    setupRemoteVideo: canvas => { canvases.push(canvas.id); return 0; }
  });
  create = config => { handlers = config.mEventHandler; return videoEngine; };
  mixed.host.connect(mixed);
  mixed.onListen(null, { success: value => events.push(Object.fromEntries(value)) });
  mixed.onAttachedToAbility(mockAbility);
  const host = mixed.host;
  await invoke(mixed, 'updatePresentation', {sessionId: 'waiting', mode: 'mini', probe: true});
  host.background(); assert.equal(events.at(-1).type, 'hostBackground'); assert.equal(events.at(-1).sessionId, 'waiting');
  host.foreground();
  const admissionModes = [];
  const stopAdmission = host.observeFullscreen(full => admissionModes.push(full));
  const admissionTicket = host.attach(() => {});
  for (const admissionLoading of [false, true]) {
    await invoke(mixed, 'updatePresentation', {sessionId: 'live', mode: 'full', phase: 'waiting',
      admissionPending: true, admissionLoading});
    assert.equal(host.snapshot.sessionId, 'live');
    assert.equal(host.snapshot.admissionPending, true);
    assert.equal(host.snapshot.admissionLoading, admissionLoading);
    assert.equal(admissionModes.at(-1), false, 'the H5 page keeps its own system bar style');
    assert.equal(host.back(), false, 'no pending call can be minimized');
  }
  await invoke(mixed, 'updatePresentation', {sessionId: 'live', mode: 'full'});
  assert.equal(host.snapshot.admissionPending, false);
  assert.equal(host.snapshot.admissionLoading, false);
  assert.equal(admissionModes.at(-1), true);
  host.detach(admissionTicket);
  stopAdmission();
  await invoke(mixed, 'join', {sessionId: 'live', appId: '0'.repeat(32), channel: 'test', token: 'test',
    uid: 12, expectedPeerUid: 21, cameraFacing: 'rear', videoQuality: 'sd'});
  assert.equal(direction, native.Constants.CameraDirection.REAR);
  assert.deepEqual([dimensions.width, dimensions.height], [640, 360]);
  assert.deepEqual([captures[0].width, captures[0].height, captures[0].fps], [1280, 720, 15]);
  assert.equal(options.enableAudioRecordingOrPlayout, true);
  assert.equal(options.autoSubscribeAudio, false); assert.equal(options.autoSubscribeVideo, false);
  handlers.onUserJoined(99); handlers.onUserJoined(21); handlers.onUserJoined(44);
  assert.deepEqual(subscriptions, [['audio', 21, false], ['video', 21, false]]);
  handlers.onNetworkQuality(99, 3, 3); handlers.onNetworkQuality(21, 4, 3); handlers.onNetworkQuality(0, 2, 2);
  await new Promise(resolve => setTimeout(resolve, 1));
  assert.deepEqual(events.filter(e => e.type === 'networkQuality').map(e => e.uid), [21, 0]);
  handlers.onLocalAudioStateChanged(1, 0); handlers.onLocalVideoStateChanged(0, 2, 0);
  handlers.onLocalVideoStateChanged(1, 1, 0); handlers.onRemoteVideoStateChanged(21, 2, 0);
  handlers.onRemoteVideoStateChanged(99, 1, 0);
  await new Promise(resolve => setTimeout(resolve, 1));
  assert.deepEqual(events.filter(e => e.type === 'mediaTrackState').map(e => [e.track, e.state, e.uid]),
    [['localAudio', 1, undefined], ['localVideo', 2, undefined], ['remoteVideo', 2, 21]]);
  mixed.videoReady({role: 'remote', ready: true, probe: false, disposed: false, id: 2, renderId: 'flutter'});
  assert.equal(canvases.at(-1), 'flutter');
  let rendered;
  const presenters = [];
  const stopPresenters = host.observeFullscreen((full, w) => presenters.push(w));
  const ticket = host.attach(snapshot => { rendered = snapshot; }, subWindow);
  assert.equal(presenters.at(-1), subWindow);
  await invoke(mixed, 'updatePresentation', {sessionId: 'live', mode: 'full', canControl: true, muted: true,
    cameraEnabled: false, speaker: false, quality: 'hd', bindingFailed: true});
  assert.deepEqual([rendered.canControl, rendered.muted, rendered.cameraEnabled, rendered.speaker, rendered.quality, rendered.bindingFailed],
    [true, true, false, false, 'hd', true]);
  for (const [mic, camera] of [[true, false], [true, true], [false, true], [false, false]]) {
    await invoke(mixed, 'updatePresentation', { sessionId: 'live', mode: 'full', primaryVideo: 'local',
      showsCallSurface: true, microphoneCaptureFailed: mic, cameraCaptureFailed: camera });
    assert.deepEqual([rendered.microphoneCaptureFailed, rendered.cameraCaptureFailed], [mic, camera]);
    assert.deepEqual([rendered.muted, rendered.cameraEnabled, rendered.showsCameraOffBackground('local')], [false, true, false]);
  }
  // Drive the same snapshot channel used by the app, including reopen and role swaps.
  for (const [primaryVideo, cameraEnabled, miniRemoteVideo, mode, showsCallSurface, expectedRole, cardAvatar] of [
    ['local',  false, true,  'full', true,  'local',  undefined],
    ['local',  true,  true,  'full', true,  null,     undefined],
    ['remote', true,  false, 'full', true,  'remote', undefined],
    ['local',  true,  false, 'full', true,  null,     'remote'],
    ['local',  false, false, 'full', true,  'local',  'remote'],
    ['remote', false, false, 'full', true,  'remote', 'local'],
    ['remote', false, true,  'full', true,  null,     'local'],
    ['remote', false, false, 'mini', true,  null,     'remote'],
    ['remote', false, false, 'full', false, null,     'local'],
  ]) {
    await invoke(mixed, 'updatePresentation', {sessionId: 'live', primaryVideo, cameraEnabled,
      miniRemoteVideo, mode, showsCallSurface});
    assert.equal(rendered.cardAvatarRole, cardAvatar);
    for (const role of ['local', 'remote']) {
      assert.equal(rendered.showsCameraOffBackground(role), role === expectedRole);
    }
  }
  for (const action of ['toggleMuted', 'toggleCamera', 'switchCamera', 'toggleSpeaker', 'toggleQuality', 'setQualitySd', 'setQualityHd', 'swapVideo', 'rebindVideo']) {
    host.action(ticket, 'live', action);
    assert.deepEqual(events.at(-1), {type: 'presentationAction', sessionId: 'live', action});
  }
  // The requested output may already be visible before the OS reports its new route.
  for (const [audioRoute, speaker] of [['earpiece', false], ['earpiece', true], ['speaker', true], ['speaker', false],
    ['wired', false], ['bluetooth', false], ['other', true], ['other', false]]) {
    await invoke(mixed, 'updatePresentation', {sessionId: 'live', mode: 'full', audioRoute, speaker});
    assert.equal(rendered.speaker, speaker, 'keep the shared effective speaker selection');
    assert.equal(rendered.audioRoute, audioRoute, 'keep the observed route label');
  }
  for (const showsCallSurface of [false, true]) {
    await invoke(mixed, 'updatePresentation', {sessionId: 'live', mode: 'full', showsCallSurface,
      errorCode: 'tokenRefreshFailed', needsToken: true, canRefreshToken: true});
    assert.ok(rendered.needsToken && rendered.canRefreshToken);
    host.action(ticket, 'live', 'refreshToken');
    assert.equal(events.at(-1).action, 'refreshToken');
  }
  assert.deepEqual([0, 3599999, 3600000, 3661000].map(hostTypes.formatCallDuration),
    ['00:00','59:59','01:00:00','01:01:01']);
  const update = (change) => invoke(mixed, 'updatePresentation', {sessionId: 'live', mode: 'full', ...change});
  await update({errorCode: 'sdkError', controlErrorLabel: '摄像头切换失败'});
  assert.equal(rendered.controlErrorLabel, '摄像头切换失败');
  await update({localAvatarPath: '/data/storage/el2/base/files/portrait.png'});
  assert.equal(rendered.controlErrorLabel, '');
  assert.equal(rendered.localAvatarPath, '/data/storage/el2/base/files/portrait.png');
  await update({localAvatarPath: 'https://example.invalid/avatar'});
  assert.equal(rendered.localAvatarPath, '');
  testTime = 10000;
  await update({localWeak:true});
  assert.equal(rendered.weakNotice, '当前你的网络不佳');
  assert.equal(host.weakNoticeRemainingMs, 3000);
  testTime += 1200;
  await update({localWeak:true, mode:'mini'});
  assert.equal(host.weakNoticeRemainingMs, 1800, 'changing window size must not replay the same toast');
  testTime += 1801;
  await update({localWeak:true});
  assert.equal(host.weakNoticeRemainingMs, 0);
  await update({localWeak:true,remoteWeak:true});
  assert.equal(rendered.weakNotice, '当前双方网络不佳');
  assert.equal(host.weakNoticeRemainingMs, 3000);
  await update({remoteWeak:true});
  assert.equal(rendered.weakNotice, '当前对方网络不佳');
  assert.equal(host.weakNoticeRemainingMs, 0, 'partial recovery closes the obsolete both-sides toast');
  await update({localWeak:true});
  assert.equal(host.weakNoticeRemainingMs, 3000, 'a newly weak side starts its own toast');
  await update({});
  assert.equal(host.weakNoticeRemainingMs, 0, 'recovery clears the toast immediately');
  await update({remoteWeak:true});
  await update({remoteWeak:true,phase:'ending'});
  assert.equal(host.weakNoticeRemainingMs, 0, 'ending clears the toast');
  const detachedHost = new hostTypes.CustomerRtcHost();
  const weak = new hostTypes.HostSnapshot({argument: key => ({sessionId:'new',localWeak:true})[key]});
  detachedHost.update(weak);
  detachedHost.attach(() => {});
  assert.equal(detachedHost.weakNoticeRemainingMs, 0, 'native does not replay weakness reported on a Flutter page');
  testTime = undefined;
  const actionsBefore = events.length;
  host.action(ticket, 'expired', 'hangup');
  assert.equal(events.length, actionsBefore, 'old session cannot issue control through a current native view');
  host.surface(ticket, 'live', 'remote', 'native', true);
  assert.equal(canvases.at(-1), 'native');

  host.surface(ticket, 'live', 'local', 'local-native', true);
  const beforeResize = canvases.length;
  handlers.onVideoSizeChanged(1, 0, 1280, 720, 0);
  handlers.onVideoSizeChanged(0, 99, 1280, 720, 0);
  assert.deepEqual([host.localAspect, host.remoteAspect], [0, 0], 'ignore non-primary and unselected cameras');
  handlers.onFirstLocalVideoFrame(0, 1280, 720);
  assert.equal(host.localAspect, 16/9);
  handlers.onVideoSizeChanged(0, 0, 1280, 720, 270);
  handlers.onVideoSizeChanged(0, 21, 640, 480, 0);
  handlers.onFirstLocalVideoFrame(0, 1280, 720);
  handlers.onVideoSizeChanged(0, 0, 0, 720, 90);
  assert.deepEqual([host.localAspect, host.remoteAspect], [9/16, 4/3]);
  const Layout = hostTypes.VideoPlacement;
  const netPreviewTurn = () => 90 + new Layout(host.localAspect, 812, 375, 812, 375, -90).angle;
  assert.equal(netPreviewTurn(), 0, 'cancel the panel rotation on rear preview');
  const { remoteViewingAngle } = hostTypes;
  for (const [x, y, expected] of [[0, 9.8, 0], [9.8, 0, 90], [0, -9.8, 180], [-9.8, 0, -90]]) {
    const held = remoteViewingAngle(x, y, 0);
    assert.equal(held, expected);
    for (const [a, b] of [[0, 0], [3, -1], [6.9, 6.9], [-7.1, 6.7], [NaN, 8]]) {
      assert.equal(remoteViewingAngle(a, b, held), held, 'flat or ambiguous motion keeps the previous direction');
    }
  }
  for (const angle of [0, 90, -90, 180, -180]) {
    for (const ratio of [0, 1, 9/16, 16/9]) {
      const main = new Layout(ratio, 812, 375, 812, 375, angle);
      const inset = new Layout(ratio, 812, 375, 84, 150, angle);
      assert.deepEqual([main.angle, inset.angle], [angle, angle]);
      assert.deepEqual([main.width, main.height], [inset.width, inset.height], 'swapping never resizes a live surface');
      if (ratio) assert.ok(Math.abs(main.width / main.height - ratio) < 1e-6);
      const quarterTurn = angle % 180 !== 0;
      if (quarterTurn) {
        const portrait = new Layout(ratio, 375, 812, 375, 812, 0);
        assert.deepEqual([main.width, main.height, main.scale], [portrait.width, portrait.height, portrait.scale],
          'the local preview keeps its dimensions and crop even before the first frame');
      }
      for (const [layout, w, h] of [[main,812,375], [inset,84,150]]) {
        const x = layout.scale * (quarterTurn ? layout.height : layout.width);
        const y = layout.scale * (quarterTurn ? layout.width : layout.height);
        assert.ok(x >= w - 1e-6 && y >= h - 1e-6, 'uniformly cover the slot');
        assert.ok(Math.abs(x-w) < 1e-6 || Math.abs(y-h) < 1e-6, 'only one axis may be cropped');
      }
    }
  }
  assert.equal(canvases.length, beforeResize, 'SDK size callbacks never rebind the video');
  for (const primaryVideo of ['local', 'remote', 'local']) {
    await invoke(mixed, 'updatePresentation', {sessionId: 'live', mode: 'full', primaryVideo, canSwapVideo: true});
    assert.equal(rendered.primaryVideo, primaryVideo);
    assert.equal(rendered.canSwapVideo, true);
    assert.equal(host.renderId('remote', 'live'), 'native');
    assert.equal(host.renderId('local', 'live'), 'local-native');
  }
  // Native pages may mount later than the Dart callback and return from
  // background after several ticks. The host's business clock owns all labels.
  testTime = 10000;
  await update({miniElapsedMs: 41000,connectedDurationMs:null,mode:'mini'});
  assert.equal(rendered.durationLabel(testTime + 1000),'00:42');
  testTime += 1300;
  await update({miniElapsedMs: 42300,connectedDurationMs:3599500,mode:'mini'});
  assert.equal(rendered.nextTickMs(testTime),500, 'schedule display on the shared next-second boundary');
  assert.equal(rendered.nextTickMs(testTime + 499),1);
  assert.equal(rendered.durationLabel(testTime + 500),'01:00:00');
  testTime += 500;
  await update({miniElapsedMs: 42800,connectedDurationMs:3600000,mode:'full'});
  assert.equal(rendered.durationLabel(testTime + 1150),'01:00:01');
  const sampled = rendered;
  testTime += 62000;
  host.foreground();
  assert.equal(rendered,sampled, 'resume reuses the original monotonic anchor');
  assert.equal(rendered.durationLabel(testTime),'01:01:02');
  await update({phase:'ending',connectedDurationMs:3662400,miniElapsedMs:999});
  assert.equal(rendered.durationLabel(testTime + 10000),'01:01:02', 'ending freezes the final business duration');
  testTime = undefined;
  const waitingMini = {sessionId: 'live', mode: 'mini', phase: 'waiting', awaitingAnswer: true};
  await invoke(mixed, 'updatePresentation', waitingMini);
  assert.equal(rendered.compactCard, true);
  host.action(ticket, 'live', 'restore');
  assert.equal(events.at(-1).action, 'restore');
  const canvasCount = canvases.length;
  for (const change of [{mode: 'full'}, {awaitingAnswer: false}, {probe: true}, {errorCode: 'sdkError'}, {bindingFailed: true}, {restartRequired: true},
    {phase: 'ending'}, {phase: 'reconnecting'}]) {
    await invoke(mixed, 'updatePresentation', {...waitingMini, ...change});
    assert.equal(rendered.compactCard, false, JSON.stringify(change));
  }
  const accepted = {...waitingMini, phase: 'connected', awaitingAnswer: false,
    answeredMiniCard: true, connectedDurationMs: 0, showsCallSurface: true};
  for (const primaryVideo of ['local', 'remote']) {
    for (const remoteVideo of [false, true, false]) {
      await invoke(mixed, 'updatePresentation', {...accepted, primaryVideo, remoteVideo});
      assert.equal(rendered.timedCard, true, 'zero duration is a valid acceptance sample');
      assert.equal(rendered.cardShowsVideo, remoteVideo);
    }
  }
  for (const change of [{answeredMiniCard: false}, {connectedDurationMs: null}, {mode: 'full'}, {probe: true}]) {
    await invoke(mixed, 'updatePresentation', {...accepted, ...change});
    assert.equal(rendered.compactCard, false, JSON.stringify(change));
  }
  // The media-only elapsed sample comes from a real peer and does not set business acceptance.
  const peer = {...waitingMini, awaitingAnswer: false, miniElapsedMs: 8000, connectedDurationMs: null};
  for (const notice of [{localWeak: true}, {remoteWeak: true}, {errorCode: 'sdkError'}, {bindingFailed: true},
    {restartRequired: true}, {phase: 'ending'}, {phase: 'reconnecting'}]) {
    await invoke(mixed, 'updatePresentation', {...peer, ...notice, remoteVideo: true});
    assert.equal(rendered.timedCard, true);
    assert.equal(rendered.compactCard, true, 'an established mini remains compact until the session ends');
    assert.equal(rendered.miniElapsedMs, 8000);
    assert.equal(rendered.connectedDurationMs, -1);
    assert.equal(rendered.cardShowsVideo, true, 'full-screen notices never cover remote frames in mini mode');
  }
  await invoke(mixed, 'updatePresentation', {...peer, phase: 'reconnecting', remoteVideo: true, miniRemoteVideo: false});
  assert.equal(rendered.timedCard, true);
  assert.equal(rendered.cardShowsVideo, false, 'a stale last remote frame must not replace the portrait');
  await invoke(mixed, 'updatePresentation', {...peer, remoteVideo: true, miniRemoteVideo: true});
  assert.equal(rendered.cardShowsVideo, true, 'a newly available remote picture restores video');
  for (const probe of [false, true]) {
    const preview = {...waitingMini, awaitingAnswer: false, previewMiniCard: true, probe, remoteVideo: true};
    await invoke(mixed, 'updatePresentation', preview);
    assert.equal(rendered.compactCard, true);
    assert.equal(rendered.timedCard, false, 'no time before a real peer or business acceptance');
    assert.equal(rendered.cardShowsVideo, false);
    await invoke(mixed, 'updatePresentation', {...preview, bindingFailed: true});
    assert.equal(rendered.compactCard, false);
  }
  await invoke(mixed, 'updatePresentation', {...waitingMini, mode: 'full', awaitingAnswer: false});
  assert.equal(canvases.length, canvasCount, 'presentation changes keep the live native video canvas');
  mixed.onDetachedFromAbility();
  assert.equal(destroyed, 0); assert.equal(mixed.session, 'live');
  assert.equal(host.back(), true); assert.equal(events.at(-1).action, 'minimize');
  const next = host.attach(() => {});
  host.surface(next, 'live', 'remote', 'native2', true);
  host.detach(ticket); host.surface(ticket, 'live', 'remote', 'native', false);
  assert.equal(canvases.at(-1), 'native2', 'stale destroy must not unbind replacement');
  host.detach(next); assert.equal(canvases.at(-1), 'flutter');
  assert.equal(presenters.at(-1), undefined); stopPresenters();
  videoEngine.setupRemoteVideo = () => -17;
  await assert.rejects(invoke(mixed, 'rebindVideo', {sessionId: 'live'}),
    error => safeError(error, 'sdkError', 'rebindVideo', 'retryOperation', -17));
  await new Promise(resolve => setTimeout(resolve, 1));
  const failure = events.find(e => e.type === 'videoBindingError'); assert.equal(failure.role, 'remote');
  assert.equal(failure.details.get('sdkCode'), -17); assert.equal(mixed.session, 'live');
  videoEngine.setupRemoteVideo = () => 0;
  await invoke(mixed, 'rebindVideo', {sessionId: 'live'});
  await invoke(mixed, 'switchCamera', {sessionId: 'live'});
  handlers.onVideoSizeChanged(0, 0, 1280, 720, 90);
  assert.equal(netPreviewTurn(), 0, 'front-camera mirroring does not change the panel rotation');
  await invoke(mixed, 'setVideoQuality', {sessionId: 'live', quality: 'hd'});
  assert.deepEqual([dimensions.width, dimensions.height, captures.length, direction], [1280, 720, 1, 1]);
  const setEncoder = videoEngine.setVideoEncoderConfiguration;
  videoEngine.setVideoEncoderConfiguration = () => -9;
  await assert.rejects(invoke(mixed, 'setVideoQuality', {sessionId: 'live', quality: 'sd'}),
    error => safeError(error, 'sdkError', 'setVideoQuality', 'retryOperation', -9));
  assert.deepEqual([dimensions.width, dimensions.height, captures.length, direction], [1280, 720, 1, 1]);
  videoEngine.setVideoEncoderConfiguration = setEncoder;
  await invoke(mixed, 'setVideoQuality', {sessionId: 'live', quality: 'sd'});
  assert.deepEqual([dimensions.width, dimensions.height], [640, 360]);
  handlers.onUserOffline(99);
  assert.equal(subscriptions.length, 2, 'a foreign UID cannot change subscription state');
  handlers.onUserOffline(21);
  assert.deepEqual(subscriptions.slice(2), [['audio', 21, true], ['video', 21, true]]);
  handlers.onUserJoined(99);
  assert.equal(mixed.remoteUid, 0);
  mixed.onDetachedFromEngine({}); await new Promise(resolve => setTimeout(resolve, 1)); assert.equal(destroyed, 1);

  handlers.onVideoSizeChanged(0, 0, 1280, 720, 90);
  assert.deepEqual([host.localAspect, host.remoteAspect], [0, 0], 'discard stale frame geometry after teardown');

  let finishPermission, creates = 0;
  requestPermissions = () => new Promise(resolve => { finishPermission = resolve; });
  create = () => { creates++; return videoEngine; };
  const waiting = new Plugin(); waiting.onAttachedToAbility(mockAbility);
  const pendingJoin = invoke(waiting, 'join', {sessionId: 'pending', appId: '0'.repeat(32), channel: 'test', token: 'test', uid: 2});
  waiting.onDetachedFromAbility(); await assert.rejects(pendingJoin, error => error.code === 'cancelled');
  finishPermission({authResults: [0, 0]}); await Promise.resolve();
  assert.equal(creates, 0, 'a permission reply from a detached ability must not create a new engine');

  // A background transition may precede EventChannel.onListen. A quick
  // foreground transition must not resurrect that same pending session.
  const safety = new Plugin(), backgroundEvents = [];
  safety.onAttachedToAbility(mockAbility);
  safety.host.connect(safety);
  const safetyArgs = {sessionId:'early', appId:'0'.repeat(32), channel:'test', token:'t', uid:3};
  await invoke(safety, 'updatePresentation', {sessionId:'early',phase:'joining'});
  safety.host.background();
  const receiver = {success: event => { if (event.get('type') === 'hostBackground') backgroundEvents.push(event.get('sessionId')); }};
  safety.onListen(null, receiver);
  assert.deepEqual(backgroundEvents, ['early'], 'onListen must replay the background transition');
  safety.host.background();
  await invoke(safety, 'updatePresentation', {sessionId:'early',phase:'joining'});
  safety.onCancel(null); safety.onListen(null, receiver);
  assert.deepEqual(backgroundEvents, ['early'], 'deliver once across listener startup, duplicate background and presentation refresh');
  let requests = 0;
  requestPermissions = () => { requests++; return new Promise(resolve => { finishPermission = resolve; }); };
  await assert.rejects(invoke(safety, 'join', safetyArgs), e => e.code === 'host_background');
  assert.equal(requests, 0);
  await invoke(safety, 'updatePresentation', {sessionId:'late',phase:'joining'});
  assert.deepEqual(backgroundEvents, ['early','late'], 'new sessions while backgrounded receive their own event');
  safety.host.foreground();
  await assert.rejects(invoke(safety, 'join', {...safetyArgs,sessionId:'late'}), e => e.code === 'host_background');
  assert.equal(requests, 0, 'foreground must not revive an interrupted session');

  await invoke(safety, 'updatePresentation', {sessionId:'permission',phase:'joining'});
  const latePermission = invoke(safety, 'join', {...safetyArgs,sessionId:'permission'});
  assert.equal(requests, 1);
  safety.onCancel(null);
  safety.host.background(); safety.host.foreground();
  finishPermission({authResults: [0,0]});
  await assert.rejects(latePermission, e => e.code === 'host_background');
  safety.onListen(null, receiver);
  assert.deepEqual(backgroundEvents, ['early','late','permission']);
  assert.equal(creates, 0, 'permission success after background cannot create RTC even if app already returned');
  safety.onCancel(null);
  await invoke(safety, 'updatePresentation', {sessionId:'queuedA',phase:'joining'});
  safety.host.background();
  await invoke(safety, 'updatePresentation', {sessionId:'queuedB',phase:'joining'});
  safety.host.foreground();
  safety.onListen(null, receiver);
  assert.deepEqual(backgroundEvents.slice(-2), ['queuedA','queuedB']);
  await assert.rejects(invoke(safety, 'join', {...safetyArgs,sessionId:'queuedA'}), e => e.code === 'host_background');

  // Permission was requested before Dart had published a presentation. The
  // native join still has to see the complete background/foreground cycle.
  await invoke(safety, 'updatePresentation', {sessionId:null});
  const unpublished = invoke(safety, 'join', {...safetyArgs,sessionId:'unpublished'});
  safety.host.background(); safety.host.foreground(); finishPermission({authResults:[0,0]});
  await assert.rejects(unpublished, e => e.code === 'host_background');
  assert.equal(creates, 0);
  assert.equal(backgroundEvents.at(-1), 'unpublished');

  // No EventChannel listener or presentation snapshot is required to stop
  // physical capture on app background. Leave must await the same native destroy.
  requestPermissions = async () => ({authResults:[0,0]});
  const activeId = 'live-without-dart';
  await invoke(safety, 'join', {...safetyArgs,sessionId:activeId});
  safety.onCancel(null);
  let completeDestroy;
  destroy = () => new Promise(resolve => { completeDestroy = resolve; });
  safety.host.background();
  assert.equal(safety.session, activeId);
  await new Promise(resolve => setTimeout(resolve, 450));
  assert.equal(safety.session, null);
  assert.equal(typeof completeDestroy, 'function', 'ordinary background must destroy even without a Dart listener');
  await assert.rejects(invoke(safety, 'join', {...safetyArgs,sessionId:activeId}), e => e.code === 'host_background');
  const release = invoke(safety, 'leave', {sessionId:activeId});
  completeDestroy();
  assert.equal((await release).get('releaseStatus'), 'released');
  assert.equal((await invoke(safety, 'leave', {sessionId:activeId})).get('releaseStatus'), 'released');
  safety.host.foreground(); safety.onListen(null, receiver);
  assert.equal(backgroundEvents.at(-1), activeId);
  assert.equal(creates, 1);
  creates = 0;
  destroy = async () => {};
  safety.onDetachedFromEngine({});

  // TelephonyKit and Agora are mocked here. No subscriber or phone number is needed.
  const phonePlugin = new Plugin(), phoneEvents = [];
  let flutterAppLifecycle;
  const appContext = {
    on: (event, callback) => { assert.equal(event,'applicationStateChange'); flutterAppLifecycle = callback; },
    off: (_event, callback) => { assert.equal(callback,flutterAppLifecycle); flutterAppLifecycle = undefined; }
  };
  phonePlugin.onAttachedToAbility({getAbility: () => ({context: {getApplicationContext: () => appContext}})});
  phonePlugin.host.connect(phonePlugin);
  phonePlugin.onListen(null, {success: event => phoneEvents.push(Object.fromEntries(event))});
  const gate = id => invoke(phonePlugin, 'getSystemCallState', id ? {sessionId:id} : {});
  const phoneJoin = id => invoke(phonePlugin, 'join', {...safetyArgs, sessionId:id});
  for (const [raw, expected] of [[-1,'unknown'],[0,'idle'],[1,'ringing'],[2,'active'],[3,'active']]) {
    currentPhoneState = raw;
    assert.equal(await gate(), expected);
  }
  let phonePermissions = 0, phoneCreates = 0;
  const media = [];
  const phoneEngine = {...videoEngine,
    enableLocalAudio: enabled => { media.push(['capture',enabled]); return 0; },
    muteLocalAudioStream: muted => { media.push(['mute',muted]); return 0; },
    adjustPlaybackSignalVolume: level => { media.push(['volume',level]); return 0; },
    setEnableSpeakerphone: enabled => { media.push(['speaker',enabled]); return 0; }};
  create = () => { phoneCreates++; return phoneEngine; };
  requestPermissions = () => { phonePermissions++; return new Promise(resolve => { finishPermission = resolve; }); };
  assert.equal(await gate('blocked'), 'active');
  await assert.rejects(phoneJoin('blocked'), e => e.code === 'system_call_busy');
  assert.equal(phonePermissions, 0);
  currentPhoneState = 0;
  assert.equal(await gate('cancel'), 'idle');
  assert.equal(slots.size, 2);
  const stale = slots.get(1);
  await invoke(phonePlugin,'endSystemCallObservation',{sessionId:'stale'});
  assert.equal(slots.size, 2);
  await invoke(phonePlugin,'endSystemCallObservation',{sessionId:'cancel'});
  assert.equal(slots.size, 0);
  const racing = phoneJoin('racing');
  currentPhoneState = 1;
  finishPermission({authResults:[0,0]});
  await assert.rejects(racing, e => e.code === 'system_call_busy');
  assert.equal(phoneCreates, 0);
  currentPhoneState = 0;
  requestPermissions = async () => ({authResults:[0,0]});
  const signal = (slot,state,globalState = state) => {
    currentPhoneState = globalState;
    slots.get(slot)({state});
  };
  const presentQueuedCall = async id => {
    await gate(id);
    await invoke(phonePlugin, 'updatePresentation', {sessionId:id,phase:'waiting',mode:'mini',awaitingAnswer:true});
  };
  const queuedId = 'queued-without-rtc';
  await presentQueuedCall(queuedId);
  phonePlugin.host.background(); // Phone UI covers the waiting window before its telephony event.
  await invoke(phonePlugin, 'updatePresentation', {sessionId:queuedId,phase:'waiting',queueLabel:'前方1人'});
  signal(1,1);
  signal(1,0);
  await new Promise(resolve => setTimeout(resolve, 450));
  assert.deepEqual(phoneEvents.filter(e => e.sessionId === queuedId).map(e => [e.type,e.state]),
    [['systemCallState','ringing'],['systemCallState','idle']], 'decline/missed calls preserve the pre-admission queue');
  phonePlugin.host.foreground();
  phonePlugin.host.background();
  await new Promise(resolve => setTimeout(resolve, 450));
  assert.equal(phoneEvents.filter(e => e.type === 'hostBackground' && e.sessionId === queuedId).length, 1,
    'ordinary Home after returning interrupts the waiting call');
  await invoke(phonePlugin, 'endSystemCallObservation', {sessionId:queuedId});
  phonePlugin.host.foreground();
  const answeredId = 'answered-in-queue';
  await presentQueuedCall(answeredId);
  signal(0,1); // Telephony first, background callback second.
  phonePlugin.host.background();
  signal(0,3);
  assert.deepEqual(phoneEvents.filter(e => e.sessionId === answeredId).map(e => [e.type,e.state]),
    [['systemCallState','ringing'],['systemCallState','active']], 'an answered phone call ends the queued session once');
  assert.equal(phoneCreates, 0, 'waiting never starts RTC');
  assert.equal(slots.size, 0, 'answer releases the pre-join observer');
  await invoke(phonePlugin, 'updatePresentation', {sessionId:null});
  phonePlugin.host.foreground();
  currentPhoneState = 0;
  phoneEvents.length = 0;
  await phoneJoin('live-phone');
  await invoke(phonePlugin,'updatePresentation',{sessionId:'live-phone',phase:'connected'});
  const stateEvents = () => phoneEvents.filter(e => e.type === 'systemCallState').map(e => e.state);
  stale({state:3});
  assert.equal(phonePlugin.session, 'live-phone');
  phonePlugin.host.background(); // App callback arrives before the phone observer.
  flutterAppLifecycle.onApplicationBackground();
  await invoke(phonePlugin,'updatePresentation',{sessionId:'live-phone',phase:'connected'});
  assert.equal(phonePlugin.session, 'live-phone');
  await new Promise(resolve => setTimeout(resolve, 40));
  signal(1,1);
  signal(0,0,1); // An idle SIM cannot clear the ringing SIM.
  assert.equal(phonePlugin.session, 'live-phone');
  phonePlugin.handlers('live-phone', phonePlugin.generation).onLocalAudioStateChanged(3,8);
  signal(1,0);
  await new Promise(resolve => setTimeout(resolve, 1350));
  phonePlugin.host.background();
  await invoke(phonePlugin,'updatePresentation',{sessionId:'live-phone',phase:'connected'});
  assert.equal(phonePlugin.session, 'live-phone', 'the phone owns this whole background cycle after decline');
  assert.deepEqual(media,[['mute',true],['volume',0]], 'decline while the dialer covers the app keeps mic and playback held');
  await invoke(phonePlugin,'setMuted',{sessionId:'live-phone',muted:false});
  assert.deepEqual(media.at(-1), ['mute',true], 'a delayed unmute command cannot republish audio in background');
  phonePlugin.host.foreground();
  assert.deepEqual(media.at(-1), ['mute',true], 'wait for process foreground as well as the mixed host');
  flutterAppLifecycle.onApplicationForeground();
  assert.deepEqual(stateEvents(),['ringing','idle']);
  assert.deepEqual(media, [['mute',true],['volume',0],['mute',true],['capture',true],['mute',false],['volume',100],['speaker',true]]);
  assert.equal(phoneEvents.filter(e => e.type === 'hostBackground').length, 0);
  await invoke(phonePlugin,'setMuted',{sessionId:'live-phone',muted:true});
  routeDevice = 3;
  media.length = 0;
  signal(0,1);
  signal(0,0);
  assert.deepEqual(media, [['mute',true],['volume',0],['mute',true],['volume',100]], 'decline preserves mute and external audio output');
  media.length = 0;
  signal(0,1);
  flutterAppLifecycle.onApplicationBackground(); // Flutter host without a CustomerRtcHost callback.
  signal(0,0);
  assert.deepEqual(media,[['mute',true],['volume',0]]);
  flutterAppLifecycle.onApplicationForeground();
  flutterAppLifecycle.onApplicationForeground();
  assert.deepEqual(media,[['mute',true],['volume',0],['mute',true],['volume',100]]);
  signal(0,1);
  signal(0,3);
  assert.equal(phonePlugin.session, null);
  assert.deepEqual(stateEvents().slice(-2), ['ringing','active']);
  assert.equal(slots.size, 0);
  await invoke(phonePlugin,'leave',{sessionId:'live-phone'});
  currentPhoneState = 0;
  await phoneJoin('ordinary');
  signal(1,1);
  phonePlugin.host.background();
  signal(1,0);
  phonePlugin.host.foreground();
  phonePlugin.host.background();
  await new Promise(resolve => setTimeout(resolve, 450));
  assert.equal(phonePlugin.session, null, 'the next ordinary background ends the RTC session');
  await invoke(phonePlugin,'leave',{sessionId:'ordinary'});
  phonePlugin.host.foreground();
  await phoneJoin('destroyed');
  signal(1,1);
  phonePlugin.host.background();
  phonePlugin.host.destroy();
  assert.equal(phonePlugin.session, null, 'host destruction must override a confirmed dialer background');
  await invoke(phonePlugin,'leave',{sessionId:'destroyed'});
  phonePlugin.host.foreground();
  currentPhoneState = 0;
  await phoneJoin('outgoing');
  const outgoingSlot = slots.get(1);
  phonePlugin.onCancel(null);
  signal(1,2);
  assert.equal(phonePlugin.session, null);
  phonePlugin.onListen(null, {success: event => phoneEvents.push(Object.fromEntries(event))});
  assert.deepEqual(phoneEvents.at(-1),{type:'systemCallState',sessionId:'outgoing',state:'active'});
  await invoke(phonePlugin,'leave',{sessionId:'outgoing'});
  currentPhoneState = 0;
  outgoingSlot({state:0});
  phonePlugin.onDetachedFromEngine({});
  assert.equal(flutterAppLifecycle,undefined);
  create = () => { creates++; return videoEngine; };

  // Use real channel, presentation, lifecycle and resource ownership code. Only the OHOS/RTC APIs are replaced.
  const audioPlugin = new Plugin(), audioEvents = [], videoActions = [];
  const flush = () => new Promise(resolve => setImmediate(resolve));
  const audioHost = audioPlugin.host;
  audioPlugin.onAttachedToAbility({getAbility: () => ({context: {
    abilityInfo: {name:'EntryAbility', bundleName:'app.bundle'},
    applicationInfo: {accessTokenId:17},
    getApplicationContext: () => ({on() {}, off() {}})
  }})});
  audioHost.connect(audioPlugin);
  const audioSink = {success: m => audioEvents.push(Object.fromEntries(m))};
  audioPlugin.onListen(null, audioSink);
  let cameraError = false;
  create = () => ({...videoEngine,
    stopPreview: () => { videoActions.push('stopPreview'); return 0; },
    startPreview: () => { videoActions.push('startPreview'); return 0; },
    enableLocalVideo: enabled => { videoActions.push(enabled); return cameraError ? -1 : 0; },
    setupLocalVideo: () => { videoActions.push('bind'); return 0; },
    leaveChannel: () => { videoActions.push('leave'); return 0; },
    enableLocalAudio: enabled => { videoActions.push(enabled ? 'capture' : 'stop-capture'); return 0; },
    muteLocalAudioStream: muted => { videoActions.push(muted ? 'mute' : 'unmute'); return 0; },
    adjustPlaybackSignalVolume: volume => { videoActions.push('play' + volume); return 0; }
  });
  const liveAudio = async sessionId => {
    await invoke(audioPlugin, 'join', {...safetyArgs, sessionId});
    const view = {sessionId, phase:'connected', mode:'mini', backgroundAudio:true};
    await invoke(audioPlugin, 'updatePresentation', view);
    await flush();
    videoActions.length = 0;
    audioEvents.length = 0;
    return view;
  };
  const endAudio = async view => {
    await invoke(audioPlugin, 'leave', view);
    await invoke(audioPlugin, 'updatePresentation', {sessionId:null});
    audioHost.foreground();
    assert.equal(listeners.size, 0);
    assert.equal(sessions.at(-1).destroyed, true);
  };
  const lifecycle = () => audioEvents.filter(e => e.type.startsWith('host')).map(e => [e.type, e.sessionId]);
  const retained = await liveAudio('voice');
  assert.deepEqual(started[0].modes, ['voip']);
  assert.equal(started[0].agent.wants[0].abilityName, 'EntryAbility');
  const av = sessions[0];
  assert.equal(av.active, true);
  assert.equal(av.type, 'voice_call');
  assert.equal(av.metadata.name, '视频客服');
  assert.deepEqual(av.states.at(-1), {state:2, muted:false});
  await invoke(audioPlugin, 'setMuted', {...retained, muted:true});
  await flush();
  assert.deepEqual(av.states.at(-1), {state:2, muted:true});
  audioHost.background();
  audioHost.background();
  await invoke(audioPlugin, 'updatePresentation', {...retained, phase:'reconnecting', muted:true});
  assert.equal(started.length, 1);
  assert.deepEqual(videoActions, ['mute','stopPreview',false]);
  assert.equal(audioPlugin.session, 'voice');
  assert.equal(audioHost.snapshot.mode, 'mini');
  assert.deepEqual(lifecycle(), [['hostAudioBackground','voice']]);
  audioHost.foreground();
  audioHost.foreground();
  assert.deepEqual(videoActions, ['mute','stopPreview',false,true,'startPreview','bind']);
  assert.deepEqual(lifecycle(), [['hostAudioBackground','voice'],['hostAudioForeground','voice']]);
  assert.deepEqual(Object.keys(av.commands), ['hangUp']);
  await invoke(audioPlugin,'setCameraEnabled',{...retained,enabled:false});
  videoActions.length = 0;
  audioPlugin.onCancel(null);
  audioHost.background();
  audioPlugin.onListen(null, audioSink);
  assert.deepEqual(lifecycle().at(-1), ['hostAudioBackground','voice']);
  audioHost.foreground();
  assert.equal(videoActions.includes(true),false,'the user disabled their camera');
  audioHost.background();
  await invoke(audioPlugin,'setCameraEnabled',{...retained,enabled:true});
  assert.equal(videoActions.includes(true),false,'late controls may not reactivate background capture');
  audioHost.foreground();
  assert.equal(videoActions.includes(true),true);
  audioHost.background();
  av.commands.hangUp();
  assert.equal(audioEvents.at(-1).action, 'hangup');
  await endAudio(retained);
  assert.deepEqual(stopped, [1]);
  assert.equal(videoActions.at(-1),'leave');

  const cancelled = await liveAudio('revoked');
  av.commands.hangUp();
  assert.equal(audioEvents.some(e => e.action === 'hangup'), false, 'old controls cannot affect a new call');
  audioHost.background();
  listeners.get('continuousTaskCancel')({id:1});
  assert.equal(audioPlugin.session, 'revoked');
  listeners.get('continuousTaskCancel')({id:2});
  await flush();
  assert.equal(audioPlugin.session, null);
  assert.deepEqual(lifecycle().at(-1), ['hostBackground','revoked']);
  await endAudio(cancelled);
  assert.deepEqual(stopped, [1], 'already cancelled by the OS');

  let completeStart;
  issueTask = () => new Promise(resolve => { completeStart = resolve; });
  const late = await liveAudio('late-task');
  audioHost.background();
  audioHost.foreground();
  const releaseTask = endAudio(late);
  await flush();
  await assert.rejects(invoke(audioPlugin,'join',{...safetyArgs,sessionId:'racing'}),e => e.code === 'busy');
  completeStart({continuousTaskId:3});
  await releaseTask;
  assert.deepEqual(stopped,[1,3],'a late grant must be released before redial');

  issueTask = async () => { throw Error('denied'); };
  const denied = await liveAudio('denied');
  assert.equal(audioPlugin.session,'denied','resource refusal does not end a foreground call');
  audioHost.background();
  await new Promise(resolve => setTimeout(resolve,450));
  assert.deepEqual(lifecycle(),[['hostBackground','denied']]);
  await endAudio(denied);
  inventory = [{abilityName:'EntryAbility',continuousTaskId:71,backgroundModes:['voip'],suspendState:false}];
  const count = started.length;
  const shared = await liveAudio('existing-task');
  audioHost.background();
  assert.deepEqual(lifecycle(),[['hostAudioBackground','existing-task']]);
  await endAudio(shared);
  assert.equal(started.length, count);
  assert.deepEqual(stopped,[1,3],'do not stop an external task');

  const declined = await liveAudio('decline-in-background');
  audioPlugin.audioLifecycle.onApplicationBackground();
  audioHost.background();
  videoActions.length = 0;
  signal(0,1);
  audioPlugin.handlers(declined.sessionId, audioPlugin.generation).onLocalAudioStateChanged(3,8);
  signal(0,0);
  assert.deepEqual(videoActions,['mute','play0','capture','unmute','play100'],
    'a declined phone call restores duplex audio immediately without opening the camera');
  assert.equal(audioPlugin.session, declined.sessionId);
  assert.deepEqual(lifecycle(), [['hostAudioBackground',declined.sessionId]]);
  audioHost.foreground();
  audioPlugin.audioLifecycle.onApplicationForeground();
  await invoke(audioPlugin,'setMuted',{...declined, muted:true});
  audioHost.background();
  videoActions.length = 0;
  signal(0,1);
  audioPlugin.handlers(declined.sessionId, audioPlugin.generation).onLocalAudioStateChanged(3,8);
  signal(0,0);
  assert.deepEqual(videoActions,['mute','play0','mute','play100'],
    'decline must preserve an intentional mute while restoring playback in the background');
  signal(0,1);
  signal(0,3);
  assert.equal(audioPlugin.session,null);
  await endAudio(declined);
  currentPhoneState = 0;

  const interrupted = await liveAudio('ringing');
  audioHost.background();
  signal(0,1);
  listeners.get('continuousTaskSuspend')({continuousTaskId:71});
  signal(0,0);
  assert.ok(videoActions.includes('mute'));
  assert.ok(!videoActions.includes('unmute'));
  audioHost.foreground();
  assert.ok(videoActions.includes('unmute'));
  audioHost.background();
  signal(0,3);
  assert.equal(audioPlugin.session,null);
  await endAudio(interrupted);
  currentPhoneState = 0;

  const failedCamera = await liveAudio('camera-fail');
  cameraError = true;
  audioHost.background();
  await new Promise(resolve => setTimeout(resolve,450));
  assert.deepEqual(lifecycle(),[['hostBackground','camera-fail']]);
  await endAudio(failedCamera);
  cameraError = false;
  const restore = await liveAudio('camera-restore');
  audioHost.background();
  cameraError = true;
  audioHost.foreground();
  await new Promise(resolve => setTimeout(resolve,5));
  assert.ok(audioEvents.some(e => e.type === 'mediaTrackState' && e.track === 'localVideo' && e.state === 3));
  assert.equal(audioPlugin.session, 'camera-restore');
  cameraError = false;
  await endAudio(restore);

  const suspended = await liveAudio('suspend');
  audioHost.background();
  listeners.get('continuousTaskSuspend')({continuousTaskId:71});
  await flush();
  assert.equal(audioPlugin.session, null);
  assert.deepEqual(lifecycle().at(-1),['hostBackground','suspend']);
  await endAudio(suspended);

  deviceInfo.sdkApiVersion = 20;
  const legacyTask = {abilityName:'EntryAbility',notificationId:8,continuousTaskId:59,backgroundModes:['voip']};
  issueTask = async () => { inventory = [legacyTask]; return {notificationId:8}; };
  inventory = [];
  const legacy = await liveAudio('legacy');
  audioHost.background();
  assert.deepEqual(lifecycle(),[['hostAudioBackground','legacy']]);
  await endAudio(legacy);
  assert.deepEqual(stopped, [1,3,undefined], 'API 20 stops the task by Ability after verifying the notification');
  inventory = [];
  const replaced = await liveAudio('replaced');
  inventory = [{...legacyTask,continuousTaskId:60,backgroundModes:['audioPlayback']}];
  await endAudio(replaced);
  assert.deepEqual(stopped, [1,3,undefined], 'API 20 must not release the replacement task');
  deviceInfo.sdkApiVersion = 21;
  inventory = [];
  issueTask = async () => ({notificationId:8});
  let queries = 0;
  readTasks = async () => ++queries >= 3 ? [legacyTask] : [];
  const grantRace = await liveAudio('task-inventory-lag');
  await endAudio(grantRace);
  assert.equal(stopped.at(-1),59,'cleanup retries task identity when the initial task inventory was stale');
  readTasks = async () => [];
  const unidentified = await liveAudio('unidentified');
  const outcome = await invoke(audioPlugin,'leave', unidentified);
  assert.equal(outcome.get('releaseStatus'), 'releasedWithWarnings',
    'an unidentified grant cannot be reported as released');
  assert.equal(stopped.at(-1),59,'never cancel all Ability tasks just because the platform omitted a task id');
  await endAudio(unidentified);
  issueTask = () => new Promise(resolve => { completeStart = resolve; });
  const grantAfterIdle = await liveAudio('grant-after-idle');
  audioHost.background();
  signal(0,1);
  signal(0,0);
  assert.ok(!videoActions.includes('unmute'),'do not restore until the VoIP grant arrives');
  completeStart({continuousTaskId:90});
  await flush();
  assert.deepEqual(videoActions.slice(-2),['unmute','play100']);
  listeners.get('continuousTaskSuspend')({continuousTaskId:90});
  assert.equal(audioPlugin.session, null, 'a past ringing event must not mask later task suspension');
  await endAudio(grantAfterIdle);
  assert.equal(stopped.at(-1),90);
  async function waitingAudioContract() {
    // The same granted microphone is used before and after a background answer.
    const sources = [], pushes = [], operations = [];
    function newSource() {
      const source = {state:1, listeners:{}, starts:0, releases:0,
        on(name,fn) { this.listeners[name]=fn; },
        off(name) { delete this.listeners[name]; },
        async start() { this.starts++; this.state=2; },
        async stop() { this.state=3; },
        async release() { this.releases++; this.state=4; }};
      sources.push(source);
      return source;
    }
    audio.createAudioCapturer = async settings => {
      assert.equal(settings.capturerInfo.source,7);
      assert.equal(settings.streamInfo.samplingRate,16000);
      return newSource();
    };
    issueTask = async () => ({continuousTaskId:started.length});
    const waiting = sessionId => ({sessionId,phase:'waiting',waitingAudio:true,businessState:'ringing',mode:'full'});
    const answer = sessionId => ({...waiting(sessionId),phase:'joining',businessState:'accepted'});
    const present = async snapshot => { await invoke(audioPlugin,'updatePresentation',snapshot); await flush(); };
    const admit = (sessionId, extra={}) => invoke(audioPlugin,'join',
      {...safetyArgs,sessionId,waitingAudio:true,cameraFacing:'rear',...extra});
    let rtcCallbacks, joinedOptions, sdkOpens=0, joinAttempts=0;
    create = config => {
      sdkOpens++;
      rtcCallbacks = config.mEventHandler;
      return {...videoEngine,
        createCustomAudioTrack:(type,cfg) => { assert.equal(type,1); assert.equal(cfg.enableLocalPlayback,false); return 7; },
        destroyCustomAudioTrack:track => { operations.push(['destroyTrack',track]); return 0; },
        pushExternalAudioFrame:(pcm,ts,rate,channels,bytes,track) => {
          pushes.push([pcm.byteLength,ts,rate,channels,bytes,track]); return 0;
        },
        enableLocalAudio:v => { assert.equal(v,false,'never open a second SDK microphone'); return 0; },
        enableAudio:()=>0,
        muteLocalAudioStream:m => { operations.push(['mute',m]); return 0; },
        adjustPlaybackSignalVolume:v => { operations.push(['volume',v]); return 0; },
        updateChannelMediaOptions:v=>{ operations.push(['publishCamera',v.publishCameraTrack]); return 0; },
        enableVideo:()=>{ operations.push('video'); return 0; },
        startPreview:()=>{ operations.push('preview'); return 0; },
        joinChannelWithOptions:(_t,_c,_u,o)=>{ joinAttempts++; joinedOptions=o; return 0; }
      };
    };
    audioEvents.length=0;
    const q='waiting-audio';
    for (const extra of [{waitingAudio:false},{probe:true},{phase:'joining'},{admissionPending:true},{admissionLoading:true}]) {
      await present({...waiting(q),...extra});
    }
    grantMedia=false;
    await present(waiting(q));
    assert.equal(sources.length,0,'no unapproved capture');
    grantMedia=true;
    await present(waiting(q));
    await present(waiting(q));
    assert.equal(sources.length,1);
    assert.equal(sessions.at(-1).states.at(-1).state,3);
    assert.equal(sessions.at(-1).metadata.name, '等待接听');
    const source = sources[0], send = source.listeners.readData;
    const samples = new ArrayBuffer(640);
    send(samples);
    audioHost.background(); audioHost.background();
    await present({...waiting(q),mode:'mini'});
    audioHost.foreground(); audioHost.foreground(); audioHost.background();
    assert.deepEqual(lifecycle(),[['hostAudioBackground',q],['hostAudioForeground',q],['hostAudioBackground',q]]);
    assert.equal(sdkOpens,0,'no SDK or channel before acceptance');
    await assert.rejects(admit(q),e=>e.code==='invalid_arguments');
    await assert.rejects(admit('different-room'),e=>e.code==='host_background');
    await present(answer(q));
    await assert.rejects(admit(q,{waitingAudio:false}),e=>e.code==='host_background');
    testTime=1000;
    await admit(q);
    assert.equal(joinAttempts,1);
    assert.equal(sessions.at(-1).metadata.name, '等待接听');
    assert.equal(joinedOptions.publishCameraTrack,false);
    assert.equal(joinedOptions.publishMicrophoneTrack,false);
    assert.equal(joinedOptions.publishCustomAudioTrack,true);
    assert.equal(joinedOptions.publishCustomAudioTrackId,7);
    assert.equal(joinedOptions.enableAudioRecordingOrPlayout,true);
    assert.equal(joinedOptions.autoSubscribeAudio,false);
    assert.equal(joinedOptions.autoSubscribeVideo,false);
    send(samples);
    assert.equal(pushes.length,0,'do not send on join acceptance');
    rtcCallbacks.onJoinChannelSuccess('test',3);
    rtcCallbacks.onUserJoined(11);
    await present({sessionId:q,phase:'connected',businessState:'accepted',backgroundAudio:true});
    assert.equal(sessions.at(-1).states.at(-1).state,2);
    assert.equal(sessions.at(-1).metadata.name, '视频客服');
    assert.deepEqual(operations,[['volume',100]],'background join restores playout without camera or preview');
    send(samples);
    assert.equal(pushes.length,0,'discard frames crossing the join boundary');
    testTime+=301;
    send(samples);
    assert.deepEqual(pushes,[[320,0,16000,1,2,7],[320,0,16000,1,2,7]]);
    await invoke(audioPlugin,'setMuted',{sessionId:q,muted:true});
    signal(0,1); signal(0,0); testTime+=500; send(samples);
    assert.equal(pushes.length,2,'declining a call does not cancel the user mute');
    await invoke(audioPlugin,'setMuted',{sessionId:q,muted:false});
    testTime+=500; send(samples);
    assert.equal(pushes.length,4);
    signal(0,1);
    source.state=3;
    source.listeners.stateChange(3);
    send(samples);
    assert.equal(pushes.length,4,'no audio during a phone call');
    signal(0,0); await flush();
    assert.equal(source.starts,2,'recover the same capturer after a phone interruption');
    testTime+=500; send(samples);
    assert.equal(pushes.length,6);
    audioHost.foreground();
    assert.equal(operations.filter(x=>x==='video').length,1);
    assert.ok(operations.includes('preview'));
    assert.ok(operations.find(x=>x[0]==='publishCamera' && x[1]));
    const staleRtc = rtcCallbacks;
    await endAudio({sessionId:q});
    assert.equal(source.releases,1);
    assert.equal(operations.filter(x=>x[0]==='destroyTrack').length,1);
    staleRtc.onJoinChannelSuccess('test',3);
    send(samples); testTime=undefined;
    assert.equal(pushes.length,6,'a queued callback cannot send after teardown');
    await present(waiting(q));
    assert.equal(sources.length,1,'a stale update cannot reopen the microphone');
    const early='waiting-cancel';
    await present(waiting(early));
    audioHost.background();
    await present({sessionId:early,phase:'ending'});
    await invoke(audioPlugin,'endSystemCallObservation',{sessionId:early});
    assert.equal(sources.at(-1).releases,1);
    assert.equal(audioPlugin.session,null);
    assert.equal(listeners.size,0);
    audioHost.foreground();
    await present(waiting('incoming-while-waiting'));
    signal(0,1); signal(0,3);
    await invoke(audioPlugin,'endSystemCallObservation',{sessionId:'incoming-while-waiting'});
    assert.equal(sources.at(-1).releases,1);
    currentPhoneState=0;
    const baseCreate=audio.createAudioCapturer;
    let deliverInput;
    audio.createAudioCapturer=()=>new Promise(resolve=>{ deliverInput=resolve; });
    await present(waiting('late-microphone'));
    const stopping=invoke(audioPlugin,'endSystemCallObservation',{sessionId:'late-microphone'});
    await assert.rejects(invoke(audioPlugin,'join',{...safetyArgs,sessionId:'too-soon'}),e=>e.code==='busy');
    const lateInput=newSource();
    deliverInput(lateInput);
    await stopping;
    assert.equal(lateInput.starts,0);
    assert.equal(lateInput.releases,1);
    assert.equal(sdkOpens,1,'no pre-answer case should have created another engine');
    audio.createAudioCapturer=baseCreate;
    await present(waiting('lost-while-waiting'));
    audioHost.background();
    listeners.get('continuousTaskCancel')({id:started.length});
    await invoke(audioPlugin,'endSystemCallObservation',{sessionId:'lost-while-waiting'});
    assert.equal(sources.at(-1).releases,1);
    assert.deepEqual(lifecycle().at(-1),['hostBackground','lost-while-waiting']);
    await present({sessionId:null});
    audioHost.foreground();
    await present(waiting('foreground-answer'));
    await present(answer('foreground-answer'));
    await admit('foreground-answer');
    assert.equal(joinedOptions.publishCameraTrack,true);
    assert.equal(joinedOptions.publishMicrophoneTrack,false);
    // Returning from an arbitrarily long background period must neither
    // recreate the capture stream nor send buffered/muted data.
    const transition = sources.at(-1);
    const beforeHomePushes = pushes.length;
    testTime = 100;
    audioHost.background();
    rtcCallbacks.onJoinChannelSuccess('test',3);
    await present({sessionId:'foreground-answer',phase:'connected',businessState:'accepted',backgroundAudio:true});
    testTime += 3600000;
    transition.listeners.readData(samples);
    assert.equal(pushes.length,beforeHomePushes+2);
    await invoke(audioPlugin,'setMuted',{sessionId:'foreground-answer',muted:true});
    audioHost.foreground();
    testTime += 1000;
    transition.listeners.readData(samples);
    assert.equal(pushes.length,beforeHomePushes+2);
    assert.equal(transition.starts,1);
    assert.equal(audioPlugin.userMuted,true);
    testTime=undefined;
    await endAudio({sessionId:'foreground-answer'});
    await present(waiting('system-hangup'));
    audioPlugin.onCancel(null);
    sessions.at(-1).commands.hangUp();
    await invoke(audioPlugin,'endSystemCallObservation',{sessionId:'system-hangup'});
    assert.equal(sources.at(-1).releases,1,'system hangup releases without a Dart listener');
    audioPlugin.onListen(null,audioSink);
    await present(waiting('ability-teardown'));
    audioHost.background();
    audioHost.destroy();
    await invoke(audioPlugin,'endSystemCallObservation',{sessionId:'ability-teardown'});
    assert.equal(audioPlugin.session,null);
    assert.equal(listeners.size,0);
    assert.equal(slots.size,0);
    await present({sessionId:null});
    audioHost.foreground();
    assert.equal(sources.at(-1).releases,1);
    console.log('PASS: pre-answer permission, dialing, home, custom track, mute, phone, video restore, pre-join cancellation and late callbacks');
  }
  await waitingAudioContract();
  audioPlugin.onDetachedFromEngine({});
  create = () => { creates++; return videoEngine; };

  // A best-effort audio unsubscribe throwing for a departed user must not
  // skip video unsubscribe or reopen that UID after a different peer is selected.
  const peerOperations = [];
  const peers = active('peers', engine({
    muteRemoteAudioStream: (uid, mute) => {
      peerOperations.push(['audio', uid, mute]);
      if (mute) throw new Error('already offline');
      return 0;
    },
    muteRemoteVideoStream: (uid, mute) => { peerOperations.push(['video', uid, mute]); return mute ? -3 : 0; }
  }));
  const peerEvents = peers.handlers('peers', peers.generation);
  await invoke(peers, 'updatePresentation', {sessionId:'peers', mode:'full'});
  peerEvents.onUserJoined(10);
  peerEvents.onVideoSizeChanged(0, 10, 640, 480, 0);
  peerEvents.onUserOffline(99);
  assert.equal(peers.host.remoteAspect, 4/3, 'ignore other departures');
  peerEvents.onUserOffline(10);
  assert.equal(peers.host.remoteAspect, 0, 'clear the outgoing peer geometry within the same session');
  peerEvents.onUserJoined(11); peerEvents.onUserJoined(10);
  assert.equal(peers.remoteUid, 11);
  peerEvents.onFirstRemoteVideoFrame(10, 640, 480);
  peerEvents.onFirstRemoteVideoFrame(11, 720, 1280);
  assert.equal(peers.host.remoteAspect, 9/16, 'a new peer can report only a first frame');
  assert.deepEqual(peerOperations, [['audio',10,false],['video',10,false],['audio',10,true],['video',10,true],
    ['audio',11,false],['video',11,false]]);
  await invoke(peers, 'leave', {sessionId:'peers'});
  // Video subscription fails after audio succeeds. Even failed rollback cannot
  // leave a window where another UID becomes eligible.
  const failedSubs = [], forced = active('partial', engine({
    muteRemoteAudioStream: (uid, muted) => { failedSubs.push([uid, muted]); return muted ? -4 : 0; },
    muteRemoteVideoStream: () => -3
  }));
  let partialError;
  forced.sink = { success: value => { partialError = value; } };
  const onJoined = forced.handlers('partial', forced.generation).onUserJoined;
  onJoined(9); onJoined(10);
  assert.equal(partialError.get('type'), 'error'); assert.equal(partialError.get('sessionId'), 'partial');
  assert.equal(partialError.get('details').get('sdkCode'), -3);
  assert.deepEqual(failedSubs, [[9, false], [9, true]]); assert.equal(forced.session, null);
  await new Promise(resolve => setTimeout(resolve, 1));
  assert.equal((await invoke(forced, 'leave', {sessionId:'partial'})).get('releaseStatus'), 'released');

  // A new FlutterEngine must neither create while old global destroy is pending,
  // nor recover a process whose destroy rejected.
  requestPermissions = async () => ({ authResults: [0, 0] });
  const args = {sessionId: 'old', appId: '0'.repeat(32), channel: 'test', token: 't', uid: 1};
  const owner = new Plugin(), successor = new Plugin(), afterFailure = new Plugin();
  for (const instance of [owner, successor, afterFailure]) {
    instance.onAttachedToAbility(mockAbility);
  }
  destroy = () => new Promise(resolve => { confirm = resolve; });
  await invoke(owner, 'join', args);
  owner.onDetachedFromEngine({});
  await assert.rejects(invoke(successor, 'join', {...args,sessionId:'second'}), e => e.code === 'busy');
  assert.equal(creates, 1);
  confirm(); await new Promise(resolve => setTimeout(resolve, 0));
  await invoke(successor, 'join', {...args,sessionId:'second'});
  destroy = async () => { throw new Error('destroy failed'); };
  successor.onDetachedFromEngine({}); await new Promise(resolve => setTimeout(resolve, 0));
  await assert.rejects(invoke(afterFailure, 'join', {...args,sessionId:'third'}),
    e => safeError(e, 'cleanup_failed', 'join', 'restartRequired'));
  assert.equal(creates, 2);

  console.log('PASS: cleanup, stale events, permissions, selected peer, media, mixed-host handoff, audio routes, phone calls and VoIP background audio lifecycle');
})().catch(error => { console.error(error); process.exitCode = 1; }).finally(() => clearTimeout(deadline));
