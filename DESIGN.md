# OpenSkyDiver annotation overlay

Jake chose the hand-drawn direction for rings, arrows, and underlines. Rings draw in over 240 ms, and label arrows and captions fade in over 150 ms. Explicit box annotations use an unfilled outline with the same fade. With Reduce Motion on, annotations appear immediately. Marks leave the target visible. The overlay remains click-through.

Use Sky for the default overlay. Sky uses `#38BDF8` with a 2-point stroke, and high contrast uses white at 3 points. Rings add half a point to the stroke for legibility. A dark outer edge keeps the mark readable on light and dark content. Use a small, stable wobble for an irregular ring, a gently curved leader with an open arrowhead for labels, and a thin curved underline for passages. The view keeps its existing system typography, caption surfaces and positioning.

The TypeScript JSON Render catalog owns rings, label arrows and replies in the native WebKit overlay. Swift still places the overlay and paints text underlines at the resolved page rectangles. New visual components belong in the existing catalog.

## Native interface

Use monochrome navigation and controls with semantic status colors. Sky.panel uses #F5F5F5 / #0C0C0E, Sky.raised uses #FFFFFF / #121214, Sky.ink uses #0A0A0A / #F5F5F5, and Sky.ink2 uses #52525B / #A1A1AA. The Sky annotation preset keeps its sky-blue stroke. Keep system fonts, monospaced times, 4-point spacing increments, 8-point controls and 16-point panels.

The command panel leads with the input and a labeled Speak or Stop button. Show Send with a draft. Put pointer mode, target, video and model under the disclosure. Keep Tasks, Activity and Settings one click away. Use segmented navigation in Settings, a two-step setup progress bar and searchable, split-view history.

Group Activity by session and request. Show calls in chronological order with location, state and duration. Keep older ungrouped entries separate. Use call metadata only. Preserve keyboard navigation, stronger hairlines with Increase Contrast, immediate stop feedback and reduced motion.

The OpenSkyDiver mark shows a goggled skydiver under a parachute. The app icon uses sky blue and white on a dark field. The menu bar and command panel use a simpler monochrome silhouette, with an outline canopy when the microphone is off and a filled canopy when it is on.
