"""Add 'limi' into the user's white-squircle icon (crop out black + signature)."""
from PIL import Image, ImageDraw, ImageFont

SRC = "/home/hatch/workspace/user/files/15A23F2F-D3AC-4438-A8A0-59195CA91EC8-photo-9EB44972-854D-4925-A834-3348E0FE0414.jpg"
OUT = "/home/hatch/workspace/animerep-ios/icon-drafts"
NOTO_BOLD = "/usr/share/fonts/truetype/noto/NotoSans-Bold.ttf"

img = Image.open(SRC).convert("RGB")
# white squircle bbox (measured)
crop = img.crop((169, 194, 896, 885))  # 727x691
# pad to square on white
S = 727
canvas = Image.new("RGB", (S, S), (255, 255, 255))
canvas.paste(crop, (0, (S - 691) // 2))
icon = canvas.resize((1024, 1024), Image.LANCZOS).convert("RGB")
# fill the black corner triangles (outside the white squircle) with white
import numpy as np
arr = np.array(icon).astype(int)
Hh, Ww = arr.shape[:2]
yy, xx = np.mgrid[0:Hh, 0:Ww]
near_black = (arr[..., 0] < 70) & (arr[..., 1] < 70) & (arr[..., 2] < 70)
corner = (
    ((xx + yy) < 150) | ((Ww - 1 - xx + yy) < 150) |
    ((xx + Hh - 1 - yy) < 150) | ((Ww - 1 - xx + Hh - 1 - yy) < 150)
)
fill = near_black & corner
arr[fill] = [255, 255, 255]
icon = Image.fromarray(arr.astype("uint8"), "RGB").convert("RGBA")

# draw limi in the empty white band below the drawing
d = ImageDraw.Draw(icon, "RGBA")
text = "l\u0131m\u0131"
fs = 120
font = ImageFont.truetype(NOTO_BOLD, fs)
total_w = d.textlength(text, font=font)
target = 400
fs = int(fs * target / total_w)
font = ImageFont.truetype(NOTO_BOLD, fs)
total_w = d.textlength(text, font=font)
ascent, descent = font.getmetrics()
total_h = ascent + descent
cx, cy = 512, 895
x0 = cx - total_w / 2
y0 = cy - total_h / 2
d.text((x0, y0), text, font=font, fill=(28, 28, 48, 255))
# pink dots on the two i's
xb = font.getbbox("x")
x_top = xb[1]
r = int(fs * 0.075)
gap = int(fs * 0.06)
dot_cy = y0 + x_top - gap - r
x = x0
for ch in text:
    w = d.textlength(ch, font=font)
    if ch == "\u0131":
        dcx = x + w / 2
        d.ellipse([dcx - r, dot_cy - r, dcx + r, dot_cy + r], fill=(255, 90, 160, 255))
    x += w

icon.convert("RGB").save(f"{OUT}/AN6-white-icon-limi.png")
print("saved, text w:", int(total_w))
