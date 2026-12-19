import React from "react";
import { createRoot } from "react-dom/client";
import { defineCatalog } from "@json-render/core";
import { defineRegistry, JSONUIProvider, Renderer } from "@json-render/react";
import { schema } from "@json-render/react/schema";
import { z } from "zod";

const circle = z.object({
  x: z.number(),
  y: z.number(),
  width: z.number().positive(),
  height: z.number().positive(),
  color: z.string().regex(/^#[0-9a-f]{6}$/i),
  stroke: z.number().positive().max(4),
});

const placement = {
  x: z.number(), y: z.number(), width: z.number().positive(), text: z.string(),
};
const label = z.object({
  ...placement, fromX: z.number(), fromY: z.number(), targetX: z.number(), targetY: z.number(),
  color: z.string().regex(/^#[0-9a-f]{6}$/i),
});
const reply = z.object({ ...placement, height: z.number().nonnegative(), below: z.boolean() });

const catalog = defineCatalog(schema, {
  components: {
    Overlay: { props: z.object({}), slots: ["default"] },
    Circle: { props: circle },
    Label: { props: label },
    Reply: { props: reply },
  },
});

const { registry } = defineRegistry(catalog, {
  components: {
    Overlay: ({ children }) => <>{children}</>,
    Circle: ({ props }) => {
      const parsed = circle.safeParse(props);
      if (!parsed.success) return null;
      const { x, y, width, height, color, stroke } = parsed.data;
      const ellipse = { cx: x + width / 2, cy: y + height / 2, rx: width / 2 + 5, ry: height / 2 + 5 };
      return <svg aria-hidden="true" fill="none">
        <ellipse {...ellipse} stroke="#12151a" strokeWidth={stroke + 2} />
        <ellipse {...ellipse} stroke={color} strokeWidth={stroke} />
      </svg>;
    },
    Label: ({ props }) => {
      const parsed = label.safeParse(props);
      if (!parsed.success) return null;
      const { x, y, width, text, fromX, fromY, targetX, targetY, color } = parsed.data;
      return <>
        <svg aria-hidden="true">
          <line x1={fromX} y1={fromY} x2={targetX} y2={targetY} stroke={color} strokeWidth={1.5} />
          <circle cx={targetX} cy={targetY} r={2.5} fill={color} stroke="#10171e" />
        </svg>
        <div className="label" style={{ left: x, top: y, width }}>
          <span>{text}</span>
        </div>
      </>;
    },
    Reply: ({ props }) => {
      const parsed = reply.safeParse(props);
      if (!parsed.success) return null;
      const { x, y, width, height, below, text } = parsed.data;
      return <div className="reply-area" style={{ left: x, top: y, width, height, justifyContent: below ? "start" : "end" }}>
        <div className="reply"><span>{text}</span></div>
      </div>;
    },
  },
});

const root = createRoot(document.getElementById("annotations"));
window.renderAnnotations = (spec) => {
  root.render(
    <JSONUIProvider registry={registry}>
      <Renderer registry={registry} spec={spec} />
    </JSONUIProvider>,
  );
};
