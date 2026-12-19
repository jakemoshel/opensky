# OpenSky annotation overlay

Jake chose the hand-drawn direction for rings, arrows, and underlines. Marks appear in place immediately and leave the marked content visible. No stroke animation plays, including with Reduce Motion enabled. The overlay remains click-through.

Use the existing overlay presets. Sky uses `#8CCBF2` with a 2-point stroke. High contrast uses white at 3 points. A dark outer edge keeps the mark readable on light and dark content. Use a small, stable wobble for an irregular ring, a gently curved leader with an open arrowhead for labels, and a thin curved underline for passages. The view keeps its existing system typography, caption surfaces and positioning.

The TypeScript JSON Render catalog owns rings, label arrows and replies in the native WebKit overlay. Swift still places the overlay and paints text underlines at the resolved page rectangles. New visual components belong in the existing catalog.
