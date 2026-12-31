#!/usr/bin/env python3
"""
合成测试：与 Swift 端 StitchEngine 相同的拼接算法逻辑（同常量、同公式）。
生成带固定顶栏/底栏、中间滚动的合成帧序列（含停顿、变速、小幅回滚），
验证：偏移检测、顶/底栏识别、关键帧选择、最终高度与内容正确性、接缝警告。

运行：python3 tests/test_stitch.py
"""
import numpy as np

# ---- 与 Swift StitchEngine 相同的常量 ----
PROFILE_WIDTH = 180
CROP_X0_FRAC = 0.02
CROP_X1_FRAC = 0.96
COL_STEP = 2
FIXED_ROW_DIFF = 6.0
FIXED_ROW_FRACTION = 0.85
BAND_CAP_FRAC = 0.30
BAND_GAP_FRAC = 0.02  # 允许时钟等小块变化造成的间隙（占帧高比例）
PROV_TOP_FRAC = 0.16
PROV_BOTTOM_FRAC = 0.16
KEYFRAME_MIN_FRAC = 0.28
TAIL_MIN_FRAC = 0.08
SEAM_SCORE_WARN = 14.0
SEAM_CONF_WARN = 0.18
SEAM_OVERLAP_WARN_FRAC = 0.92


def make_profile(gray):
    """gray: (H, W) uint8 全图灰度 -> 裁掉左右边缘的剖面 (H, w)。"""
    h, w = gray.shape
    x0 = int(w * CROP_X0_FRAC)
    x1 = int(w * CROP_X1_FRAC)
    return gray[:, x0:x1].astype(np.float32)


def estimate_offset(a, b, top, bottom):
    """估计 b 相对 a 的垂直滚动量（剖面行，正=向下滚）。返回 (offset, best_score, confidence)。"""
    h = a.shape[0]
    mid_top, mid_bot = top, h - bottom
    mid_h = mid_bot - mid_top
    max_shift = int(mid_h * 0.97)
    min_shift = -int(mid_h * 0.5)
    scores = {}
    for d in range(min_shift, max_shift + 1):
        if d >= 0:
            ra = a[mid_top + d:mid_bot, ::COL_STEP]
            rb = b[mid_top:mid_bot - d, ::COL_STEP]
        else:
            ra = a[mid_top:mid_bot + d, ::COL_STEP]
            rb = b[mid_top - d:mid_bot, ::COL_STEP]
        if ra.shape[0] < 20:
            continue
        scores[d] = float(np.mean(np.abs(ra - rb)))
    best_d = min(scores, key=scores.get)
    best = scores[best_d]
    second = min((s for d, s in scores.items() if abs(d - best_d) > 2), default=best + 1)
    conf = max(0.0, min(1.0, (second - best) / (second + 1.0)))
    return best_d, best, conf


def detect_bands(profiles, offsets):
    """profiles: 关键帧剖面列表；offsets: 相邻关键帧偏移。返回 (top, bottom) 剖面行。"""
    h = profiles[0].shape[0]
    pairs = [(profiles[i], profiles[i + 1]) for i, d in enumerate(offsets) if abs(d) >= 8]
    if not pairs:
        return 0, 0
    fixed = np.zeros(h, dtype=bool)
    for y in range(h):
        ok = sum(1 for a, b in pairs
                 if float(np.mean(np.abs(a[y, ::COL_STEP] - b[y, ::COL_STEP]))) <= FIXED_ROW_DIFF)
        fixed[y] = ok >= FIXED_ROW_FRACTION * len(pairs)
    cap = int(h * BAND_CAP_FRAC)
    gap_allow = max(3, int(h * BAND_GAP_FRAC))
    top = 0
    gap = 0
    y = 0
    while y < cap:
        if fixed[y]:
            top = y + 1
            gap = 0
        else:
            gap += 1
            if gap > gap_allow:
                break
        y += 1
    bottom = 0
    gap = 0
    y = h - 1
    while y >= h - cap:
        if fixed[y]:
            bottom = h - y
            gap = 0
        else:
            gap += 1
            if gap > gap_allow:
                break
        y -= 1
    return top, bottom


def make_plan(profiles, frame_h, scale_y, manual_top=None, manual_bottom=None):
    """返回 dict: top_px, bottom_px, height_px, segments[(frame,src_y,h,dst_y)], warnings[str]。
    坐标均为全分辨率像素（合成测试里 scale_y=1，剖面行=像素行）。"""
    h = profiles[0].shape[0]
    prov_top = int(h * PROV_TOP_FRAC)
    prov_bottom = int(h * PROV_BOTTOM_FRAC)
    prov_offsets = [estimate_offset(profiles[i], profiles[i + 1], prov_top, prov_bottom)[0]
                    for i in range(len(profiles) - 1)]
    if manual_top is None:
        top_p, bottom_p = detect_bands(profiles, prov_offsets)
    else:
        top_p = round(manual_top / scale_y)
        bottom_p = round(manual_bottom / scale_y)
    mid_h_p = h - top_p - bottom_p
    offsets, warnings = [], []
    for i in range(len(profiles) - 1):
        d, score, conf = estimate_offset(profiles[i], profiles[i + 1], top_p, bottom_p)
        offsets.append(d)
        if score > SEAM_SCORE_WARN or conf < SEAM_CONF_WARN or d > SEAM_OVERLAP_WARN_FRAC * mid_h_p:
            warnings.append(f"第 {i + 1} 处接缝可能缺失或错位（偏移 {d}，分数 {score:.1f}，置信度 {conf:.2f}）")
    top_px = round(top_p * scale_y)
    bottom_px = round(bottom_p * scale_y)
    mid_h_px = frame_h - top_px - bottom_px
    segments = [(0, 0, top_px + mid_h_px, 0)]  # 首帧：顶栏 + 中间区
    covered_end = mid_h_px  # 内容坐标（不含顶栏）
    pos = 0
    dst = top_px + mid_h_px
    for i, d in enumerate(offsets, start=1):
        pos += round(d * scale_y)
        strip_start_content = max(covered_end, pos)
        strip_end_content = pos + mid_h_px
        if strip_end_content > strip_start_content:
            src_y = top_px + (strip_start_content - pos)
            seg_h = strip_end_content - strip_start_content
            segments.append((i, src_y, seg_h, dst))
            dst += seg_h
            covered_end = strip_end_content
    segments.append((len(profiles) - 1, frame_h - bottom_px, bottom_px, dst))
    return {"top_px": top_px, "bottom_px": bottom_px, "height_px": dst + bottom_px,
            "segments": segments, "warnings": warnings, "offsets": offsets}


class KeyframeSelector:
    """与 Swift FrameCollector 相同的关键帧选择逻辑（剖面层）。"""

    def __init__(self):
        self.keyframes = []       # 剖面
        self.total = 0
        self.last_profile = None
        self.prov_top = self.prov_bottom = 0

    def ingest(self, profile, force=False):
        self.total += 1
        h = profile.shape[0]
        self.prov_top = int(h * PROV_TOP_FRAC)
        self.prov_bottom = int(h * PROV_BOTTOM_FRAC)
        prov_mid = h - self.prov_top - self.prov_bottom
        self.last_profile = profile
        if force or not self.keyframes:
            self.keyframes.append(profile)
            return True
        d, score, conf = estimate_offset(self.keyframes[-1], profile,
                                         self.prov_top, self.prov_bottom)
        if d >= KEYFRAME_MIN_FRAC * prov_mid:
            self.keyframes.append(profile)
            return True
        return False

    def finalize(self):
        if self.keyframes and self.last_profile is not None and self.last_profile is not self.keyframes[-1]:
            h = self.last_profile.shape[0]
            prov_mid = h - self.prov_top - self.prov_bottom
            d, _, _ = estimate_offset(self.keyframes[-1], self.last_profile,
                                      self.prov_top, self.prov_bottom)
            if d >= TAIL_MIN_FRAC * prov_mid:
                self.keyframes.append(self.last_profile)
        return self.keyframes


# ---------------- 合成数据 ----------------
def build_synthetic(seed=7):
    rng = np.random.default_rng(seed)
    W, H = PROFILE_WIDTH, 800
    TOP, BOTTOM = 110, 90           # 真实顶/底栏高度（剖面行=像素）
    CONTENT_H = 4200                # 中间内容总高
    # 内容：每行一个可辨识的灰度图案（行号编码 + 随机纹理），保证行匹配唯一
    content = np.zeros((CONTENT_H, W), dtype=np.uint8)
    for y in range(CONTENT_H):
        base = (y * 37) % 200 + 28
        tex = rng.integers(0, 40, size=W)
        content[y] = np.clip(base + tex + ((np.arange(W) + y) % 17), 0, 255)
    # 顶栏：固定图案，含一个会变的“时钟”小块（每帧不同）
    top_bar = np.tile(np.linspace(40, 90, W).astype(np.uint8), (TOP, 1))
    top_bar[20:44, :] = 200
    bottom_bar = np.tile(np.linspace(160, 210, W).astype(np.uint8), (BOTTOM, 1))
    bottom_bar[10:34, :] = 60
    mid_h = H - TOP - BOTTOM

    def frame(scroll, tick):
        f = np.zeros((H, W), dtype=np.uint8)
        f[:TOP] = top_bar
        f[28:36, 130:160] = 30 + ((tick // 6) % 5) * 40   # 时钟变化
        f[TOP:H - BOTTOM] = content[scroll:scroll + mid_h]
        f[H - BOTTOM:] = bottom_bar
        # 右侧滚动条（会移动，应被剖面裁剪排除）
        bar_y = TOP + int((scroll / CONTENT_H) * mid_h)
        f[bar_y:bar_y + 60, W - 4:] = 20
        return f

    # 滚动轨迹：变速 + 停顿 + 小幅回滚，最终停在内容底部附近
    scrolls = [0, 0, 0, 60, 150, 260, 260, 260, 430, 640, 900, 1150, 1330,
               1300, 1280, 1500, 1780, 2050, 2300, 2520, 2750, 2980, 3200,
               3400, 3550, 3550, 3600]  # 3600 = CONTENT_H - mid_h，到底
    frames = [frame(s, i) for i, s in enumerate(scrolls)]
    return frames, scrolls, TOP, BOTTOM, CONTENT_H, H


def main():
    frames, scrolls, TOP, BOTTOM, CONTENT_H, H = build_synthetic()
    profiles = [make_profile(f) for f in frames]
    sel = KeyframeSelector()
    for p in profiles:
        sel.ingest(p)
    keyframes = sel.finalize()
    print(f"总帧数 {sel.total}，关键帧 {len(keyframes)}")
    assert 4 <= len(keyframes) <= 20, "关键帧数量不合理"

    plan = make_plan(keyframes, H, scale_y=1.0)
    print(f"识别顶栏 {plan['top_px']}（真实 {TOP}），底栏 {plan['bottom_px']}（真实 {BOTTOM}）")
    print(f"相邻关键帧偏移 {plan['offsets']}")
    print(f"长图高度 {plan['height_px']}，期望 {TOP + CONTENT_H + BOTTOM}")
    print(f"接缝警告 {plan['warnings']}")
    assert abs(plan["top_px"] - TOP) <= 4, "顶栏识别误差过大"
    assert abs(plan["bottom_px"] - BOTTOM) <= 4, "底栏识别误差过大"
    assert abs(plan["height_px"] - (TOP + CONTENT_H + BOTTOM)) <= 6, "最终高度不正确"
    assert not plan["warnings"], "正常滚动不应有接缝警告"

    # 内容正确性：按 segments 拼出长图，中间区应与原始内容逐行一致（容忍时钟/滚动条列）
    # 需要知道每个关键帧对应的真实 scroll：用偏移累计反推并与轨迹比对太脆弱，
    # 改为检查拼接图中间区每一行都能在原始内容中找到且行序单调。
    # 这里直接重建：关键帧来自 frames 子集，按对象 id 找回 scroll。
    id2scroll = {id(p): s for p, s in zip(profiles, scrolls)}
    kf_scrolls = [id2scroll[id(p)] for p in keyframes]
    print(f"关键帧真实滚动位置 {kf_scrolls}")
    # 偏移估计 vs 真实差
    for i, d in enumerate(plan["offsets"]):
        real = kf_scrolls[i + 1] - kf_scrolls[i]
        assert abs(d - real) <= 2, f"第 {i} 段偏移估计 {d} vs 真实 {real}"
    print("偏移估计全部准确（误差 ≤2 行）")

    # 拼图逐行校验
    stitched = np.zeros((plan["height_px"], PROFILE_WIDTH), dtype=np.uint8)
    kf_frames = [frames[scrolls.index(s)] if False else None for s in kf_scrolls]
    # 按 id 找回原始帧
    id2frame = {id(p): f for p, f in zip(profiles, frames)}
    kf_frames = [id2frame[id(p)] for p in keyframes]
    for fi, src_y, seg_h, dst_y in plan["segments"]:
        stitched[dst_y:dst_y + seg_h] = kf_frames[fi][src_y:src_y + seg_h]
    mid = stitched[plan["top_px"]:plan["top_px"] + CONTENT_H, 10:160]
    # 与真实内容比对（重建内容需同 seed，简单做法：检查相邻行差分模式存在于任一帧中间区）
    # 更直接：中间区高度应等于 CONTENT_H，且首尾行与首/末帧中间区首尾行一致
    assert mid.shape[0] == CONTENT_H
    first_mid_first_row = kf_frames[0][TOP, 10:160]
    last_mid_last_row = kf_frames[-1][H - BOTTOM - 1, 10:160]
    assert np.array_equal(mid[0], first_mid_first_row), "长图中间区首行不对"
    assert np.array_equal(mid[-1], last_mid_last_row), "长图中间区末行不对"
    print("拼接内容首尾行校验通过，中间区高度 = 内容总高")

    # 滑太快场景：两帧之间跳过一整屏以上，应产生接缝警告
    fast = [make_profile(frames[0])]
    # 构造 scroll=2000 的帧（与首帧无重叠）
    frames2, _, _, _, _, _ = build_synthetic()
    # frames 里最大 scroll 3600，与 0 无重叠
    fast.append(make_profile(frames2[-1]))
    plan_fast = make_plan(fast, H, scale_y=1.0)
    print(f"滑太快场景警告：{plan_fast['warnings']}")
    assert plan_fast["warnings"], "无重叠时应给出接缝警告"

    # 多截图场景：等距截图直接拼接（force 关键帧）
    shots = [profiles[i] for i in (0, 10, 17, 23)]  # scroll 0/900/2050/3400，间距过大改用下面
    shots_idx = [0, 8, 10, 12, 16, 18, 20, 22, 23, 26]  # scroll 0..3600，相邻重叠充足
    shots = [profiles[i] for i in shots_idx]
    plan_shots = make_plan(shots, H, scale_y=1.0)
    expect = TOP + (3600 + (H - TOP - BOTTOM)) + BOTTOM
    print(f"多截图拼接高度 {plan_shots['height_px']}，期望约 {expect}，警告 {plan_shots['warnings']}")
    assert abs(plan_shots["height_px"] - expect) <= 6

    print("\n全部合成测试通过 ✅")


if __name__ == "__main__":
    main()
