"""Pack the Godot bake as little-endian GCTY v1 and a periodic 1 m surface map."""

import argparse
import math
import struct
from pathlib import Path

from PIL import Image, ImageDraw

WIDTH, DEPTH = 4572, 2442
RECORD = struct.Struct("<iiHHHhBBHI")
TRIANGLE = struct.Struct("<IIffffff")


def rasterize(source: Path, records: bytes, target: Path, color_target: Path):
    roads = Image.new("L", (WIDTH, DEPTH), 0)
    urban = Image.new("L", (WIDTH, DEPTH), 202)
    water = Image.new("L", (WIDTH, DEPTH), 0)
    atlas = Image.new("RGBA", (WIDTH, DEPTH), (173, 165, 141, 80))
    color_draw = ImageDraw.Draw(atlas)
    road_draw = ImageDraw.Draw(roads)
    urban_draw = ImageDraw.Draw(urban)
    water_draw = ImageDraw.Draw(water)
    road_layers = {480: 221, 490: 221, 970: 242, 1130: 255, 1260: 182, 1290: 209, 1340: 197}
    # Rail and bridge layers keep their painted colours over the asphalt mask.
    asphalt_layers = {480, 490, 970, 1130}
    polygons = sorted(TRIANGLE.iter_unpack(source.read_bytes()), key=lambda row: row[0])
    for layer, color, ax, az, bx, bz, cx, cz in polygons:
        if layer == 0:
            continue
        rgb = (color >> 24, (color >> 16) & 255, (color >> 8) & 255)
        points = ((ax, az), (bx, bz), (cx, cz))
        x_min, x_max = min(ax, bx, cx), max(ax, bx, cx)
        z_min, z_max = min(az, bz, cz), max(az, bz, cz)
        for dx in (-WIDTH, 0, WIDTH):
            for dz in (-DEPTH, 0, DEPTH):
                if x_max + dx < -WIDTH / 2 or x_min + dx >= WIDTH / 2:
                    continue
                if z_max + dz < -DEPTH / 2 or z_min + dz >= DEPTH / 2:
                    continue
                poly = [(round(x + dx + WIDTH / 2 - 0.5), round(z + dz + DEPTH / 2 - 0.5)) for x, z in points]
                color_draw.polygon(poly, fill=rgb + ((0 if layer in asphalt_layers else 80),))
                if layer in road_layers:
                    road_draw.polygon(poly, fill=road_layers[layer])
                elif layer in {750, 800}:
                    water_draw.polygon(poly, fill=115 if layer == 750 else 255)
                elif layer == 1600:
                    road_draw.polygon(poly, fill=0)
                    urban_draw.polygon(poly, fill=18 if color == 0x89A46CFF else 163)
                elif layer == 1660 and color == 0x7299A3FF:
                    water_draw.polygon(poly, fill=255)
    # The surface-only tiers still see the roof footprints in the same blocks.
    for x_cm, z_cm, w_cm, d_cm, _, bearing, model, flags, _, roof in RECORD.iter_unpack(records):
        if flags & 4 and model not in (46, 47):
            continue
        x = x_cm * 0.01 + WIDTH * 0.5 - 0.5
        z = z_cm * 0.01 + DEPTH * 0.5 - 0.5
        width = w_cm * 0.0046
        depth = d_cm * 0.0046
        angle = math.radians(bearing * 0.01)
        c, s = math.cos(angle), math.sin(angle)
        corners = [(x + w * c + d * s, z - w * s + d * c)
                   for w, d in ((-width, -depth), (width, -depth), (width, depth), (-width, depth))]
        tone = 102 + round(((roof >> 24) * 0.3 + ((roof >> 16) & 255) * 0.6 + ((roof >> 8) & 255) * 0.1) * 0.30)
        left, right = min(p[0] for p in corners), max(p[0] for p in corners)
        top, bottom = min(p[1] for p in corners), max(p[1] for p in corners)
        for dx in (-WIDTH, 0, WIDTH):
            if right + dx < 0 or left + dx >= WIDTH:
                continue
            for dz in (-DEPTH, 0, DEPTH):
                if bottom + dz >= 0 and top + dz < DEPTH:
                    if flags & 4:
                        px, pz = x + dx, z + dz
                        color_draw.ellipse((px - width + 1, pz - depth + 1, px + width + 1, pz + depth + 1),
                                           fill=(90, 113, 74, 80))
                        color_draw.ellipse((px - width, pz - depth, px + width, pz + depth),
                                           fill=(91, 135, 78, 248) if model == 47 else (113, 151, 92, 248))
                    else:
                        poly = [(round(u + dx), round(v + dz)) for u, v in corners]
                        urban_draw.polygon(poly, fill=tone)
                        color_draw.polygon([(u + 1, v + 1) for u, v in poly], fill=(133, 127, 108, 82))
                        color_draw.polygon(poly, fill=(roof >> 24, (roof >> 16) & 255, (roof >> 8) & 255, 255))
    size = (4096, 2048)
    rgb = atlas.convert("RGB").resize(size, Image.Resampling.LANCZOS)
    rgb = rgb.quantize(colors=192, dither=Image.Dither.NONE).convert("RGB")
    # Alpha carries asphalt (0), ground (80), and roofs/trees (248–255).
    alpha = atlas.getchannel("A").resize(size, Image.Resampling.LANCZOS)
    Image.merge("RGBA", rgb.split() + (alpha,)).save(color_target, optimize=True)
    Image.merge("RGB", (roads, urban, water)).save(target, format="PNG", optimize=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("staging", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    records = (args.staging / "records.raw").read_bytes()
    count = len(records) // RECORD.size
    buildings = sum(not (row[7] & 4) for row in RECORD.iter_unpack(records))
    if buildings != 111203:
        raise ValueError(f"Expected 111203 buildings, got {buildings}")
    header = struct.pack("<4sIIIII", b"GCTY", 1, WIDTH, DEPTH, count, buildings)
    (args.output / "tokyo_v1.gcity").write_bytes(header + records)
    rasterize(args.staging / "surfaces.raw", records, args.output / "tokyo_surface_v1.gmask",
              args.output / "tokyo_color_v1.png")


if __name__ == "__main__":
    main()
