#!/usr/bin/env python3
"""Render a Markdown architecture canvas with fast Canvas2D edges & organic layout."""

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
    "blue": ("#2563eb", "rgba(37, 99, 235, 0.055)", "rgba(37, 99, 235, 0.28)", "#eff6ff"),
    "green": ("#16a34a", "rgba(22, 163, 74, 0.055)", "rgba(22, 163, 74, 0.28)", "#f0fdf4"),
    "orange": ("#ea580c", "rgba(234, 88, 12, 0.055)", "rgba(234, 88, 12, 0.28)", "#fff7ed"),
    "purple": ("#9333ea", "rgba(147, 51, 234, 0.055)", "rgba(147, 51, 234, 0.28)", "#faf5ff"),
    "teal": ("#0d9488", "rgba(13, 148, 136, 0.055)", "rgba(13, 148, 136, 0.28)", "#f0fdfa"),
}

COMMON_SYMBOLS = set(
    "Body State Error Mode Kind Item Row Cell View Type Key Keys Info Data Page List Card Form "
    "Style Color Label Title Value Entry Event Alert Sheet Route Scope Stage Phase Order Index "
    "Count Token Cache Store Draft Input Reply Badge Theme Image Media Focus Field Group Stack "
    "Layer Model Shell Panel Toast Modal Action Result Status Option Filter Header Footer Button "
    "Layout Metric Config Client Server Target Source Record Detail Window CodingKeys Preview "
    "Defaults Constants Snapshot Response Request".split()
)

DECL_RE = re.compile(
    r"(?m)^\s*(?:@[A-Za-z_]\w*(?:\([^)]*\))?\s+)*"
    r"(?:(?:public|internal|package|open|final|indirect|nonisolated|MainActor)\s+)*"
    r"(?:struct|class|enum|actor|protocol)\s+([A-Z][A-Za-z0-9_]{3,})\b"
)
IMPORT_RE = re.compile(r"(?m)^\s*(?:@\w+\s+)?import\s+([A-Za-z0-9_]+)\b")
IDENT_RE = re.compile(r"\b([A-Z][A-Za-z0-9_]{3,})\b")


@dataclass
class Edge:
    source: str; target: str; label: str; dashed: bool = False  # noqa: E702


@dataclass
class Node:
    name: str; group: str; color: str; summary: str = ""  # noqa: E702
    items: list[tuple[str, str]] = field(default_factory=list)
    edges: list[Edge] = field(default_factory=list)
    files: int = 0; lines: int = 0; path_hint: str = ""  # noqa: E702


@dataclass
class Group:
    name: str; color: str  # noqa: E702
    nodes: list[Node] = field(default_factory=list)


@dataclass
class Canvas:
    title: str; subtitle: str; groups: list[Group]  # noqa: E702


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
            if body.startswith(("→ ", "⇢ ")):
                parts = re.split(r"\s*[:：]\s*", body[2:].strip(), maxsplit=1)
                lbl = parts[1].strip() if len(parts) > 1 else ""
                cur_node.edges.append(Edge(cur_node.name, parts[0].strip(), lbl, body[0] == "⇢"))
            else:
                parts = re.split(r"\s+[-–—]\s+", body, maxsplit=1)
                desc = parts[1].strip() if len(parts) > 1 else ""
                cur_node.items.append((parts[0].strip(), desc))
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
        node.files, node.lines, node.path_hint = len(swift_files), 0, str(target.relative_to(ROOT))
        mod_syms = symbols_by_mod.setdefault(node.name, {})
        for sf in swift_files:
            text = sf.read_text(encoding="utf-8", errors="ignore")
            line_count = len(text.splitlines())
            node.lines += line_count
            rel = sf.relative_to(target).as_posix()
            fid = f"{node.name}/{rel}"
            unique_decls = list(dict.fromkeys(
                s for s in DECL_RE.findall(text) if s not in COMMON_SYMBOLS
            ))
            for sym in unique_decls:
                mod_syms.setdefault(sym, fid)
            file_texts[fid] = (
                node.name, set(IMPORT_RE.findall(text)) & known_mods, set(IDENT_RE.findall(text))
            )
            accent, bg, border, pill = COLORS.get(node.color, COLORS["teal"])
            files.append({
                "id": fid, "name": sf.name, "rel": rel, "module": node.name,
                "domain": mod_group[node.name], "lines": line_count, "symbols": unique_decls[:4],
                "accent": accent, "bg": bg, "border": border, "pillBg": pill,
                "inCount": 0, "outCount": 0,
            })
    in_counts, out_counts = {f["id"]: 0 for f in files}, {f["id"]: 0 for f in files}
    file_mod = {f["id"]: f["module"] for f in files}
    edges: list[dict] = []
    for f in files:
        fid = f["id"]
        mod, imports, tokens = file_texts[fid]
        refs_by_target: dict[str, list[str]] = {}
        for vmod in ({mod} | imports):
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
                "dashed": file_mod[target_fid] != mod, "color": f["accent"],
                "pillBg": f["pillBg"], "crossMod": file_mod[target_fid] != mod,
            })
    for f in files:
        f["inCount"], f["outCount"] = in_counts[f["id"]], out_counts[f["id"]]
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
                "name": node.name, "group": group.name, "accent": na, "bg": nbg, "border": nb,
                "summary": node.summary, "items": [{"path": p, "desc": d} for p, d in node.items],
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
*{box-sizing:border-box;margin:0;padding:0}
body{background:#f6f8fa radial-gradient(rgba(15,23,42,.09) 1px,transparent 1px);
  background-size:24px 24px;color:#0f172a;overflow:hidden;height:100vh;width:100vw;
  font-family:-apple-system,BlinkMacSystemFont,"SF Pro Text","PingFang SC",sans-serif;
  user-select:none}
#toolbar{position:fixed;top:14px;left:16px;right:16px;z-index:20;gap:8px;display:flex;
  align-items:center;padding:8px 14px;border-radius:12px;background:rgba(255,255,255,.9);
  border:1px solid rgba(15,23,42,.12);backdrop-filter:blur(16px);
  box-shadow:0 4px 20px rgba(15,23,42,.07)}
#toolbar h1{font-size:14px;font-weight:700;color:#0f172a;white-space:nowrap}
#toolbar .sub{font-size:12px;color:#64748b;flex:1;overflow:hidden;text-overflow:ellipsis;
  white-space:nowrap}
#viewSelect,#search{background:#fff;border:1px solid rgba(15,23,42,.16);color:#0f172a;
  border-radius:8px;padding:5px 9px;font-size:12px;outline:none}
#search{width:155px} #search:focus,#viewSelect:focus{border-color:#2563eb}
.btn{background:#fff;border:1px solid rgba(15,23,42,.14);color:#334155;border-radius:8px;
  padding:5px 10px;font-size:12px;cursor:pointer;white-space:nowrap}
.btn:hover{background:#f1f5f9;color:#0f172a}
.btn.active{border-color:rgba(13,148,136,.45);color:#0f766e;background:rgba(20,184,166,.1)}
#viewport{width:100vw;height:100vh;cursor:default;overflow:hidden;position:relative}
#viewport.dragging{cursor:grabbing}
canvas#edgeCanvas{position:fixed;inset:0;width:100vw;height:100vh;pointer-events:none;z-index:4}
#stage{transform-origin:0 0;position:absolute;top:0;left:0;will-change:transform}
.group-box{position:absolute;top:0;left:0;border-radius:26px;border:1.5px solid;
  padding:14px 18px;cursor:grab;will-change:transform;
  box-shadow:0 8px 28px rgba(15,23,42,.045)}
.group-box.dragging-group{cursor:grabbing;box-shadow:0 12px 32px rgba(15,23,42,.12)}
.group-title{font-size:13px;font-weight:700;display:flex;align-items:center;gap:7px}
.group-dot{width:7px;height:7px;border-radius:50%;display:inline-block}
.node-card{position:absolute;top:0;left:0;border-radius:14px;border:1px solid;background:#fff;
  padding:10px 12px;will-change:transform;cursor:grab;contain:layout style;display:flex;
  flex-direction:column;justify-content:center;box-shadow:0 3px 10px rgba(15,23,42,.06)}
.node-card.compact{padding:7px 11px;border-radius:13px}
.node-card.shape-pill{border-radius:999px;padding:6px 16px;text-align:center}
.node-card.shape-pill .node-head{border-bottom:none;padding-bottom:0;margin-bottom:2px;
  justify-content:center}
.node-card.shape-pill .node-summary{font-size:9.5px;opacity:.78}
.node-card.shape-hub{border-radius:18px;border-width:1.6px;
  box-shadow:0 8px 22px rgba(15,23,42,.1)}
.node-card.focused{box-shadow:0 0 0 2.5px rgba(37,99,235,.34),0 12px 26px rgba(15,23,42,.14);
  z-index:8}
.node-card.dragging-card{cursor:grabbing;z-index:12;
  box-shadow:0 0 0 2.5px rgba(37,99,235,.42),0 18px 36px rgba(15,23,42,.2)}
.node-card.dimmed{opacity:.18}
.hub-bar{position:absolute;top:0;left:10px;right:10px;height:3px;border-radius:0 0 3px 3px;
  opacity:.85}
.node-head{display:flex;align-items:baseline;justify-content:space-between;gap:6px;
  padding-bottom:5px;margin-bottom:5px;border-bottom:1px solid rgba(15,23,42,.08)}
.node-card.compact .node-head{padding-bottom:3px;margin-bottom:3px}
.node-name{font-size:12.5px;font-weight:700;color:#0f172a;white-space:nowrap;overflow:hidden;
  text-overflow:ellipsis}
.node-card.compact .node-name{font-size:11.5px;font-family:ui-monospace,Menlo,monospace}
.node-card.compact.shape-hub .node-name{font-size:12.5px}
.node-meta{font-size:10px;color:#64748b;white-space:nowrap}
.node-summary{font-size:11px;color:#475569;line-height:1.4;margin-bottom:6px;
  white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.node-card:not(.compact) .node-summary{white-space:normal}
.node-card.compact .node-summary{font-size:10px;color:#64748b;margin-bottom:0}
.node-items{display:flex;flex-direction:column;gap:3px}
.node-item{display:flex;justify-content:space-between;gap:8px;font-size:10.5px}
.item-path{color:#334155;font-family:ui-monospace,Menlo,monospace;white-space:nowrap;
  overflow:hidden;text-overflow:ellipsis}
.item-desc{color:#64748b;text-align:right;white-space:nowrap}
.port{position:absolute;top:50%;transform:translateY(-50%);min-width:18px;height:18px;
  padding:0 4px;border-radius:9px;font-size:9.5px;font-weight:700;display:flex;
  align-items:center;justify-content:center;background:#fff;border:1.5px solid;color:#0f172a;
  box-shadow:0 1px 4px rgba(15,23,42,.14)}
.port.in{left:-9px} .port.out{right:-9px}
#legend{position:fixed;bottom:14px;left:16px;z-index:20;gap:14px;background:rgba(255,255,255,.9);
  border:1px solid rgba(15,23,42,.12);border-radius:10px;padding:7px 12px;font-size:11.5px;
  color:#475569;display:flex;align-items:center;backdrop-filter:blur(12px);
  box-shadow:0 4px 16px rgba(15,23,42,.06)}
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
  <div id="stage"><div id="groups"></div></div>
  <canvas id="edgeCanvas"></canvas>
</div>
<div id="legend">
  <span>左键拖动矩形/椭圆 · 按行数与扇入扇出分配大小与形状 · 局部有机散排 · 中键平移 · 滚轮缩放</span>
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
const canvasEl = document.getElementById("edgeCanvas");
const ctx = canvasEl.getContext("2d");
const stage = document.getElementById("stage");
const vp = document.getElementById("viewport");

const viewOptions = [
  { id: "overview", label: "模块总览（25 模块）" },
  { id: "all-files", label: `全仓库逐文件铺开（${DATA.fileGraph.files.length} 文件）` },
  ...DATA.groups.map(g => ({ id: "domain:" + g.name, label: `逐文件 · ${g.name}` })),
];
viewOptions.forEach(opt => {
  const o = document.createElement("option");
  o.value = opt.id; o.textContent = opt.label; viewSelect.appendChild(o);
});
let currentView = "overview", currentEdges = [], visibleEdges = [];
let adjOut = {}, adjIn = {}, currentCompact = false, simpleEdges = true;
let lockedNode = null, hoveredNode = null, nodeDrag = null, groupDrag = null, suppressClick = false;
let nodeRects = {}, groupRects = [], cardEls = {}, stageW = 1200, stageH = 800;
let scale = 1, tx = 0, ty = 0, dragging = false, sx = 0, sy = 0;
let rafId = 0, dpr = Math.min(window.devicePixelRatio || 1, 2);
function resizeCanvas() {
  dpr = Math.min(window.devicePixelRatio || 1, 2);
  canvasEl.width = Math.floor(window.innerWidth * dpr);
  canvasEl.height = Math.floor(window.innerHeight * dpr); scheduleDraw();
}
window.addEventListener("resize", resizeCanvas);

function buildFileScene(filterFn, groupBy) {
  const picked = DATA.fileGraph.files.filter(filterFn);
  const ids = new Set(picked.map(f => f.id));
  const edges = DATA.fileGraph.edges.filter(e => ids.has(e.source) && ids.has(e.target));
  const byGroup = new Map();
  picked.forEach(f => {
    const key = f[groupBy];
    if (!byGroup.has(key)) {
      byGroup.set(key, {
        name: key, domain: f.domain, accent: f.accent, bg: f.bg,
        border: f.border, pillBg: f.pillBg, nodes: []
      });
    }
    byGroup.get(key).nodes.push({
      id: f.id, name: f.name, group: key, accent: f.accent, bg: f.bg, border: f.border,
      summary: f.symbols.join(", ") || f.rel, items: [], files: 0, lines: f.lines,
      inCount: f.inCount, outCount: f.outCount,
    });
  });
  return { groups: Array.from(byGroup.values()), edges, compact: true };
}

function buildScene(viewId) {
  if (viewId === "overview") {
    return {
      groups: DATA.groups.map(g => ({ ...g, nodes: g.nodes.map(n => ({ ...n, id: n.name })) })),
      edges: DATA.edges, compact: false,
    };
  }
  if (viewId === "all-files") return buildFileScene(() => true, "module");
  if (viewId.startsWith("domain:")) {
    const dom = viewId.slice(7); return buildFileScene(f => f.domain === dom, "module");
  }
  if (viewId.startsWith("mod:")) {
    const mod = viewId.slice(4);
    const modIds = new Set(DATA.fileGraph.files.filter(f => f.module === mod).map(f => f.id));
    const near = new Set(modIds);
    DATA.fileGraph.edges.forEach(e => {
      if (modIds.has(e.source)) near.add(e.target);
      if (modIds.has(e.target)) near.add(e.source);
    });
    return buildFileScene(f => near.has(f.id), "module");
  }
  return buildScene("overview");
}

function hashStr(s) {
  let h = 2166136261;
  for (let i = 0; i < s.length; i++) { h ^= s.charCodeAt(i); h = Math.imul(h, 16777619); }
  return (h >>> 0) / 4294967295;
}

function nodeMetrics(node, compact, maxDeg, maxLines) {
  const deg = (node.inCount || 0) * 1.3 + (node.outCount || 0);
  const dR = Math.log1p(deg) / Math.log1p(maxDeg);
  const lR = Math.log1p(node.lines || 0) / Math.log1p(maxLines);
  const weight = 0.56 * dR + 0.44 * lR;
  const isHub = weight >= 0.64 && deg >= (compact ? 8 : 6);
  if (compact) {
    const isSink = (node.inCount || 0) >= Math.max(3, (node.outCount || 0) * 1.6);
    const isLeaf = deg <= 2.6 && (node.lines || 0) <= 180;
    const shape = isHub ? "hub" : ((isSink || isLeaf) ? "pill" : "rect");
    if (shape === "pill") {
      const w = Math.round(148 + weight * 108), h = Math.round(42 + weight * 22);
      return { w, h, weight, shape, isHub };
    }
    const w = Math.round((isHub ? 220 : 172) + weight * (isHub ? 92 : 80));
    const h = Math.round((isHub ? 62 : 48) + weight * (isHub ? 28 : 22));
    return { w, h, weight, shape, isHub };
  }
  const w = Math.round(268 + weight * 86);
  const sLines = Math.max(1, Math.ceil((node.summary || "").length / 20));
  const itemH = (node.items || []).length * 20;
  const h = 72 + sLines * 19 + itemH + (itemH ? 10 : 0) + Math.round(weight * 14);
  const shape = isHub ? "hub" : ((node.inCount || 0) >= 6 && (node.outCount || 0) <= 2
    ? "pill" : "rect");
  return { w, h, weight, shape, isHub };
}

function resolveOverlaps(list, getW, getH, gapFn, maxPasses) {
  for (let pass = 0, n = list.length; pass < maxPasses; pass++) {
    let moved = false;
    for (let i = 0; i < n; i++) {
      const a = list[i], aw = getW(a), ah = getH(a);
      for (let j = i + 1; j < n; j++) {
        const b = list[j], g = gapFn(a, b);
        let dx = b.cx - a.cx, dy = b.cy - a.cy;
        if (Math.abs(dx) < 0.01 && Math.abs(dy) < 0.01) { dx = 1; dy = 0.5; }
        const ox = (aw + getW(b)) * 0.5 + g - Math.abs(dx);
        const oy = (ah + getH(b)) * 0.5 + g - Math.abs(dy);
        if (ox > 0 && oy > 0) {
          moved = true;
          if (ox < oy) { const p = (ox * 0.5 + 1) * (dx >= 0 ? 1 : -1); a.cx -= p; b.cx += p; }
          else { const p = (oy * 0.5 + 1) * (dy >= 0 ? 1 : -1); a.cy -= p; b.cy += p; }
        }
      }
    }
    if (!moved) break;
  }
}

function layoutGroupNodes(group, compact, maxDeg, maxLines, edgeList) {
  const nodes = [...group.nodes];
  const n = nodes.length;
  const items = nodes.map(nd => ({ node: nd, ...nodeMetrics(nd, compact, maxDeg, maxLines) }));
  items.sort((a, b) => b.weight - a.weight);

  const byId = new Map(items.map((it, idx) => [it.node.id, idx]));
  const localEdges = [];
  edgeList.forEach(e => {
    const si = byId.get(e.source), ti = byId.get(e.target);
    if (si !== undefined && ti !== undefined && si !== ti) localEdges.push([si, ti]);
  });

  // Golden-angle organic scatter seeded by node id; hubs near center, flow gently L->R
  const stepR = compact ? 86 : 175;
  items.forEach((it, i) => {
    const seed = hashStr(it.node.id);
    const angle = i * 2.399963 + (seed - 0.5) * 0.65;
    const rad = i === 0 ? 0 : Math.sqrt(i) * stepR;
    const flowBias = ((it.node.inCount || 0) - (it.node.outCount || 0)) * (compact ? 7 : 16);
    it.cx = Math.cos(angle) * rad * 1.28 + flowBias;
    it.cy = Math.sin(angle) * rad * 0.86 + (hashStr(it.node.id + "y") - 0.5) * 28;
  });

  const padGap = compact ? 22 : 30, iters = n <= 1 ? 0 : (compact ? 42 : 30);
  for (let iter = 0; iter < iters; iter++) {
    const cool = 1 - iter / (iters + 6);
    for (let k = 0; k < localEdges.length; k++) {
      const a = items[localEdges[k][0]], b = items[localEdges[k][1]], pull = 0.014 * cool;
      const dx = (b.cx - a.cx) * pull, dy = (b.cy - a.cy) * pull;
      a.cx += dx; a.cy += dy; b.cx -= dx; b.cy -= dy;
    }
    for (let i = 0; i < n; i++) {
      items[i].cx *= (1 - 0.014 * cool); items[i].cy *= (1 - 0.024 * cool);
    }
    resolveOverlaps(items, it => it.w, it => it.h, () => padGap, 2);
  }
  let minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity;
  items.forEach(it => {
    minX = Math.min(minX, it.cx - it.w * 0.5); minY = Math.min(minY, it.cy - it.h * 0.5);
    maxX = Math.max(maxX, it.cx + it.w * 0.5); maxY = Math.max(maxY, it.cy + it.h * 0.5);
  });
  const padX = compact ? 38 : 34, padTop = 50, padBot = 28;
  const placements = items.map(it => ({
    node: it.node, w: it.w, h: it.h, isHub: it.isHub, shape: it.shape,
    lx: Math.round(it.cx - it.w * 0.5 - minX + padX),
    ly: Math.round(it.cy - it.h * 0.5 - minY + padTop),
  }));
  return {
    placements, gW: Math.round(maxX - minX + padX * 2),
    gH: Math.round(maxY - minY + padTop + padBot),
  };
}
const DOMAIN_ANCHORS = {
  "应用入口与壳层": [-1150, -320], "日程与课表域": [160, -680],
  "成绩与评教域": [-560, 560], "社区与内容域": [680, 480], "通用与基础层": [1320, -40],
};
function layoutMacroGroups(measured, edges, gap) {
  const byMod = new Map(measured.map((m, i) => [m.group.name, i])), domIdx = {}, nodeMod = {};
  measured.forEach(m => {
    const dom = m.group.domain || m.group.name, k = domIdx[dom] || 0; domIdx[dom] = k + 1;
    const anc = DOMAIN_ANCHORS[dom] || [0, 0];
    const ang = k * 2.399963 + hashStr(m.group.name) * 0.5, r = k ? 180 + Math.sqrt(k) * 260 : 0;
    m.cx = anc[0] + Math.cos(ang) * r * 1.15; m.cy = anc[1] + Math.sin(ang) * r * 0.85;
    m.placements.forEach(p => { nodeMod[p.node.id] = m.group.name; });
  });
  const pairW = new Map(), links = [];
  edges.forEach(e => {
    const sm = nodeMod[e.source], tm = nodeMod[e.target];
    if (!sm || !tm || sm === tm) return;
    const key = sm < tm ? sm + "|" + tm : tm + "|" + sm;
    pairW.set(key, (pairW.get(key) || 0) + 1);
  });
  pairW.forEach((w, key) => {
    const [a, b] = key.split("|"), ia = byMod.get(a), ib = byMod.get(b);
    if (ia !== undefined && ib !== undefined) links.push([ia, ib, Math.min(4, Math.log1p(w))]);
  });
  const mGap = (a, b) =>
    (a.group.domain && a.group.domain === b.group.domain ? gap * 0.72 : gap * 1.18);
  for (let iter = 0, n = measured.length; iter < 68; iter++) {
    const cool = 1 - iter / 74;
    links.forEach(([ia, ib, w]) => {
      const a = measured[ia], b = measured[ib], pull = 0.008 * w * cool;
      const dx = (b.cx - a.cx) * pull, dy = (b.cy - a.cy) * pull;
      a.cx += dx; a.cy += dy; b.cx -= dx; b.cy -= dy;
    });
    for (let i = 0; i < n; i++) {
      const a = measured[i], anc = DOMAIN_ANCHORS[a.group.domain || a.group.name] || [0, 0];
      a.cx += (anc[0] - a.cx) * 0.028 * cool; a.cy += (anc[1] - a.cy) * 0.028 * cool;
      a.cx *= (1 - 0.006 * cool); a.cy *= (1 - 0.01 * cool);
      for (let j = i + 1; j < n; j++) {
        const b = measured[j];
        if (a.group.domain && a.group.domain === b.group.domain) {
          const dx = (b.cx - a.cx) * 0.015 * cool, dy = (b.cy - a.cy) * 0.015 * cool;
          a.cx += dx; a.cy += dy; b.cx -= dx; b.cy -= dy;
        }
      }
    }
    resolveOverlaps(measured, m => m.gW, m => m.gH, mGap, 2);
  }
  measured.forEach(m => {
    m.gx = Math.round(m.cx - m.gW * 0.5); m.gy = Math.round(m.cy - m.gH * 0.5);
  });
}
function enforceNoOverlap(compact) {
  Object.entries(cardEls).forEach(([id, el]) => {
    const r = nodeRects[id];
    r.w = Math.max(r.w, el.offsetWidth); r.h = Math.max(r.h, el.offsetHeight);
  });
  const padGap = compact ? 24 : 32, padX = compact ? 38 : 34, padTop = 50, padBot = 28;
  groupRects.forEach(gr => {
    const list = gr.nodeIds.map(id => {
      const r = nodeRects[id]; r.cx = r.x + r.w * 0.5; r.cy = r.y + r.h * 0.5; return r;
    });
    resolveOverlaps(list, r => r.w, r => r.h, () => padGap, 400);
    let minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity;
    list.forEach(r => {
      minX = Math.min(minX, r.cx - r.w * 0.5); minY = Math.min(minY, r.cy - r.h * 0.5);
      maxX = Math.max(maxX, r.cx + r.w * 0.5); maxY = Math.max(maxY, r.cy + r.h * 0.5);
    });
    list.forEach(r => {
      r.lx = Math.round(r.cx - r.w * 0.5 - minX + padX);
      r.ly = Math.round(r.cy - r.h * 0.5 - minY + padTop);
    });
    gr.w = Math.round(maxX - minX + padX * 2); gr.h = Math.round(maxY - minY + padTop + padBot);
    gr.cx = gr.x + gr.w * 0.5; gr.cy = gr.y + gr.h * 0.5;
  });
  const gGap = (a, b) =>
    (a.group.domain && a.group.domain === b.group.domain ? 52 : (compact ? 74 : 90));
  resolveOverlaps(groupRects, g => g.w, g => g.h, gGap, 400);
  let minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity;
  groupRects.forEach(g => {
    minX = Math.min(minX, g.cx - g.w * 0.5); minY = Math.min(minY, g.cy - g.h * 0.5);
    maxX = Math.max(maxX, g.cx + g.w * 0.5); maxY = Math.max(maxY, g.cy + g.h * 0.5);
  });
  groupRects.forEach(g => {
    g.x = g.origX = Math.round(g.cx - g.w * 0.5 - minX + 80);
    g.y = g.origY = Math.round(g.cy - g.h * 0.5 - minY + 90);
    g.el.style.width = g.w + "px"; g.el.style.height = g.h + "px"; setPos(g.el, g.x, g.y);
    g.nodeIds.forEach(id => {
      const r = nodeRects[id]; r.x = r.origX = g.x + r.lx; r.y = r.origY = g.y + r.ly;
      setPos(cardEls[id], r.x, r.y);
    });
  });
  stageW = Math.round(maxX - minX + 180); stageH = Math.round(maxY - minY + 190);
}
function setPos(el, x, y) { el.style.transform = `translate3d(${x}px, ${y}px, 0)`; }

function loadView(viewId) {
  currentView = viewId;
  lockedNode = null; hoveredNode = null; nodeDrag = null; groupDrag = null;
  backBtn.style.display = viewId.startsWith("mod:") ? "inline-block" : "none";
  if (!viewId.startsWith("mod:")) viewSelect.value = viewId;

  const scene = buildScene(viewId);
  currentEdges = scene.edges;
  currentCompact = scene.compact;
  adjOut = {}; adjIn = {};
  currentEdges.forEach(e => {
    (adjOut[e.source] = adjOut[e.source] || []).push(e.target);
    (adjIn[e.target] = adjIn[e.target] || []).push(e.source);
  });

  groupsEl.innerHTML = "";
  nodeRects = {}; groupRects = []; cardEls = {};

  const allNodes = scene.groups.flatMap(g => g.nodes);
  const maxDeg = Math.max(1, ...allNodes.map(n => (n.inCount || 0) * 1.3 + (n.outCount || 0)));
  const maxLines = Math.max(1, ...allNodes.map(n => n.lines || 0));
  const measured = scene.groups.map(g => ({
    group: g, ...layoutGroupNodes(g, scene.compact, maxDeg, maxLines, currentEdges)
  }));

  if (viewId === "overview") {
    const mm = new Map(measured.map(m => [m.group.name, m]));
    const used = new Set();
    const columns = OVERVIEW_COLS.map(ns => {
      const list = ns.map(n => mm.get(n)).filter(Boolean);
      list.forEach(m => used.add(m.group.name));
      return list;
    }).filter(c => c.length);
    measured.forEach(m => { if (!used.has(m.group.name)) columns.push([m]); });
    let curX = 64, maxY = 0;
    columns.forEach(col => {
      let curY = 84;
      const colMaxW = Math.max(...col.map(m => m.gW));
      col.forEach(m => { m.gx = curX; m.gy = curY; curY += m.gH + 44; });
      maxY = Math.max(maxY, curY); curX += colMaxW + 148;
    });
    stageW = curX + 90; stageH = maxY + 90;
  } else {
    layoutMacroGroups(measured, currentEdges, 68);
  }

  measured.forEach(m => {
    const nodeIds = [];
    m.placements.forEach(p => {
      const nx = m.gx + p.lx, ny = m.gy + p.ly;
      nodeRects[p.node.id] = {
        node: p.node, x: nx, y: ny, origX: nx, origY: ny,
        w: p.w, h: p.h, isHub: p.isHub, shape: p.shape,
      };
      nodeIds.push(p.node.id);
    });
    groupRects.push({
      group: m.group, x: m.gx, y: m.gy, origX: m.gx, origY: m.gy,
      w: m.gW, h: m.gH, nodeIds,
    });
  });
  const frag = document.createDocumentFragment();

  groupRects.forEach(gr => {
    const div = document.createElement("div");
    div.className = "group-box";
    div.style.width = gr.w + "px"; div.style.height = gr.h + "px";
    div.style.background = gr.group.bg; div.style.borderColor = gr.group.border;
    setPos(div, gr.x, gr.y);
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
    frag.appendChild(div);
  });

  Object.values(nodeRects).forEach(p => {
    const n = p.node;
    const card = document.createElement("div");
    card.className = "node-card"
      + (scene.compact ? " compact" : "")
      + (p.shape === "pill" ? " shape-pill" : "")
      + (p.shape === "hub" ? " shape-hub" : "");
    card.style.width = p.w + "px";
    if (scene.compact) card.style.height = p.h + "px"; else card.style.minHeight = p.h + "px";
    card.style.borderColor = p.isHub ? n.accent : n.border;
    if (p.shape === "pill" && scene.compact) card.style.background = n.bg;
    setPos(card, p.x, p.y);
    const meta = scene.compact
      ? `${n.lines} 行` : (n.files ? `${n.files} 文件 · ${n.lines} 行` : "");
    const itemsHtml = (n.items || []).map(it =>
      `<div class="node-item"><span class="item-path">${it.path}</span>
       <span class="item-desc">${it.desc}</span></div>`).join("");
    const port = (cls, c) => c
      ? `<div class="port ${cls}" style="border-color:${n.accent}">${c}</div>` : "";
    const bar = p.isHub ? `<div class="hub-bar" style="background:${n.accent}"></div>` : "";
    card.innerHTML = `${bar}${port("in", n.inCount)}${port("out", n.outCount)}
      <div class="node-head">
        <span class="node-name">${n.name}</span><span class="node-meta">${meta}</span>
      </div>
      <div class="node-summary">${n.summary || ""}</div>
      ${itemsHtml ? `<div class="node-items">${itemsHtml}</div>` : ""}`;

    card.addEventListener("mouseenter", () => {
      if (!lockedNode && !nodeDrag && !groupDrag) { hoveredNode = n.id; refreshFocus(); }
    });
    card.addEventListener("mouseleave", () => {
      if (!lockedNode && !nodeDrag && !groupDrag) { hoveredNode = null; refreshFocus(); }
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
      lockedNode = lockedNode === n.id ? null : n.id; hoveredNode = null; refreshFocus();
    });
    if (!scene.compact) {
      card.addEventListener("dblclick", e => { e.stopPropagation(); loadView("mod:" + n.name); });
    }
    frag.appendChild(card); cardEls[n.id] = card;
  });
  groupsEl.appendChild(frag);
  enforceNoOverlap(scene.compact);
  document.getElementById("stats").textContent =
    `${Object.keys(nodeRects).length} 节点 · ${currentEdges.length} 条依赖`;
  refreshFocus(); fitView();
}

function activeFocus() { return (nodeDrag && nodeDrag.id) || lockedNode || hoveredNode; }
function refreshFocus() {
  const focus = activeFocus();
  const query = document.getElementById("search").value.trim().toLowerCase();
  const related = new Set();
  if (focus) {
    related.add(focus);
    (adjOut[focus] || []).forEach(id => related.add(id));
    (adjIn[focus] || []).forEach(id => related.add(id));
  }
  visibleEdges = currentEdges.filter(e => {
    if (!simpleEdges || (focus && (e.source === focus || e.target === focus))) return true;
    return currentCompact ? !e.crossMod : !BASE_TARGETS.has(e.target);
  });
  Object.entries(cardEls).forEach(([id, el]) => {
    const label = (nodeRects[id]?.node.name || id).toLowerCase();
    const ok = (!query || label.includes(query)) && (!focus || related.has(id));
    el.classList.toggle("focused", id === focus);
    el.classList.toggle("dimmed", !ok);
  });
  scheduleDraw();
}
function scheduleDraw() {
  if (!rafId) rafId = requestAnimationFrame(() => { rafId = 0; drawCanvasEdges(); });
}
function drawArrow(x, y, ang, size, color) {
  ctx.beginPath(); ctx.moveTo(x, y);
  ctx.lineTo(x - size * Math.cos(ang - 0.42), y - size * Math.sin(ang - 0.42));
  ctx.lineTo(x - size * 0.65 * Math.cos(ang), y - size * 0.65 * Math.sin(ang));
  ctx.lineTo(x - size * Math.cos(ang + 0.42), y - size * Math.sin(ang + 0.42));
  ctx.closePath(); ctx.fillStyle = color; ctx.fill();
}

function drawCanvasEdges() {
  const cw = canvasEl.width, ch = canvasEl.height;
  ctx.setTransform(1, 0, 0, 1, 0, 0);
  ctx.clearRect(0, 0, cw, ch);
  ctx.setTransform(scale * dpr, 0, 0, scale * dpr, tx * dpr, ty * dpr);

  const focus = activeFocus();
  const minX = -tx / scale - 220, maxX = (window.innerWidth - tx) / scale + 220;
  const minY = -ty / scale - 220, maxY = (window.innerHeight - ty) / scale + 220;

  const outMap = {}, inMap = {};
  visibleEdges.forEach((e, i) => {
    (outMap[e.source] = outMap[e.source] || []).push(i);
    (inMap[e.target] = inMap[e.target] || []).push(i);
  });
  const byY = (k, a, b) => (nodeRects[visibleEdges[a][k]]?.y || 0)
    - (nodeRects[visibleEdges[b][k]]?.y || 0);
  Object.values(outMap).forEach(list => list.sort((a, b) => byY("target", a, b)));
  Object.values(inMap).forEach(list => list.sort((a, b) => byY("source", a, b)));
  function spreadY(rect, list, idx) {
    const pos = list.indexOf(idx), total = list.length;
    if (total <= 1) return rect.y + rect.h * 0.5;
    const pad = Math.min(18, rect.h * 0.22);
    return rect.y + pad + (Math.max(8, rect.h - pad * 2) * pos) / (total - 1);
  }

  const pills = [];
  visibleEdges.forEach((edge, idx) => {
    const s = nodeRects[edge.source], t = nodeRects[edge.target];
    if (!s || !t) return;
    const isHit = Boolean(focus && (edge.source === focus || edge.target === focus));
    const exMin = Math.min(s.x, t.x), exMax = Math.max(s.x + s.w, t.x + t.w);
    const eyMin = Math.min(s.y, t.y), eyMax = Math.max(s.y + s.h, t.y + t.h);
    if (!isHit && (exMax < minX || exMin > maxX || eyMax < minY || eyMin > maxY)) return;

    const scx = s.x + s.w * 0.5, scy = s.y + s.h * 0.5;
    const tcx = t.x + t.w * 0.5, tcy = t.y + t.h * 0.5;
    const cdx = tcx - scx, cdy = tcy - scy;
    const vertical = Math.abs(cdy) > Math.abs(cdx) * 1.35;
    let x0, y0, x1, y1, x2, y2, x3, y3;

    if (vertical) {
      const down = cdy >= 0;
      x0 = scx; y0 = down ? s.y + s.h + 2 : s.y - 2;
      x3 = tcx; y3 = down ? t.y - 4 : t.y + t.h + 4;
      const dy = Math.max(26, Math.abs(y3 - y0) * 0.44) * (down ? 1 : -1);
      x1 = x0; y1 = y0 + dy; x2 = x3; y2 = y3 - dy;
    } else if (cdx >= 0) {
      x0 = s.x + s.w + 8; x3 = t.x - 9;
      y0 = spreadY(s, outMap[edge.source], idx); y3 = spreadY(t, inMap[edge.target], idx);
      const dx = Math.max(36, Math.abs(x3 - x0) * 0.45);
      x1 = x0 + dx; y1 = y0; x2 = x3 - dx; y2 = y3;
    } else {
      x0 = s.x - 8; x3 = t.x + t.w + 9;
      y0 = spreadY(s, outMap[edge.source], idx); y3 = spreadY(t, inMap[edge.target], idx);
      const dx = Math.max(36, Math.abs(x0 - x3) * 0.45);
      x1 = x0 - dx; y1 = y0; x2 = x3 + dx; y2 = y3;
    }
    ctx.save();
    ctx.globalAlpha = focus ? (isHit ? 0.96 : 0.06) : (currentCompact ? 0.32 : 0.56);
    ctx.strokeStyle = edge.color; ctx.lineWidth = isHit ? 2.3 : 1.5; ctx.lineCap = "round";
    if (edge.dashed) ctx.setLineDash([5, 5]);
    ctx.beginPath(); ctx.moveTo(x0, y0); ctx.bezierCurveTo(x1, y1, x2, y2, x3, y3);
    ctx.stroke(); ctx.setLineDash([]);
    drawArrow(x3, y3, Math.atan2(y3 - y2, x3 - x2), isHit ? 9 : 7.5, edge.color);
    ctx.beginPath(); ctx.arc(x0, y0, isHit ? 2.8 : 2.1, 0, Math.PI * 2);
    ctx.fillStyle = edge.color; ctx.fill(); ctx.restore();
    if (edge.label && (isHit || (vertical && !currentCompact && !focus))) {
      const mx = 0.125 * x0 + 0.375 * x1 + 0.375 * x2 + 0.125 * x3;
      const my = 0.125 * y0 + 0.375 * y1 + 0.375 * y2 + 0.125 * y3;
      pills.push({ text: edge.label, x: mx, y: my, bg: edge.pillBg, border: edge.color });
    }
  });
  if (pills.length) {
    ctx.font = '600 10.5px -apple-system, "PingFang SC", sans-serif';
    ctx.textAlign = "center"; ctx.textBaseline = "middle";
    pills.forEach(p => {
      const tw = Math.min(220, ctx.measureText(p.text).width + 16), th = 20;
      ctx.beginPath(); ctx.roundRect(p.x - tw / 2, p.y - th / 2, tw, th, 10);
      ctx.fillStyle = p.bg; ctx.fill();
      ctx.strokeStyle = p.border; ctx.lineWidth = 1; ctx.stroke();
      ctx.fillStyle = "#0f172a"; ctx.fillText(p.text, p.x, p.y + 0.5, tw - 10);
    });
  }
}

viewSelect.addEventListener("change", () => loadView(viewSelect.value));
backBtn.addEventListener("click", () => loadView("overview"));
vp.addEventListener("click", () => { if (lockedNode) { lockedNode = null; refreshFocus(); } });
document.getElementById("search").addEventListener("input", refreshFocus);
document.getElementById("toggleEdgeMode").addEventListener("click", e => {
  simpleEdges = !simpleEdges; e.target.classList.toggle("active", simpleEdges);
  e.target.textContent = simpleEdges ? "精简连线" : "全部连线"; refreshFocus();
});
document.getElementById("resetBtn").addEventListener("click", () => {
  groupRects.forEach(gr => { gr.x = gr.origX; gr.y = gr.origY; setPos(gr.el, gr.x, gr.y); });
  Object.entries(nodeRects).forEach(([id, r]) => {
    r.x = r.origX; r.y = r.origY; setPos(cardEls[id], r.x, r.y);
  });
  fitView();
});
function updateTransform() {
  stage.style.transform = `translate3d(${tx}px, ${ty}px, 0) scale(${scale})`; scheduleDraw();
}
function fitView() {
  const vw = window.innerWidth, vh = window.innerHeight - 64;
  scale = Math.min(vw / stageW, vh / stageH, 1) * 0.94;
  tx = (vw - stageW * scale) / 2; ty = 58 + (vh - stageH * scale) / 2; updateTransform();
}
vp.addEventListener("mousedown", e => {
  if (e.button !== 1) return;
  e.preventDefault(); dragging = true; sx = e.clientX - tx; sy = e.clientY - ty;
  vp.classList.add("dragging");
});
vp.addEventListener("auxclick", e => { if (e.button === 1) e.preventDefault(); });
window.addEventListener("mousemove", e => {
  if (nodeDrag) {
    const dx = e.clientX - nodeDrag.startClientX, dy = e.clientY - nodeDrag.startClientY;
    if (!nodeDrag.moved && Math.hypot(dx, dy) > 3) {
      nodeDrag.moved = true; nodeDrag.el.classList.add("dragging-card"); refreshFocus();
    }
    if (nodeDrag.moved) {
      const r = nodeRects[nodeDrag.id];
      r.x = nodeDrag.startX + dx / scale; r.y = nodeDrag.startY + dy / scale;
      setPos(nodeDrag.el, r.x, r.y); scheduleDraw();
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
      setPos(groupDrag.el, groupDrag.gr.x, groupDrag.gr.y);
      groupDrag.nodeStarts.forEach(item => {
        const r = nodeRects[item.id]; r.x = item.x + ddx; r.y = item.y + ddy;
        setPos(cardEls[item.id], r.x, r.y);
      });
      scheduleDraw();
    }
    return;
  }
  if (!dragging) return;
  tx = e.clientX - sx; ty = e.clientY - sy; updateTransform();
});
window.addEventListener("mouseup", () => {
  if (nodeDrag) {
    if (nodeDrag.moved) { nodeDrag.el.classList.remove("dragging-card"); suppressClick = true; }
    nodeDrag = null; refreshFocus();
  }
  if (groupDrag) {
    if (groupDrag.moved) groupDrag.el.classList.remove("dragging-group");
    groupDrag = null; scheduleDraw();
  }
  dragging = false; vp.classList.remove("dragging");
});
vp.addEventListener("wheel", e => {
  e.preventDefault();
  const next = Math.min(Math.max(scale * (e.deltaY < 0 ? 1.1 : 0.9), 0.1), 2.5);
  tx = e.clientX - (e.clientX - tx) * (next / scale);
  ty = e.clientY - (e.clientY - ty) * (next / scale); scale = next; updateTransform();
}, { passive: false });
document.getElementById("fitBtn").addEventListener("click", fitView);
document.getElementById("zoomIn").addEventListener("click", () => {
  scale = Math.min(scale * 1.18, 2.5); updateTransform();
});
document.getElementById("zoomOut").addEventListener("click", () => {
  scale = Math.max(scale * 0.85, 0.1); updateTransform();
});
resizeCanvas(); loadView("overview");
</script></body></html>
"""


def render_html(payload: dict) -> str:
    return HTML_TEMPLATE.replace("__TITLE__", payload["title"]).replace(
        "__DATA__", json.dumps(payload, ensure_ascii=False)
    )


def main() -> int:
    parser = argparse.ArgumentParser(description="Render Markdown architecture canvas.")
    parser.add_argument("--input", type=Path, default=DEFAULT_MD)
    parser.add_argument("--output", type=Path, default=DEFAULT_OUT)
    parser.add_argument("--open", action="store_true", help="Open HTML in browser.")
    args = parser.parse_args()
    payload = build_payload(parse_markdown(args.input))
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(render_html(payload), encoding="utf-8")
    fg = payload["fileGraph"]
    print(f"已生成架构画布：{args.output}（{len(fg['files'])} 文件 · {len(fg['edges'])} 条文件依赖）")
    if args.open:
        subprocess.run(["open", str(args.output)], check=False)
    return 0


if __name__ == "__main__":
    sys.exit(main())
