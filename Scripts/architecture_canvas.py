#!/usr/bin/env python3
"""Render a Markdown architecture canvas with module & Swift file-level views."""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_MD = ROOT / "docs" / "architecture-canvas.md"
DEFAULT_OUT = ROOT / ".build" / "architecture-canvas.html"

COLORS = {
    "blue": ("#2563eb", "rgba(37, 99, 235, 0.06)", "rgba(37, 99, 235, 0.28)", "#eff6ff"),
    "green": ("#16a34a", "rgba(22, 163, 74, 0.06)", "rgba(22, 163, 74, 0.28)", "#f0fdf4"),
    "orange": ("#ea580c", "rgba(234, 88, 12, 0.06)", "rgba(234, 88, 12, 0.28)", "#fff7ed"),
    "purple": ("#9333ea", "rgba(147, 51, 234, 0.06)", "rgba(147, 51, 234, 0.28)", "#faf5ff"),
    "teal": ("#0d9488", "rgba(13, 148, 136, 0.06)", "rgba(13, 148, 136, 0.28)", "#f0fdfa"),
}

COMMON_SYMBOLS = {
    "Body", "State", "Error", "Mode", "Kind", "Item", "Row", "Cell", "View", "Type",
    "Key", "Keys", "Info", "Data", "Page", "List", "Card", "Form", "Style", "Color",
    "Label", "Title", "Value", "Entry", "Event", "Alert", "Sheet", "Route", "Scope",
    "Stage", "Phase", "Order", "Index", "Count", "Token", "Cache", "Store", "Draft",
    "Input", "Reply", "Badge", "Theme", "Image", "Media", "Focus", "Field", "Group",
    "Stack", "Layer", "Model", "Shell", "Panel", "Toast", "Modal", "Action", "Result",
    "Status", "Option", "Filter", "Header", "Footer", "Button", "Layout", "Metric",
    "Config", "Client", "Server", "Target", "Source", "Record", "Detail", "Window",
    "CodingKeys", "Preview", "Defaults", "Constants", "Snapshot", "Response", "Request",
}

DECL_RE = re.compile(
    r"(?m)^\s*(?:@[A-Za-z_]\w*(?:\([^)]*\))?\s+)*"
    r"(?:(?:public|internal|package|open|final|indirect|nonisolated|MainActor)\s+)*"
    r"(?:struct|class|enum|actor|protocol)\s+([A-Z][A-Za-z0-9_]{3,})\b"
)
IMPORT_RE = re.compile(r"(?m)^\s*(?:@\w+\s+)?import\s+([A-Za-z0-9_]+)\b")
IDENT_RE = re.compile(r"\b([A-Z][A-Za-z0-9_]{3,})\b")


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
    color = next((t for t in match.group(2).split() if t in COLORS), "teal")
    return match.group(1).strip(), color


def parse_markdown(path: Path) -> Canvas:
    title, subtitle_lines, groups = "Architecture Canvas", [], []
    cur_group: Group | None = None
    cur_node: Node | None = None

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
                cur_group = Group(name=name, color=color)
                groups.append(cur_group)
                cur_node = None
        elif line.startswith("## "):
            if cur_group is None:
                cur_group = Group(name="默认分组", color="teal")
                groups.append(cur_group)
            name, color = parse_header(line[3:].strip())
            cur_node = Node(name=name, group=cur_group.name, color=color)
            cur_group.nodes.append(cur_node)
        elif line.startswith("- ") and cur_node is not None:
            body = line[2:].strip()
            if body.startswith("→ ") or body.startswith("⇢ "):
                dashed = body.startswith("⇢ ")
                parts = re.split(r"\s*[:：]\s*", body[2:].strip(), maxsplit=1)
                cur_node.edges.append(
                    Edge(cur_node.name, parts[0].strip(),
                         parts[1].strip() if len(parts) > 1 else "", dashed)
                )
            else:
                parts = re.split(r"\s+[-–—]\s+", body, maxsplit=1)
                cur_node.items.append(
                    (parts[0].strip(), parts[1].strip() if len(parts) > 1 else "")
                )
        elif cur_node is not None and not cur_node.summary:
            cur_node.summary = line
        elif not groups:
            subtitle_lines.append(line)

    return Canvas(title=title, subtitle=" ".join(subtitle_lines), groups=groups)


def module_source_dir(name: str) -> Path | None:
    mod_dir = ROOT / "Modules" / name / "Sources"
    if mod_dir.is_dir():
        return mod_dir
    app_dir = ROOT / name
    return app_dir if app_dir.is_dir() else None


def collect_file_graph(all_nodes: list[Node]) -> dict:
    files: list[dict] = []
    file_texts: dict[str, tuple[str, set[str], set[str]]] = {}
    symbols_by_mod: dict[str, dict[str, str]] = {}
    mod_color = {n.name: n.color for n in all_nodes}
    mod_group = {n.name: n.group for n in all_nodes}
    known_mods = set(mod_color)

    for node in all_nodes:
        target = module_source_dir(node.name)
        if target is None:
            continue
        swift_files = sorted(target.rglob("*.swift"))
        node.files = len(swift_files)
        node.lines = 0
        node.path_hint = str(target.relative_to(ROOT))
        mod_syms = symbols_by_mod.setdefault(node.name, {})

        for sf in swift_files:
            text = sf.read_text(encoding="utf-8", errors="ignore")
            line_count = len(text.splitlines())
            node.lines += line_count
            rel = sf.relative_to(target).as_posix()
            fid = f"{node.name}/{rel}"
            decls = [s for s in DECL_RE.findall(text) if s not in COMMON_SYMBOLS]
            unique_decls = list(dict.fromkeys(decls))
            for sym in unique_decls:
                mod_syms.setdefault(sym, fid)
            imports = set(IMPORT_RE.findall(text)) & known_mods
            tokens = set(IDENT_RE.findall(text))
            file_texts[fid] = (node.name, imports, tokens)
            accent, bg, border, pill = COLORS.get(node.color, COLORS["teal"])
            files.append({
                "id": fid, "name": sf.name, "rel": rel, "module": node.name,
                "domain": mod_group[node.name], "lines": line_count,
                "symbols": unique_decls[:4], "accent": accent, "bg": bg,
                "border": border, "pillBg": pill, "inCount": 0, "outCount": 0,
            })

    in_counts = {f["id"]: 0 for f in files}
    out_counts = {f["id"]: 0 for f in files}
    file_mod = {f["id"]: f["module"] for f in files}
    edges: list[dict] = []

    for f in files:
        fid = f["id"]
        mod, imports, tokens = file_texts[fid]
        visible_mods = {mod} | imports
        refs_by_target: dict[str, list[str]] = {}
        for vmod in visible_mods:
            for sym, target_fid in symbols_by_mod.get(vmod, {}).items():
                if target_fid != fid and sym in tokens:
                    refs_by_target.setdefault(target_fid, []).append(sym)
        for target_fid, syms in sorted(refs_by_target.items()):
            syms.sort()
            label = ", ".join(syms[:2]) + (f" +{len(syms) - 2}" if len(syms) > 2 else "")
            out_counts[fid] += 1
            in_counts[target_fid] += 1
            edges.append({
                "source": fid, "target": target_fid, "label": label,
                "dashed": file_mod[target_fid] != mod,
                "color": f["accent"], "pillBg": f["pillBg"],
                "crossMod": file_mod[target_fid] != mod,
            })

    for f in files:
        f["inCount"] = in_counts[f["id"]]
        f["outCount"] = out_counts[f["id"]]
    return {"files": files, "edges": edges}


def build_payload(canvas: Canvas) -> dict:
    all_nodes = [n for g in canvas.groups for n in g.nodes]
    file_graph = collect_file_graph(all_nodes)
    known = {n.name for n in all_nodes}
    in_counts = {n.name: 0 for n in all_nodes}
    out_counts = {n.name: 0 for n in all_nodes}
    edges: list[dict] = []
    for node in all_nodes:
        accent, _, _, pill_bg = COLORS.get(node.color, COLORS["teal"])
        for edge in node.edges:
            if edge.target not in known:
                continue
            out_counts[edge.source] += 1
            in_counts[edge.target] += 1
            edges.append({
                "source": edge.source, "target": edge.target, "label": edge.label,
                "dashed": edge.dashed, "color": accent, "pillBg": pill_bg,
            })

    groups_data = []
    for group in canvas.groups:
        accent, bg, border, pill_bg = COLORS.get(group.color, COLORS["teal"])
        nodes_data = []
        for node in group.nodes:
            na, nbg, nb, _ = COLORS.get(node.color, COLORS["teal"])
            nodes_data.append({
                "name": node.name, "group": group.name, "accent": na, "bg": nbg,
                "border": nb, "summary": node.summary,
                "items": [{"path": p, "desc": d} for p, d in node.items],
                "files": node.files, "lines": node.lines, "pathHint": node.path_hint,
                "inCount": in_counts[node.name], "outCount": out_counts[node.name],
            })
        groups_data.append({
            "name": group.name, "accent": accent, "bg": bg, "border": border,
            "pillBg": pill_bg, "nodes": nodes_data,
        })

    return {
        "title": canvas.title, "subtitle": canvas.subtitle,
        "groups": groups_data, "edges": edges, "fileGraph": file_graph,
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
    background-color: #f6f8fa;
    background-image: radial-gradient(rgba(15, 23, 42, 0.1) 1px, transparent 1px);
    background-size: 24px 24px; color: #0f172a; overflow: hidden;
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", sans-serif;
    height: 100vh; width: 100vw; user-select: none;
  }
  #toolbar {
    position: fixed; top: 14px; left: 16px; right: 16px; z-index: 20;
    display: flex; align-items: center; gap: 8px;
    background: rgba(255, 255, 255, 0.9); border: 1px solid rgba(15, 23, 42, 0.12);
    border-radius: 12px; padding: 8px 14px; backdrop-filter: blur(16px);
    box-shadow: 0 4px 20px rgba(15, 23, 42, 0.07);
  }
  #toolbar h1 { font-size: 14px; font-weight: 700; color: #0f172a; white-space: nowrap; }
  #toolbar .sub {
    font-size: 12px; color: #64748b; overflow: hidden;
    text-overflow: ellipsis; white-space: nowrap; flex: 1;
  }
  #viewSelect, #search {
    background: #fff; border: 1px solid rgba(15, 23, 42, 0.16); color: #0f172a;
    border-radius: 8px; padding: 5px 9px; font-size: 12px; outline: none;
  }
  #search { width: 155px; }
  #search:focus, #viewSelect:focus { border-color: #2563eb; }
  .btn {
    background: #fff; border: 1px solid rgba(15, 23, 42, 0.14); color: #334155;
    border-radius: 8px; padding: 5px 10px; font-size: 12px; cursor: pointer;
    white-space: nowrap; transition: background 0.15s ease, color 0.15s ease;
  }
  .btn:hover { background: #f1f5f9; color: #0f172a; }
  .btn.active {
    border-color: rgba(13, 148, 136, 0.45); color: #0f766e;
    background: rgba(20, 184, 166, 0.1);
  }
  #viewport { width: 100vw; height: 100vh; cursor: default; overflow: hidden; position: relative; }
  #viewport.dragging { cursor: grabbing; }
  #stage { transform-origin: 0 0; position: absolute; top: 0; left: 0; }
  svg#edges { position: absolute; top: 0; left: 0; overflow: visible; pointer-events: none; }
  .group-box {
    position: absolute; border-radius: 16px; border: 1.5px solid; padding: 14px;
    cursor: grab; box-shadow: 0 6px 24px rgba(15, 23, 42, 0.05);
  }
  .group-box.dragging-group {
    cursor: grabbing; box-shadow: 0 12px 32px rgba(15, 23, 42, 0.12);
  }
  .group-title {
    font-size: 13px; font-weight: 700; letter-spacing: 0.2px;
    display: flex; align-items: center; gap: 7px;
  }
  .group-dot { width: 7px; height: 7px; border-radius: 50%; display: inline-block; }
  .node-card {
    position: absolute; border-radius: 12px; border: 1px solid; background: #fff;
    padding: 10px 12px; box-shadow: 0 3px 12px rgba(15, 23, 42, 0.06);
    transition: opacity 0.15s ease, box-shadow 0.15s ease; cursor: grab;
  }
  .node-card.compact { padding: 8px 10px; border-radius: 10px; }
  .node-card:hover, .node-card.focused {
    box-shadow: 0 0 0 2px rgba(37, 99, 235, 0.24), 0 10px 24px rgba(15, 23, 42, 0.12);
    z-index: 6;
  }
  .node-card.dragging-card {
    cursor: grabbing; z-index: 12; transition: none;
    box-shadow: 0 0 0 2px rgba(37, 99, 235, 0.34), 0 16px 32px rgba(15, 23, 42, 0.18);
  }
  .node-card.dimmed { opacity: 0.18; }
  .node-head {
    display: flex; align-items: baseline; justify-content: space-between; gap: 6px;
    padding-bottom: 5px; margin-bottom: 5px; border-bottom: 1px solid rgba(15, 23, 42, 0.08);
  }
  .node-card.compact .node-head { padding-bottom: 3px; margin-bottom: 4px; }
  .node-name {
    font-size: 12.5px; font-weight: 700; color: #0f172a;
    white-space: nowrap; overflow: hidden; text-overflow: ellipsis;
  }
  .node-card.compact .node-name {
    font-size: 11.5px; font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
  }
  .node-meta { font-size: 10px; color: #64748b; white-space: nowrap; }
  .node-summary {
    font-size: 11px; color: #475569; line-height: 1.4; margin-bottom: 6px;
    white-space: nowrap; overflow: hidden; text-overflow: ellipsis;
  }
  .node-card:not(.compact) .node-summary { white-space: normal; }
  .node-card.compact .node-summary { font-size: 10px; color: #64748b; margin-bottom: 0; }
  .node-items { display: flex; flex-direction: column; gap: 3px; }
  .node-item { display: flex; justify-content: space-between; gap: 8px; font-size: 10.5px; }
  .item-path {
    color: #334155; font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
    white-space: nowrap; overflow: hidden; text-overflow: ellipsis;
  }
  .item-desc { color: #64748b; text-align: right; white-space: nowrap; }
  .port {
    position: absolute; top: 50%; transform: translateY(-50%); min-width: 18px;
    height: 18px; padding: 0 4px; border-radius: 9px; font-size: 9.5px; font-weight: 700;
    display: flex; align-items: center; justify-content: center;
    background: #fff; border: 1.5px solid; color: #0f172a;
    box-shadow: 0 1px 4px rgba(15, 23, 42, 0.14);
  }
  .port.in { left: -9px; }
  .port.out { right: -9px; }
  .edge-path {
    fill: none; stroke-width: 1.65; stroke-linecap: round;
    opacity: 0.55; transition: opacity 0.15s ease, stroke-width 0.15s ease;
  }
  .edge-path.dashed { stroke-dasharray: 5 5; }
  .edge-path.active { opacity: 0.96; stroke-width: 2.3; }
  .edge-path.dimmed { opacity: 0.06; }
  .edge-dot { transition: opacity 0.15s ease; opacity: 0.72; }
  .edge-dot.active { opacity: 1; }
  .edge-dot.dimmed { opacity: 0.06; }
  .edge-label-g { opacity: 0; transition: opacity 0.15s ease; }
  .edge-label-g.always { opacity: 0.94; }
  .edge-label-g.active { opacity: 1; }
  .edge-label-g.dimmed { opacity: 0.06; }
  .edge-pill { stroke-width: 1; }
  .edge-text { font-size: 10px; fill: #0f172a; font-weight: 600; }
  #legend {
    position: fixed; bottom: 14px; left: 16px; z-index: 20;
    background: rgba(255, 255, 255, 0.9); border: 1px solid rgba(15, 23, 42, 0.12);
    border-radius: 10px; padding: 7px 12px; font-size: 11.5px; color: #475569;
    display: flex; gap: 14px; align-items: center; backdrop-filter: blur(12px);
    box-shadow: 0 4px 16px rgba(15, 23, 42, 0.06);
  }
</style>
</head>
<body>
<div id="toolbar">
  <h1 id="title"></h1>
  <select id="viewSelect"></select>
  <button class="btn" id="backBtn" style="display:none">← 返回总览</button>
  <div class="sub" id="subtitle"></div>
  <input id="search" type="search" placeholder="筛选节点或文件..." />
  <button class="btn active" id="toggleEdgeMode">精简连线</button>
  <button class="btn" id="resetBtn">重置布局</button>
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
  <span>左键拖动矩形 · 双击模块下钻文件 · 中键平移 · 滚轮缩放</span>
  <span id="stats"></span>
</div>
<script>
const DATA = __DATA__;
const BASE_TARGETS = new Set(["DesignSystemKit", "TransportCore", "StorageCore", "MediaKit"]);
const OVERVIEW_COLS = [
  ["应用入口与壳层"], ["日程与课表域", "成绩与评教域"],
  ["校园社区与地图域"], ["共享基础与视觉套件"]
];
document.getElementById("title").textContent = DATA.title;
document.getElementById("subtitle").textContent = DATA.subtitle;

const viewSelect = document.getElementById("viewSelect");
const backBtn = document.getElementById("backBtn");
const groupsEl = document.getElementById("groups");
const svgEl = document.getElementById("edges");
const stage = document.getElementById("stage");
const vp = document.getElementById("viewport");

const viewOptions = [
  { id: "overview", label: "模块总览（25 模块）" },
  { id: "all-files", label: `全仓库逐文件铺开（${DATA.fileGraph.files.length} 文件）` },
  ...DATA.groups.map(g => ({ id: "domain:" + g.name, label: `逐文件 · ${g.name}` })),
];
viewOptions.forEach(opt => {
  const o = document.createElement("option");
  o.value = opt.id; o.textContent = opt.label;
  viewSelect.appendChild(o);
});

let currentView = "overview";
let currentEdges = [];
let currentCompact = false;
let simpleEdges = true;
let lockedNode = null, hoveredNode = null, nodeDrag = null, groupDrag = null;
let suppressClick = false;
let nodeRects = {}, groupRects = [], cardEls = {};
let stageW = 1200, stageH = 800;
let scale = 1, tx = 0, ty = 0, dragging = false, sx = 0, sy = 0;

function buildFileScene(filterFn, groupBy) {
  const picked = DATA.fileGraph.files.filter(filterFn);
  const pickedIds = new Set(picked.map(f => f.id));
  const edges = DATA.fileGraph.edges.filter(
    e => pickedIds.has(e.source) && pickedIds.has(e.target)
  );
  const byGroup = new Map();
  picked.forEach(f => {
    const key = f[groupBy];
    if (!byGroup.has(key)) {
      byGroup.set(key, {
        name: key, accent: f.accent, bg: f.bg, border: f.border,
        pillBg: f.pillBg, nodes: []
      });
    }
    byGroup.get(key).nodes.push({
      id: f.id, name: f.name, group: key, accent: f.accent, bg: f.bg,
      border: f.border, summary: f.symbols.join(", ") || f.rel,
      items: [], files: 0, lines: f.lines,
      inCount: f.inCount, outCount: f.outCount,
    });
  });
  return { groups: Array.from(byGroup.values()), edges, compact: true };
}

function buildScene(viewId) {
  if (viewId === "overview") {
    const groups = DATA.groups.map(g => ({
      ...g, nodes: g.nodes.map(n => ({ ...n, id: n.name }))
    }));
    return { groups, edges: DATA.edges, compact: false };
  }
  if (viewId === "all-files") {
    return buildFileScene(() => true, "module");
  }
  if (viewId.startsWith("domain:")) {
    const domain = viewId.slice(7);
    return buildFileScene(f => f.domain === domain, "module");
  }
  if (viewId.startsWith("mod:")) {
    const mod = viewId.slice(4);
    const modIds = new Set(
      DATA.fileGraph.files.filter(f => f.module === mod).map(f => f.id)
    );
    const neighborIds = new Set(modIds);
    DATA.fileGraph.edges.forEach(e => {
      if (modIds.has(e.source)) neighborIds.add(e.target);
      if (modIds.has(e.target)) neighborIds.add(e.source);
    });
    return buildFileScene(f => neighborIds.has(f.id), "module");
  }
  return buildScene("overview");
}

function estimateCardH(node, compact) {
  if (compact) return 54;
  const sLines = Math.max(1, Math.ceil((node.summary || "").length / 22));
  const itemH = (node.items || []).length * 19;
  return 54 + sLines * 17 + itemH + (itemH ? 8 : 0);
}

function loadView(viewId) {
  currentView = viewId;
  lockedNode = null; hoveredNode = null; nodeDrag = null; groupDrag = null;
  backBtn.style.display = viewId.startsWith("mod:") ? "inline-block" : "none";
  if (!viewId.startsWith("mod:")) viewSelect.value = viewId;

  const scene = buildScene(viewId);
  currentEdges = scene.edges;
  currentCompact = scene.compact;
  groupsEl.innerHTML = "";
  nodeRects = {}; groupRects = []; cardEls = {};

  let columns = [];
  if (viewId === "overview") {
    const gm = new Map(scene.groups.map(g => [g.name, g]));
    const used = new Set();
    columns = OVERVIEW_COLS.map(ns => {
      const list = ns.map(n => gm.get(n)).filter(Boolean);
      list.forEach(g => used.add(g.name));
      return list;
    }).filter(c => c.length);
    scene.groups.forEach(g => { if (!used.has(g.name)) columns.push([g]); });
  } else {
    const colCount = viewId === "all-files" ? 5 : Math.min(4, Math.max(1, scene.groups.length));
    columns = Array.from({ length: colCount }, () => []);
    const heights = new Array(colCount).fill(0);
    scene.groups.forEach(g => {
      const ci = heights.indexOf(Math.min(...heights));
      columns[ci].push(g);
      heights[ci] += Math.ceil(g.nodes.length / (g.nodes.length > 10 ? 2 : 1)) + 2;
    });
    columns = columns.filter(c => c.length);
  }

  const cardW = scene.compact ? 228 : 316;
  const gapX = scene.compact ? 26 : 48;
  const gapY = scene.compact ? 14 : 30;
  const padX = scene.compact ? 18 : 24;
  const padTop = 44, padBot = 20;
  const colGap = scene.compact ? 92 : 148;
  const groupGapY = scene.compact ? 30 : 44;

  let curX = 64, maxY = 0;
  columns.forEach(colGroups => {
    let curY = 84, colMaxW = 0;
    colGroups.forEach(group => {
      const innerCols = group.nodes.length >= (scene.compact ? 10 : 6) ? 2 : 1;
      const gW = padX * 2 + innerCols * cardW + (innerCols - 1) * gapX;
      colMaxW = Math.max(colMaxW, gW);
      const colH = new Array(innerCols).fill(padTop);
      const placements = [];
      group.nodes.forEach(node => {
        const ci = colH.indexOf(Math.min(...colH));
        const h = estimateCardH(node, scene.compact);
        const nx = curX + padX + ci * (cardW + gapX);
        const ny = curY + colH[ci];
        placements.push({
          node, x: nx, y: ny, origX: nx, origY: ny, w: cardW, h
        });
        colH[ci] += h + gapY;
      });
      const gH = Math.max(...colH) - gapY + padBot;
      groupRects.push({
        group, x: curX, y: curY, origX: curX, origY: curY, w: gW, h: gH,
        nodeIds: placements.map(p => p.node.id)
      });
      placements.forEach(p => { nodeRects[p.node.id] = p; });
      curY += gH + groupGapY;
    });
    maxY = Math.max(maxY, curY);
    curX += colMaxW + colGap;
  });

  stageW = curX + 90; stageH = maxY + 90;
  svgEl.setAttribute("width", stageW); svgEl.setAttribute("height", stageH);

  groupRects.forEach(gr => {
    const div = document.createElement("div");
    div.className = "group-box";
    div.style.left = gr.x + "px"; div.style.top = gr.y + "px";
    div.style.width = gr.w + "px"; div.style.height = gr.h + "px";
    div.style.background = gr.group.bg; div.style.borderColor = gr.group.border;
    div.innerHTML = `<div class="group-title" style="color:${gr.group.accent}">
      <span class="group-dot" style="background:${gr.group.accent}"></span>
      ${gr.group.name} (${gr.group.nodes.length})</div>`;
    div.addEventListener("mousedown", e => {
      if (e.button !== 0) return;
      e.stopPropagation();
      groupDrag = {
        gr, el: div, startClientX: e.clientX, startClientY: e.clientY,
        startX: gr.x, startY: gr.y, moved: false,
        nodeStarts: gr.nodeIds.map(id => ({ id, x: nodeRects[id].x, y: nodeRects[id].y })),
      };
    });
    gr.el = div;
    groupsEl.appendChild(div);
  });

  Object.values(nodeRects).forEach(p => {
    const n = p.node;
    const card = document.createElement("div");
    card.className = "node-card" + (scene.compact ? " compact" : "");
    card.style.left = p.x + "px"; card.style.top = p.y + "px";
    card.style.width = p.w + "px"; card.style.minHeight = p.h + "px";
    card.style.borderColor = n.border;
    const meta = scene.compact
      ? `${n.lines} 行`
      : (n.files ? `${n.files} 文件 · ${n.lines} 行` : "");
    const itemsHtml = (n.items || []).map(it =>
      `<div class="node-item"><span class="item-path">${it.path}</span>
       <span class="item-desc">${it.desc}</span></div>`
    ).join("");
    const inP = n.inCount
      ? `<div class="port in" style="border-color:${n.accent}">${n.inCount}</div>` : "";
    const outP = n.outCount
      ? `<div class="port out" style="border-color:${n.accent}">${n.outCount}</div>` : "";
    card.innerHTML = `${inP}${outP}
      <div class="node-head">
        <span class="node-name">${n.name}</span><span class="node-meta">${meta}</span>
      </div>
      <div class="node-summary">${n.summary || ""}</div>
      ${itemsHtml ? `<div class="node-items">${itemsHtml}</div>` : ""}`;

    card.addEventListener("mouseenter", () => {
      if (!lockedNode && !nodeDrag && !groupDrag) { hoveredNode = n.id; renderEdges(); }
    });
    card.addEventListener("mouseleave", () => {
      if (!lockedNode && !nodeDrag && !groupDrag) { hoveredNode = null; renderEdges(); }
    });
    card.addEventListener("mousedown", e => {
      if (e.button !== 0) return;
      e.stopPropagation();
      nodeDrag = {
        id: n.id, el: card, startClientX: e.clientX, startClientY: e.clientY,
        startX: p.x, startY: p.y, moved: false,
      };
    });
    card.addEventListener("click", e => {
      e.stopPropagation();
      if (suppressClick) { suppressClick = false; return; }
      lockedNode = lockedNode === n.id ? null : n.id;
      hoveredNode = null;
      renderEdges();
    });
    if (!scene.compact) {
      card.addEventListener("dblclick", e => {
        e.stopPropagation();
        loadView("mod:" + n.name);
      });
    }
    groupsEl.appendChild(card);
    cardEls[n.id] = card;
  });

  document.getElementById("stats").textContent =
    `${Object.keys(nodeRects).length} 节点 · ${currentEdges.length} 条依赖`;
  renderEdges();
  fitView();
}

function cubicPoint(p0, p1, p2, p3, t) {
  const m = 1 - t;
  return [
    m*m*m*p0[0] + 3*m*m*t*p1[0] + 3*m*t*t*p2[0] + t*t*t*p3[0],
    m*m*m*p0[1] + 3*m*m*t*p1[1] + 3*m*t*t*p2[1] + t*t*t*p3[1],
  ];
}

function renderEdges() {
  svgEl.innerHTML = "";
  const ns = "http://www.w3.org/2000/svg";
  const defs = document.createElementNS(ns, "defs");
  const focus = (nodeDrag && nodeDrag.id) || lockedNode || hoveredNode;

  const visibleEdges = currentEdges.filter(e => {
    if (!simpleEdges) return true;
    if (focus && (e.source === focus || e.target === focus)) return true;
    if (currentView === "all-files") return !e.crossMod && currentEdges.length < 400;
    if (currentCompact) return !e.crossMod;
    return !BASE_TARGETS.has(e.target);
  });

  new Set(visibleEdges.map(e => e.color)).forEach(c => {
    const m = document.createElementNS(ns, "marker");
    m.setAttribute("id", "arr-" + c.slice(1));
    m.setAttribute("viewBox", "0 0 12 12");
    m.setAttribute("refX", "9.5"); m.setAttribute("refY", "6");
    m.setAttribute("markerWidth", "6.5"); m.setAttribute("markerHeight", "6.5");
    m.setAttribute("orient", "auto");
    const p = document.createElementNS(ns, "path");
    p.setAttribute("d", "M 2 2.2 L 9.8 6 L 2 9.8 L 3.8 6 Z");
    p.setAttribute("fill", c);
    m.appendChild(p); defs.appendChild(m);
  });
  svgEl.appendChild(defs);

  const outMap = {}, inMap = {};
  visibleEdges.forEach((e, i) => {
    (outMap[e.source] = outMap[e.source] || []).push(i);
    (inMap[e.target] = inMap[e.target] || []).push(i);
  });
  Object.values(outMap).forEach(list => list.sort(
    (a, b) => (nodeRects[visibleEdges[a].target]?.y || 0)
      - (nodeRects[visibleEdges[b].target]?.y || 0)
  ));
  Object.values(inMap).forEach(list => list.sort(
    (a, b) => (nodeRects[visibleEdges[a].source]?.y || 0)
      - (nodeRects[visibleEdges[b].source]?.y || 0)
  ));

  function spreadY(rect, list, idx) {
    const pos = list.indexOf(idx), total = list.length;
    if (total <= 1) return rect.y + rect.h * 0.5;
    const pad = Math.min(20, rect.h * 0.22);
    return rect.y + pad + (Math.max(8, rect.h - pad * 2) * pos) / (total - 1);
  }

  visibleEdges.forEach((edge, idx) => {
    const s = nodeRects[edge.source], t = nodeRects[edge.target];
    if (!s || !t) return;
    const sameCol = Math.abs(s.x - t.x) < 20;
    const below = sameCol && t.y > s.y && (t.y - (s.y + s.h)) < 55;
    let p0, p1, p2, p3, mid;

    if (below) {
      const cx = s.x + s.w * 0.5;
      p0 = [cx, s.y + s.h + 2]; p3 = [cx, t.y - 4];
      const dy = (p3[1] - p0[1]) * 0.45;
      p1 = [cx, p0[1] + dy]; p2 = [cx, p3[1] - dy];
      mid = [cx, (p0[1] + p3[1]) * 0.5];
    } else if (sameCol) {
      const sx = s.x + s.w + 8, tx = t.x + t.w + 8;
      const sy = spreadY(s, outMap[edge.source], idx);
      const ty = spreadY(t, inMap[edge.target], idx);
      const bow = 32 + Math.min(68, Math.abs(ty - sy) * 0.16);
      p0 = [sx, sy]; p3 = [tx, ty]; p1 = [sx + bow, sy]; p2 = [tx + bow, ty];
      mid = cubicPoint(p0, p1, p2, p3, 0.5);
    } else if (t.x > s.x) {
      const sx = s.x + s.w + 8, tx = t.x - 10;
      const sy = spreadY(s, outMap[edge.source], idx);
      const ty = spreadY(t, inMap[edge.target], idx);
      const dx = Math.max(42, (tx - sx) * 0.46);
      p0 = [sx, sy]; p3 = [tx, ty]; p1 = [sx + dx, sy]; p2 = [tx - dx, ty];
      mid = cubicPoint(p0, p1, p2, p3, 0.5);
    } else {
      const sx = s.x - 8, tx = t.x + t.w + 10;
      const sy = spreadY(s, outMap[edge.source], idx);
      const ty = spreadY(t, inMap[edge.target], idx);
      const dx = Math.max(42, (sx - tx) * 0.46);
      p0 = [sx, sy]; p3 = [tx, ty]; p1 = [sx - dx, sy]; p2 = [tx + dx, ty];
      mid = cubicPoint(p0, p1, p2, p3, 0.5);
    }

    const d = `M ${p0[0]} ${p0[1]} C ${p1[0]} ${p1[1]}, ${p2[0]} ${p2[1]}, ${p3[0]} ${p3[1]}`;
    const path = document.createElementNS(ns, "path");
    path.setAttribute("d", d); path.setAttribute("stroke", edge.color);
    path.setAttribute("marker-end", `url(#arr-${edge.color.slice(1)})`);
    path.classList.add("edge-path");
    if (edge.dashed) path.classList.add("dashed");
    path.dataset.source = edge.source; path.dataset.target = edge.target;
    svgEl.appendChild(path);

    const dot = document.createElementNS(ns, "circle");
    dot.setAttribute("cx", p0[0]); dot.setAttribute("cy", p0[1]);
    dot.setAttribute("r", "2.4"); dot.setAttribute("fill", edge.color);
    dot.classList.add("edge-dot");
    dot.dataset.source = edge.source; dot.dataset.target = edge.target;
    svgEl.appendChild(dot);

    if (edge.label) {
      const g = document.createElementNS(ns, "g");
      g.classList.add("edge-label-g");
      if (below && !currentCompact) g.classList.add("always");
      g.dataset.source = edge.source; g.dataset.target = edge.target;
      const text = document.createElementNS(ns, "text");
      text.textContent = edge.label;
      text.setAttribute("x", mid[0]); text.setAttribute("y", mid[1] + 3.5);
      text.setAttribute("text-anchor", "middle"); text.classList.add("edge-text");
      const w = Math.min(220, edge.label.length * 7.4 + 18);
      const rect = document.createElementNS(ns, "rect");
      rect.setAttribute("x", mid[0] - w / 2); rect.setAttribute("y", mid[1] - 9.5);
      rect.setAttribute("width", w); rect.setAttribute("height", 19);
      rect.setAttribute("rx", 9.5); rect.setAttribute("fill", edge.pillBg);
      rect.setAttribute("stroke", edge.color); rect.classList.add("edge-pill");
      g.appendChild(rect); g.appendChild(text); svgEl.appendChild(g);
    }
  });
  applyHighlight();
}

function applyHighlight() {
  const focus = (nodeDrag && nodeDrag.id) || lockedNode || hoveredNode;
  const query = document.getElementById("search").value.trim().toLowerCase();
  const related = new Set();
  if (focus) {
    related.add(focus);
    currentEdges.forEach(e => {
      if (e.source === focus) related.add(e.target);
      if (e.target === focus) related.add(e.source);
    });
  }
  Object.entries(cardEls).forEach(([id, el]) => {
    const label = (nodeRects[id]?.node.name || id).toLowerCase();
    const match = !query || label.includes(query);
    const isRel = !focus || related.has(id);
    el.classList.toggle("focused", id === focus);
    el.classList.toggle("dimmed", !(match && isRel));
  });
  svgEl.querySelectorAll(".edge-path, .edge-dot, .edge-label-g").forEach(el => {
    const hit = focus && (el.dataset.source === focus || el.dataset.target === focus);
    el.classList.toggle("active", Boolean(hit));
    el.classList.toggle("dimmed", Boolean(focus && !hit));
  });
}

viewSelect.addEventListener("change", () => loadView(viewSelect.value));
backBtn.addEventListener("click", () => loadView("overview"));
vp.addEventListener("click", () => { if (lockedNode) { lockedNode = null; renderEdges(); } });
document.getElementById("search").addEventListener("input", applyHighlight);
document.getElementById("toggleEdgeMode").addEventListener("click", e => {
  simpleEdges = !simpleEdges;
  e.target.classList.toggle("active", simpleEdges);
  e.target.textContent = simpleEdges ? "精简连线" : "全部连线";
  renderEdges();
});
document.getElementById("resetBtn").addEventListener("click", () => {
  groupRects.forEach(gr => {
    gr.x = gr.origX; gr.y = gr.origY;
    gr.el.style.left = gr.x + "px"; gr.el.style.top = gr.y + "px";
  });
  Object.entries(nodeRects).forEach(([id, r]) => {
    r.x = r.origX; r.y = r.origY;
    cardEls[id].style.left = r.x + "px"; cardEls[id].style.top = r.y + "px";
  });
  renderEdges(); fitView();
});

function updateTransform() {
  stage.style.transform = `translate(${tx}px, ${ty}px) scale(${scale})`;
}
function fitView() {
  const vw = window.innerWidth, vh = window.innerHeight - 64;
  scale = Math.min(vw / stageW, vh / stageH, 1) * 0.94;
  tx = (vw - stageW * scale) / 2; ty = 58 + (vh - stageH * scale) / 2;
  updateTransform();
}

vp.addEventListener("mousedown", e => {
  if (e.button !== 1) return;
  e.preventDefault();
  dragging = true; sx = e.clientX - tx; sy = e.clientY - ty;
  vp.classList.add("dragging");
});
vp.addEventListener("auxclick", e => { if (e.button === 1) e.preventDefault(); });
window.addEventListener("mousemove", e => {
  if (nodeDrag) {
    const dx = e.clientX - nodeDrag.startClientX, dy = e.clientY - nodeDrag.startClientY;
    if (!nodeDrag.moved && Math.hypot(dx, dy) > 3) {
      nodeDrag.moved = true; nodeDrag.el.classList.add("dragging-card");
    }
    if (nodeDrag.moved) {
      const r = nodeRects[nodeDrag.id];
      r.x = nodeDrag.startX + dx / scale; r.y = nodeDrag.startY + dy / scale;
      nodeDrag.el.style.left = r.x + "px"; nodeDrag.el.style.top = r.y + "px";
      renderEdges();
    }
    return;
  }
  if (groupDrag) {
    const dx = e.clientX - groupDrag.startClientX, dy = e.clientY - groupDrag.startClientY;
    if (!groupDrag.moved && Math.hypot(dx, dy) > 3) {
      groupDrag.moved = true; groupDrag.el.classList.add("dragging-group");
    }
    if (groupDrag.moved) {
      const ddx = dx / scale, ddy = dy / scale;
      groupDrag.gr.x = groupDrag.startX + ddx; groupDrag.gr.y = groupDrag.startY + ddy;
      groupDrag.el.style.left = groupDrag.gr.x + "px";
      groupDrag.el.style.top = groupDrag.gr.y + "px";
      groupDrag.nodeStarts.forEach(item => {
        const r = nodeRects[item.id];
        r.x = item.x + ddx; r.y = item.y + ddy;
        cardEls[item.id].style.left = r.x + "px"; cardEls[item.id].style.top = r.y + "px";
      });
      renderEdges();
    }
    return;
  }
  if (!dragging) return;
  tx = e.clientX - sx; ty = e.clientY - sy; updateTransform();
});
window.addEventListener("mouseup", () => {
  if (nodeDrag) {
    if (nodeDrag.moved) { nodeDrag.el.classList.remove("dragging-card"); suppressClick = true; }
    nodeDrag = null; renderEdges();
  }
  if (groupDrag) {
    if (groupDrag.moved) groupDrag.el.classList.remove("dragging-group");
    groupDrag = null; renderEdges();
  }
  dragging = false; vp.classList.remove("dragging");
});
vp.addEventListener("wheel", e => {
  e.preventDefault();
  const next = Math.min(Math.max(scale * (e.deltaY < 0 ? 1.1 : 0.9), 0.12), 2.5);
  tx = e.clientX - (e.clientX - tx) * (next / scale);
  ty = e.clientY - (e.clientY - ty) * (next / scale);
  scale = next; updateTransform();
}, { passive: false });

document.getElementById("fitBtn").addEventListener("click", fitView);
document.getElementById("zoomIn").addEventListener("click", () => {
  scale = Math.min(scale * 1.18, 2.5); updateTransform();
});
document.getElementById("zoomOut").addEventListener("click", () => {
  scale = Math.max(scale * 0.85, 0.12); updateTransform();
});

loadView("overview");
</script>
</body>
</html>
"""


def render_html(payload: dict) -> str:
    return (
        HTML_TEMPLATE.replace("__TITLE__", payload["title"])
        .replace("__DATA__", json.dumps(payload, ensure_ascii=False))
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
    fg = payload["fileGraph"]
    print(f"已生成架构画布：{args.output}（{len(fg['files'])} 文件 · {len(fg['edges'])} 条文件依赖）")
    if args.open:
        subprocess.run(["open", str(args.output)], check=False)
    return 0


if __name__ == "__main__":
    sys.exit(main())
