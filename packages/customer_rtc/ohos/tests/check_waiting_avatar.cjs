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
const Image = {
  create() {}, scale() {}, objectFit() {}, accessibilityText() {},
  width(value) { this.w = value; },
  height(value) { this.h = value; }
};
const runtime = {
  exports: {}, require: () => ({}), ViewPU: class {}, Image, ImageFit: {},
  Stack: {pop() {}}, Column: {pop() {}}, Text: {pop() {}}
};
vm.runInNewContext(js, runtime);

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
