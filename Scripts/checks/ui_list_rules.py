"""Check shared UI source rules."""

from __future__ import annotations
from pathlib import Path
import re
import sys
from ui_source_facts import (
    ROOT,
    call_name,
    child_view_entries,
    mask_comments,
    mask_literals_and_comments,
    rendered_scope_facts,
    source_text,
    swift_files,
)


def is_interactive_list_row(row: dict, facts: dict) -> bool:
    if row["name"] == "LabeledContent":
        return False
    if any(
        item["scope"] == row["scope"] and item["start"] <= row["start"] < item["end"]
        for item in facts.get("nonRenderedRanges", [])
    ):
        return False
    if set(row.get("containers", [])) & {"List", "Form", "Section"}:
        return True
    # 按列表引用追踪返回 View 的属性和函数，核对实际渲染的交互行。
    helpers = []
    for binding in facts.get("bindings", []):
        match = re.match(
            r"(\w+)\s*:\s*some\s+View\s*\{", mask_literals_and_comments(binding["value"])
        )
        if match and binding["scope"] == row["scope"]:
            helpers.append(
                {
                    "name": match[1],
                    "start": binding["start"],
                    "end": binding["start"] + len(binding["value"].encode()),
                }
            )
    helpers += [
        item
        for item in facts.get("functionRanges", [])
        if item["scope"] == row["scope"] and item.get("returnsView")
    ]
    ranges = [
        (item["start"], item["start"] + len(item["invocation"].encode()))
        for item in facts.get("listControls", [])
        if item["scope"] == row["scope"]
    ]
    reachable = set()
    while ranges:
        start, end = ranges.pop()
        symbols = {
            item["value"]
            for item in facts.get("scopedIdentifiers", [])
            if item["scope"] == row["scope"]
            and start <= item["start"] < end
            and not any(
                excluded["scope"] == row["scope"]
                and excluded["start"] <= item["start"] < excluded["end"]
                for excluded in facts.get("nonRenderedRanges", [])
            )
        }
        for helper in helpers:
            if helper["name"] in symbols and helper["name"] not in reachable:
                reachable.add(helper["name"])
                ranges.append((helper["start"], helper["end"]))
    return any(
        helper["name"] in reachable and helper["start"] <= row["start"] < helper["end"]
        for helper in helpers
    )


def interactive_list_row_findings(path: Path, facts: dict, syntax: dict[str, dict]) -> list[str]:
    """逐行核对样式；标题组件的显式前景色同样接受检查。"""
    findings = []
    neutral = re.compile(
        (
            "\\.foreground(?:Style|Color)\\s*\\(\\s*(?:AppDesignSystem\\.(?:Foreground\\.(?:second"
            "ary|tertiary)|Course\\.accent|Schedule\\.tabAccent|Palette\\.(?:Accent|Highlight)\\.["
            "\\w]+)|\\.(?:tint|secondary|tertiary|black|white|gray))\\s*\\)"
        )
    )

    def title_override(
        owner: dict, start: int, end: int, scope: list[str], visited: set[str]
    ) -> bool:
        texts = [
            item
            for item in owner.get("invocations", [])
            if start <= item["start"] < end
            and item["scope"] == scope
            and re.match(r"Text\s*\(", item["value"])
        ]
        labeled = [
            item
            for item in owner.get("accessibilityControls", [])
            if item["name"] == "LabeledContent"
            and start <= item["start"] < end
            and item["scope"] == scope
        ]
        first_text = min((item["start"] for item in texts), default=sys.maxsize)
        if labeled and min(item["start"] for item in labeled) < first_text:
            content = min(labeled, key=lambda item: item["start"])
            suffix = content["expression"][len(content["invocation"]) :]
            if neutral.search(mask_literals_and_comments(suffix)):
                return True
            return content["labelStart"] >= 0 and title_override(
                owner, content["labelStart"], content["labelEnd"], scope, visited
            )
        if texts:
            first_start = min(item["start"] for item in texts)
            expression = max(
                (item["value"] for item in texts if item["start"] == first_start), key=len
            )
            return bool(neutral.search(mask_literals_and_comments(expression)))
        for call in owner.get("calls", []):
            if not start <= call["start"] < end or call["scope"] != scope:
                continue
            for child_path, child, child_scope in child_view_entries(syntax, call["value"], scope):
                key = f"{child_path}:{'.'.join(child_scope)}"
                if key in visited:
                    continue
                rendered = rendered_scope_facts(child, child_scope, syntax)
                if title_override(rendered, 0, sys.maxsize, child_scope, visited | {key}):
                    return True
        return False

    def value_override(row: dict) -> bool:
        start, end = row["labelStart"], row["labelEnd"]
        if start < 0:
            return False
        labeled = [
            item
            for item in facts.get("accessibilityControls", [])
            if item["name"] == "LabeledContent" and start <= item["start"] < end
        ]
        trailing = re.compile(
            (
                "\\.foreground(?:Style|Color)\\s*\\(\\s*(?:AppDesignSystem\\.Foreground\\.[\\w]+|"
                "\\.(?:primary|secondary|tertiary))\\s*\\)"
            )
        )
        for item in labeled:
            content_end = (
                item["labelStart"]
                if item["labelStart"] >= 0
                else item["start"] + len(item["invocation"].encode())
            )
            expressions = [
                node["value"]
                for node in facts.get("invocations", [])
                if re.match(r"Text\s*\(", node.get("value", ""))
                and item["start"] <= node["start"] < content_end
            ]
            if any(trailing.search(mask_literals_and_comments(value)) for value in expressions):
                return True
        spacers = [
            node["start"]
            for node in facts.get("invocations", [])
            if node.get("calledExpression") == "Spacer" and start <= node["start"] < end
        ]
        if not labeled and spacers:
            texts = [
                node["value"]
                for node in facts.get("invocations", [])
                if re.match(r"Text\s*\(", node.get("value", ""))
                and min(spacers) < node["start"] < end
            ]
            if any(trailing.search(mask_literals_and_comments(value)) for value in texts):
                return True
        return False

    for row in facts.get("accessibilityControls", []):
        if row["name"] in {
            "TextField",
            "SecureField",
            "TextEditor",
            "Slider",
            "Stepper",
            "ScrollView",
            "List",
            "TabView",
            "onTapGesture",
            "onLongPressGesture",
            "gesture",
            "simultaneousGesture",
            "highPriorityGesture",
            "refreshable",
            "onSubmit",
            "onDelete",
            "onMove",
            "searchable",
            "contextMenu",
            "swipeActions",
        }:
            continue
        if not is_interactive_list_row(row, facts):
            continue
        suffix = mask_literals_and_comments(row["expression"][len(row["invocation"]) :])
        line = source_text(path).encode()[: row["start"]].count(b"\n") + 1 if path.is_file() else 1
        location = f"{path.relative_to(ROOT) if path.is_relative_to(ROOT) else path}:{line}"
        has_list_style = re.search(r"\.appInteractiveListRow\s*\(", suffix)
        if re.search(r"\.buttonStyle\s*\(\s*\.borderedProminent\s*\)", suffix):
            if has_list_style:
                findings.append(f"{location}: 填充按钮应沿用系统文字样式")
            continue
        if not has_list_style:
            findings.append(f"{location}: {row['name']} 交互列表行必须接入 appInteractiveListRow")
        if re.search(
            r"\brole\s*:\s*\.destructive\b", mask_comments(row["invocation"]).split("label:", 1)[0]
        ) and not re.search(r"appInteractiveListRow\s*\(\s*isDestructive:\s*true", suffix):
            findings.append(f"{location}: 删除列表行必须使用警示色")
        if neutral.search(suffix) or (
            row["labelStart"] >= 0
            and title_override(facts, row["labelStart"], row["labelEnd"], row["scope"], set())
        ):
            findings.append(f"{location}: 交互列表行左侧标题沿系统主文字色")
        if value_override(row):
            findings.append(f"{location}: 交互列表行右侧值使用页面主题色")
    return findings


def list_themes_findings(syntax: dict[str, dict]) -> list[str]:
    findings = []
    for path, facts in syntax.items():
        for call in facts.get("invocations", []):
            name = call_name(call["calledExpression"])
            labels = call.get("argumentLabels", []) + call.get("trailingClosureLabels", [])
            if name == "Section" and "footer" in labels:
                line = facts["source"].encode()[: call["start"]].count(b"\n") + 1
                findings.append(
                    f"{path}:{line}: 列表分组内容使用正文行，Section footer 说明需要清理"
                )
            if call.get("scope", []) == ["AppListSectionHeader"] and name in {
                "font",
                "foregroundStyle",
                "foregroundColor",
            }:
                findings.append(f"{path}: 列表分组标题继承系统样式")
            if not (
                name == ("Image")
                and any(
                    (
                        value in str(call.get(("arguments"), []))
                        for value in (("chevron.right"), ("chevron.forward"), ("arrow.right"))
                    )
                )
            ):
                continue
            expression = mask_literals_and_comments(
                max(
                    (
                        node.get("value", "")
                        for node in facts.get("invocations", [])
                        if node["start"] == call["start"]
                    ),
                    key=len,
                    default="",
                )
            )
            if re.search(
                (
                    "\\.foreground(?:Style|Color)\\(\\s*(?:\\.tint|AppDesignSystem\\.(?:Course"
                    "\\.accent|Schedule\\.tabAccent))"
                ),
                expression,
            ):
                findings.append(f"{path}: 列表披露箭头沿系统符号颜色")
    return findings


def button_contrast_findings(syntax: dict[str, dict]) -> list[str]:
    findings = []
    for path, facts in syntax.items():
        source = facts.get("source", "")
        for row in facts.get("accessibilityControls", []):
            if row["name"] != "Button":
                continue
            suffix = mask_literals_and_comments(row["expression"][len(row["invocation"]) :])
            invocation = mask_comments(row["invocation"]).split("label:", 1)[0]
            is_destructive = bool(re.search(r"\brole\s*:\s*\.destructive\b", invocation))
            line = source.encode()[: row["start"]].count(b"\n") + 1
            if (
                re.search(r"\.buttonStyle\s*\(\s*\.bordered\s*\)", suffix)
                and not is_destructive
                and not re.search(
                    r"\.tint\s*\(\s*AppDesignSystem\.Foreground\.primaryColor\s*\)", suffix
                )
            ):
                findings.append(
                    f"{path}:{line}: 次级边框按钮需指定 AppDesignSystem.Foreground.primaryColor 保持黑白文字"
                )
            if re.search(r"\.buttonStyle\s*\(\s*\.borderedProminent\s*\)", suffix) and (
                is_destructive or "Status.danger" in mask_literals_and_comments(row["expression"])
            ):
                findings.append(f"{path}:{line}: 警示操作按钮搭配透明或中性底色")
    return findings


def check_interactive_list_colors(errors: list[str], syntax: dict[str, dict]) -> None:
    errors.extend(list_themes_findings(syntax))
    errors.extend(button_contrast_findings(syntax))
    errors.extend(list_row_size_findings(syntax))
    errors.extend(page_surface_continuity_findings(syntax))
    for path in swift_files():
        errors.extend(interactive_list_row_findings(path, syntax[str(path)], syntax))


def page_surface_continuity_findings(syntax: dict[str, dict]) -> list[str]:
    findings: list[str] = []
    allowed_system_bg = {
        "AppDesignSystem.swift",
        "AppSurfaceComponents.swift",
        "ScheduleCalendarViews.swift",
        "ScheduleLinearCalendarViews.swift",
    }
    system_bg = re.compile(r"(?:\bPalette\.Background\.system\b|\.\s*systemBackground\b)")
    for path, facts in syntax.items():
        source = facts.get("source", "")
        masked = mask_literals_and_comments(source)
        if Path(path).name not in allowed_system_bg:
            for match in system_bg.finditer(masked):
                line = source.encode()[: len(masked[: match.start()].encode())].count(b"\n") + 1
                findings.append(
                    f"{path}:{line}: 页面与卡片底色统一使用 grouped / secondaryGrouped 层级，避免出现冷暖底色断层"
                )
        calls = facts.get("invocations", [])
        geometries = [
            call for call in calls if call_name(call["calledExpression"]) == "GeometryReader"
        ]
        for call in calls:
            name = call_name(call["calledExpression"])
            scope = call.get("scope", [])
            line = source.encode()[: call["start"]].count(b"\n") + 1
            if name == "NavigationStack" and any(
                geo["scope"] == scope
                and geo["start"] < call["start"] < geo["start"] + len(geo["value"].encode())
                for geo in geometries
            ):
                findings.append(
                    f"{path}:{line}: NavigationStack 禁止嵌入 GeometryReader，避免导航栏在安全区交界处产生白条"
                )
            compact = re.sub(r"\s+", "", mask_literals_and_comments(call["value"]))
            if "AppPageColumnClip" in scope and name == "CGRect":
                if "y:rect.minY-topInset" not in compact:
                    findings.append(
                        f"{path}:{line}: AppPageColumnClip 需向上延伸 topInset，避免裁切状态栏背景"
                    )
            if "AppFeedCardStyleModifier" in scope and name == "AppSelectableRowBackground":
                if "color:.clear" not in compact:
                    findings.append(
                        f"{path}:{line}: 信息流行样式需使用透明底色承接页面 grouped 背景，保持顶栏与详情页色彩一致"
                    )
        findings.extend(feed_card_typography_findings(path, source, calls))
    return findings


def feed_card_typography_findings(path: str, source: str, calls: list[dict]) -> list[str]:
    card_types = {
        call["scope"][0]
        for call in calls
        if call.get("scope") and call_name(call["calledExpression"]) == "appFeedCardStyle"
    }
    if not card_types:
        return []
    findings: list[str] = []
    for call in calls:
        scope = call.get("scope", [])
        if not scope or scope[0] not in card_types or call_name(call["calledExpression"]) != "font":
            continue
        args = " ".join(call.get("arguments", []))
        chain = [item for item in calls if item["start"] == call["start"]]
        styles = [
            " ".join(item.get("arguments", []))
            for item in chain
            if call_name(item["calledExpression"]) == "foregroundStyle"
        ]
        line = source.encode()[: call["start"]].count(b"\n") + 1
        if "Typography.title" in args and not any("Palette.Accent.primary" in s for s in styles):
            findings.append(f"{path}:{line}: 信息流预览卡片标题统一使用 Palette.Accent.primary")
        if "Typography.body" in args and any("Foreground.secondary" in s for s in styles):
            findings.append(f"{path}:{line}: 信息流预览卡片正文预览统一使用主文字色")
    return findings


def list_row_size_findings(syntax: dict[str, dict]) -> list[str]:
    findings = []
    for path, facts in syntax.items():
        calls = facts.get("invocations", [])
        for call in calls:
            reason = list_row_size_issue(call, facts) or list_row_horizontal_inset_issue(path, call)
            if reason:
                line = facts["source"].encode()[: call["start"]].count(b"\n") + 1
                findings.append(f"{path}:{line}: {reason}")
        for row in facts.get("accessibilityControls", []):
            reason = list_picker_row_issue(row, facts)
            if reason:
                line = facts["source"].encode()[: row["start"]].count(b"\n") + 1
                findings.append(f"{path}:{line}: {reason}")
    return findings


def list_row_horizontal_inset_issue(path: Path, call: dict) -> str | None:
    if call_name(call["calledExpression"]) != "listRowInsets":
        return None
    if Path(path).name == "AppSurfaceComponents.swift":
        return None
    args = [mask_comments(arg).strip() for arg in call.get("arguments", [])]
    if not args:
        return None
    if len(args) == 2 and re.search(r"\.(horizontal|leading|trailing|all)\b", args[0]):
        return "列表行保持系统水平内容边距，禁止自定义水平 listRowInsets"
    if len(args) == 1 and args[0].startswith("EdgeInsets("):
        for side in ("leading", "trailing"):
            match = re.search(rf"\b{side}\s*:\s*([^,)]+)", args[0])
            if match and match[1].strip() not in {"0", "0.0", "AppDesignSystem.Spacing.none"}:
                return "列表行保持系统水平内容边距，禁止在 listRowInsets 中自定义非零水平边距"
    return None


def list_picker_row_issue(row: dict, facts: dict) -> str | None:
    if row["name"] != "Picker" or not is_interactive_list_row(row, facts):
        return None
    suffix = mask_literals_and_comments(row["expression"][len(row["invocation"]) :])
    if re.search(r"\.pickerStyle\(\s*\.(inline|wheel|segmented|navigationLink)\s*\)", suffix):
        return None
    if not re.search(r"\.appListRowInsets\s*\(\s*\)", suffix):
        return "列表菜单选择器使用 appListRowInsets，避免控件高度叠加默认上下留白"
    return None


def list_row_size_issue(call: dict, facts: dict) -> str | None:
    name = call_name(call["calledExpression"])
    arguments = call.get("arguments", [])
    if name == "environment" and arguments and "defaultMinListRowHeight" in arguments[0]:
        return "分组列表行高继承系统默认值，组件专用高度只用于对应组件"
    labels = call.get("argumentLabels", [])
    vertical = name == "padding" and (
        not arguments
        or re.search(r"\.(vertical|all|top|bottom)\b", arguments[0])
        or len(arguments) == 1
        and not arguments[0].strip().startswith(".")
    )
    height = name == "frame" and set(labels) & {"height", "minHeight"}
    if not (vertical or height):
        return None
    calls = facts.get("invocations", [])
    parents = [
        parent
        for parent in calls
        if parent["start"] < call["start"]
        and call["start"] < parent["start"] + len(parent["value"].encode())
    ]
    row = {
        **call,
        "name": name,
        "containers": [call_name(item["calledExpression"]) for item in parents],
    }
    if not is_interactive_list_row(row, facts):
        return None
    parent = min(parents, key=lambda item: len(item["value"]), default=None)
    containers = {"List", "Form", "Section", "ForEach"}
    if parent and call_name(parent["calledExpression"]) not in containers:
        return None
    chain = [item for item in calls if item["start"] == call["start"]]
    names = {call_name(item["calledExpression"]) for item in chain}
    if names & {"AppEmptyState", "AppInlineLoadingState"}:
        return None
    if height and "TextEditor" in names:
        return None
    if (
        height
        and "TextField" in names
        and any(
            "axis" in item.get("argumentLabels", []) and ".vertical" in item.get("arguments", [])
            for item in chain
        )
    ):
        return None
    if vertical and names & {"listRowInsets", "appListRowInsets"}:
        return None
    return "普通列表行使用系统内容间距；自定义行间距统一替换 listRowInsets"
