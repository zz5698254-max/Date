"""用 Blender（pip install bpy）渲染內建背景。
用法：python backgrounds.py <輸出資料夾> <解析度> <取樣數> [背景名稱 ...]
構圖是正方形，中間留給人；直式和橫式都從這張裁。"""
import math
import os
import random
import sys

import bpy
from mathutils import Vector


def reset(world=(0.02, 0.02, 0.02), strength=1.0):
    bpy.ops.wm.read_factory_settings(use_empty=True)
    w = bpy.data.worlds.new("w")
    bpy.context.scene.world = w
    w.use_nodes = True
    bg = w.node_tree.nodes.get("Background") or w.node_tree.nodes.new("ShaderNodeBackground")
    bg.inputs[0].default_value = (*world, 1)
    bg.inputs[1].default_value = strength


def camera(loc=(0, -5, 1.4), target=(0, 0, 1.4), lens=45, fstop=None, focus=5.0):
    c = bpy.data.cameras.new("c")
    c.lens = lens
    o = bpy.data.objects.new("c", c)
    o.location = loc
    o.rotation_euler = (Vector(target) - Vector(loc)).to_track_quat("-Z", "Y").to_euler()
    if fstop:
        c.dof.use_dof = True
        c.dof.aperture_fstop = fstop
        c.dof.focus_distance = focus
    bpy.context.collection.objects.link(o)
    bpy.context.scene.camera = o


def light(kind, loc, target, energy, color=(1, 1, 1), size=1.0, spot=40, blend=1.0):
    l = bpy.data.lights.new("l", kind)
    l.energy = energy
    l.color = color
    if kind == "AREA":
        l.size = size
    elif kind == "SPOT":
        l.spot_size = math.radians(spot)
        l.spot_blend = blend
        l.shadow_soft_size = size
    elif kind == "SUN":
        l.angle = size
    o = bpy.data.objects.new("l", l)
    o.location = loc
    o.rotation_euler = (Vector(target) - Vector(loc)).to_track_quat("-Z", "Y").to_euler()
    bpy.context.collection.objects.link(o)
    return o


def material(c1, c2, scale=2.0, detail=8.0, rough=0.8, bump=0.0, bump_scale=30.0, sheen=0.0,
             stretch=(1, 1, 1), contrast=(0.35, 0.65)):
    m = bpy.data.materials.new("m")
    m.use_nodes = True
    n, k = m.node_tree.nodes, m.node_tree.links
    b = next(x for x in n if x.type == "BSDF_PRINCIPLED")
    b.inputs["Roughness"].default_value = rough
    if sheen:
        b.inputs["Sheen Weight"].default_value = sheen
        b.inputs["Sheen Roughness"].default_value = 0.35
    co = n.new("ShaderNodeTexCoord")
    mp = n.new("ShaderNodeMapping")
    mp.inputs["Scale"].default_value = stretch
    k.new(co.outputs["Object"], mp.inputs["Vector"])
    t = n.new("ShaderNodeTexNoise")
    t.inputs["Scale"].default_value = scale
    t.inputs["Detail"].default_value = detail
    t.inputs["Roughness"].default_value = 0.6
    k.new(mp.outputs[0], t.inputs["Vector"])
    r = n.new("ShaderNodeValToRGB")
    r.color_ramp.elements[0].position, r.color_ramp.elements[1].position = contrast
    r.color_ramp.elements[0].color = (*c1, 1)
    r.color_ramp.elements[1].color = (*c2, 1)
    k.new(t.outputs[0], r.inputs[0])
    k.new(r.outputs[0], b.inputs["Base Color"])
    if bump:
        t2 = n.new("ShaderNodeTexNoise")
        t2.inputs["Scale"].default_value = bump_scale
        t2.inputs["Detail"].default_value = 10
        k.new(mp.outputs[0], t2.inputs["Vector"])
        bp = n.new("ShaderNodeBump")
        bp.inputs["Strength"].default_value = bump
        bp.inputs["Distance"].default_value = 0.03
        k.new(t2.outputs[0], bp.inputs["Height"])
        k.new(bp.outputs[0], b.inputs["Normal"])
    return m


def box(loc, dim, mat, bevel=0.0):
    bpy.ops.mesh.primitive_cube_add(size=1, location=loc)
    o = bpy.context.object
    o.scale = dim
    bpy.ops.object.transform_apply(location=False, rotation=False, scale=True)
    if bevel:
        x = o.modifiers.new("b", "BEVEL")
        x.width = bevel
        x.segments = 3
    if mat:
        o.data.materials.append(mat)
    return o


def wall(mat, y=0.0):
    return box((0, y + 0.05, 1.5), (12, 0.1, 9), mat)


def curtain(mat, seed, folds=17, depth=0.16):
    rnd = random.Random(seed)
    nx, nz, w, h = 900, 60, 8.0, 6.5
    ph = [rnd.uniform(0, 6.28) for _ in range(6)]
    verts, faces = [], []
    for j in range(nz + 1):
        z = j / nz
        for i in range(nx + 1):
            u = i / nx
            warp = u + 0.012 * math.sin(6.28 * 3 * u + ph[0]) + 0.008 * math.sin(6.28 * 7 * u + ph[1])
            warp += 0.004 * math.sin(3.0 * z + 9 * u + ph[2])
            a = 6.283 * folds * warp
            y = depth * (math.sin(a) + 0.16 * math.sin(2 * a + ph[3] + 1.2 * z))
            y *= 0.75 + 0.25 * math.sin(6.28 * 2.3 * u + ph[4])
            verts.append(((u - 0.5) * w, y, z * h - 1.4))
    for j in range(nz):
        for i in range(nx):
            a = j * (nx + 1) + i
            faces.append((a, a + 1, a + nx + 2, a + nx + 1))
    me = bpy.data.meshes.new("curtain")
    me.from_pydata(verts, [], faces)
    me.shade_smooth()
    o = bpy.data.objects.new("curtain", me)
    o.data.materials.append(mat)
    bpy.context.collection.objects.link(o)


# ---------- 場景 ----------

def window_light():
    """右側窗戶斜射進來的下午陽光。窗框立在側面，投到牆上就是斜的。"""
    reset((0.55, 0.60, 0.72), 0.10)
    wall(material((0.42, 0.34, 0.27), (0.56, 0.47, 0.38), 1.3, 9, 0.9, 0.35, 14))
    dark = material((0.02, 0.02, 0.02), (0.02, 0.02, 0.02))
    x, y0, y1, z0, z1 = 2.6, -3.0, -0.9, 1.0, 3.5
    parts = []
    for y in (y0, (y0 + y1) / 2, y1):
        parts.append(box((x, y, (z0 + z1) / 2), (0.04, 0.07, z1 - z0), dark))
    for i in range(4):
        parts.append(box((x, (y0 + y1) / 2, z0 + (z1 - z0) * i / 3), (0.04, y1 - y0, 0.06), dark))
    parts.append(box((x, y0 - 5, 2), (0.04, 10, 20), dark))
    parts.append(box((x, y1 + 5, 2), (0.04, 10, 20), dark))
    parts.append(box((x, -2, z1 + 5), (0.04, 12, 10), dark))
    parts.append(box((x, -2, z0 - 5), (0.04, 12, 10), dark))
    for p in parts:
        p.visible_camera = p.visible_diffuse = p.visible_glossy = False
    light("SUN", (3.0, -2.1, 1.35), (0, 0, 0), 11, (1.0, 0.74, 0.48), 0.03)
    light("AREA", (-3.5, -3, 2.5), (0, 0, 1.4), 38, (0.80, 0.88, 1.0), 3)
    camera()


def velvet(c1, c2, warm=(1.0, 0.86, 0.70), seed=3):
    reset((0.01, 0.01, 0.012), 1)
    curtain(material(c1, c2, 1.5, 4, 0.75, 0.12, 160, sheen=0.08), seed)
    light("SPOT", (-1.6, -3.2, 5.2), (-0.1, 0, 1.6), 1300, warm, 0.35, 48, 1.0)
    light("AREA", (3.6, -2.2, 2.2), (0.8, 0, 1.2), 35, (0.70, 0.80, 1.0), 1.5)
    camera()


def velvet_green():
    velvet((0.006, 0.050, 0.036), (0.012, 0.085, 0.060))


def velvet_red():
    velvet((0.090, 0.006, 0.010), (0.150, 0.012, 0.018), seed=8)


def wood_slats():
    reset((0.03, 0.025, 0.02), 1)
    wall(material((0.012, 0.010, 0.009), (0.02, 0.016, 0.013)), 0.10)
    rnd = random.Random(5)
    x = -4.2
    while x < 4.2:
        t = rnd.uniform(0.75, 1.25)
        m = material((0.10 * t, 0.045 * t, 0.018 * t), (0.27 * t, 0.135 * t, 0.060 * t), 5, 10, 0.42, 0.10, 40,
                     stretch=(5, 5, 0.35))
        o = box((x, 0.0, 1.5), (0.085, 0.09, 7), m, 0.006)
        for p in o.data.vertices:
            p.co.z += 0
        o.data.materials[0].node_tree.nodes["Mapping"].inputs["Location"].default_value = (
            rnd.uniform(0, 50), rnd.uniform(0, 50), rnd.uniform(0, 50))
        x += 0.128
    light("AREA", (-2.4, -1.0, 4.4), (-1.0, 0, 1.0), 170, (1.0, 0.72, 0.42), 0.9)
    light("AREA", (2.8, -1.2, 4.2), (1.6, 0, 1.2), 70, (1.0, 0.74, 0.46), 0.8)
    light("AREA", (0, -4.5, 1.5), (0, 0, 1.4), 22, (0.8, 0.87, 1.0), 3)
    camera()


def night_bokeh(path, res):
    """失焦的燈串。直接畫光圈比用路徑追蹤乾淨，所以不走 Blender。"""
    import numpy as np
    from PIL import Image

    rnd = random.Random(12)
    yy, xx = np.mgrid[0:res, 0:res] / res
    img = np.zeros((res, res, 3))
    img += np.array([0.010, 0.010, 0.016]) * (1.3 - yy)[..., None]
    img += np.array([0.060, 0.026, 0.010]) * np.exp(-((xx - 0.5) ** 2 / 0.20 + (yy - 0.42) ** 2 / 0.07))[..., None]
    warm = [(1.0, 0.50, 0.17), (1.0, 0.58, 0.24), (1.0, 0.66, 0.36), (1.0, 0.42, 0.13)]

    def disc(cx, cy, r, c, e):
        x0, x1 = max(0, int((cx - r * 1.2) * res)), min(res, int((cx + r * 1.2) * res) + 1)
        y0, y1 = max(0, int((cy - r * 1.2) * res)), min(res, int((cy + r * 1.2) * res) + 1)
        if x0 >= x1 or y0 >= y1:
            return
        d = np.hypot(xx[y0:y1, x0:x1] - cx, yy[y0:y1, x0:x1] - cy) / r
        edge = np.clip((1.0 - d) / 0.07, 0, 1)
        edge = edge * edge * (3 - 2 * edge)
        img[y0:y1, x0:x1] += (edge * (0.72 + 0.28 * np.clip(d, 0, 1) ** 4))[..., None] * np.array(c) * e

    for s in range(5):
        y0, sag = 0.05 + s * 0.095 + rnd.uniform(-0.02, 0.02), rnd.uniform(0.05, 0.13)
        r, tilt = rnd.uniform(0.018, 0.040), rnd.uniform(-0.06, 0.06)
        n = int(0.30 / r)
        for i in range(-1, n + 2):
            u = i / n
            disc(u + rnd.uniform(-0.01, 0.01), y0 + sag * (1 - (2 * u - 1) ** 2) + tilt * u,
                 r * rnd.uniform(0.9, 1.08), rnd.choice(warm), rnd.choice((0.08, 0.16, 0.30, 0.55, 0.9)))
    for _ in range(34):
        disc(rnd.uniform(0, 1), rnd.uniform(0.58, 0.80), rnd.uniform(0.010, 0.030), rnd.choice(warm),
             rnd.uniform(0.03, 0.16))
    img = 1 - np.exp(-img * 1.5)
    g = np.where(img <= 0.0031308, img * 12.92, 1.055 * img ** (1 / 2.4) - 0.055)
    g += np.random.default_rng(1).normal(0, 0.004, (res, res, 1))
    Image.fromarray((np.clip(g, 0, 1) * 255).astype("uint8")).save(path, quality=92)


def concrete():
    reset((0.5, 0.58, 0.68), 0.10)
    m = material((0.16, 0.165, 0.17), (0.29, 0.29, 0.285), 0.9, 12, 0.85, 0.5, 9, contrast=(0.3, 0.7))
    for i in range(-3, 4):
        for j in range(-2, 4):
            box((i * 1.8 + 0.5, 0.05, j * 1.35 + 0.6), (1.788, 0.1, 1.338), m, 0.006)
    hole = material((0.02, 0.02, 0.02), (0.03, 0.03, 0.03))
    for i in range(-3, 4):
        for j in range(-2, 4):
            for sx in (-0.55, 0.55):
                bpy.ops.mesh.primitive_cylinder_add(radius=0.022, depth=0.01, vertices=32,
                                                    location=(i * 1.8 + 0.5 + sx, -0.002, j * 1.35 + 0.6),
                                                    rotation=(math.pi / 2, 0, 0))
                bpy.context.object.data.materials.append(hole)
    light("AREA", (-3.4, -1.3, 4.6), (0.2, 0, 1.4), 330, (1.0, 0.93, 0.84), 1.2)
    light("AREA", (4, -3, 1), (1, 0, 1), 30, (0.6, 0.75, 1.0), 2)
    camera()


def canvas_backdrop():
    reset((0.02, 0.02, 0.02), 1)
    wall(material((0.070, 0.060, 0.038), (0.200, 0.170, 0.110), 0.85, 5, 0.95, 0.10, 220, contrast=(0.25, 0.75)))
    light("SPOT", (0.5, -4.0, 4.6), (0.1, 0, 1.7), 1100, (1.0, 0.90, 0.76), 0.6, 36, 1.0)
    light("AREA", (-4, -3, 2), (-1, 0, 1), 25, (0.8, 0.88, 1.0), 2)
    camera()


def midnight_blue():
    reset((0.01, 0.015, 0.03), 1)
    wall(material((0.018, 0.036, 0.080), (0.036, 0.066, 0.130), 0.8, 7, 0.9, 0.22, 12, contrast=(0.25, 0.75)))
    light("SPOT", (0.0, -2.6, -0.9), (0.0, 0, 1.7), 520, (0.55, 0.72, 1.0), 0.6, 62, 1.0)
    light("AREA", (3.4, -1.4, 4.0), (1.6, 0, 1.8), 55, (1.0, 0.58, 0.30), 0.8)
    camera()


SCENES = {f.__name__: f for f in (window_light, velvet_green, velvet_red, wood_slats, night_bokeh, concrete,
                                  canvas_backdrop, midnight_blue)}


def main():
    a = sys.argv[1:]
    out, res, spp = os.path.abspath(a[0]), int(a[1]), int(a[2])
    os.makedirs(out, exist_ok=True)
    for name in a[3:] or SCENES:
        if name == "night_bokeh":
            night_bokeh(os.path.join(out, name + ".jpg"), res)
            continue
        SCENES[name]()
        s = bpy.context.scene
        s.render.engine = "CYCLES"
        s.cycles.device = "CPU"
        s.cycles.samples = spp
        s.cycles.use_denoising = True
        s.cycles.max_bounces = 5
        s.render.resolution_x = s.render.resolution_y = res
        s.render.image_settings.file_format = "JPEG"
        s.render.image_settings.quality = 92
        s.view_settings.view_transform = "AgX"
        s.render.filepath = os.path.join(out, name + ".jpg")
        bpy.ops.render.render(write_still=True)


if __name__ == "__main__":
    main()
