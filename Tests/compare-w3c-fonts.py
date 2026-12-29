"""Build an offline W3C font comparison from two --pixels runs (NumPy, Pillow)."""

import argparse
import base64
import csv
import html
import io
import json
import shutil
from pathlib import Path

import numpy as np
from PIL import Image


def rows(folder):
    records = json.loads((folder / "results.json").read_text())
    indexed = {item["name"]: item for item in records}
    if (
        not indexed
        or len(indexed) != len(records)
        or any(
            Path(name).name != name or not name.endswith((".svg", ".svgz"))
            for name in indexed
        )
    ):
        raise ValueError(f"Invalid or duplicate case names in {folder}")
    return indexed


def matched(records):
    return sum(row["status"] == "match" for row in records.values())


def read(folder, n):
    return [
        np.fromfile(folder / (n + "." + s + ".rgba"), np.uint8)
        .reshape(
            *Image.open(folder.parent / "fixtures/png" / (Path(n).stem + ".png")).size[
                ::-1
            ],
            4,
        )
        .astype(int)
        for s in ["reference", "metal"]
    ]


def white(x):
    return x[:, :, :3] + 255 - x[:, :, 3:]


def diff(x, y):
    z = abs(x - y)
    return np.stack([z[:, :, :3].max(2), z[:, :, 3], z[:, :, 3]], 2)


def img(x):
    return Image.fromarray(x.clip(0, 255).astype(np.uint8))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("pinned", type=Path)
    parser.add_argument("requested", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    pinned, d, out = args.pinned, args.requested, args.output
    a, b = rows(pinned), rows(d)
    if a.keys() != b.keys() or any(
        row["status"] not in ("difference", "match")
        for group in (a, b)
        for row in group.values()
    ):
        parser.error("Expected two completed runs with identical case lists")
    if json.loads((pinned / "font-hashes.json").read_text()):
        parser.error("The first run must use --fonts pinned")
    names = [name for name, row in a.items() if row["status"] == "difference"]
    lower = sum(b[n]["mean"] < a[n]["mean"] for n in names)
    higher = sum(b[n]["mean"] > a[n]["mean"] for n in names)
    notes = json.loads(
        Path(__file__).with_name("w3c-svg11-font-review.json").read_text()
    )
    sc = [
        json.loads((folder / "text-scenes.json").read_text()) for folder in (pinned, d)
    ]
    for key in names:
        if "meanOnWhite" not in b[key]:
            x, y = read(d / "pixels", key)
            b[key]["meanOnWhite"] = float(abs(white(x) - white(y)).sum() / x.size)
    out.mkdir(parents=True, exist_ok=True)
    doc = [
        """<!doctype html><html lang=zh><meta charset=utf-8><meta name=viewport content="width=device-width,initial-scale=1"><title>W3C SVG 1.1 · 380</title>
    <style>body{font:16px/1.6 system-ui;background:#f2f5f7;color:#172a3c;margin:2vw}main{max-width:1470px;margin:auto}h1,h2,p{margin:.5em 0}section,header{background:white;border-radius:12px;padding:1em;margin-bottom:1em}nav{position:sticky;top:0;background:#f2f5f7;padding:10px 0}input,select{padding:8px;font-size:1em;max-width:45%}article{display:grid;grid-template-columns:repeat(3,1fr);gap:8px}img{width:100%;display:block}small{color:#4c6171}b{color:#116354}section[data-s="上升"] b{color:#b34918}h2{font-size:1.15em}figure{margin:0}figcaption{font-size:.85em;color:#445566}button{cursor:pointer;padding:.5em}body.grid img:not(.diff){background:repeating-conic-gradient(#eee 0 25%,#fff 0 50%) 0/16px 16px}@media(max-width:700px){article{grid-template-columns:1fr}}</style><main>
    <header><small>MVG 380　 /　 W3C SVG 1.1　 /　 Metal</small><h1>@total 项原差异逐例对照</h1>
    <p>匹配 @summary</p>
    <p>仅更换可用字体集。原始 PNG 不变。差异图用预乘 RGBA 绝对差，红色表示 RGB 最大差值，青色表示 Alpha 差值，亮度放大 3 倍。合格要求均差小于 3 且通道差大于 32 的像素占比小于 5.5%。白底数据只作诊断。</p>
    <p>分组取自固定字体运行。归因来自第 380 阶段，其他环境请重新核对。字体变化有双配置对照，其他视觉归因均为排查线索，不能单凭热图判定实现错误。</p></header>
    <nav><input placeholder="文件名或关键词" oninput="selectRows()" id=q> <select id=s onchange="selectRows()"><option value="">全部</option><option>转匹配</option><option>上升</option><option>下降</option><option>持平</option><option>非文字</option><option>文字组</option></select> <button onclick="document.body.classList.toggle('grid')">切换透明底</button> <span id=num>@total</span></nav>"""
    ]
    summary = f"{matched(a)} → {matched(b)}　 ·　 新增匹配 {sum(b[n]['status'] == 'match' for n in names)}　 ·　 原差异中均差下降 {lower}、持平 {len(names) - lower - higher}、升高 {higher}"
    doc[0] = doc[0].replace("@total", str(len(names))).replace("@summary", summary)

    def rgba(x):
        a = x[:, :, 3:]
        return img(
            np.concatenate([np.rint(x[:, :, :3] * 255 / np.maximum(1, a)), a], 2)
        )

    def pic(data, label, css=""):
        if not isinstance(data, bytes):
            f = io.BytesIO()
            data.save(f, format="PNG")
            data = f.getvalue()
        return f'<figure><figcaption>{label}</figcaption><img loading=lazy class="{css}" alt="{label}" src="data:image/png;base64,{base64.b64encode(data).decode()}"></figure>'

    with open(out / "metrics.csv", "w", encoding="utf-8-sig") as file:
        c = csv.writer(file)
        c.writerow(
            [
                "用例",
                "原分类",
                "状态",
                "原均差",
                "现均差",
                "原超差比例",
                "现超差比例",
                "原Alpha均差",
                "现Alpha均差",
                "白底均差",
                "近文字比例",
                "归因线索",
            ]
        )
        for n in a:
            l, r = a[n], b[n]
            note = notes.get(n, "") if n in names else ""
            c.writerow(
                [
                    n,
                    l["triage"],
                    r["status"],
                    l["mean"],
                    r["mean"],
                    l["outliers"],
                    r["outliers"],
                    l["alphaMean"],
                    r["alphaMean"],
                    r.get("meanOnWhite"),
                    r.get("outlierShareNearText"),
                    note,
                ]
            )
    for n in names:
        note = html.escape(notes.get(n, "待核查"))
        l, r = a[n], b[n]
        ref, m = read(d / "pixels", n)
        oldref, prev = read(pinned / "pixels", n)
        if (
            not np.array_equal(ref, oldref)
            or abs(abs(ref - m).mean() - r["mean"]) >= 1e-9
            or abs(abs(ref - prev).mean() - l["mean"]) >= 1e-9
        ):
            raise ValueError(f"Pixel data and metrics disagree for {n}")
        trend = (
            "上升"
            if r["mean"] > l["mean"]
            else "持平"
            if r["mean"] == l["mean"]
            else "下降"
        )
        group = "文字组" if l["triage"] == "font-layout" else "非文字"
        tag = "转匹配" if r["status"] == "match" else "仍有差异"
        faces = [
            "、".join(sorted({j["face"].split("|")[0] for j in scene.get(n, [])}))
            for scene in sc
        ]
        doc.append(f"""<section data-s="{trend}" data-tags="{trend} {group} {tag}"><h2>{html.escape(n)}　<b>{tag} · 均差{trend}</b></h2>
     <small>{html.escape(l["triage"])}　均差 {l["mean"]:.5f} → {r["mean"]:.5f}　超差 {l["outliers"]:.3%} → {r["outliers"]:.3%}　Alpha 均差 {r["alphaMean"]:.3f}　白底均差 {r.get("meanOnWhite", 0):.3f}</small>
     <p>{note}</p>""")
        if faces[0]:
            doc.append(
                "<small>场景字体　" + html.escape(" → ".join(faces)) + "</small>"
            )
        doc.append(
            "<article>"
            + pic(
                (d / "fixtures/png" / (Path(n).stem + ".png")).read_bytes(),
                "W3C 固定参考",
            )
            + pic(rgba(m), "指定字体 · Metal")
            + pic(img(diff(ref, m) * 3), "绝对差 × 3", "diff")
            + "</article>"
        )
        if not np.array_equal(prev, m):
            doc.append(
                "<details><summary>对比原固定字体</summary><article>"
                + pic(rgba(prev), "固定字体 · Metal")
                + pic(img(diff(ref, prev) * 3), "原绝对差 × 3", "diff")
                + pic(img(diff(prev, m) * 3), "字体变动影响 × 3", "diff")
                + "</article></details>"
            )
        doc.append("</section>")
    doc.append(
        """<script>function selectRows(){let n=0;for(let r of document.querySelectorAll("section")){r.hidden=!(r.dataset.tags.includes(s.value)&&r.textContent.toLowerCase().includes(q.value.toLowerCase()));if(!r.hidden)n++}num.textContent=n}</script></main></html>"""
    )
    (out / "index.html").write_text("".join(doc))
    shutil.copy(d / "font-hashes.json", out)
    print(out.resolve(), (out / "index.html").stat().st_size)


if __name__ == "__main__":
    main()
