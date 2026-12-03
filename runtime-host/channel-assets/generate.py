#!/usr/bin/env python3
"""Generate the per-channel HSL runtime icons.

One shared source of truth: the golden Spire icon in
`runtime-host/AppScope/resources/base/media/app_icon.png` (the Launcher icon), so
the whole suite looks related. Each runtime channel gets

    channel-assets/<channel>/app_icon.png    512x512, desktop / app manager
    channel-assets/<channel>/startIcon.png   144x144, splash window icon

with a channel-coloured rim frame plus a bottom banner (`AOT` / `CLR` / `BETA`)
that stays legible at 48–64 px in the taskbar.

Usage (Pillow is the only dependency):

    py -3 -m pip install pillow      # or: uv run --with pillow python generate.py
    py -3 runtime-host/channel-assets/generate.py

`scripts/build_runtime_hap.py` copies the result into the hvigor project, so the
generated PNGs are committed and can be inspected before a build.
"""
from __future__ import annotations

import sys
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

HERE = Path(__file__).resolve().parent
APP_ICON = HERE.parent / "AppScope" / "resources" / "base" / "media" / "app_icon.png"
FONT_CANDIDATES = [
    "C:/Windows/Fonts/segoeuib.ttf",   # Segoe UI Bold
    "C:/Windows/Fonts/bahnschrift.ttf",
    "C:/Windows/Fonts/arialbd.ttf",
    "/System/Library/Fonts/Supplemental/Arial Bold.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
]

APP_SIZE = 512
START_SIZE = 144

CHANNELS: dict[str, dict] = {
    # label on the banner, rim + glow colour, banner gradient, banner border
    "aot": {
        "label": "AOT",
        "accent": (34, 168, 216),      # #22A8D8
        "banner": ((11, 79, 108), (20, 122, 166)),  # #0B4F6C -> #147AA6
        "border": (255, 255, 255),
    },
    "coreclr": {
        "label": "CLR",
        "accent": (155, 93, 229),      # #9B5DE5
        "banner": ((76, 29, 149), (124, 58, 237)),  # #4C1D95 -> #7C3AED
        "border": (255, 255, 255),
    },
    "beta": {
        "label": "BETA",
        "accent": (242, 169, 59),      # #F2A93B
        "banner": ((122, 74, 11), (199, 126, 21)),  # #7A4A0B -> #C77E15
        "border": (255, 255, 255),
    },
}


def load_font(size: int) -> ImageFont.FreeTypeFont:
    for cand in FONT_CANDIDATES:
        p = Path(cand)
        if p.is_file():
            return ImageFont.truetype(str(p), size)
    raise SystemExit("no bold TrueType font found; add one to FONT_CANDIDATES")


def vertical_gradient(size: tuple[int, int], top: tuple[int, int, int],
                      bottom: tuple[int, int, int]) -> Image.Image:
    w, h = size
    grad = Image.new("RGB", (1, h))
    px = grad.load()
    for y in range(h):
        t = y / max(1, h - 1)
        px[0, y] = (
            round(top[0] + (bottom[0] - top[0]) * t),
            round(top[1] + (bottom[1] - top[1]) * t),
            round(top[2] + (bottom[2] - top[2]) * t),
        )
    return grad.resize((w, h), Image.BILINEAR)


def fit_font(label: str, max_width: int, start: int
             ) -> tuple[ImageFont.FreeTypeFont, int, int]:
    size = start
    while size > 24:
        font = load_font(size)
        box = font.getbbox(label)
        if (box[2] - box[0]) <= max_width:
            return font, box[2] - box[0], box[3] - box[1]
        size -= 4
    font = load_font(24)
    box = font.getbbox(label)
    return font, box[2] - box[0], box[3] - box[1]


def render(spec: dict, size: int = APP_SIZE) -> Image.Image:
    base = Image.open(APP_ICON).convert("RGB")
    img = base.resize((size, size), Image.LANCZOS)

    accent = spec["accent"]
    label: str = spec["label"]
    margin = round(size * 0.035)
    frame_w = max(6, round(size / 36))       # ~14 px at 512
    radius = round(size * 0.19)

    # Channel color halo just inside the frame: tints the icon without touching
    # the artwork, and survives downscaling (reads as a coloured edge).
    glow = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    gd = ImageDraw.Draw(glow)
    ring = round(size * 0.075)
    gd.rounded_rectangle(
        (margin + frame_w, margin + frame_w, size - margin - frame_w, size - margin - frame_w),
        radius=radius - frame_w, outline=accent + (90,), width=ring)
    img = Image.alpha_composite(img.convert("RGBA"), glow)

    draw = ImageDraw.Draw(img)

    # Bottom banner (~28% of the height) with a gradient, crisp border, label.
    # Keep it strictly inside the rim frame, otherwise the frame stroke (drawn
    # last) clips the banner's white border at the corners.
    inset = margin + frame_w + max(2, round(size * 0.004))
    bx0 = inset
    bx1 = size - inset
    bh = round(size * 0.245)
    by1 = size - inset - round(size * 0.008)
    by0 = by1 - bh
    banner_radius = bh // 2

    grad = vertical_gradient((bx1 - bx0, bh), spec["banner"][0], spec["banner"][1])
    mask = Image.new("L", (bx1 - bx0, bh), 0)
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, bx1 - bx0 - 1, bh - 1),
                                           radius=banner_radius, fill=255)
    img.paste(grad, (bx0, by0), mask)

    border_w = max(3, round(size / 120))     # 4 px at 512
    draw.rounded_rectangle((bx0, by0, bx1, by1), radius=banner_radius,
                           outline=spec["border"], width=border_w)

    # Auto-fit the label: 130 px for 3 letters at 512, less for BETA.
    max_text = (bx1 - bx0) - round(bh * 0.9)
    font, tw, th = fit_font(label, max_text, round(size * 0.26))
    cx = (bx0 + bx1) // 2
    cy = (by0 + by1) // 2
    # 1 px outline keeps the glyphs crisp against the gradient.
    draw.text((cx, cy), label, font=font, fill=(255, 255, 255), anchor="mm",
              stroke_width=max(1, size // 256), stroke_fill=spec["banner"][0])

    # Rim frame last so it stays perfectly sharp.
    draw.rounded_rectangle((margin, margin, size - margin, size - margin),
                           radius=radius, outline=accent, width=frame_w)

    return img.convert("RGB")


def main() -> int:
    if not APP_ICON.is_file():
        sys.exit(f"!! base icon missing: {APP_ICON}")
    for channel, spec in CHANNELS.items():
        out_dir = HERE / channel
        out_dir.mkdir(parents=True, exist_ok=True)
        big = render(spec, APP_SIZE)
        small = big.resize((START_SIZE, START_SIZE), Image.LANCZOS)

        app_path = out_dir / "app_icon.png"
        start_path = out_dir / "startIcon.png"
        big.save(app_path, optimize=True, compress_level=9)
        small.save(start_path, optimize=True, compress_level=9)
        print(f"  {channel}: {app_path.name} {big.size[0]}x{big.size[1]} "
              f"{app_path.stat().st_size / 1024:.0f} KB, "
              f"{start_path.name} {small.size[0]}x{small.size[1]} "
              f"{start_path.stat().st_size / 1024:.0f} KB "
              f"(label={spec['label']})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
