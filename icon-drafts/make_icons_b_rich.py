"""limi icon drafts — B style (limi wordmark) but richer (v4). 2048 -> 1024."""
import numpy as np
from PIL import Image, ImageDraw, ImageFont, ImageFilter

S = 2048
OUT = "/home/hatch/workspace/animerep-ios/icon-drafts"
NOTO_LIGHT = "/usr/share/fonts/truetype/noto/NotoSans-Light.ttf"

def diag_gradient(size, c1, c2):
    t = (np.add.outer(np.linspace(0, 1, size), np.linspace(0, 1, size)) / 2)[..., None]
    c1 = np.array(c1, dtype=np.float32)
    c2 = np.array(c2, dtype=np.float32)
    return Image.fromarray((c1 + (c2 - c1) * t).astype(np.uint8), "RGB")

def radial_glow(size, center, radius, color, peak=140):
    y, x = np.mgrid[0:size, 0:size]
    d = np.sqrt((x - center[0]) ** 2 + (y - center[1]) ** 2) / radius
    a = np.clip(1 - d, 0, 1) ** 2 * peak
    layer = np.zeros((size, size, 4), dtype=np.uint8)
    layer[..., 0], layer[..., 1], layer[..., 2] = color
    layer[..., 3] = a.astype(np.uint8)
    return Image.fromarray(layer, "RGBA")

def limi_layout(font_size):
    """Return (font, x0, y0, dot_positions) for limi centered at S/2, S/2."""
    font = ImageFont.truetype(NOTO_LIGHT, font_size)
    scale = font_size / 300.0
    ascent, descent = font.getmetrics()
    tmp = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    d = ImageDraw.Draw(tmp)
    text = "l\u0131m\u0131"
    total_w = d.textlength(text, font=font)
    total_h = ascent + descent
    x0 = (S - total_w) / 2
    y0 = (S - total_h) / 2
    x_top = 161 * scale
    r = int(font_size * 0.068)
    gap = int(font_size * 0.055)
    dot_cy = y0 + x_top - gap - r
    dots = []
    x = x0
    for ch in text:
        w = d.textlength(ch, font=font)
        if ch == "\u0131":
            dots.append((x + w / 2, dot_cy, r))
        x += w
    return font, x0, y0, dots

def limi_mask(font_size):
    """White limi text (dotless i) rendered to an L mask."""
    font, x0, y0, dots = limi_layout(font_size)
    mask = Image.new("L", (S, S), 0)
    d = ImageDraw.Draw(mask)
    d.text((x0, y0), "l\u0131m\u0131", font=font, fill=255)
    return mask, dots

def draw_dots(img, dots, color=(255, 90, 160, 255)):
    d = ImageDraw.Draw(img, "RGBA")
    for (cx, cy, r) in dots:
        d.ellipse([cx - r, cy - r, cx + r, cy + r], fill=color)

def save(img, name):
    img.convert("RGB").resize((1024, 1024), Image.LANCZOS).save(f"{OUT}/{name}.png")
    print(name, "ok")

FS = int(S * 0.34)

# ---------- BR1: 深色极光 + 白色 limi + 粉色光晕 + 横线 ----------
img = diag_gradient(S, (16, 13, 28), (34, 18, 52)).convert("RGBA")
img.alpha_composite(radial_glow(S, (S * 0.18, S * 0.12), S * 0.55, (255, 70, 150)))
img.alpha_composite(radial_glow(S, (S * 0.85, S * 0.88), S * 0.55, (110, 70, 255)))
mask, dots = limi_mask(FS)
# soft pink glow behind the letters
glow = Image.new("RGBA", (S, S), (0, 0, 0, 0))
glow.paste((255, 90, 160, 90), (0, 0), mask)
glow = glow.filter(ImageFilter.GaussianBlur(int(S * 0.02)))
img.alpha_composite(glow)
# crisp white letters
img.paste((255, 255, 255, 255), (0, 0), mask)
draw_dots(img, dots)
d = ImageDraw.Draw(img, "RGBA")
uw = int(S * 0.20)
d.rounded_rectangle([S // 2 - uw // 2, int(S * 0.72), S // 2 + uw // 2, int(S * 0.728)],
                    radius=int(S * 0.004), fill=(255, 90, 160, 255))
save(img, "BR1-aurora-limi")

# ---------- BR2: 粉紫渐变 + 玻璃卡 + 白色 limi ----------
img = diag_gradient(S, (255, 110, 185), (140, 70, 250)).convert("RGBA")
img.alpha_composite(radial_glow(S, (S * 0.5, S * 0.5), S * 0.5, (255, 255, 255), peak=60))
overlay = Image.new("RGBA", (S, S), (0, 0, 0, 0))
d = ImageDraw.Draw(overlay)
box = [S * 0.10, S * 0.30, S * 0.90, S * 0.70]
d.rounded_rectangle(box, radius=int(S * 0.10), fill=(255, 255, 255, 55))
d.rounded_rectangle(box, radius=int(S * 0.10), outline=(255, 255, 255, 200), width=4)
img.alpha_composite(overlay)
mask, dots = limi_mask(FS)
img.paste((255, 255, 255, 255), (0, 0), mask)
draw_dots(img, dots, color=(255, 255, 255, 255))
# sparkles
d = ImageDraw.Draw(img, "RGBA")
for (sx, sy, sr) in [(0.14, 0.16, 10), (0.86, 0.18, 13), (0.12, 0.84, 9), (0.88, 0.82, 11)]:
    x, y = int(S * sx), int(S * sy)
    d.ellipse([x - sr, y - sr, x + sr, y + sr], fill=(255, 255, 255, 230))
save(img, "BR2-glasscard-limi")

# ---------- BR3: 深色底 + 渐变粉紫 limi 字母 + 白点 ----------
img = diag_gradient(S, (14, 12, 24), (28, 16, 44)).convert("RGBA")
img.alpha_composite(radial_glow(S, (S * 0.5, S * 0.5), S * 0.6, (255, 80, 160), peak=55))
mask, dots = limi_mask(FS)
grad = diag_gradient(S, (255, 130, 195), (180, 90, 255)).convert("RGBA")
img.paste(grad, (0, 0), mask)
draw_dots(img, dots, color=(255, 255, 255, 255))
d = ImageDraw.Draw(img, "RGBA")
for (sx, sy, sr) in [(0.16, 0.20, 9), (0.85, 0.22, 12), (0.14, 0.80, 8)]:
    x, y = int(S * sx), int(S * sy)
    d.ellipse([x - sr, y - sr, x + sr, y + sr], fill=(255, 140, 200, 220))
save(img, "BR3-gradient-limi")
print("done")
