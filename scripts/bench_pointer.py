#!/usr/bin/env python3
"""Reproduce the production AX center -> screenshot pixel -> desktop point round trip."""

import math

from oxearth.server.ws_brain import _format_compact_elements, _map_image_point_to_screen


DISPLAYS = (
    ("MacBook Retina", (1512, 982), (1280, 831), (0, 0)),
    ("4K", (3840, 2160), (3840, 2160), (0, 0)),
    ("Ultrawide", (3440, 1440), (3440, 1440), (0, 0)),
    ("Left secondary", (1920, 1080), (1920, 1080), (-1920, 0)),
)


def samples(size, shot_size):
    # Include both sides of every image-pixel boundary and the display edges.
    points = {0.0, size - 1.0}
    for pixel in range(shot_size + 1):
        boundary = pixel * size / shot_size
        points.update(x for x in (boundary - 1e-6, boundary, boundary + 1e-6) if 0 <= x <= size - 1)
    return sorted(points)


def maximum_error(size, shot, origin):
    width, height = size
    sw, sh = shot
    ox, oy = origin
    frame = {
        "screen_width": width, "screen_height": height,
        "image_width": sw, "image_height": sh,
        "display_origin_x": ox, "display_origin_y": oy,
    }

    def round_trip(x, y):
        target = {"id": "#1", "role": "AXButton", "frame": {"x": x, "y": y, "w": 0, "h": 0}}
        (compact,) = _format_compact_elements([target], frame)
        px, py = map(int, compact.rsplit("@", 1)[1].split(","))
        mapped = _map_image_point_to_screen(px, py, frame)
        assert ox <= mapped[0] <= ox + width - 1 and oy <= mapped[1] <= oy + height - 1
        return mapped

    # Both production transforms are separable, so combine the worst x and y
    # errors without traversing the Cartesian product of every screen pixel.
    xs, ys = samples(width, sw), samples(height, sh)
    dx, x = max((abs(round_trip(ox + x, oy)[0] - (ox + x)), x) for x in xs)
    dy, y = max((abs(round_trip(ox, oy + y)[1] - (oy + y)), y) for y in ys)
    measured = math.dist((ox + x, oy + y), round_trip(ox + x, oy + y))
    assert math.isclose(measured, math.hypot(dx, dy), abs_tol=1e-9)
    return measured, len(xs) + len(ys)


def main():
    print(f"{'Display':<17} {'Points':>11} {'Screenshot':>12} {'Origin':>13} {'Probe count':>12} {'Max error':>12}")
    maximum = 0.0
    for name, points, shot, origin in DISPLAYS:
        error, sample_count = maximum_error(points, shot, origin)
        maximum = max(maximum, error)
        print(f"{name:<17} {f'{points[0]}×{points[1]}':>11} {f'{shot[0]}×{shot[1]}':>12} "
              f"{f'{origin[0]},{origin[1]}':>13} {sample_count:>12,} {error:>9.6f} pt")
    passed = maximum <= 1.0
    print(f"{'PASS' if passed else 'FAIL'} bench-pointer: max round-trip error {maximum:.6f} pt (limit 1.000000 pt)")
    return 0 if passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
