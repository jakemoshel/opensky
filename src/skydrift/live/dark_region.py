"""Find a well-defined, mostly solid dark rectangle in the current screenshot."""

from collections import deque
from io import BytesIO

from PIL import Image

from ..types import Frame


def dark_rectangle(frame: Frame) -> tuple[int, int, int, int] | None:
    with Image.open(BytesIO(frame.jpeg)) as original:
        image = original.convert("L")
        image.thumbnail((96, 96))
    width, height = image.size
    dark = {i for i, value in enumerate(image.tobytes()) if value < 32}
    matches = []
    while dark:
        start = dark.pop()
        queue = deque([start])
        x0 = x1 = start % width
        y0 = y1 = start // width
        count = 0
        while queue:
            pixel = queue.popleft()
            count += 1
            y, x = divmod(pixel, width)
            x0, x1 = min(x0, x), max(x1, x)
            y0, y1 = min(y0, y), max(y1, y)
            for xx, yy in ((x-1,y),(x+1,y),(x,y-1),(x,y+1)):
                idx = yy * width + xx
                if 0 <= xx < width and 0 <= yy < height and idx in dark:
                    dark.remove(idx)
                    queue.append(idx)
        area = (x1 - x0 + 1) * (y1 - y0 + 1)
        if (x1-x0 >= 6 and y1-y0 >= 6 and 0.025 <= area/(width*height) <= 0.8
                and count / area >= 0.82):
            matches.append((area, x0, y0, x1 + 1, y1 + 1))
    matches.sort(reverse=True)
    if not matches or (len(matches) > 1 and matches[1][0] >= matches[0][0] * 0.65):
        return None
    _, x0, y0, x1, y1 = matches[0]
    left, top = x0 * frame.width // width, y0 * frame.height // height
    return left, top, x1 * frame.width // width - left, y1 * frame.height // height - top
