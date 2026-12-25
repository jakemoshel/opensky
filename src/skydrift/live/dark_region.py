"""Find a well-defined, mostly solid dark rectangle in the current screenshot."""

from io import BytesIO

from PIL import Image

from ..types import Frame

_DARK_LUT = [1 if v < 32 else 0 for v in range(256)]


def dark_rectangle(frame: Frame) -> tuple[int, int, int, int] | None:
    with Image.open(BytesIO(frame.jpeg)) as original:
        ow, oh = original.size
        long_edge = max(ow, oh)
        if long_edge <= 96:
            target = (ow, oh)
        else:
            scale = 96 / long_edge
            target = (max(1, round(ow * scale)), max(1, round(oh * scale)))
        original.draft("L", target)
        image = original if original.mode == "L" else original.convert("L")
        if image.size != target:
            image = image.resize(target, Image.Resampling.BILINEAR, reducing_gap=2.0)
        width, height = image.size
        grid = bytearray(image.point(_DARK_LUT).tobytes())
    total = width * height
    matches = []
    idx = 0
    while True:
        start = grid.find(1, idx)
        if start == -1:
            break
        idx = start + 1
        grid[start] = 0
        stack = [start]
        x0 = x1 = start % width
        y0 = y1 = start // width
        count = 0
        while stack:
            pixel = stack.pop()
            count += 1
            y = pixel // width
            x = pixel - y * width
            if x < x0:
                x0 = x
            elif x > x1:
                x1 = x
            if y < y0:
                y0 = y
            elif y > y1:
                y1 = y
            if x > 0:
                n = pixel - 1
                if grid[n]:
                    grid[n] = 0
                    stack.append(n)
            if x + 1 < width:
                n = pixel + 1
                if grid[n]:
                    grid[n] = 0
                    stack.append(n)
            if y > 0:
                n = pixel - width
                if grid[n]:
                    grid[n] = 0
                    stack.append(n)
            if y + 1 < height:
                n = pixel + width
                if grid[n]:
                    grid[n] = 0
                    stack.append(n)
        area = (x1 - x0 + 1) * (y1 - y0 + 1)
        if (x1 - x0 >= 6 and y1 - y0 >= 6 and 0.025 <= area / total <= 0.8
                and count / area >= 0.82):
            matches.append((area, x0, y0, x1 + 1, y1 + 1))
    matches.sort(reverse=True)
    if not matches or (len(matches) > 1 and matches[1][0] >= matches[0][0] * 0.65):
        return None
    _, x0, y0, x1, y1 = matches[0]
    left, top = x0 * frame.width // width, y0 * frame.height // height
    return left, top, x1 * frame.width // width - left, y1 * frame.height // height - top
