#!/usr/bin/env python3
"""Schreibt alle SVGs des DiskMoth-Sets aus den Konturen in dieser Datei. Aufruf: ./render.sh --zeichnen"""
from pathlib import Path
Q=Path(__file__).resolve().parent; O=Q.parent
WB,WP=(Q/"wortmarke.txt").read_text().split("\n")[:2]; WB=int(WB)
P=lambda d:f'<path d="{d}"/>'
SP='matrix(-1 0 0 1 {} 0)'
def paar(r,b): return f'<g id="fluegel-rechts">{r}</g><g id="fluegel-links" transform="{SP.format(b)}">{r}</g>'
# --- grosse Fassung, 256er Raster
GROSS=(P("M138 96C154 58 194 38 239 45C248 46.500 251 54 245 61C232 77 217 92 201 102C198 104 195 105 191 105.500C172 109 157 116 145 127C141 118 138 107 138 96Z")
      +P("M147.500 142C160 130 176 122 195 118C200 117 204 118 207 121C216 131 217 143 210 154C203 165 192 171 188 185C183 203 192 222 208 240C211 243.500 209 247 204 247C184 246 168 234 160 214C152 194 149 166 147.500 142Z")
      +P("M135 57C135 32 155 14 189 12C193 12 194 15 191 17C174 26 153 37 135 57Z"))
# --- kleine Fassung (24 bis 40 px): Fluegel verschmolzen, breitere Mitte, groesserer Kopf
KLEIN=(P("M142 101C157 58 196 36 240 42C250 44 253 53 246 62C234 78 219 92 202 103C216 114 219 134 209 150C201 162 193 170 191 184C188 203 197 220 212 238C216 243 213 248 206 248C182 246 164 232 156 208C147 180 142 138 142 101Z")
      +P("M137 52C139 28 159 9 194 7C200 7 201 13 196 16C178 26 159 37 145 58Z"))
# --- 18er Raster fuer die Menueleiste, 16er fuer das kleinste App-Icon
M18=(P("M10.00 7.47C10.81 5.04 12.97 3.60 15.67 3.78C16.57 3.87 16.84 4.68 16.30 5.40C15.58 6.39 14.77 7.11 13.87 7.65C14.77 8.46 14.95 9.72 14.32 10.71C13.78 11.52 13.33 11.97 13.33 12.78C13.33 13.95 13.87 14.85 14.59 15.75C14.95 16.20 14.68 16.47 14.23 16.47C12.61 16.38 11.44 15.48 10.90 13.86C10.27 11.97 10.00 9.72 10.00 7.47Z")
     +P("M9.73 3.69C10.00 2.43 11.26 1.53 13.06 1.44C13.51 1.44 13.60 1.98 13.24 2.16C12.25 2.70 11.35 3.33 10.63 4.23Z"))
M16=(P("M8.950 6.900C9.500 5.300 11.100 4.300 13 4.400C13.900 4.500 14.200 5.200 13.700 5.900C13.200 6.600 12.600 7.100 12 7.500C12.600 8.200 12.700 9.100 12.200 9.900C11.800 10.500 11.500 10.900 11.600 11.600C11.700 12.300 12 12.800 12.400 13.300C12.700 13.700 12.500 13.900 12.100 13.900C10.700 13.800 9.800 13.100 9.400 11.800C9 10.200 8.950 8.500 8.950 6.900Z")
     +P("M8.500 4C8.700 2.900 9.800 2.200 11.100 2.100C11.600 2.100 11.700 2.700 11.300 2.900C10.500 3.300 9.900 3.800 9.400 4.500Z"))
def falter(f,l,art="gross"):
    r,b,c={"gross":(GROSS,256,(128,73,15)),"klein":(KLEIN,256,(128,75,19)),"m18":(M18,18,(9,5.6,1.5)),"m16":(M16,16,(8,6,1.22))}[art]
    return f'<g id="falter" fill="{f}">{paar(r,b)}<circle id="kopf" cx="{c[0]}" cy="{c[1]}" r="{c[2]}"'+(f' fill="{l}"' if l!=f else '')+'/></g>'
def svg(vb,inhalt,attr='role="img" aria-label="DiskMoth"',hoch=None,masse=None):
    w,h=vb if isinstance(vb,tuple) else (vb,vb)
    m=f' width="{masse[0]}" height="{masse[1]}"' if masse else ''
    return f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}"{m} {attr}>{inhalt}</svg>\n'
PETROL,MINT,AMBER,AMBER_H,TEXT,TEXT_D="#006952","#80f3c6","#ffc06b","#e8912d","#131c20","#f4f6f7"
def ab(p,s): (O/p).write_text(s)
ab("svg/mark.svg",svg(256,falter(PETROL,AMBER_H)))
ab("svg/mark-dark.svg",svg(256,falter(MINT,AMBER)))
ab("svg/mark-small.svg",svg(256,falter(PETROL,AMBER_H,"klein")))
ab("svg/mark-small-dark.svg",svg(256,falter(MINT,AMBER,"klein")))
ab("svg/mark-mono.svg",svg(256,falter("#000","#000")))
ab("svg/mark-reverse.svg",svg(256,falter("#fff","#fff")))
ab("svg/sidebar.svg",svg(40,f'<g transform="translate(.8 .8) scale(.15)">{falter("currentColor","currentColor","klein")}</g>','aria-hidden="true"'))
ab("svg/menubar-template.svg",svg(18,falter("#000","#000","m18"),masse=(18,18)))
wort=lambda c,x,y,s:f'<g id="schriftzug" fill="{c}" transform="translate({x} {y}) scale({s})">{P(WP)}</g>'
ab("svg/wordmark.svg",svg((WB,742),wort(TEXT,0,28,1)))
# Kombination: Zeichen 256 hoch, Versalhoehe 112, optisch auf Fluegelmitte
LS=.16; LB=round(290+WB*LS+8)
def kombi(f,l,t): return f'<g id="zeichen">{falter(f,l)}</g>'+wort(t,290,76,LS)
ab("svg/lockup-light.svg",svg((LB,256),kombi(PETROL,AMBER_H,TEXT)))
ab("svg/lockup-dark.svg",svg((LB,256),kombi(MINT,AMBER,TEXT_D)))
VERLAUF='<defs><linearGradient id="nacht" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#1b5450"/><stop offset="1" stop-color="#0c2429"/></linearGradient></defs>'
# Schatten aus gestapelten Flaechen statt Filter: identisch in WebKit, CoreSVG und Vektorprogrammen
def schatten():
    n=14; r=""
    for i in range(n):
        g=28-i*4.0   # von +28 bis -24
        r+=f'<rect x="{100-g:g}" y="{110-g:g}" width="{824+2*g:g}" height="{824+2*g:g}" rx="{185+g:g}"/>'
    return f'<g id="schatten" fill="#000" fill-opacity=".026">{r}</g>'
def icon(art,s,cy,kachel,rx,sch,b=256):
    x,w=kachel
    return svg(1024,VERLAUF+sch+f'<rect id="kachel" x="{x}" y="{x}" width="{w}" height="{w}" rx="{rx}" fill="url(#nacht)"/><g id="zeichen" transform="translate({512-b/2*s:g} {512-cy*s:g}) scale({s})">{falter(MINT,AMBER,art)}</g>')
ab("svg/app-icon.svg",icon("gross",2.42,132,(100,824),185,schatten()))
ab("svg/app-icon-32.svg",icon("klein",2.75,131,(96,832),188,""))      # 32 px
ab("svg/app-icon-16.svg",icon("m16",64,8,(64,896),204,"",16))          # 16 px, volles Pixelraster
ab("github/avatar.svg",svg(1024,VERLAUF+f'<rect id="grund" width="1024" height="1024" fill="url(#nacht)"/><g id="zeichen" transform="translate({512-128*2.5:g} {512-131*2.5:g}) scale(2.5)">{falter(MINT,AMBER)}</g>',masse=(1024,1024)))
g=1.02; bw=LB*g
ab("github/social-preview.svg",svg((1280,640),VERLAUF+f'<rect id="grund" width="1280" height="640" fill="url(#nacht)"/><g id="kombination" transform="translate({640-bw/2:g} {320-131*g:g}) scale({g})">{kombi(MINT,AMBER,TEXT_D)}</g>',masse=(1280,640)))
