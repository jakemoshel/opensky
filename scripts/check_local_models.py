"""Compare live System One servers with MLX candidates on ports 18000 and 18001."""
import base64
import io
import json
import statistics
import time
import urllib.request

from PIL import Image, ImageDraw


def post(port, body, endpoint="systemone"):
    request = urllib.request.Request(f"http://127.0.0.1:{port}/v1/{endpoint}", json.dumps(body).encode(),
                                     {"Content-Type": "application/json"})
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)


def sample(i, vision):
    options = ["Mail", "Calendar", "Terminal", "Chrome"]
    task = ["read my inbox", "view appointments", "run a shell command", "browse the web",
            "compose an email", "check tomorrow's meetings", "use zsh", "open a browser"][i % 8]
    body = {"state": task, "questions": {"app": {"type": "choice", "instructions": "Which app should I use?",
                                                 "criteria": dict.fromkeys(options, "")}}}
    if vision:
        image = Image.new("RGB", (480, 320), "white")
        draw = ImageDraw.Draw(image)
        for j, name in enumerate(options):
            draw.text((30, 25 + j * 65), name, fill="black", font_size=24)
        if i >= 8:
            draw.rectangle((20, 18 + i % 4 * 65, 180, 58 + i % 4 * 65), outline="red", width=3)
            body["state"] = "Identify the app outlined in red"
        buf = io.BytesIO()
        image.save(buf, "JPEG")
        body["images"] = ["data:image/jpeg;base64," + base64.b64encode(buf.getvalue()).decode()]
    return body


def compare(port):
    times = [[], []]
    changes = []
    delta = 0
    for i in range(-2, 24):
        body = sample(i % 12, port == 8001)
        answers = {}
        for j in (i % 2, 1 - i % 2):
            start = time.perf_counter()
            answers[j] = post(port + j * 10000, body)["answers"]["app"]
            if i >= 0:
                times[j].append((time.perf_counter() - start) * 1000)
        a, b = answers[0], answers[1]
        if a["choice"] != b["choice"]:
            changes.append(i)
        delta = max(delta, max(abs(v - b["probabilities"][k]) for k, v in a["probabilities"].items()))
    print(port, "changed", changes, "max delta", round(delta, 4), "median/p95 ms",
          [(round(statistics.median(t), 1), round(sorted(t)[-2], 1)) for t in times], flush=True)
    return not changes


if __name__ == "__main__":
    results = [compare(p) for p in (8000, 8001)]
    for text in ("circle", "circle search", "open mail"):
        body = {"text": text, "candidates": ["Search", "Mail"]}
        results.append(post(8001, body, "timing") == post(18001, body, "timing"))
    if not all(results):
        raise SystemExit("Decision mismatch")
