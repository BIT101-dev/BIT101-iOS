#!/usr/bin/env python3
"""Render a Markdown architecture canvas into an interactive HTML graph."""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_MD = ROOT / "Docs" / "architecture-canvas.md"
DEFAULT_OUT = ROOT / ".build" / "architecture-canvas.html"

COLORS = {
    "blue": ("#3b82f6", "#132238", "#1d3b66"),
    "green": ("#22c55e", "#10261b", "#1c4d32"),
    "orange": ("#f97316", "#2b1910", "#593018"),
    "purple": ("#a855f7", "#20142e", "#462666"),
    "teal": ("#14b8a6", "#0e2626", "#194d4c"),
}


@dataclass
class Edge:
    source: str
    target: str
    label: str
    dashed: bool = False


@dataclass
class Node:
    name: str
    group: str
    color: str
    summary: str = ""
    items: list[tuple[str, str]] = field(default_factory=list)
    edges: list[Edge] = field(default_factory=list)
    files: int = 0
    lines: int = 0
    path_hint: str = ""


@dataclass
class Group:
    name: str
    color: str
    nodes: list[Node] = field(default_factory=list)


@dataclass
class Canvas:
    title: str
    subtitle: str
    groups: list[Group]


def parse_header(text: str) -> tuple[str, str]:
    match = re.match(r"^(.*?)\s*\{([^}]+)\}\s*$", text.strip())
    if not match:
        return text.strip(), "teal"
    tokens = match.group(2).split()
    color = next((t for t in tokens if t in COLORS), "teal")
    return match.group(1).strip(), color


def parse_markdown(path: Path) -> Canvas:
    title = "Architecture Canvas"
    subtitle_lines: list[str] = []
    groups: list[Group] = []
    current_group: Group | None = None
    current_node: Node | None = None

    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line == "---":
            continue
        if line.startswith("# "):
            heading = line[2:].strip()
            if not groups and "{" not in heading:
                title = heading
            else:
                name, color = parse_header(heading)
                current_group = Group(name=name, color=color)
                groups.append(current_group)
                current_node = None
            continue
        if line.startswith("## "):
            if current_group is None:
                current_group = Group(name="默认分组", color="teal")
                groups.append(current_group)
            name, color = parse_header(line[3:].strip())
            current_node = Node(name=name, group=current_group.name, color=color)
            current_group.nodes.append(current_node)
            continue
        if line.startswith("- "):
            if current_node is None:
                continue
            body = line[2:].strip()
            if body.startswith("→ ") or body.startswith("⇢ "):
                dashed = body.startswith("⇢ ")
                rest = body[2:].strip()
                parts = re.split(r"\s*[:：]\s*", rest, maxsplit=1)
                target = parts[0].strip()
                label = parts[1].strip() if len(parts) > 1 else ""
                current_node.edges.append(
                    Edge(current_node.name, target, label, dashed)
                )
            else:
                parts = re.split(r"\s+[-–—]\s+", body, maxsplit=1)
                left = parts[0].strip()
                right = parts[1].strip() if len(parts) > 1 else ""
                current_node.items.append((left, right))
            continue
        if current_node is not None and not current_node.summary:
            current_node.summary = line
        elif not groups:
            subtitle_lines.append(line)

    return Canvas(title=title, subtitle=" ".join(subtitle_lines), groups=groups)


def collect_swift_stats(node: Node) -> None:
    mod_dir = ROOT / "Modules" / node.name / "Sources"
    app_dir = ROOT / node.name
    target = mod_dir if mod_dir.is_dir() else (app_dir if app_dir.is_dir() else None)
    if target is None:
        return
    swift_files = sorted(target.rglob("*.swift"))
    node.files = len(swift_files)
    node.lines = sum(
        len(f.read_text(encoding="utf-8", errors="ignore").splitlines())
        for f in swift_files
    )
    node.path_hint = str(target.relative_to(ROOT))


def build_payload(canvas: Canvas) -> dict:
    all_nodes: list[Node] = []
    for group in canvas.groups:
        for node in group.nodes:
            collect_swift_stats(node)
            all_nodes.append(node)

    known = {n.name for n in all_nodes}
    in_counts = {n.name: 0 for n in all_nodes}
    out_counts = {n.name: 0 for n in all_nodes}
    edges: list[dict] = []
    for node in all_nodes:
        for edge in node.edges:
            if edge.target not in known:
                continue
            out_counts[edge.source] += 1
            in_counts[edge.target] += 1
            edges.append(
                {
                    "source": edge.source,
                    "target": edge.target,
                    "label": edge.label,
                    "dashed": edge.dashed,
                    "color": COLORS.get(node.color, COLORS["teal"])[0],
                }
            )

    groups_data = []
    for group in canvas.groups:
        accent, bg, border = COLORS.get(group.color, COLORS["teal"])
        nodes_data = []
        for node in group.nodes:
            n_accent, n_bg, n_border = COLORS.get(node.color, COLORS["teal"])
            nodes_data.append(
                {
                    "name": node.name,
                    "group": group.name,
                    "accent": n_accent,
                    "bg": n_bg,
                    "border": n_border,
                    "summary": node.summary,
                    "items": [{"path": p, "desc": d} for p, d in node.items],
                    "files": node.files,
                    "lines": node.lines,
                    "pathHint": node.path_hint,
                    "inCount": in_counts[node.name],
                    "outCount": out_counts[node.name],
                }
            )
        groups_data.append(
            {
                "name": group.name,
                "accent": accent,
                "bg": bg,
                "border": border,
                "nodes": nodes_data,
            }
        )

    return {
        "title": canvas.title,
        "subtitle": canvas.subtitle,
        "groups": groups_data,
        "edges": edges,
    }


HTML_TEMPLATE = """<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>__TITLE__</title>
<style>
  * { box-sizing: border-box; margin: 0; padding: 0; }
  body {
    background: #0b0f14;
    color: #e6edf3;
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", sans-serif;
    overflow: hidden;
    height: 100vh;
    width: 100vw;
    user-select: none;
  }
  #toolbar {
    position: fixed; top: 14px; left: 16px; right: 16px; z-index: 20;
    display: flex; align-items: center; gap: 12px;
    background: rgba(15, 20, 27, 0.9);
    border: 1px solid #243040;
    border-radius: 12px;
    padding: 10px 16px;
    backdrop-filter: blur(12px);
  }
  #toolbar h1 { font-size: 15px; font-weight: 600; color: #f0f6fc; white-space: nowrap; }
  #toolbar .sub {
    font-size: 12px; color: #8b949e; overflow: hidden;
    text-overflow: ellipsis; white-space: nowrap; flex: 1;
  }
  #search {
    background: #0d1117; border: 1px solid #30363d; color: #e6edf3;
    border-radius: 8px; padding: 5px 10px; font-size: 12px; width: 170px;
    outline: none;
  }
  #search:focus { border-color: #3b82f6; }
  .btn {
    background: #161d27; border: 1px solid #2d3748; color: #cbd5e1;
    border-radius: 8px; padding: 5px 10px; font-size: 12px; cursor: pointer;
    white-space: nowrap;
  }
  .btn:hover { background: #1f2937; color: #fff; }
  .btn.active { border-color: #14b8a6; color: #5eead4; background: #0f2928; }
  #viewport { width: 100vw; height: 100vh; cursor: grab; overflow: hidden; position: relative; }
  #viewport.dragging { cursor: grabbing; }
  #stage { transform-origin: 0 0; position: absolute; top: 0; left: 0; }
  svg#edges { position: absolute; top: 0; left: 0; overflow: visible; pointer-events: none; }
  .group-box {
    position: absolute; border-radius: 14px; border: 1.5px solid;
    padding: 14px; box-shadow: 0 8px 28px rgba(0, 0, 0, 0.35);
  }
  .group-title {
    font-size: 14px; font-weight: 700; letter-spacing: 0.3px;
    margin-bottom: 10px; display: flex; align-items: center; gap: 8px;
  }
  .group-dot { width: 8px; height: 8px; border-radius: 50%; display: inline-block; }
  .node-card {
    position: absolute; border-radius: 11px; border: 1px solid;
    background: #111822; padding: 10px 12px;
    transition: opacity 0.16s ease, box-shadow 0.16s ease, border-color 0.16s ease;
    cursor: pointer;
  }
  .node-card:hover, .node-card.focused {
    box-shadow: 0 0 0 2px rgba(255,255,255,0.22), 0 10px 24px rgba(0,0,0,0.45);
    z-index: 6;
  }
  .node-card.dimmed { opacity: 0.2; }
  .node-head {
    display: flex; align-items: baseline; justify-content: space-between;
    gap: 8px; margin-bottom: 4px;
  }
  .node-name { font-size: 13px; font-weight: 700; color: #f8fafc; }
  .node-meta { font-size: 11px; color: #7d8590; white-space: nowrap; }
  .node-summary { font-size: 11.5px; color: #9da7b3; line-height: 1.4; margin-bottom: 7px; }
  .node-items { display: flex; flex-direction: column; gap: 3px; }
  .node-item {
    display: flex; justify-content: space-between; gap: 8px;
    font-size: 11px; line-height: 1.35;
  }
  .item-path {
    color: #c9d1d9; font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
    white-space: nowrap; overflow: hidden; text-overflow: ellipsis;
  }
  .item-desc { color: #7d8590; text-align: right; white-space: nowrap; }
  .port {
    position: absolute; top: 50%; transform: translateY(-50%);
    min-width: 20px; height: 20px; padding: 0 5px;
    border-radius: 10px; font-size: 10px; font-weight: 700;
    display: flex; align-items: center; justify-content: center;
    background: #0d131c; border: 1.5px solid; color: #e2e8f0;
  }
  .port.in { left: -11px; }
  .port.out { right: -11px; }
  .edge-path { fill: none; stroke-width: 1.7; opacity: 0.42; transition: opacity 0.16s ease; }
  .edge-path.dashed { stroke-dasharray: 5 4; }
  .edge-path.active { opacity: 0.98; stroke-width: 2.5; }
  .edge-path.dimmed { opacity: 0.06; }
  .edge-label-g { opacity: 0; transition: opacity 0.16s ease; }
  .edge-label-g.active { opacity: 1; }
  .edge-pill { fill: #0f1722; stroke-width: 1; }
  .edge-text { font-size: 10.5px; fill: #e2e8f0; font-weight: 500; }
  #legend {
    position: fixed; bottom: 14px; left: 16px; z-index: 20;
    background: rgba(15, 20, 27, 0.88); border: 1px solid #243040;
    border-radius: 10px; padding: 7px 12px; font-size: 11.5px; color: #9da7b3;
    display: flex; gap: 14px; align-items: center;
  }
</style>
</head>
<body>
<div id="toolbar">
  <h1 id="title"></h1>
  <div class="sub" id="subtitle"></div>
  <input id="search" type="search" placeholder="筛选模块..." />
  <button class="btn active" id="toggleBase">仅业务连线</button>
  <button class="btn" id="fitBtn">适配画布</button>
  <button class="btn" id="zoomOut">-</button>
  <button class="btn" id="zoomIn">+</button>
</div>
<div id="viewport">
  <div id="stage">
    <div id="groups"></div>
    <svg id="edges"></svg>
  </div>
</div>
<div id="legend">
  <span>点击或悬停模块高亮上下游依赖</span>
  <span>滚轮缩放 · 拖拽画布</span>
  <span id="stats"></span>
</div>
<script>
const DATA = __DATA__;
const BASE_TARGETS = new Set(["DesignSystemKit", "TransportCore", "StorageCore", "MediaKit"]);
const COL_LAYOUT = [
  ["应用入口与壳层"],
  ["日程与课表域", "成绩与评教域"],
  ["校园社区与地图域"],
  ["共享基础与视觉套件"]
];

document.getElementById("title").textContent = DATA.title;
document.getElementById("subtitle").textContent = DATA.subtitle;

const groupMap = new Map(DATA.groups.map(g => [g.name, g]));
const usedGroups = new Set();
const columns = COL_LAYOUT.map(names => {
  const list = names.map(n => groupMap.get(n)).filter(Boolean);
  list.forEach(g => usedGroups.add(g.name));
  return list;
}).filter(c => c.length > 0);
DATA.groups.forEach(g => {
  if (!usedGroups.has(g.name)) columns.push([g]);
});

const CARD_W = 310;
const CARD_GAP_X = 24;
const CARD_GAP_Y = 16;
const GROUP_PAD_X = 20;
const GROUP_PAD_TOP = 42;
const GROUP_PAD_BOT = 18;
const COL_GAP = 104;
const GROUP_GAP_Y = 36;

function estimateCardH(node) {
  const summaryLines = Math.max(1, Math.ceil((node.summary || "").length / 22));
  const itemH = (node.items || []).length * 18;
  return 44 + summaryLines * 16 + itemH + (itemH ? 10 : 0);
}

const nodeRects = {};
const groupRects = [];
let curX = 60;
let maxY = 0;

columns.forEach(colGroups => {
  let curY = 84;
  let colMaxW = 0;
  colGroups.forEach(group => {
    const innerCols = group.nodes.length >= 6 ? 2 : 1;
    const gW = GROUP_PAD_X * 2 + innerCols * CARD_W + (innerCols - 1) * CARD_GAP_X;
    colMaxW = Math.max(colMaxW, gW);
    const colHeights = new Array(innerCols).fill(GROUP_PAD_TOP);
    const placements = [];
    group.nodes.forEach(node => {
      const ci = colHeights.indexOf(Math.min(...colHeights));
      const h = estimateCardH(node);
      const nx = curX + GROUP_PAD_X + ci * (CARD_W + CARD_GAP_X);
      const ny = curY + colHeights[ci];
      placements.push({ node, x: nx, y: ny, w: CARD_W, h });
      colHeights[ci] += h + CARD_GAP_Y;
    });
    const gH = Math.max(...colHeights) - CARD_GAP_Y + GROUP_PAD_BOT;
    groupRects.push({ group, x: curX, y: curY, w: gW, h: gH });
    placements.forEach(p => { nodeRects[p.node.name] = p; });
    curY += gH + GROUP_GAP_Y;
  });
  maxY = Math.max(maxY, curY);
  curX += colMaxW + COL_GAP;
});

const stageW = curX + 80;
const stageH = maxY + 80;
const groupsEl = document.getElementById("groups");
const svgEl = document.getElementById("edges");
svgEl.setAttribute("width", stageW);
svgEl.setAttribute("height", stageH);

groupRects.forEach(gr => {
  const div = document.createElement("div");
  div.className = "group-box";
  div.style.left = gr.x + "px";
  div.style.top = gr.y + "px";
  div.style.width = gr.w + "px";
  div.style.height = gr.h + "px";
  div.style.background = gr.group.bg;
  div.style.borderColor = gr.group.border;
  div.innerHTML = `<div class="group-title" style="color:${gr.group.accent}">
    <span class="group-dot" style="background:${gr.group.accent}"></span>${gr.group.name}
  </div>`;
  groupsEl.appendChild(div);
});

const cardEls = {};
Object.values(nodeRects).forEach(p => {
  const n = p.node;
  const card = document.createElement("div");
  card.className = "node-card";
  card.dataset.name = n.name;
  card.style.left = p.x + "px";
  card.style.top = p.y + "px";
  card.style.width = p.w + "px";
  card.style.minHeight = p.h + "px";
  card.style.borderColor = n.border;
  const meta = n.files ? `${n.files} 文件 · ${n.lines} 行` : "";
  const itemsHtml = (n.items || []).map(it =>
    `<div class="node-item"><span class="item-path">${it.path}</span>
     <span class="item-desc">${it.desc}</span></div>`
  ).join("");
  const inPort = n.inCount
    ? `<div class="port in" style="border-color:${n.accent}">${n.inCount}</div>` : "";
  const outPort = n.outCount
    ? `<div class="port out" style="border-color:${n.accent}">${n.outCount}</div>` : "";
  card.innerHTML = `${inPort}${outPort}
    <div class="node-head">
      <span class="node-name">${n.name}</span><span class="node-meta">${meta}</span>
    </div>
    <div class="node-summary">${n.summary || ""}</div>
    <div class="node-items">${itemsHtml}</div>`;
  groupsEl.appendChild(card);
  cardEls[n.name] = card;
});

function roundedOrthoPath(pts, r = 10) {
  let d = `M ${pts[0][0]} ${pts[0][1]}`;
  for (let i = 1; i < pts.length - 1; i++) {
    const [x0, y0] = pts[i - 1], [x1, y1] = pts[i], [x2, y2] = pts[i + 1];
    const d1 = Math.hypot(x1 - x0, y1 - y0), d2 = Math.hypot(x2 - x1, y2 - y1);
    const rr = Math.min(r, d1 / 2, d2 / 2);
    const ax = x1 - ((x1 - x0) / (d1 || 1)) * rr, ay = y1 - ((y1 - y0) / (d1 || 1)) * rr;
    const bx = x1 + ((x2 - x1) / (d2 || 1)) * rr, by = y1 + ((y2 - y1) / (d2 || 1)) * rr;
    d += ` L ${ax} ${ay} Q ${x1} ${y1} ${bx} ${by}`;
  }
  const last = pts[pts.length - 1];
  return d + ` L ${last[0]} ${last[1]}`;
}

let hideBase = true;
let lockedNode = null;
let hoveredNode = null;

function renderEdges() {
  svgEl.innerHTML = "";
  const ns = "http://www.w3.org/2000/svg";
  const defs = document.createElementNS(ns, "defs");
  const seenColors = new Set(DATA.edges.map(e => e.color));
  seenColors.forEach(c => {
    const id = "arr-" + c.slice(1);
    const m = document.createElementNS(ns, "marker");
    m.setAttribute("id", id);
    m.setAttribute("viewBox", "0 0 10 10");
    m.setAttribute("refX", "8"); m.setAttribute("refY", "5");
    m.setAttribute("markerWidth", "6"); m.setAttribute("markerHeight", "6");
    m.setAttribute("orient", "auto-start-reverse");
    const p = document.createElementNS(ns, "path");
    p.setAttribute("d", "M 0 1.5 L 8.5 5 L 0 8.5 z");
    p.setAttribute("fill", c);
    m.appendChild(p);
    defs.appendChild(m);
  });
  svgEl.appendChild(defs);

  const visibleEdges = DATA.edges.filter(e => {
    if (!hideBase) return true;
    const active = lockedNode || hoveredNode;
    if (active && (e.source === active || e.target === active)) return true;
    return !BASE_TARGETS.has(e.target);
  });

  const laneCounters = {};
  visibleEdges.forEach((edge, idx) => {
    const s = nodeRects[edge.source], t = nodeRects[edge.target];
    if (!s || !t) return;
    const forward = t.x >= s.x + s.w * 0.5;
    const sx = forward ? s.x + s.w + 10 : s.x - 10;
    const sy = s.y + s.h * 0.5;
    const tx = forward ? t.x - 12 : t.x + t.w + 12;
    const ty = t.y + t.h * 0.5;
    const laneKey = Math.round(sx / 120) + ":" + Math.round(tx / 120);
    const laneIdx = (laneCounters[laneKey] = (laneCounters[laneKey] || 0) + 1);
    const offset = ((laneIdx % 9) - 4) * 7;
    const midX = forward ? (sx + tx) / 2 + offset : Math.min(sx, tx) - 28 - (laneIdx % 6) * 7;
    const pts = [[sx, sy], [midX, sy], [midX, ty], [tx, ty]];

    const path = document.createElementNS(ns, "path");
    path.setAttribute("d", roundedOrthoPath(pts));
    path.setAttribute("stroke", edge.color);
    path.setAttribute("marker-end", `url(#arr-${edge.color.slice(1)})`);
    path.classList.add("edge-path");
    if (edge.dashed) path.classList.add("dashed");
    path.dataset.source = edge.source;
    path.dataset.target = edge.target;
    svgEl.appendChild(path);

    if (edge.label) {
      const g = document.createElementNS(ns, "g");
      g.classList.add("edge-label-g");
      g.dataset.source = edge.source;
      g.dataset.target = edge.target;
      const lx = midX;
      const ly = (sy + ty) / 2;
      const text = document.createElementNS(ns, "text");
      text.textContent = edge.label;
      text.setAttribute("x", lx);
      text.setAttribute("y", ly + 3.5);
      text.setAttribute("text-anchor", "middle");
      text.classList.add("edge-text");
      const w = edge.label.length * 10 + 14;
      const rect = document.createElementNS(ns, "rect");
      rect.setAttribute("x", lx - w / 2);
      rect.setAttribute("y", ly - 9);
      rect.setAttribute("width", w);
      rect.setAttribute("height", 18);
      rect.setAttribute("rx", 9);
      rect.setAttribute("stroke", edge.color);
      rect.classList.add("edge-pill");
      g.appendChild(rect);
      g.appendChild(text);
      svgEl.appendChild(g);
    }
  });
  applyHighlight();
}

function applyHighlight() {
  const focus = lockedNode || hoveredNode;
  const query = document.getElementById("search").value.trim().toLowerCase();
  const related = new Set();
  if (focus) {
    related.add(focus);
    DATA.edges.forEach(e => {
      if (e.source === focus) related.add(e.target);
      if (e.target === focus) related.add(e.source);
    });
  }
  Object.entries(cardEls).forEach(([name, el]) => {
    const matchQuery = !query || name.toLowerCase().includes(query);
    const isRel = !focus || related.has(name);
    el.classList.toggle("focused", name === focus);
    el.classList.toggle("dimmed", !(matchQuery && isRel));
  });
  svgEl.querySelectorAll(".edge-path").forEach(p => {
    const hit = focus && (p.dataset.source === focus || p.dataset.target === focus);
    p.classList.toggle("active", Boolean(hit));
    p.classList.toggle("dimmed", Boolean(focus && !hit));
  });
  svgEl.querySelectorAll(".edge-label-g").forEach(g => {
    const hit = focus && (g.dataset.source === focus || g.dataset.target === focus);
    g.classList.toggle("active", Boolean(hit));
  });
}

Object.entries(cardEls).forEach(([name, el]) => {
  el.addEventListener("mouseenter", () => {
    if (!lockedNode) { hoveredNode = name; renderEdges(); }
  });
  el.addEventListener("mouseleave", () => {
    if (!lockedNode) { hoveredNode = null; renderEdges(); }
  });
  el.addEventListener("click", e => {
    e.stopPropagation();
    lockedNode = lockedNode === name ? null : name;
    hoveredNode = null;
    renderEdges();
  });
});

document.getElementById("viewport").addEventListener("click", () => {
  if (lockedNode) { lockedNode = null; renderEdges(); }
});
document.getElementById("search").addEventListener("input", applyHighlight);
document.getElementById("toggleBase").addEventListener("click", e => {
  hideBase = !hideBase;
  e.target.classList.toggle("active", hideBase);
  e.target.textContent = hideBase ? "仅业务连线" : "显示全部连线";
  renderEdges();
});

const stage = document.getElementById("stage");
const vp = document.getElementById("viewport");
let scale = 1, tx = 0, ty = 0, dragging = false, sx = 0, sy = 0;

function updateTransform() {
  stage.style.transform = `translate(${tx}px, ${ty}px) scale(${scale})`;
}
function fitView() {
  const vw = window.innerWidth, vh = window.innerHeight - 64;
  scale = Math.min(vw / stageW, vh / stageH, 1) * 0.94;
  tx = (vw - stageW * scale) / 2;
  ty = 58 + (vh - stageH * scale) / 2;
  updateTransform();
}

vp.addEventListener("mousedown", e => {
  if (e.target.closest(".node-card")) return;
  dragging = true; sx = e.clientX - tx; sy = e.clientY - ty;
  vp.classList.add("dragging");
});
window.addEventListener("mousemove", e => {
  if (!dragging) return;
  tx = e.clientX - sx; ty = e.clientY - sy; updateTransform();
});
window.addEventListener("mouseup", () => { dragging = false; vp.classList.remove("dragging"); });
vp.addEventListener("wheel", e => {
  e.preventDefault();
  const factor = e.deltaY < 0 ? 1.1 : 0.9;
  const next = Math.min(Math.max(scale * factor, 0.25), 2.5);
  const mx = e.clientX, my = e.clientY;
  tx = mx - (mx - tx) * (next / scale);
  ty = my - (my - ty) * (next / scale);
  scale = next; updateTransform();
}, { passive: false });

document.getElementById("fitBtn").addEventListener("click", fitView);
document.getElementById("zoomIn").addEventListener("click", () => {
  scale = Math.min(scale * 1.18, 2.5); updateTransform();
});
document.getElementById("zoomOut").addEventListener("click", () => {
  scale = Math.max(scale * 0.85, 0.25); updateTransform();
});

const totalNodes = Object.keys(nodeRects).length;
document.getElementById("stats").textContent =
  `${totalNodes} 模块 · ${DATA.edges.length} 条依赖`;
renderEdges();
fitView();
</script>
</body>
</html>
"""


def render_html(payload: dict) -> str:
    data_json = json.dumps(payload, ensure_ascii=False)
    return (
        HTML_TEMPLATE.replace("__TITLE__", payload["title"])
        .replace("__DATA__", data_json)
    )


def main() -> int:
    parser = argparse.ArgumentParser(description="Render Markdown architecture canvas.")
    parser.add_argument("--input", type=Path, default=DEFAULT_MD)
    parser.add_argument("--output", type=Path, default=DEFAULT_OUT)
    parser.add_argument("--open", action="store_true", help="Open HTML in browser.")
    args = parser.parse_args()

    canvas = parse_markdown(args.input)
    payload = build_payload(canvas)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(render_html(payload), encoding="utf-8")
    print(f"已生成架构画布：{args.output}")
    if args.open:
        subprocess.run(["open", str(args.output)], check=False)
    return 0


if __name__ == "__main__":
    sys.exit(main())
