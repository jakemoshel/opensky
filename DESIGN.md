# OpenSkyDrive annotation overlay

Jake chose the hand-drawn direction for rings, arrows, and underlines. Marks appear in place immediately and leave the marked content visible. No stroke animation plays, including with Reduce Motion enabled. The overlay remains click-through.

Use Sky for the default overlay. Sky uses `#8CCBF2` with a 2-point stroke. High contrast uses white at 3 points. A dark outer edge keeps the mark readable on light and dark content. Use a small, stable wobble for an irregular ring, a gently curved leader with an open arrowhead for labels, and a thin curved underline for passages. The view keeps its existing system typography, caption surfaces and positioning.

The TypeScript JSON Render catalog owns rings, label arrows and replies in the native WebKit overlay. Swift still places the overlay and paints text underlines at the resolved page rectangles. New visual components belong in the existing catalog.

## Native interface

The command panel, Settings, History, and setup use neutral macOS light and dark surfaces with blue for selection and primary actions. Keep controls close to the content they affect. Use thin separators within lists and reserve bordered cards for groups of related information.

Model Logs and task history use compact rows inspired by Detent's run trace. Name the model or action first, use text and symbols for the state, and align elapsed times on the right. Use a separate line for details such as token counts and timestamps. Keep model-call history on device and show only call metadata. [Detent UI](https://detentui.com/)

The OpenSkyDrive mark uses an open annotation ring with a rising arrow. The app icon pairs sky blue and white on a dark field. The menu bar uses the same silhouette as a template image.
