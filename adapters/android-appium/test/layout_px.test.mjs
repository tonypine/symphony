import assert from "node:assert/strict";
import { test } from "node:test";
import { screenDensity } from "../lib/host.mjs";
import { inLayoutPx } from "../lib/layout_px.mjs";

test("a call and its answer are in the px the app is laid out in, and the driver works in the screen's pixels", async () => {
  const calls = [];
  let asked = 0;
  const frame = { x: 25, y: 50, width: 270, height: 100 };
  const driver = {
    find: async () => ({ elements: [{ role: "button", frame, states: [], handle: "1.0", children: [{ frame }] }] }),
    click: async (params) => (calls.push(params), {}),
    scroll: async (params) => (calls.push(params), { moved: { x: 0, y: 250 } }),
    look: async () => ({ picture: "p.png", picture_size: { width: 1080, height: 2400 }, pixel_density: 2.5, frame: { x: 0, y: 0, width: 1080, height: 2400 }, tree: { frame } }),
    status: async () => ({ state: "running" }),
    close: () => "closed",
  };
  const layout = inLayoutPx(driver, async () => (asked++, 2.5));

  assert.deepEqual(await layout.status({}), { state: "running" });
  assert.equal(asked, 0, "a call with no coordinate asks no density");
  const [found] = (await layout.find({ test_id: "save" })).elements;
  assert.deepEqual(found.frame, { x: 10, y: 20, width: 108, height: 40 });
  assert.deepEqual(found.children[0].frame, found.frame);
  await layout.click({ target: { point: { x: 10, y: 21 } } });
  assert.deepEqual(calls.at(-1), { target: { point: { x: 25, y: 53 } } }, "a point is a whole pixel of the screen");
  assert.deepEqual(await layout.scroll({ target: { handle: "1.0" }, by: { y: 100 } }), { moved: { x: 0, y: 100 } });
  assert.deepEqual(calls.at(-1), { target: { handle: "1.0" }, by: { y: 250 } });
  const look = await layout.look({ target: "screen" });
  assert.deepEqual(look.frame, { x: 0, y: 0, width: 432, height: 960 });
  assert.deepEqual([look.picture_size, look.pixel_density], [{ width: 1080, height: 2400 }, 2.5], "the file keeps its own size");
  assert.equal(layout.close(), "closed", "what is not a method of the protocol is the driver's own");
});

test("the screen's density is its override, else its own, 160 dots an inch being one", async () => {
  const told = (answer) => screenDensity({}, async () => answer);
  assert.equal(await told("Physical density: 420\n"), 2.625);
  assert.equal(await told("Physical density: 420\nOverride density: 320\n"), 2);
  await assert.rejects(told("wm: not found"), (error) => error.code === "adapter_fault");
});
