"""limi mini icon drafts — 3 variants, 1024x1024, supersampled 4x. v2."""
from PIL import Image, ImageDraw, ImageFont

S = 4096
OUT = "/home/hatch/workspace/animerep-ios/icon-drafts"
NOTO_LIGHT = "/usr/share/fonts/truetype/noto/NotoSans-Light.ttf"

def lerp(a, b, t):
    return tuple(int(a[i] + (b[i] - a[i]) * t) for i in range(3))

def diag_gradient(size, c1, c2):
    img = Image.new("RGB", (size, size))
    px = img.load()
    for y in range(size):
        for x in range(size):
            t = (x + y) / (2 * size)
            px[x, y] = lerp(c1, c2, t)
    return img

def play_triangle(size, cx, cy, w, h):
    """Sharp play triangle, supersampling keeps edges smooth."""
    mask = Image.new("L", (size, size), 0)
    md = ImageDraw.Draw(mask)
    md.polygon([
        (cx - w / 2, cy - h / 2),
        (cx - w / 2, cy + h / 2),
        (cx + w / 2, cy),
    ], fill=255)
    return mask

def save(img, name):
    img.resize((1024, 1024), Image.LANCZOS).save(f"{OUT}/{name}.png")
    print(name, "ok")

# ---------- A: 极简小三角 ----------
img = diag_gradient(S, (16, 13, 24), (30, 18, 44))
grad = diag_gradient(S, (255, 110, 180), (255, 60, 120))
mask = play_triangle(S, S // 2, S // 2, int(S * 0.28), int(S * 0.34))
img.paste(grad, (0, 0), mask)
save(img, "A-mini-triangle")

# ---------- B: limi 字母（无点 i + 粉色圆点） ----------
img = diag_gradient(S, (14, 12, 22), (26, 16, 40))
d = ImageDraw.Draw(img, "RGBA")
fs = int(S * 0.30)
font = ImageFont.truetype(NOTO_LIGHT, fs)
scale = fs / 300.0
ascent, descent = font.getmetrics()
text = "l\u0131m\u0131"  # dotless i
total_w = d.textlength(text, font=font)
total_h = (ascent + descent) * scale / (fs / 300.0)  # = ascent+descent in px
total_h = ascent + descent
x0 = (S - total_w) / 2
y0 = (S - total_h) / 2  # top of ascender
d.text((x0, y0), text, font=font, fill=(245, 245, 248, 255))
# pink dots above the two dotless i stems
x_top = 161 * scale          # x-height top offset from ascender top
r = int(S * 0.020)
gap = int(S * 0.016)
dot_cy = y0 + x_top - gap - r
cx = x0
for ch in text:
    w = d.textlength(ch, font=font)
    if ch == "\u0131":
        dot_cx = cx + w / 2
        d.ellipse([dot_cx - r, dot_cy - r, dot_cx + r, dot_cy + r],
                  fill=(255, 90, 160, 255))
    cx += w
save(img, "B-limi-word")

# ---------- C: 粉色底白三角 ----------
img = diag_gradient(S, (255, 110, 185), (235, 45, 110))
white = Image.new("RGB", (S, S), (255, 255, 255))
mask = play_triangle(S, S // 2, S // 2, int(S * 0.32), int(S * 0.38))
img.paste(white, (0, 0), mask)
save(img, "C-pink-play")
print("done")
