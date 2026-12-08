"""limi icon drafts — richer versions (v3). 2048 supersample -> 1024."""
import numpy as np
from PIL import Image, ImageDraw, ImageFont, ImageFilter

S = 2048
OUT = "/home/hatch/workspace/animerep-ios/icon-drafts"
NOTO_LIGHT = "/usr/share/fonts/truetype/noto/NotoSans-Light.ttf"
NOTO_REG = "/usr/share/fonts/truetype/noto/NotoSans-Regular.ttf"

def diag_gradient(size, c1, c2):
    t = (np.add.outer(np.linspace(0, 1, size), np.linspace(0, 1, size)) / 2)[..., None]
    c1 = np.array(c1, dtype=np.float32)
    c2 = np.array(c2, dtype=np.float32)
    arr = (c1 + (c2 - c1) * t).astype(np.uint8)
    return Image.fromarray(arr, "RGB")

def radial_glow(size, center, radius, color, peak=140):
    y, x = np.mgrid[0:size, 0:size]
    d = np.sqrt((x - center[0]) ** 2 + (y - center[1]) ** 2) / radius
    a = np.clip(1 - d, 0, 1) ** 2 * peak
    layer = np.zeros((size, size, 4), dtype=np.uint8)
    layer[..., 0], layer[..., 1], layer[..., 2] = color
    layer[..., 3] = a.astype(np.uint8)
    return Image.fromarray(layer, "RGBA")

def play_mask(size, cx, cy, w, h):
    mask = Image.new("L", (size, size), 0)
    md = ImageDraw.Draw(mask)
    md.polygon([(cx - w / 2, cy - h / 2), (cx - w / 2, cy + h / 2), (cx + w / 2, cy)], fill=255)
    return mask

def glass_rect(img, box, radius, fill_alpha=48, border_alpha=150):
    overlay = Image.new("RGBA", img.size, (0, 0, 0, 0))
    d = ImageDraw.Draw(overlay)
    d.rounded_rectangle(box, radius=radius, fill=(255, 255, 255, fill_alpha))
    d.rounded_rectangle(box, radius=radius, outline=(255, 255, 255, border_alpha), width=3)
    img.alpha_composite(overlay)
    return img

def limi_text(img, cx, cy, font_size, color=(245, 245, 248, 255), dot_color=(255, 90, 160, 255)):
    """Draw 'limi' centered at (cx, cy) with pink dots on the i's."""
    d = ImageDraw.Draw(img, "RGBA")
    font = ImageFont.truetype(NOTO_LIGHT, font_size)
    scale = font_size / 300.0
    ascent, descent = font.getmetrics()
    text = "l\u0131m\u0131"
    total_w = d.textlength(text, font=font)
    total_h = ascent + descent
    x0 = cx - total_w / 2
    y0 = cy - total_h / 2
    d.text((x0, y0), text, font=font, fill=color)
    x_top = 161 * scale
    r = int(font_size * 0.068)
    gap = int(font_size * 0.055)
    dot_cy = y0 + x_top - gap - r
    x = x0
    for ch in text:
        w = d.textlength(ch, font=font)
        if ch == "\u0131":
            dcx = x + w / 2
            d.ellipse([dcx - r, dot_cy - r, dcx + r, dot_cy + r], fill=dot_color)
        x += w

def save(img, name):
    img.convert("RGB").resize((1024, 1024), Image.LANCZOS).save(f"{OUT}/{name}.png")
    print(name, "ok")

# ---------- R1: 深紫光晕 + 玻璃卡 + 粉三角 + limi ----------
img = diag_gradient(S, (18, 14, 30), (38, 20, 58)).convert("RGBA")
img.alpha_composite(radial_glow(S, (S * 0.78, S * 0.16), S * 0.55, (255, 80, 160)))
img.alpha_composite(radial_glow(S, (S * 0.15, S * 0.9), S * 0.5, (120, 70, 255)))
box = [S * 0.20, S * 0.16, S * 0.80, S * 0.68]
img = glass_rect(img, box, radius=int(S * 0.16))
# pink gradient triangle inside glass
grad = diag_gradient(S, (255, 120, 190), (255, 55, 120)).convert("RGBA")
tri = play_mask(S, S // 2, int(S * 0.40), int(S * 0.26), int(S * 0.30))
img.paste(grad, (0, 0), tri)
limi_text(img, S // 2, int(S * 0.82), int(S * 0.13))
save(img, "R1-glass-limi")

# ---------- R2: 粉紫渐变 + 白色玻璃圆 + limi ----------
img = diag_gradient(S, (255, 110, 185), (150, 70, 250)).convert("RGBA")
img.alpha_composite(radial_glow(S, (S * 0.5, S * 0.42), S * 0.42, (255, 255, 255), peak=70))
# glass circle
overlay = Image.new("RGBA", (S, S), (0, 0, 0, 0))
d = ImageDraw.Draw(overlay)
cx, cy, r = S // 2, int(S * 0.40), int(S * 0.26)
d.ellipse([cx - r, cy - r, cx + r, cy + r], fill=(255, 255, 255, 70))
d.ellipse([cx - r, cy - r, cx + r, cy + r], outline=(255, 255, 255, 200), width=4)
img.alpha_composite(overlay)
grad = diag_gradient(S, (255, 90, 170), (235, 40, 110)).convert("RGBA")
tri = play_mask(S, cx + int(S * 0.015), cy, int(S * 0.20), int(S * 0.24))
img.paste(grad, (0, 0), tri)
# sparkles
d = ImageDraw.Draw(img, "RGBA")
for (sx, sy, sr) in [(0.16, 0.20, 10), (0.84, 0.24, 13), (0.12, 0.62, 8), (0.88, 0.66, 11), (0.24, 0.86, 9)]:
    x, y = int(S * sx), int(S * sy)
    d.ellipse([x - sr, y - sr, x + sr, y + sr], fill=(255, 255, 255, 220))
limi_text(img, S // 2, int(S * 0.82), int(S * 0.14), dot_color=(255, 255, 255, 255))
save(img, "R2-pink-circle-limi")

# ---------- R3: 极光 + 玻璃播放钮 + limi ----------
img = diag_gradient(S, (12, 11, 22), (24, 14, 38)).convert("RGBA")
blob = Image.new("RGBA", (S, S), (0, 0, 0, 0))
bd = ImageDraw.Draw(blob)
bd.ellipse([int(S * -0.1), int(S * -0.15), int(S * 0.55), int(S * 0.45)], fill=(255, 70, 150, 170))
bd.ellipse([int(S * 0.5), int(S * 0.55), int(S * 1.1), int(S * 1.15)], fill=(110, 70, 255, 160))
blob = blob.filter(ImageFilter.GaussianBlur(int(S * 0.09)))
img.alpha_composite(blob)
# glass rounded square, centered upper
box = [S * 0.24, S * 0.14, S * 0.76, S * 0.62]
img = glass_rect(img, box, radius=int(S * 0.14), fill_alpha=60, border_alpha=170)
# white triangle inside
tri = play_mask(S, S // 2 + int(S * 0.01), int(S * 0.38), int(S * 0.22), int(S * 0.26))
white = Image.new("RGBA", (S, S), (255, 255, 255, 255))
img.paste(white, (0, 0), tri)
limi_text(img, S // 2, int(S * 0.80), int(S * 0.13))
# thin pink underline accent
d = ImageDraw.Draw(img, "RGBA")
uw = int(S * 0.16)
d.rounded_rectangle([S // 2 - uw // 2, int(S * 0.875), S // 2 + uw // 2, int(S * 0.885)],
                    radius=int(S * 0.005), fill=(255, 90, 160, 255))
save(img, "R3-aurora-glass")
print("done")
