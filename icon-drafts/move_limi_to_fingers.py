"""Move the fancy 'limi' from the bottom to the fingers position."""
import numpy as np
from PIL import Image, ImageDraw, ImageFont, ImageFilter

SRC = "/home/hatch/workspace/animerep-ios/icon-drafts/media-generation-an5-no-bottom-text-0-574d91d3-41c2-4975-9959-e4a80c77ccc7.webp"
OUT = "/home/hatch/workspace/animerep-ios/icon-drafts"
NOTO_BOLD = "/usr/share/fonts/truetype/noto/NotoSans-Bold.ttf"

img = Image.open(SRC).convert("RGB")
W, H = img.size
arr = np.array(img).astype(np.int16)
R, G, B = arr[..., 0], arr[..., 1], arr[..., 2]

# --- 1. (base already has no bottom text; skip erase) ---
img = img.convert("RGBA")
print("base clean, skipping erase")

# --- 2. draw new fancy limi over the fingers ---
d = ImageDraw.Draw(img, "RGBA")
text = "l\u0131m\u0131"  # dotless i, pink dots drawn separately
# size text to ~0.38 * W wide
fs = 170
font = ImageFont.truetype(NOTO_BOLD, fs)
total_w = d.textlength(text, font=font)
target = int(W * 0.38)
fs = int(fs * target / total_w)
font = ImageFont.truetype(NOTO_BOLD, fs)
total_w = d.textlength(text, font=font)
ascent, descent = font.getmetrics()
total_h = ascent + descent
cx, cy = int(W * 0.52), int(H * 0.80)  # fingers center
x0 = cx - total_w / 2
y0 = cy - total_h / 2

# text mask
tmask = Image.new("L", (W, H), 0)
td = ImageDraw.Draw(tmask)
td.text((x0, y0), text, font=font, fill=255)
# dark soft shadow for readability over light skin
shadow = Image.new("RGBA", (W, H), (0, 0, 0, 0))
shadow.paste((20, 8, 40, 170), (0, 0), tmask)
shadow = shadow.filter(ImageFilter.GaussianBlur(14))
img.alpha_composite(shadow)
# pink glow
glow = Image.new("RGBA", (W, H), (0, 0, 0, 0))
glow.paste((255, 90, 180, 110), (0, 0), tmask)
glow = glow.filter(ImageFilter.GaussianBlur(10))
img.alpha_composite(glow)
# gradient fill pink -> violet across the text bbox
grad = np.zeros((H, W, 3), dtype=np.uint8)
xs = np.linspace(0, 1, W)
c1 = np.array([255, 110, 195], dtype=np.float32)
c2 = np.array([165, 90, 255], dtype=np.float32)
row = (c1[None, :] + (c2 - c1)[None, :] * xs[:, None]).astype(np.uint8)
grad[:] = row[None, :, :]
grad_img = Image.fromarray(grad, "RGB").convert("RGBA")
img.paste(grad_img, (0, 0), tmask)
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
        d.ellipse([dcx - r, dot_cy - r, dcx + r, dot_cy + r], fill=(255, 80, 165, 255))
    x += w

img.convert("RGB").resize((1024, 1024), Image.LANCZOS).save(f"{OUT}/AN5-limi-on-fingers.png")
img.convert("RGB").save(f"{OUT}/AN5-limi-on-fingers-1600.png")
print("saved, text w:", int(total_w), "at", int(x0), int(y0))
