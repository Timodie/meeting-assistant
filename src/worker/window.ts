import type { Page } from "playwright";
import { captureSize } from "../core/recording/writer";

function captureBounds() {
  const [w, h] = captureSize().split("x").map(Number);
  return { width: w, height: h };
}
export async function maximizeZoomWindow(page: Page) {
  const cdp = await page.context().newCDPSession(page);
  try {
    const { windowId } = await cdp.send("Browser.getWindowForTarget");
    await cdp.send("Browser.setWindowBounds", {
      windowId,
      bounds: { windowState: "normal" },
    });
    await cdp.send("Browser.setWindowBounds", {
      windowId,
      bounds: { left: 0, top: 0, ...captureBounds() },
    });
    await cdp.send("Browser.setWindowBounds", {
      windowId,
      bounds: { windowState: "fullscreen" },
    });
    const { width, height } = captureBounds();
    await page.waitForFunction(
      ([w, h]) => innerWidth >= w - 20 && innerHeight >= h - 180,
      [width, height],
      { timeout: 20000 },
    );
  } finally {
    await cdp.detach();
  }
}
