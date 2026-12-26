"""Build the offline care guide with Python 3.9+ and Mistune 3."""
import html
import re
from pathlib import Path
from urllib.parse import unquote, urlsplit

import mistune

ROOT = Path(__file__).resolve().parents[1]
DOC = ROOT / "需求文档" / "家庭健康工作台"
OUT = DOC / "图文需求.html"
PAGES = [
    ("README.md", "产品总览"), ("01-档案.md", "档案"), ("02-咨询.md", "咨询"),
    ("03-服务.md", "服务"), ("04-视觉与交互.md", "视觉与交互"), ("05-验收和维护.md", "验收和维护"),
]
md = mistune.create_markdown(escape=True, plugins=["table"])
anchors = {name: f"#p{i}" for i, (name, _) in enumerate(PAGES)}
images = set()


def link(match):
    attr, value = match.groups()
    parsed = urlsplit(html.unescape(value))
    if parsed.scheme or parsed.netloc:
        if attr == "src":
            raise ValueError("External image " + value)
        return match.group()
    path = unquote(parsed.path)
    if path in anchors:
        return f'href="{anchors[path]}"'
    if path == OUT.name:
        return 'href="#p0"'
    target = (DOC / path).resolve()
    if not target.is_file() or ROOT not in target.parents:
        raise ValueError("Missing or invalid link " + path)
    if attr == "src":
        images.add(target)
        return f'loading="lazy" decoding="async" src="{value}"'
    return match.group()


def card_table(match):
    table = match.group()
    if "<img " not in table:
        return '<div class="scroll">' + table + '</div>'
    return table.replace("<table>", '<table class="gallery">')


def chapter(i, file):
    body = md((DOC / file).read_text(encoding="utf-8"))
    body = re.sub(r'(href|src)="([^"]+)"', link, body)
    body = re.sub(r'<p><a href="#p0">.*?</p>', '', body, count=1)
    body = re.sub(r'<table>.*?</table>', card_table, body, flags=re.S)
    return f'<article id="p{i}">{body}</article>'


def main():
    chapters = [chapter(i, f) for i, (f, _) in enumerate(PAGES)]
    menu = ''.join(f'<a href="#p{i}"><b>{i:02}</b>{name}</a>' for i, (_, name) in enumerate(PAGES))
    template = Path(__file__).with_name("care_reader.template.html").read_text(encoding="utf-8")
    result = template.replace("%%MENU%%", menu).replace("%%CHAPTERS%%", "\n".join(chapters))
    result = result.replace("%%COUNT%%", str(len(images)))
    OUT.write_text(result, encoding="utf-8")
    print(f"{len(chapters)} chapters, {len(images)} unique inline screenshots")


if __name__ == "__main__":
    main()
