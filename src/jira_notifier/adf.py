from __future__ import annotations

from typing import Any


def adf_to_markdown(value: object) -> str:
    """Convert the common Jira ADF nodes to compact Markdown."""
    if value is None:
        return ""
    if isinstance(value, str):
        return value
    if not isinstance(value, dict):
        return str(value)
    return _render_node(value).strip()


def _render_node(node: dict[str, Any], depth: int = 0) -> str:
    node_type = node.get("type")
    content = node.get("content")
    children = content if isinstance(content, list) else []

    if node_type == "text":
        text = str(node.get("text", ""))
        marks = node.get("marks") if isinstance(node.get("marks"), list) else []
        for mark in marks:
            if not isinstance(mark, dict):
                continue
            mark_type = mark.get("type")
            if mark_type == "strong":
                text = f"**{text}**"
            elif mark_type == "em":
                text = f"*{text}*"
            elif mark_type == "code":
                text = f"`{text}`"
            elif mark_type == "link":
                href = (mark.get("attrs") or {}).get("href")
                if href:
                    text = f"[{text}]({href})"
        return text
    if node_type == "hardBreak":
        return "  \n"
    if node_type == "rule":
        return "\n---\n"

    rendered = "".join(
        _render_node(child, depth + 1) for child in children if isinstance(child, dict)
    )
    if node_type == "doc":
        return rendered
    if node_type == "paragraph":
        return f"{rendered}\n\n"
    if node_type == "heading":
        level = min(max(int((node.get("attrs") or {}).get("level", 2)), 1), 6)
        return f"{'#' * level} {rendered}\n\n"
    if node_type == "codeBlock":
        language = (node.get("attrs") or {}).get("language", "")
        return f"```{language}\n{rendered}\n```\n\n"
    if node_type in {"bulletList", "orderedList"}:
        lines: list[str] = []
        for index, child in enumerate(children, start=1):
            if not isinstance(child, dict):
                continue
            item = _render_node(child, depth + 1).strip().replace("\n", "\n  ")
            prefix = "-" if node_type == "bulletList" else f"{index}."
            lines.append(f"{prefix} {item}")
        return "\n".join(lines) + "\n\n"
    if node_type == "listItem":
        return rendered.strip()
    if node_type == "blockquote":
        return "\n".join(f"> {line}" for line in rendered.strip().splitlines()) + "\n\n"
    if node_type == "inlineCard":
        return str((node.get("attrs") or {}).get("url", ""))
    if node_type == "mention":
        return str((node.get("attrs") or {}).get("text", "@user"))
    return rendered
