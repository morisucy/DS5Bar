#!/usr/bin/env python3
import json
import os
import shutil
import subprocess
from pathlib import Path
from PIL import Image, ImageChops, ImageDraw, ImageFilter

BASE = Path(__file__).resolve().parent
ASSETS = BASE / "assets"
LIGHT_RAW = ASSETS / "icon_light_raw.jpg"
DARK_RAW = ASSETS / "icon_dark_raw.jpg"

CANVAS = 1024
ICON_SIZE = 824
SUPERSAMPLE = 4


def make_squircle_mask(size: int, exponent: float = 4.6) -> Image.Image:
    """Create a continuous-curve macOS squircle alpha mask using 4x supersampling."""
    hi = size * SUPERSAMPLE
    # Compute analytically with Pillow/Python bytes for crisp anti-aliasing
    half = (hi - 1) / 2.0
    inv_half = 1.0 / (hi / 2.0)
    # Precompute |x|^p and |y|^p tables
    coords = [abs((i - half) * inv_half) ** exponent for i in range(hi)]
    buf = bytearray(hi * hi)
    offset = 0
    for y_pow in coords:
        # Row-wise scan
        if y_pow >= 1.0:
            offset += hi
            continue
        for x_pow in coords:
            if x_pow + y_pow <= 1.0:
                buf[offset] = 255
            offset += 1
    mask_hi = Image.frombytes("L", (hi, hi), bytes(buf))
    return mask_hi.resize((size, size), Image.Resampling.LANCZOS)


def compose_macos_icon(raw_path: Path, out_path: Path, mask: Image.Image, rim_alpha: int, subject_scale: float = 1.0) -> None:
    """Mask raw 1:1 artwork into a centered 824x824 squircle on a 1024x1024 transparent canvas."""
    src_orig = Image.open(raw_path).convert("RGBA")
    if subject_scale < 0.999:
        # Sample solid corner color to cleanly pad the outer margin while keeping solid-color uniformity
        bg_color = src_orig.getpixel((12, 12))
        scaled_size = int(round(ICON_SIZE * subject_scale))
        inner = src_orig.resize((scaled_size, scaled_size), Image.Resampling.LANCZOS)
        src = Image.new("RGBA", (ICON_SIZE, ICON_SIZE), bg_color)
        pad = (ICON_SIZE - scaled_size) // 2
        src.paste(inner, (pad, pad))
    else:
        src = src_orig.resize((ICON_SIZE, ICON_SIZE), Image.Resampling.LANCZOS)

    masked = Image.new("RGBA", (ICON_SIZE, ICON_SIZE), (0, 0, 0, 0))
    masked.paste(src, (0, 0), mask)

    if rim_alpha > 0:
        rim_outer = mask
        rim_inner_raw = mask.resize((ICON_SIZE - 4, ICON_SIZE - 4), Image.Resampling.LANCZOS)
        rim_inner = Image.new("L", (ICON_SIZE, ICON_SIZE), 0)
        rim_inner.paste(rim_inner_raw, (2, 2))
        rim_band = ImageChops.subtract(rim_outer, rim_inner)
        grad = Image.new("L", (ICON_SIZE, ICON_SIZE), 0)
        gdraw = ImageDraw.Draw(grad)
        for y in range(ICON_SIZE):
            val = int(rim_alpha * max(0.18, 1.0 - (y / float(ICON_SIZE)) * 0.78))
            gdraw.line([(0, y), (ICON_SIZE, y)], fill=val)
        rim_alpha_img = ImageChops.multiply(rim_band, grad)
        rim_layer = Image.new("RGBA", (ICON_SIZE, ICON_SIZE), (255, 255, 255, 0))
        rim_layer.putalpha(rim_alpha_img)
        masked = Image.alpha_composite(masked, rim_layer)

    # Subtle standard macOS icon shadow on 1024x1024 canvas
    offset_xy = (CANVAS - ICON_SIZE) // 2
    shadow_alpha = Image.new("L", (CANVAS, CANVAS), 0)
    shadow_alpha.paste(mask, (offset_xy, offset_xy + 14))
    shadow_alpha = shadow_alpha.filter(ImageFilter.GaussianBlur(radius=20))
    shadow_alpha = shadow_alpha.point(lambda p: int(p * 0.22))
    shadow_layer = Image.new("RGBA", (CANVAS, CANVAS), (0, 0, 0, 0))
    shadow_layer.putalpha(shadow_alpha)

    canvas = Image.new("RGBA", (CANVAS, CANVAS), (0, 0, 0, 0))
    canvas = Image.alpha_composite(canvas, shadow_layer)
    canvas.paste(masked, (offset_xy, offset_xy), masked)
    canvas.save(out_path, "PNG")


def build_iconset_and_icns(light_png: Path) -> None:
    iconset = ASSETS / "AppIcon.iconset"
    if iconset.exists():
        shutil.rmtree(iconset)
    iconset.mkdir(parents=True)

    light_img = Image.open(light_png).convert("RGBA")
    specs = [
        ("icon_16x16.png", 16),
        ("icon_16x16@2x.png", 32),
        ("icon_32x32.png", 32),
        ("icon_32x32@2x.png", 64),
        ("icon_128x128.png", 128),
        ("icon_128x128@2x.png", 256),
        ("icon_256x256.png", 256),
        ("icon_256x256@2x.png", 512),
        ("icon_512x512.png", 512),
        ("icon_512x512@2x.png", 1024),
    ]
    for name, px in specs:
        resized = light_img if px == 1024 else light_img.resize((px, px), Image.Resampling.LANCZOS)
        resized.save(iconset / name, "PNG")

    icns_out = ASSETS / "AppIcon.icns"
    subprocess.run(["iconutil", "-c", "icns", str(iconset), "-o", str(icns_out)], check=True)
    print(f"Generated {icns_out}")


def main() -> None:
    print("Generating squircle mask...")
    mask = make_squircle_mask(ICON_SIZE)
    light_png = ASSETS / "AppIcon-Light.png"
    dark_png = ASSETS / "AppIcon-Dark.png"

    print("Composing Light icon...")
    compose_macos_icon(LIGHT_RAW, light_png, mask, rim_alpha=0, subject_scale=0.87)
    print("Composing Dark icon...")
    compose_macos_icon(DARK_RAW, dark_png, mask, rim_alpha=0, subject_scale=1.0)

    build_iconset_and_icns(light_png)
    print("Done!")


if __name__ == "__main__":
    main()
