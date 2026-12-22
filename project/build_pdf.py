#!/usr/bin/env python3
"""Build a single PDF containing all five project stages and schema diagrams."""

from __future__ import annotations

import sys
from pathlib import Path


ROOT = Path(__file__).resolve().parent
OUTPUT = ROOT / "all_stages.pdf"
STAGES = [ROOT / f"stage{number}.md" for number in range(1, 6)]
DIAGRAMS = [
    (ROOT / "diagrams" / "conceptual.svg", "Концептуальная схема (этап 2)"),
    (ROOT / "diagrams" / "relational.svg", "Реляционная схема (этапы 3–5)"),
]


def main() -> int:
    try:
        import markdown
        from weasyprint import HTML
    except ImportError as error:
        print(f"Missing PDF dependency: {error}. Install with: python3 -m pip install -r requirements.txt", file=sys.stderr)
        return 1

    missing = [path for path in [*STAGES, *(path for path, _ in DIAGRAMS)] if not path.is_file()]
    if missing:
        print("Missing project files: " + ", ".join(str(path) for path in missing), file=sys.stderr)
        return 1

    body = [
        '<section class="cover"><p class="eyebrow">Проектирование баз данных · тема 11</p>'
        "<h1>Складской учёт<br>интернет-магазина</h1>"
        "<p>Полный проект: анализ требований, концептуальная и реляционная модели,"
        " физическое проектирование и реализация в PostgreSQL.</p>"
        "<p class=\"meta\">Этапы 1–5 · PostgreSQL · декабрь 2026</p></section>",
        '<section class="diagrams"><h1>Схемы проекта</h1>',
    ]
    for path, caption in DIAGRAMS:
        body.append(
            f'<figure><img class="diagram" src="{path.relative_to(ROOT).as_posix()}" '
            f'alt="{caption}"><figcaption>{caption}</figcaption></figure>'
        )
    body.append("</section>")

    for number, stage in enumerate(STAGES, start=1):
        source = stage.read_text(encoding="utf-8")
        rendered = markdown.markdown(
            source,
            extensions=["tables", "fenced_code", "sane_lists", "nl2br"],
            output_format="html5",
        )
        body.append(f'<article class="stage stage-{number}">{rendered}</article>')

    css = """
    @page { size: A4; margin: 17mm 16mm 18mm;
      @bottom-right { content: "Тема 11 · " counter(page); color: #64727a; font-size: 8pt; }
    }
    @page:first { margin: 0; @bottom-right { content: none; } }
    * { box-sizing: border-box; }
    body { font-family: "DejaVu Sans", sans-serif; color: #25323a; font-size: 9pt; line-height: 1.48; }
    h1 { font-size: 22pt; line-height: 1.2; color: #173d47; margin: 0 0 12pt; }
    h2 { font-size: 15pt; line-height: 1.25; color: #176f68; margin: 20pt 0 8pt; }
    h3 { font-size: 11pt; color: #315b70; margin: 14pt 0 6pt; }
    h4 { font-size: 9.5pt; margin: 11pt 0 4pt; }
    p { margin: 5pt 0 8pt; orphans: 3; widows: 3; }
    li { margin: 2pt 0; }
    table { width: 100%; border-collapse: collapse; margin: 8pt 0 12pt; font-size: 7.4pt; line-height: 1.35; }
    th { background: #e4efed; color: #173d47; font-weight: 700; text-align: left; }
    th, td { border: 0.5pt solid #bcc9c9; padding: 4pt 5pt; vertical-align: top; overflow-wrap: anywhere; }
    tr { break-inside: avoid; }
    code { font-family: "DejaVu Sans Mono", monospace; font-size: 0.88em; color: #8a4828; }
    pre { white-space: pre-wrap; overflow-wrap: anywhere; background: #f0f3f2; border-left: 2.5pt solid #168b82; padding: 8pt; font-size: 7.2pt; line-height: 1.38; break-inside: avoid; }
    pre code { color: #26363c; }
    blockquote { margin: 8pt 0; padding: 2pt 10pt; border-left: 2pt solid #bd7628; color: #53636b; }
    a { color: #176f68; text-decoration: none; }
    hr { border: 0; border-top: 1pt solid #cbd4d2; margin: 14pt 0; }
    .cover { height: 297mm; padding: 52mm 24mm 25mm; color: #fff; background: #163f49; page-break-after: always; }
    .cover h1 { margin-top: 34mm; color: #fff; font-size: 34pt; }
    .cover p { max-width: 125mm; font-size: 13pt; color: #e1efeb; }
    .cover .eyebrow { color: #9ed5c6; font-size: 10pt; }
    .cover .meta { margin-top: 24mm; font-size: 10pt; color: #b7cbc8; }
    .diagrams { page-break-after: always; }
    .diagrams h1 { margin: 0 0 8mm; }
    figure { margin: 0 0 10mm; text-align: center; break-inside: avoid; }
    .diagram { width: 100%; max-height: 112mm; object-fit: contain; }
    figcaption { margin-top: 3mm; color: #52636a; font-size: 8pt; }
    .stage { page-break-before: always; }
    .stage h1:first-child { border-bottom: 2pt solid #168b82; padding-bottom: 6pt; }
    """
    html = (
        "<!doctype html><html lang=\"ru\"><head><meta charset=\"utf-8\">"
        f"<style>{css}</style></head><body>{''.join(body)}</body></html>"
    )
    HTML(string=html, base_url=str(ROOT)).write_pdf(OUTPUT)
    print(f"Built {OUTPUT.name} ({OUTPUT.stat().st_size:,} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())