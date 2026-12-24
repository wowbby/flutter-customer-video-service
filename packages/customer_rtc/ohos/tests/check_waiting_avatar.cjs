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
const js = ts.transpileModule(fs.readFileSync(process.argv[2], 'utf8'), {
  compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS }
}).outputText;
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
  constraintSize() {}, alignItems() {}, enabled() {}, opacity() {}, accessibilityText() {}, onClick() {}
});
const Stack = component({linearGradient() {}, borderRadius() {}});
const Text = component({
  fontColor() {}, fontSize() {}, maxFontSize() {}, minFontSize() {}, lineHeight() {}, maxLines() {}, textAlign() {}
});
const runtime = {
  exports: {}, require: () => ({}), ViewPU: class {}, Image, ImageFit: {},
  Stack, Column, Text, If: component({}), Color: {}, TextAlign: {}, HorizontalAlign: {}, Alignment: {},
  ViewStackProcessor: {visualState() {}}
};
vm.runInNewContext(js, runtime);

test('only the local camera and media readiness control camera flipping', () => {
  const state = {canControl: true, cameraEnabled: false};
  const view = Object.create(runtime.exports.CustomerRtcOverlay.prototype, {state: {value: state}});
  assert.equal(view.controlEnabled('switchCamera'), false);
  assert.equal(view.controlEnabled('toggleCamera'), true);
  state.cameraEnabled = true;
  assert.equal(view.controlEnabled('switchCamera'), true);
  state.canControl = false;
  assert.equal(view.controlEnabled('switchCamera'), false);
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
    assert.deepEqual([Image.w, Image.h], [diameter, diameter], `avatar after resize to ${height} vp`);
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
    if (type === Text) labels.push(Text.value);
  };
  for (const label of ['', '排队中，前面还有 2 人']) {
    state.queueLabel = label;
    for (const [waitingAudio, accepted] of [[false, false], [true, false], [true, true]]) {
      state.waitingAudio = waitingAudio;
      state.accepted = accepted;
      labels.length = 0;
      view.waiting();
      assert.deepEqual(labels, [label || '等待坐席接听，请稍等…']);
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
    {speaker: false, audioRoute: 'bluetooth'}
  ],
  toggleCamera: [{cameraEnabled: true}, {cameraEnabled: false}],
  hangup: [{showsCallSurface: true}, {showsCallSurface: false}],
  switchCamera: [{canControl: true}, {canControl: false}],
  toggleOrientation: [{canToggleOrientation: true}, {canToggleOrientation: false}]
};
for (const [action, states] of Object.entries(actions)) test(`${action} keeps its column and icon size`, () => {
  const view = Object.create(runtime.exports.CustomerRtcOverlay.prototype, {
    state: {value: {mode: 'full', showsCallSurface: true, canControl: true, canToggleOrientation: true}},
    widthVp: {value: 375, writable: true},
    heightVp: {value: 700, writable: true}
  });
  const updates = [];
  view.observeComponentCreation2 = update => updates.push(update);
  view.actionButton({}, action);
  let initial = true;
  const labels = new Set();
  for (const [width, height, rotated] of [[375, 700, false], [300, 320, false], [375, 700, true], [375, 700, false]]) {
    view.widthVp = width;
    view.heightVp = height;
    view.state.rotated = rotated;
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
