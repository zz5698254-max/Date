"""畫 App 圖示：斜射窗光裡的音孔和琴弦。用法：python icon.py <輸出.png>"""
import sys

import numpy as np
from PIL import Image

N, SS = 1024, 2
n = N * SS
y, x = np.mgrid[0:n, 0:n] / n
def aa(d): return np.clip(0.5 - d * n / 1.5, 0, 1)[..., None]
img = np.array([0.115, 0.082, 0.062]) * (1.25 - 0.7 * y)[..., None]
glow = np.exp(-(((x - 0.62) ** 2 + (y - 0.36) ** 2) / 0.16))[..., None]
img = img + glow * np.array([0.50, 0.27, 0.10])
r = np.hypot(x - 0.5, y - 0.5)
for radius, width, c, a in ((0.335, 0.011, (0.98, 0.83, 0.58), 0.95), (0.306, 0.004, (0.98, 0.83, 0.58), 0.65)):
    img = img + (np.array(c) - img) * aa(np.abs(r - radius) - width) * a
img = img + (np.array([0.028, 0.018, 0.014]) - img) * aa(r - 0.285)
for i in range(6):
    cx = 0.5 + (i - 2.5) * 0.062
    w = 0.0052 - i * 0.00052
    lit = (0.62 + 0.38 * np.exp(-((y - 0.40) ** 2) / 0.05))[..., None]
    img = img + (np.array([1.0, 0.90, 0.72]) * lit - img) * aa(np.abs(x - cx) - w)
img = (np.clip(img, 0, 1) * 255).astype("uint8")
Image.fromarray(img).resize((N, N), Image.LANCZOS).save(sys.argv[1])
