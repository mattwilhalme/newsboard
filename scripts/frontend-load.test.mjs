import assert from "node:assert/strict";
import test from "node:test";
import { readFile } from "node:fs/promises";

const source = await readFile(new URL("../docs/js/app.js", import.meta.url), "utf8");

test("secondary startup requests run concurrently after the initial overview paint", () => {
  const initialRender = source.indexOf("renderOverview(sources, preliminary.indicators, {});");
  const paintYield = source.indexOf("requestAnimationFrame", initialRender);
  const parallelHydration = source.indexOf("await Promise.all([", paintYield);
  const timeline = source.indexOf("const timelinePromise", paintYield);
  const storyBadges = source.indexOf("const storyBadgesPromise", paintYield);
  const history = source.indexOf("const historyPromise", paintYield);
  const visibleDetails = source.indexOf("await loadVisibleDetails();", parallelHydration);

  assert.ok(initialRender >= 0, "initial overview should render as soon as the live snapshot is ready");
  assert.ok(paintYield > initialRender, "the browser should get a paint opportunity before hydration");
  for (const request of [timeline, storyBadges, history]) {
    assert.ok(request > paintYield && request < parallelHydration, "secondary requests should start before the shared await");
  }
  assert.ok(visibleDetails > parallelHydration, "view-specific detail requests must wait until the initial overview is ready");
});
