"""Draws the icon options as SVG files and puts them on one page (index.html)."""
import base64, math, pathlib
here = pathlib.Path(__file__).parent

def squircle(c=512, r=412, n=5, steps=180):
    pts = []
    for i in range(steps):
        t = 2 * math.pi * i / steps
        x, y = math.cos(t), math.sin(t)
        pts.append(f"{c + r * math.copysign(abs(x) ** (2 / n), x):.1f} {c + r * math.copysign(abs(y) ** (2 / n), y):.1f}")
    return "M" + "L".join(pts) + "Z"

TILE = squircle()

def grad(id, a, b, x1=0, y1=0, x2=0, y2=1):
    return f'<linearGradient id="{id}" x1="{x1}" y1="{y1}" x2="{x2}" y2="{y2}"><stop stop-color="{a}"/><stop offset="1" stop-color="{b}"/></linearGradient>'

def icon(bg, defs, body):
    return f'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024">
<defs>{grad("bg", *bg)}<clipPath id="tile"><path d="{TILE}"/></clipPath>{grad("rim", "#ffffff80", "#ffffff00")}
<filter id="drop" x="-20%" y="-20%" width="140%" height="150%"><feDropShadow dx="0" dy="14" stdDeviation="16" flood-opacity=".28"/></filter>{defs}</defs>
<path d="{TILE}" fill="url(#bg)" filter="url(#drop)"/>
<g clip-path="url(#tile)">{body}<path d="{TILE}" fill="none" stroke="url(#rim)" stroke-width="8"/></g>
</svg>'''

def arrow(x, up, fill, extra=""):
    s = 1 if up else -1
    p = [(0, -250), (190, -40), (82, -40), (82, 250), (-82, 250), (-82, -40), (-190, -40)]
    d = "M" + "L".join(f"{x + a} {512 + s * b}" for a, b in p) + "Z"
    return f'<path d="{d}" fill="{fill}" stroke="{fill}" stroke-width="56" stroke-linejoin="round" {extra}/>'

def slab(y, top, side):
    d = f"M512 {y-150}L800 {y}L512 {y+150}L224 {y}Z"
    j = 'stroke-width="44" stroke-linejoin="round"'
    return f'<path d="M224 {y}L512 {y+150}L800 {y}V{y+62}L512 {y+212}L224 {y+62}Z" fill="{side}" stroke="{side}" {j}/><path d="{d}" fill="{top}" stroke="{top}" {j}/>'

RING = "M152 514A360 118 0 0 1 872 514"
RING_FRONT = "M152 512A360 118 0 0 0 872 512"
U = "M322 300V530A190 190 0 0 0 702 530V300"

ICONS = [
 ("arrows", "Туда-сюда", "Загрузка и скачивание одним знаком. Там, где стрелки пересекаются, появляется третий цвет.", icon(
    ("#fff6e6", "#ffe3bd"), f'<mask id="up"><rect width="1024" height="1024"/>{arrow(400, True, "#fff")}</mask>',
    arrow(400, True, "#ff4b2e") + arrow(624, False, "#2b50ff") + arrow(624, False, "#8a1fe0", 'mask="url(#up)"'))),
 ("planet", "Планета", "Твои файлы живут на отдельной планете. Кольцо даёт узнаваемый силуэт.", icon(
    ("#3b1d8f", "#160a45"), grad("p", "#ffd23f", "#ff3d6e") + grad("r", "#8ff7ff", "#3fb4ff", 0, 0, 1, 0) + '<clipPath id="b"><circle cx="512" cy="512" r="236"/></clipPath>',
    f'''<g transform="rotate(-24 512 512)"><path d="{RING}" fill="none" stroke="#2f7fd6" stroke-width="60"/>
<circle cx="512" cy="512" r="236" fill="url(#p)"/><g clip-path="url(#b)" fill="#fff" opacity=".25"><rect x="250" y="330" width="520" height="56"/><rect x="250" y="425" width="520" height="28"/></g>
<path d="{RING_FRONT}" fill="none" stroke="url(#r)" stroke-width="60"/></g>''')),
 ("cloud", "Три круга", "Облако из трёх прозрачных кругов. Самый плоский и графичный вариант.", icon(
    ("#ffffff", "#eef0f6"), "",
    '''<g style="isolation:isolate" transform="translate(512 512) scale(1.1) translate(-519 -486)"><circle cx="338" cy="566" r="154" fill="#00c2f0"/><circle cx="520" cy="486" r="234" fill="#ff3f8e" style="mix-blend-mode:multiply"/>
<circle cx="700" cy="556" r="164" fill="#ffd000" style="mix-blend-mode:multiply"/></g>''')),
 ("sheet", "Живой файл", "Лист, который смотрит вверх, туда, куда сейчас улетит. Самый весёлый из всех.", icon(
    ("#ffd91a", "#ffae00"), grad("s", "#ffffff", "#eef1ff"),
    '''<g transform="rotate(-7 512 512)"><path d="M322 222H584L742 380V762A52 52 0 0 1 690 814H322A52 52 0 0 1 270 762V274A52 52 0 0 1 322 222Z" fill="#c97f00" opacity=".35" transform="translate(18 24)"/>
<path d="M322 210H584L742 368V750A52 52 0 0 1 690 802H322A52 52 0 0 1 270 750V262A52 52 0 0 1 322 210Z" fill="url(#s)"/>
<path d="M584 210L742 368H630A46 46 0 0 1 584 322Z" fill="#b9c4ff"/>
<g fill="#17171f"><ellipse cx="410" cy="520" rx="70" ry="92"/><ellipse cx="602" cy="520" rx="70" ry="92"/></g>
<g fill="#fff"><circle cx="432" cy="474" r="32"/><circle cx="624" cy="474" r="32"/></g>
<path d="M446 676Q506 728 566 676" fill="none" stroke="#17171f" stroke-width="30" stroke-linecap="round"/></g>''')),
 ("magnet", "Магнит", "Притягивает файлы. Форма знакома всем и не теряется ни в каком размере.", icon(
    ("#19e3c2", "#0098a8"), grad("m", "#ff5a4d", "#e0123f"),
    f'''<g transform="translate(-6 8) rotate(18 512 512) translate(0 20)"><path d="{U}" fill="none" stroke="#005f6e" opacity=".35" stroke-width="172" transform="translate(16 26)"/>
<path d="{U}" fill="none" stroke="url(#m)" stroke-width="172"/>
<path d="M236 262H408V396H236ZM616 262H788V396H616Z" fill="#fff"/>
<path d="M270 420V530A242 242 0 0 0 330 690" fill="none" stroke="#fff" opacity=".45" stroke-width="26" stroke-linecap="round"/></g>''')),
 ("ufo", "Тарелка", "Луч забирает файл наверх. Загрузка в облако, только интереснее.", icon(
    ("#5a2bff", "#1d0a66"), grad("beam", "#c6ff1f", "#efffa0") + grad("u", "#ff8a5c", "#ff2f6d") + grad("dome", "#e6fbff", "#79d9ff"),
    '''<path d="M372 470H652L830 960H194Z" fill="url(#beam)"/>
<g transform="rotate(8 512 730)"><path d="M440 610H548L604 666V826A24 24 0 0 1 580 850H444A24 24 0 0 1 420 826V630A20 20 0 0 1 440 610Z" fill="#fff"/><path d="M548 610L604 666H566A18 18 0 0 1 548 648Z" fill="#a99bff"/></g>
<path d="M336 400A176 190 0 0 1 688 400Z" fill="url(#dome)"/><path d="M394 356A124 124 0 0 1 462 268" fill="none" stroke="#fff" stroke-width="28" stroke-linecap="round"/>
<ellipse cx="512" cy="440" rx="336" ry="112" fill="url(#u)"/><g fill="#ffe94d"><circle cx="318" cy="446" r="34"/><circle cx="512" cy="478" r="38"/><circle cx="706" cy="446" r="34"/></g>''')),
 ("portal", "Портал", "Проход в другое место. Дуги заполняют всю иконку, в Dock это самое яркое пятно.", icon(
    ("#ff5b3a", "#ff2e63"), grad("glow", "#ffffff", "#fff3b0"),
    "".join(f'<path d="M{512-r} 940V{580}A{r} {r} 0 0 1 {512+r} 580V940Z" fill="{c}"/>' for r, c in
            [(330, "#ff9f1c"), (246, "#ffe14d"), (162, "#22c7a9"), (78, "#1b2a6b")]))),
 ("stack", "Стопка", "Хранилище слоями, верхний уже взлетает. Самый спокойный и «рабочий» вариант.", icon(
    ("#20243a", "#0c0e1a"), "",
    '<g transform="translate(512 512) scale(.94) translate(-512 -512)">' + slab(630, "#6a5cff", "#4335c9") + slab(500, "#ff4f8b", "#c42460") + slab(330, "#ffd84a", "#f09a1a") + "</g>")),
]

cards, dock = [], []
for i, (name, title, text, svg) in enumerate(ICONS, 1):
    (here / f"{i}-{name}.svg").write_text(svg)
    uri = "data:image/svg+xml;base64," + base64.b64encode(svg.encode()).decode()
    img = lambda s: f'<img src="{uri}" width="{s}" height="{s}" alt="">'
    cards.append(f'<article><div class="big">{img(248)}</div><h2>{i}. {title}</h2><p>{text}</p><div class="sizes">{img(64)}{img(32)}{img(16)}</div></article>')
    dock.append(f'<span title="{title}">{img(72)}</span>')
bar = "".join(dock)
(here / "index.html").write_text(f'''<!DOCTYPE html><html lang="ru"><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>Варианты иконки</title>
<style>
:root{{--bg:#f4f4f6;--fg:#16171c;--mut:#5d606b;color-scheme:light dark}}
@media(prefers-color-scheme:dark){{:root{{--bg:#17181d;--fg:#f1f1f4;--mut:#a3a6b2}}}}
*{{box-sizing:border-box}}body{{margin:0 auto;max-width:1240px;padding:48px 32px 72px;background:var(--bg);color:var(--fg);font:16px/1.5 -apple-system,system-ui,sans-serif}}
h1{{font-size:34px;line-height:1.2;margin:0 0 32px;letter-spacing:-.02em}}h2{{font-size:19px;margin:12px 0 4px}}h3{{font-size:19px;margin:64px 0 16px}}
p{{margin:0;color:var(--mut)}}main{{display:grid;grid-template-columns:repeat(auto-fit,minmax(248px,1fr));gap:48px 32px}}
article{{display:flex;flex-direction:column}}article p{{flex:1;max-width:30ch}}.big{{margin-left:-24px}}img{{display:block}}
.sizes{{display:flex;align-items:center;gap:16px;margin-top:16px}}
.desk{{padding:40px 16px 20px;border-radius:16px;display:flex;justify-content:center;margin-bottom:16px}}
.light{{background:linear-gradient(160deg,#cfe3f7,#e9dcee)}}.dark{{background:linear-gradient(160deg,#1c2b46,#2c1e3a)}}
.dock{{display:flex;flex-wrap:wrap;justify-content:center;gap:4px;padding:6px 10px;border-radius:24px;background:#ffffff59}}.dark .dock{{background:#ffffff26}}
</style><h1>Варианты иконки</h1><main>{"".join(cards)}</main>
<h3>Как смотрятся в Dock</h3><div class="desk light"><div class="dock">{bar}</div></div><div class="desk dark"><div class="dock">{bar}</div></div></html>''')
