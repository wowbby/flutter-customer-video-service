// node tests/check_waiting_avatar.cjs <Hvigor-generated CustomerRtcOverlay.ts>
// Use the compiled ArkUI builder to exercise its actual partial-update closures.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { test } = require('node:test');
const vm = require('node:vm');
const arktsdoc = path.resolve(path.dirname(process.execPath), '../../arktsdoc');
const ts = require(process.env.CUSTOMER_RTC_TYPESCRIPT || require.resolve('typescript', {paths: [__dirname, arktsdoc]}));

assert.ok(process.argv[2], 'Pass the compiled CustomerRtcOverlay.ts from the Hvigor build cache');
function compile(file) {
  return ts.transpileModule(fs.readFileSync(file, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS }
  }).outputText;
}
const host = { exports: {}, require: () => ({ systemDateTime: { TimeType: { STARTUP: 0 }, getUptime: () => 0 } }) };
vm.runInNewContext(compile(path.join(__dirname, '../src/main/ets/components/plugin/HostPresentation.ets')), host);
const js = compile(process.argv[2]);
function component(attributes) {
  return {
    create(value) { this.value = value; },
    pop() {},
    width(value) { this.w = value; },
    height(value) { this.h = value; },
    ...attributes
  };
}
const Image = component({
  scale() {}, objectFit() {}, accessibilityText() {}, aspectRatio() {}, colorFilter() {}
});
const Column = component({
  position(value) { this.pos = value; }, markAnchor() {}, hitTestBehavior() {},
  constraintSize() {}, alignItems() {}, enabled() {}, opacity() {}, accessibilityText() {}, onClick() {}
});
const Stack = component({linearGradient() {}, borderRadius() {}});
const Text = component({
  fontColor() {}, fontSize(size) { this.size = size; }, fontWeight() {}, position() {}, markAnchor() {}, backgroundColor() {},
  maxFontSize() {}, minFontSize() {}, lineHeight(height) { this.line = height; }, maxLines() {}, textAlign() {}
});
const sensor = { SensorId: { GRAVITY: 9 } };
const display = {};
const runtime = {
  __BUNDLE_NAME__: '', __MODULE_NAME__: '',
  exports: {}, require: key => key.includes('/HostPresentation') ? host.exports :
    {default: key.endsWith(':sensor') ? sensor : display}, ViewPU: class {}, Image, ImageFit: {}, setTimeout, clearTimeout,
  Row: component({alignItems() {}, position(value) { this.pos = value; }}), Blank: component({}),
  Button: component({createWithLabel(label) {this.label = label;}, fontSize(size) { this.size = size; },
    fontWeight() {}, accessibilitySelected() {}, padding() {}, backgroundColor() {}, fontColor() {}, onClick() {}}),
  Divider: component({strokeWidth(width) { this.stroke = width; }, color(c) { this.tint = c; }, hitTestBehavior() {}}),
  FontWeight: {}, VerticalAlign: {}, HitTestMode: {}, ButtonType: {},
  Stack, Column, Text, If: component({}), Color: {}, TextAlign: {}, HorizontalAlign: {}, Alignment: {},
  ViewStackProcessor: {visualState() {}}
};
vm.runInNewContext(js, runtime);

test('local stays on device axes and remote follows gravity across main and inset slots', () => {
  const view = Object.create(runtime.exports.CustomerRtcOverlay.prototype);
  const state = { mode: 'full', primaryVideo: 'local', rotated: true };
  Object.defineProperties(view, {
    landscapeSide: {value: 90, writable: true}, heldAngle: {value: 0, writable: true}, displayAngle: {value: 0, writable: true},
    state: {value: state}, viewportWidth: {value: 375}, viewportHeight: {value: 812},
    localAspect: {value: 9/16, writable: true}, remoteAspect: {value: 16/9, writable: true},
    widthVp: {value: 375}, heightVp: {value: 812}, insetX: {value: 0}, insetY: {value: 0}
  });
  // Exercise both generated Stack builders, skipping the native video child.
  runtime.__Common__ = component({});
  runtime.RenderFit = {};
  const turns = [];
  const scales = [];
  Object.assign(Stack, {
    position() {}, opacity() {}, clip() {}, zIndex() {}, hitTestBehavior() {}, renderFit() {},
    rotate(value) { turns.push(value.angle); }, scale(value) { scales.push(value); }
  });
  view.observeComponentCreation2 = (render, type) => { if (type === Stack) render(1, true); };
  for (const aspect of [0, 9/16, 16/9, 1]) {
    view.localAspect = view.remoteAspect = aspect;
    for (const [mode, rotated, localTurn] of [
      ['full', false, 0], ['full', true, -90], ['mini', true, 0], ['mini', false, 0]
    ]) {
      Object.assign(state, {mode, rotated, requestedLandscape: rotated});
      for (const primaryVideo of ['local', 'remote']) {
        state.primaryVideo = primaryVideo;
        for (const [held, native] of [[0, 0], [90, 0], [-90, 0], [180, 0], [90, 90], [-90, 270], [0, 180]]) {
          view.heldAngle = held;
          view.displayAngle = native;
          for (const role of ['local', 'remote']) view.streamLayer(role, 'live');
          const remote = mode === 'full' ? held + native + localTurn : 0;
          assert.equal(turns.length, 2);
          assert.equal(turns[0], localTurn);
          assert.equal((turns[1] + 720) % 360, (remote + 720) % 360);
          turns.length = 0;
        }
      }
    }
  }
  assert.equal(scales.length, 64 * 7);
  assert.ok(scales.every(({x, y}) => x === y && x > 0));
});

test('gravity tracking belongs to the foreground overlay and unregisters only its own callbacks', () => {
  const hostState = host.exports.CustomerRtcHost.shared;
  const state = {sessionId: 'live', mode: 'full', showsCallSurface: true, miniRemoteVideo: true};
  const view = Object.create(runtime.exports.CustomerRtcOverlay.prototype, {
    landscapeSide: {value: 90, writable: true}, heldAngle: {value: 0, writable: true}, displayAngle: {value: 0, writable: true}
  });
  Object.defineProperty(view, 'state', {value: state});
  const sensors = new Set(), displays = new Set();
  sensor.on = (kind, fn) => { assert.equal(kind, 9); sensors.add(fn); };
  sensor.off = (kind, fn) => { assert.equal(kind, 9); sensors.delete(fn); };
  let rotation = 0;
  display.getDefaultDisplaySync = () => ({rotation});
  display.on = (kind, fn) => { assert.equal(kind, 'change'); displays.add(fn); };
  display.off = (kind, fn) => { assert.equal(kind, 'change'); displays.delete(fn); };
  const sync = () => view.syncRemoteTracking(state);
  sync(); sync();
  assert.deepEqual([sensors.size, displays.size], [1, 1]);
  const old = [...sensors][0];
  old({x:9.8, y:0});
  assert.equal(view.heldAngle, 90);
  rotation = 1;
  for (const changed of displays) changed(0);
  assert.equal(view.displayAngle, 90);
  state.mode = 'mini'; sync();
  assert.deepEqual([sensors.size, displays.size], [0, 0]);
  state.mode = 'full'; state.miniRemoteVideo = false; sync();
  assert.equal(sensors.size, 1, 'the remote avatar also tracks gravity');
  old({x:-9.8, y:0});
  assert.equal(view.heldAngle, 90, 'discard stale callbacks after restoring full screen');
  hostState.appBackground = true; sync();
  assert.deepEqual([sensors.size, displays.size], [0, 0]);
  hostState.appBackground = false;
  for (const blocked of [{phase:'ending'}, {probe:true}, {admissionPending:true}, {showsCallSurface:false}]) {
    sync();
    view.syncRemoteTracking({...state, ...blocked});
    assert.deepEqual([sensors.size, displays.size], [0, 0]);
  }
  sync();
  view.stopRemoteTracking();
  assert.deepEqual([sensors.size, displays.size], [0, 0]);
  sensor.on = () => { throw new Error('no gravity sensor'); };
  sync();
  assert.deepEqual([sensors.size, displays.size], [0, 0]);
});

test('landscape controls flip only on a definite left or right hold and swap the safe edges', () => {
  const state = {mode: 'full', rotated: false};
  const view = Object.create(runtime.exports.CustomerRtcOverlay.prototype, {
    state: {value: state}, displayAngle: {value: 0}, heldAngle: {value: 0, writable: true},
    landscapeSide: {value: 90, writable: true}, viewportWidth: {value: 440}, viewportHeight: {value: 900},
    widthVp: {value: 400}, heightVp: {value: 790}, insetX: {value: 10}, insetY: {value: 60}
  });
  for (const [rotated, held, panel, left, top] of [
    [false, 90, 0, 10, 60], [true, 0, 90, 60, 30], [true, -90, -90, 50, 10],
    [true, 0, -90, 50, 10], [true, 180, -90, 50, 10], [true, 90, 90, 60, 30],
    [true, -90, -90, 50, 10], [false, -90, 0, 10, 60], [true, 0, 90, 60, 30]
  ]) {
    state.requestedLandscape = state.rotated = rotated;
    view.heldAngle = held;
    view.updateLandscapeSide();
    assert.deepEqual([view.panelAngle(), view.safeX(), view.safeY()], [panel, left, top]);
    assert.equal(view.streamAngle('local') + panel, 0);
    assert.equal((view.streamAngle('remote') + panel + 360) % 360, (held + 360) % 360);
    if (rotated) assert.equal(view.headerTop() + top, 44);
  }
});

test('the expanded display supplies its own turn and a tap survives a resize before the reply', () => {
  const presenter = new host.exports.CustomerRtcHost();
  const view = Object.create(runtime.exports.CustomerRtcOverlay.prototype, {
    state: {value: null, writable: true}, landscapeSide: {value: 90, writable: true},
    viewportWidth: {value: 0, writable: true}, viewportHeight: {value: 0, writable: true},
    widthVp: {value: 0, writable: true}, heightVp: {value: 0, writable: true},
    heldAngle: {value: NaN, writable: true}, displayAngle: {value: 0, writable: true}
  });
  const apply = (rotated, mode = 'full', sessionId = 'live') => {
    const snapshot = new host.exports.HostSnapshot();
    Object.assign(snapshot, {sessionId, mode, rotated, showsCallSurface:true});
    presenter.update(snapshot);
    view.state = snapshot;
    view.updateLandscapeSide();
  };
  const move = (width, height, rotation, held) => {
    view.viewportWidth = view.widthVp = width;
    view.viewportHeight = view.heightVp = height;
    view.heldAngle = held;
    view.displayAngle = rotation;
    view.updateLandscapeSide();
  };
  const check = (panel, landscape) => {
    assert.equal(view.panelAngle(), panel);
    assert.equal(view.controlLabel('toggleOrientation'), landscape ? '切换竖屏' : '切换横屏');
    assert.equal(view.canvasWidth() > view.canvasHeight(), landscape);
    assert.equal(view.streamAngle('local') + panel, 0);
    assert.equal(view.streamAngle('remote') + panel, 0);
  };
  let ticket = presenter.attach(() => {});
  const toggle = () => presenter.action(ticket, 'live', 'toggleOrientation', !view.landscapeMode());
  apply(false);
  move(2584, 1828, 270, NaN); // flat startup on an already rotated inner display
  check(0, true);
  move(2584, 1828, 270, 90);  // HOP-AL00, device top to the left
  check(0, true);
  toggle();
  move(1264, 1848, 0, 0);    // system changes shape before Dart acknowledges the button
  apply(true);
  check(0, false);
  move(2584, 1828, 270, 90);
  check(-90, false);
  toggle(); apply(false);
  check(0, true);
  move(2584, 1828, 90, -90); // device top to the right
  check(0, true);
  apply(false, 'mini');
  assert.equal(view.panelAngle(), 0);
  presenter.detach(ticket);
  ticket = presenter.attach(() => {});
  move(1264, 1848, 0, 0);
  apply(false);
  check(90, true);
  move(2584, 1828, 270, 90);
  check(0, true);
  move(1264, 1848, 0, 0);
  check(90, true);
  apply(false, 'full', 'new');
  check(0, false);
  move(2584, 1828, 270, 90);
  check(0, true);
  presenter.detach(ticket);
});

test('only the full-screen remote portrait turns around the face centre', () => {
  const state = {mode: 'full', rotated: true, requestedLandscape: true};
  const view = Object.create(runtime.exports.CustomerRtcOverlay.prototype, {
    state: {value: state}, landscapeSide: {value: 90, writable: true}, displayAngle: {value: 0}, heldAngle: {value: 0, writable: true},
    widthVp: {value: 375}, heightVp: {value: 812}, viewportWidth: {value: 375}, viewportHeight: {value: 812}
  });
  const rotations = [];
  Stack.rotate = value => rotations.push(value.angle);
  Image.translate = value => { Image.offset = value.y; };
  view.observeComponentCreation2 = (render, type) => {
    if (type === Stack || type === Image) render(1, true);
  };
  for (const inset of [true, false]) {
    state.mode = 'full';
    for (const held of [0, 90, -90, 180]) {
      view.heldAngle = held;
      view.remotePortrait(inset);
      assert.equal((rotations.pop() + 360) % 360, (held + 270) % 360);
      assert.equal(Stack.w, Stack.h);
      assert.equal(Image.w, Stack.w);
      assert.ok(Math.abs(Image.offset - 15.5 * Stack.w / 180) < 1e-6);
    }
    state.mode = 'mini';
    view.remotePortrait(inset);
    assert.deepEqual(rotations.splice(0), [0]);
  }
});

test('camera-off flip gives one toast, while busy taps and duplicate commands stay blocked', () => {
  const state = {canControl: true, cameraEnabled: false};
  const view = Object.create(runtime.exports.CustomerRtcOverlay.prototype, {
    state: {value: state}, cameraNotice: {value: false, writable: true}
  });
  const commands = [];
  view.send = a => commands.push(a);
  view.tapControl('switchCamera');
  assert.equal(view.cameraNotice, true);
  const first = view.cameraNoticeTimer;
  view.tapControl('switchCamera');
  assert.equal(view.cameraNoticeTimer, first);
  assert.deepEqual(commands, []);
  view.clearCameraNotice();
  state.cameraEnabled = true;
  view.tapControl('switchCamera');
  state.canControl = false;
  view.tapControl('switchCamera');
  assert.equal(view.cameraNotice, false);
  assert.deepEqual(commands, ['switchCamera']);
});

test('speaker follows the latest selection and accepts repeat taps before the route changes', () => {
  const state = {canControl: true, speaker: false, audioRoute: 'earpiece'};
  const view = Object.create(runtime.exports.CustomerRtcOverlay.prototype, {state: {value: state}});
  const commands = [];
  view.send = action => commands.push(action);
  for (const enabled of [true, false, true]) {
    view.tapControl('toggleSpeaker');
    state.speaker = enabled;
    assert.equal(view.activeControl('toggleSpeaker'), enabled);
    assert.equal(view.controlLabel('toggleSpeaker'), enabled ? '扬声器已开' : '扬声器已关');
    assert.equal(view.controlEnabled('toggleSpeaker'), true);
  }
  state.canControl = false;
  view.tapControl('toggleSpeaker');
  assert.deepEqual(commands, ['toggleSpeaker', 'toggleSpeaker', 'toggleSpeaker']);
});

test('headsets disable only the speaker, including a tap queued before the route changed', () => {
  const state = {canControl: true, speaker: true, audioRoute: 'speaker', cameraEnabled: true};
  const view = Object.create(runtime.exports.CustomerRtcOverlay.prototype, {state: {value: state}});
  const commands = [];
  view.send = action => commands.push(action);
  for (const [route, label] of [['bluetooth', '蓝牙设备'], ['wired', '有线耳机']]) {
    // An earlier speaker preference can still be true during headset takeover.
    state.audioRoute = route;
    assert.equal(view.controlLabel('toggleSpeaker'), label);
    assert.equal(view.controlEnabled('toggleSpeaker'), false);
    assert.equal(view.activeControl('toggleSpeaker'), false);
    view.tapControl('toggleSpeaker');
    assert.equal(view.controlEnabled('toggleMuted'), true);
    assert.equal(view.controlEnabled('toggleCamera'), true);
  }
  assert.deepEqual(commands, []);
  state.audioRoute = 'speaker';
  assert.equal(view.controlEnabled('toggleSpeaker'), true);
  assert.equal(view.activeControl('toggleSpeaker'), true);
  view.tapControl('toggleSpeaker');
  assert.deepEqual(commands, ['toggleSpeaker']);
});

test('waiting and connected views share the same 24 vp minimize icon', () => {
  const state = {mode: 'full', showsCallSurface: false};
  const view = Object.create(runtime.exports.CustomerRtcOverlay.prototype, {
    state: {value: state}, qualityMenuOpen: {value: false}, cameraNotice: {value: false}
  });
  const icons = [];
  view.waiting = view.controls = () => {};
  view.ifElseBranchUpdateFunction = (_n, render) => render();
  view.observeComponentCreation2 = (update, type) => {
    if (type !== Image && type !== runtime.If) return;
    update(1, true);
    if (type === Image) icons.push([Image.value.params[0], Image.w, Image.h]);
  };
  for (const connected of [false, true, false]) {
    state.showsCallSurface = connected;
    icons.length = 0;
    view.fullChrome();
    assert.deepEqual(icons[0], ['app.media.call_minimize_connected', 24, 24]);
  }
});

test('full header uses the media midpoint and shared first-row centre, only mini shows card time', () => {
  const state = {mode: 'full', showsCallSurface: true, connectedDurationMs: 8000, durationLabel: () => '00:08',
    quality: 'hd', cardAvatarRole: 'remote', miniElapsedMs: 8000};
  const view = Object.create(runtime.exports.CustomerRtcOverlay.prototype, {
    state: {value: state}, widthVp: {value: 375}, heightVp: {value: 760}, viewportX: {value: 0},
    landscapeSide: {value:90, writable:true},
    viewportY: {value: 0}, viewportWidth: {value: 375}, viewportHeight: {value: 812},
    insetX: {value: 0}, insetY: {value: 44}, qualityMenuOpen: {value: false}, cameraNotice: {value: false}, now: {value: 0}
  });
  view.controls = () => {};
  view.ifElseBranchUpdateFunction = (_n, render) => render();
  const labels = [];
  view.observeComponentCreation2 = (update, type) => {
    if (![runtime.Row, Column, Text, runtime.If].includes(type)) return;
    update(1, true);
    if (type === Text) labels.push([Text.value, Text.size]);
  };
  for (const angle of [90, -90, 0]) {
    view.landscapeSide = angle;
    state.requestedLandscape = state.rotated = angle !== 0;
    labels.length = 0;
    view.fullChrome();
    assert.equal(Column.pos.x + view.safeX(), view.canvasWidth() / 2);
    assert.equal(Column.pos.y + 12, runtime.Row.pos.y + 22);
    view.cardFace();
    assert.deepEqual(labels, [['高清', 15], ['00:08', 17], ['通话时长', 13]]);
    assert.equal(view.cardCenterY() + 1.5, view.cardHeight() / 2);
  }
  state.mode = 'mini';
  state.timedCard = state.compactCard = true;
  labels.length = 0;
  view.cardFace();
  assert.deepEqual(labels, [['00:08',14]]);
  assert.equal(view.cardCenterY() + 1.5, 64);
});

test('quality options both keep 53vp touch targets with one centred, inset hairline', () => {
  const view = Object.create(runtime.exports.CustomerRtcOverlay.prototype, {
    state: {value: {mode: 'full', quality: 'hd'}}, widthVp: {value: 375}
  });
  const rows = [];
  view.observeComponentCreation2 = (update, type) => {
    if (type !== runtime.Button && type !== runtime.Divider) return;
    update(1, true);
    rows.push(type === runtime.Button ? [type.label, type.h, type.size] : [type.w, type.stroke, type.tint]);
  };
  view.qualityMenu();
  assert.deepEqual(rows, [['标清', 53, 15], ['高清',53,15], [80,0.5,'#12000000']]);
});

test('call route and reconnection labels match the other hosts', () => {
  const state = {audioRoute: 'bluetooth', phase: 'reconnecting', speaker: false, muted: true, cameraEnabled: false};
  const view = Object.create(runtime.exports.CustomerRtcOverlay.prototype, {state: {value: state}});
  assert.equal(view.controlLabel('toggleSpeaker'), '蓝牙设备');
  state.audioRoute = 'wired';
  assert.equal(view.controlLabel('toggleSpeaker'), '有线耳机');
  state.audioRoute = 'earpiece';
  assert.equal(view.controlLabel('toggleMuted'), '麦克风已关');
  assert.equal(view.controlLabel('toggleSpeaker'), '扬声器已关');
  assert.equal(view.controlLabel('toggleCamera'), '摄像头已关');
  state.audioRoute = 'speaker';
  state.speaker = true;
  assert.equal(view.controlLabel('toggleSpeaker'), '扬声器已开');
  assert.equal(view.label(), '网络重连中');
});

// A new full-screen overlay can start at zero, or at the old compact card's height.
for (const initialHeight of [0, 150]) test(`waiting avatar follows layout from ${initialHeight} vp`, () => {
  const view = Object.create(runtime.exports.CustomerRtcOverlay.prototype, {
    state: {value: {mode: 'full'}},
    heightVp: {value: initialHeight, writable: true}
  });
  let updateAvatar;
  view.endControl = () => {};
  view.observeComponentCreation2 = (update, component) => {
    if (component === Image) updateAvatar = update;
  };
  view.waiting();
  updateAvatar(1, true);
  for (const [height, diameter] of [[620, 100], [400, 76], [620, 100]]) {
    view.heightVp = height;
    updateAvatar(1, false);
    assert.deepEqual([Image.w, Image.h], [diameter * 1.295, diameter * 1.295], `avatar after resize to ${height} vp`);
  }
});

test('waiting audio never adds a second message to the queue or fallback label', () => {
  const state = {mode: 'full', waitingAudio: false, accepted: false, queueLabel: ''};
  const view = Object.create(runtime.exports.CustomerRtcOverlay.prototype, {
    state: {value: state}, widthVp: {value: 375}, heightVp: {value: 700}
  });
  view.endControl = () => {};
  view.ifElseBranchUpdateFunction = (_n, render) => render();
  const labels = [];
  view.observeComponentCreation2 = (update, type) => {
    if (type === Text || type === runtime.If) update(1, true);
    if (type === Text) labels.push([Text.value, Text.size, Text.line, Text.w]);
  };
  for (const label of ['', '排队中，前面还有 2 人']) {
    state.queueLabel = label;
    for (const [waitingAudio, accepted] of [[false, false], [true, false], [true, true]]) {
      state.waitingAudio = waitingAudio;
      state.accepted = accepted;
      labels.length = 0;
      view.waiting();
      assert.deepEqual(labels, [[label || '已成功进入视频客服，即将开始视频通话', 15, 21, 216]]);
    }
  }
});

// Reuse the compiled closures across state changes and resizes, just as ArkUI
// does. A changing label or active icon must not move the other controls.
const actions = {
  toggleMuted: [{muted: false}, {muted: true}],
  toggleSpeaker: [
    {speaker: true, audioRoute: 'speaker'},
    {speaker: false, audioRoute: 'earpiece'},
    {speaker: false, audioRoute: 'bluetooth'},
    {speaker: false, audioRoute: 'wired'}
  ],
  toggleCamera: [{cameraEnabled: true}, {cameraEnabled: false}],
  hangup: [{showsCallSurface: true}, {showsCallSurface: false}],
  switchCamera: [{canControl: true}, {canControl: false}],
  toggleOrientation: [{canToggleOrientation: true}, {canToggleOrientation: false}]
};
for (const [action, states] of Object.entries(actions)) test(`${action} keeps its column and icon size`, () => {
  const view = Object.create(runtime.exports.CustomerRtcOverlay.prototype, {
    state: {value: {mode: 'full', showsCallSurface: true, canControl: true, canToggleOrientation: true}},
    landscapeSide: {value:90}, widthVp: {value: 375, writable: true}, viewportWidth: {value:375, writable:true},
    heightVp: {value: 700, writable: true}, viewportHeight: {value:700, writable:true}
  });
  const updates = [];
  view.observeComponentCreation2 = update => updates.push(update);
  view.actionButton({}, action);
  let initial = true;
  const labels = new Set();
  for (const [width, height, rotated] of [[375, 700, false], [300, 320, false], [375, 700, true], [375, 700, false]]) {
    view.widthVp = width;
    view.heightVp = height;
    view.viewportWidth = width;
    view.viewportHeight = height;
    view.state.requestedLandscape = view.state.rotated = rotated;
    const panelWidth = rotated ? height : width;
    const compact = (rotated ? width : height) < 340;
    const icon = compact ? 20 : 27.5;
    const circle = compact ? 36 : 55;
    for (const state of states) {
      Object.assign(view.state, state);
      for (const element of [Column, Stack, Image, Text]) element.w = element.h = undefined;
      updates.forEach((update, index) => update(index + 1, initial));
      initial = false;
      assert.deepEqual({
        column: Column.w, gap: Column.value.space, icon: [Image.w, Image.h],
        circle: [Stack.w, Stack.h], label: [Text.w, Text.h]
      }, {
        column: Math.min(327, panelWidth) / 3, gap: compact ? 3 : 8, icon: [icon, icon],
        circle: [circle, circle], label: ['100%', 18]
      }, `${action} at ${width}x${height} vp, rotated=${rotated}, ${JSON.stringify(state)}`);
      labels.add(Text.value);
    }
  }
  if (action !== 'switchCamera') assert.ok(labels.size >= states.length, 'expected distinct control labels');
});
