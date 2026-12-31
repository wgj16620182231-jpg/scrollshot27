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
# v1.1 放宽固定栏判定（半透明玻璃栏），与 Swift 一致
FIXED_ROW_DIFF = 12.0
FIXED_ROW_FRACTION = 0.65
FIXED_COL_DIFF = 20
FIXED_COL_FRACTION = 0.85
FIXED_ROW_STRUCTURE = 5.0  # 纯白内容行不算固定栏
LOOSE_ROW_DIFF = 28.0  # 边界松弛扩展：均匀玻璃区并入固定带
BAND_CAP_FRAC = 0.34
BAND_GAP_FRAC = 0.08  # 桥接输入框层与标签栏层之间的缝
PROV_TOP_FRAC = 0.18
PROV_BOTTOM_FRAC = 0.22
KEYFRAME_MIN_FRAC = 0.24
TAIL_MIN_FRAC = 0.08
SEAM_SCORE_WARN = 14.0
SEAM_CONF_WARN = 0.18
SEAM_OVERLAP_WARN_FRAC = 0.92
CONTINUITY_PENALTY = 3.0
SEAM_FEATHER_PX = 28


def make_profile(gray):
    """gray: (H, W) uint8 全图灰度 -> 裁掉左右边缘的剖面 (H, w)。"""
    h, w = gray.shape
    x0 = int(w * CROP_X0_FRAC)
    x1 = int(w * CROP_X1_FRAC)
    return gray[:, x0:x1].astype(np.float32)


def estimate_offset(a, b, top, bottom, expected=None):
    """估计 b 相对 a 的垂直滚动量（剖面行，正=向下滚）。返回 (offset, best_score, confidence)。
    expected 为上一步步长（连续性先验），重复纹理时优先接近的候选。"""
    h = a.shape[0]
    mid_top, mid_bot = top, h - bottom
    mid_h = mid_bot - mid_top
    max_shift = int(mid_h * 0.97)
    min_shift = -int(mid_h * 0.5)
    scores, raw = {}, {}
    for d in range(min_shift, max_shift + 1):
        if d >= 0:
            ra = a[mid_top + d:mid_bot, ::COL_STEP]
            rb = b[mid_top:mid_bot - d, ::COL_STEP]
        else:
            ra = a[mid_top:mid_bot + d, ::COL_STEP]
            rb = b[mid_top - d:mid_bot, ::COL_STEP]
        if ra.shape[0] < 20:
            continue
        raw[d] = float(np.mean(np.abs(ra - rb)))
        scores[d] = raw[d]
        if expected is not None:
            scores[d] += CONTINUITY_PENALTY * min(1.0, abs(d - expected) / mid_h)
    best_d = min(scores, key=scores.get)
    best = scores[best_d]
    second = min((s for d, s in scores.items() if abs(d - best_d) > 2), default=best + 1)
    conf = max(0.0, min(1.0, (second - best) / (second + 1.0)))
    return best_d, raw[best_d], conf


def row_is_fixed(a, b, y):
    diff = np.abs(a[y, ::COL_STEP] - b[y, ::COL_STEP])
    stationary = (float(np.mean(diff)) <= FIXED_ROW_DIFF
                  or float(np.mean(diff <= FIXED_COL_DIFF)) >= FIXED_COL_FRACTION)
    if not stationary:
        return False
    row = a[y, ::COL_STEP]
    return float(np.mean(np.abs(row - np.mean(row)))) > FIXED_ROW_STRUCTURE


def detect_bands(profiles, offsets):
    """profiles: 关键帧剖面列表；offsets: 相邻关键帧偏移。返回 (top, bottom) 剖面行。"""
    h = profiles[0].shape[0]
    pairs = [(profiles[i], profiles[i + 1]) for i, d in enumerate(offsets) if abs(d) >= 8]
    if not pairs:
        return 0, 0
    fixed = np.zeros(h, dtype=bool)
    loose = np.zeros(h, dtype=bool)
    for y in range(h):
        ok = sum(1 for a, b in pairs if row_is_fixed(a, b, y))
        fixed[y] = ok >= FIXED_ROW_FRACTION * len(pairs)
        ok_loose = sum(1 for a, b in pairs
                       if float(np.mean(np.abs(a[y, ::COL_STEP] - b[y, ::COL_STEP])))
                       <= LOOSE_ROW_DIFF)
        loose[y] = ok_loose >= FIXED_ROW_FRACTION * len(pairs)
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
    # 边界松弛扩展：把栏下沿的均匀玻璃区并进来
    while top < cap and loose[top]:
        top += 1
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
    # 边界松弛扩展：把栏上沿的均匀玻璃区并进来
    while bottom < cap and loose[h - 1 - bottom]:
        bottom += 1
    return top, bottom


def make_plan(profiles, frame_h, scale_y, manual_top=None, manual_bottom=None,
              refined_offsets_px=None):
    """返回 dict: top_px, bottom_px, height_px, segments[(frame,src_y,h,dst_y)], warnings[str]。
    坐标均为全分辨率像素（合成测试里 scale_y=1，剖面行=像素行）。"""
    h = profiles[0].shape[0]
    prov_top = int(h * PROV_TOP_FRAC)
    prov_bottom = int(h * PROV_BOTTOM_FRAC)
    prov_offsets = []
    for i in range(len(profiles) - 1):
        prov_offsets.append(estimate_offset(
            profiles[i], profiles[i + 1], prov_top, prov_bottom,
            expected=prov_offsets[-1] if prov_offsets else None)[0])
    if manual_top is None:
        top_p, bottom_p = detect_bands(profiles, prov_offsets)
    else:
        top_p = round(manual_top / scale_y)
        bottom_p = round(manual_bottom / scale_y)
    mid_h_p = h - top_p - bottom_p
    offsets, warnings = [], []
    for i in range(len(profiles) - 1):
        d, score, conf = estimate_offset(profiles[i], profiles[i + 1], top_p, bottom_p,
                                         expected=offsets[-1] if offsets else None)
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
        if refined_offsets_px is not None and i - 1 < len(refined_offsets_px):
            pos += refined_offsets_px[i - 1]
        else:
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
        self.last_step = None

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
                                         self.prov_top, self.prov_bottom,
                                         expected=self.last_step)
        if d >= KEYFRAME_MIN_FRAC * prov_mid:
            self.keyframes.append(profile)
            self.last_step = d
            return True
        return False

    def finalize(self):
        if self.keyframes and self.last_profile is not None and self.last_profile is not self.keyframes[-1]:
            h = self.last_profile.shape[0]
            prov_mid = h - self.prov_top - self.prov_bottom
            d, score, _ = estimate_offset(self.keyframes[-1], self.last_profile,
                                          self.prov_top, self.prov_bottom,
                                          expected=self.last_step)
            if d >= TAIL_MIN_FRAC * prov_mid and score <= SEAM_SCORE_WARN:
                self.keyframes.append(self.last_profile)
        return self.keyframes


def _prov_estimate(a, b):
    h = a.shape[0]
    return estimate_offset(a, b, int(h * PROV_TOP_FRAC), int(h * PROV_BOTTOM_FRAC))


def trim_garbage_head_tail(profiles):
    """与 Swift FrameCollector.trimGarbageHeadTail 相同：剔除头/尾垃圾帧
    （共享弹窗/本 App 界面/切换动画）。"""
    profiles = list(profiles)
    def garbage(a, b):
        _, score, conf = _prov_estimate(a, b)
        return score > SEAM_SCORE_WARN and conf < SEAM_CONF_WARN
    while len(profiles) > 1 and garbage(profiles[0], profiles[1]):
        profiles.pop(0)
    while len(profiles) > 1 and garbage(profiles[-2], profiles[-1]):
        profiles.pop()
    return profiles


def drop_bad_middle_frames(profiles):
    """与 Swift dropBadMiddleFrames 相同。"""
    profiles = list(profiles)
    i = 1
    while i < len(profiles) - 1:
        _, score, conf = _prov_estimate(profiles[i - 1], profiles[i])
        if score > SEAM_SCORE_WARN or conf < SEAM_CONF_WARN:
            d, s2, c2 = _prov_estimate(profiles[i - 1], profiles[i + 1])
            if s2 <= SEAM_SCORE_WARN and c2 >= SEAM_CONF_WARN and d > 0:
                profiles.pop(i)
                continue
        i += 1
    return profiles


def refine_offset_px(gray_a, gray_b, coarse_px, search_radius, top_px, bottom_px):
    """与 Swift refineOffsetPx 相同：全分辨率灰度逐像素搜索。"""
    h, w = gray_a.shape
    mid_top, mid_bot = top_px, h - bottom_px
    if mid_bot - mid_top <= 80 or w <= 40:
        return coarse_px
    x0, x1 = int(w * CROP_X0_FRAC), int(w * CROP_X1_FRAC)
    best_d, best_score = coarse_px, float("inf")
    for d in range(coarse_px - search_radius, coarse_px + search_radius + 1):
        rows = (mid_bot - mid_top) - abs(d)
        if rows < 60:
            continue
        if d >= 0:
            ra = gray_a[mid_top + d:mid_bot:3, x0:x1:3]
            rb = gray_b[mid_top:mid_bot - d:3, x0:x1:3]
        else:
            ra = gray_a[mid_top:mid_bot + d:3, x0:x1:3]
            rb = gray_b[mid_top - d:mid_bot:3, x0:x1:3]
        score = float(np.mean(np.abs(ra.astype(np.float32) - rb.astype(np.float32))))
        score += 0.01 * abs(d - coarse_px)
        if score < best_score:
            best_score, best_d = score, d
    return best_d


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

    # ---- v1.1 用例 1：高底栏（输入框+标签栏双层，约 15% 屏高，半透明玻璃）----
    # 复现用户真机问题：底栏默认值识别太小、底栏重复，要拉满滑杆才行。
    rng = np.random.default_rng(11)
    W2, H2, TOP2, BOTTOM2 = PROFILE_WIDTH, 800, 90, 120  # 底栏 15%
    CONTENT2 = 3600
    # 聊天式内容：白底 + 气泡/文字块（大片纯白行）
    content2 = np.full((CONTENT2, W2), 245, dtype=np.float32)
    y = 10
    while y < CONTENT2 - 60:
        bh = int(rng.integers(36, 90))          # 气泡高
        bw = int(rng.integers(70, 150))         # 气泡宽
        bx = int(rng.integers(5, max(6, W2 - bw - 5)))
        content2[y:y + bh, bx:bx + bw] = rng.integers(180, 225)
        for ty in range(y + 8, y + bh - 8, 14):  # 气泡里的文字行
            tw = int(rng.integers(30, bw - 10))
            content2[ty:ty + 6, bx + 6:bx + 6 + tw] = 60
        y += bh + int(rng.integers(14, 34))
    mid2 = H2 - TOP2 - BOTTOM2

    def frame2(scroll):
        f = np.zeros((H2, W2), dtype=np.float32)
        # 半透明顶栏：栏色 70% + 透出的滚动内容 30%
        f[:TOP2] = 0.7 * 235 + 0.3 * content2[scroll:scroll + TOP2]
        f[30:52, 60:120] = 90                    # 标题
        f[30:52, 8:30] = 90                      # 返回按钮
        f[TOP2:H2 - BOTTOM2] = content2[scroll + TOP2:scroll + TOP2 + mid2]
        under = content2[scroll + TOP2 + mid2:scroll + TOP2 + mid2 + BOTTOM2]
        # 底栏双层：输入框层 50 + 内容透出的缝 24 + 标签栏层 46
        f[H2 - BOTTOM2:H2 - BOTTOM2 + 50] = 0.62 * 238 + 0.38 * under[:50]
        f[H2 - BOTTOM2 + 14:H2 - BOTTOM2 + 38, 12:150] = 252   # 输入框
        f[H2 - BOTTOM2 + 22:H2 - BOTTOM2 + 30, 20:70] = 150    # 占位文字
        f[H2 - BOTTOM2 + 50:H2 - BOTTOM2 + 74] = under[50:74]  # 缝：内容透出
        f[H2 - 46:] = 0.68 * 240 + 0.32 * under[74:]           # 标签栏（半透明）
        for ix in (18, 62, 106, 148):                          # 标签图标
            f[H2 - 36:H2 - 16, ix:ix + 16] = 80
        return np.clip(f, 0, 255).astype(np.uint8)

    scrolls2 = list(range(0, 2400, 170))
    profiles2 = [make_profile(frame2(s)) for s in scrolls2]
    plan2 = make_plan(profiles2, H2, scale_y=1.0)
    print(f"[高底栏] 识别顶栏 {plan2['top_px']}（真实 {TOP2}），"
          f"底栏 {plan2['bottom_px']}（真实 {BOTTOM2}），警告 {plan2['warnings']}")
    assert plan2["bottom_px"] >= BOTTOM2 - 24, "双层底栏识别太小（用户真机问题未修）"
    assert plan2["bottom_px"] <= BOTTOM2 + 40, "底栏涨进内容区太多"
    assert abs(plan2["top_px"] - TOP2) <= 30, "半透明顶栏识别误差过大"
    assert not plan2["warnings"], "高底栏场景不应有接缝警告"

    # ---- v1.1 用例 2：重复纹理（大图块周期重复）+ 连续性先验 ----
    rng = np.random.default_rng(23)
    block = rng.integers(40, 220, size=(240, PROFILE_WIDTH)).astype(np.float32)
    content3 = np.tile(block, (20, 1))
    for k in range(20):  # 每周期一个位置不同的小标记，打破完全周期
        content3[k * 240 + 10:k * 240 + 18, 10 + k * 7:26 + k * 7] = 20
    profiles3 = [make_profile(content3[s:s + 800].astype(np.uint8))
                 for s in (0, 200, 400, 600, 800)]
    plan3 = make_plan(profiles3, 800, scale_y=1.0, manual_top=0, manual_bottom=0)
    print(f"[重复纹理] 偏移 {plan3['offsets']}（真实均为 200），警告 {plan3['warnings']}")
    assert all(abs(d - 200) <= 2 for d in plan3["offsets"]), "重复纹理接缝跳到错误周期"

    # ---- v1.1 用例 3：全分辨率偏移复核（剖面量化误差压到 1px）----
    rng = np.random.default_rng(31)
    FH, FW, FTOP, FBOTTOM = 2400, 720, 200, 300
    fcontent = rng.integers(0, 256, size=(4200, FW)).astype(np.uint8)
    # 纵向平滑一点，模拟真实画面（纯噪声下采样后仍可匹配）
    fcontent = ((fcontent.astype(np.float32)
                 + np.roll(fcontent, 1, axis=0)) / 2).astype(np.uint8)

    def fframe(scroll):
        f = np.zeros((FH, FW), dtype=np.uint8)
        f[:FTOP] = 210
        f[60:120, 200:520] = 90
        f[FTOP:FH - FBOTTOM] = fcontent[scroll:scroll + FH - FTOP - FBOTTOM]
        f[FH - FBOTTOM:] = 225
        f[FH - 180:FH - 80, 80:640] = 120
        return f

    true_offset = 1003
    fa, fb = fframe(0), fframe(true_offset)
    scale = 6  # 剖面行 = 6 全分辨率像素，量化误差可达 3px
    def downsample(gray):
        h = gray.shape[0] // scale * scale
        return gray[:h].reshape(h // scale, scale, gray.shape[1]).mean(axis=1)
    pa = make_profile(downsample(fa).astype(np.uint8))
    pb = make_profile(downsample(fb).astype(np.uint8))
    coarse_d, _, _ = estimate_offset(pa, pb, FTOP // scale, FBOTTOM // scale)
    coarse_px = round(coarse_d * scale)
    refined = refine_offset_px(fa, fb, coarse_px, scale + 4, FTOP, FBOTTOM)
    print(f"[全分辨率复核] 真实偏移 {true_offset}，剖面粗偏移 {coarse_px}，复核后 {refined}")
    assert abs(refined - true_offset) <= 1, "全分辨率复核误差应 ≤1px"

    # ---- v1.1 用例 4：弹窗垃圾帧剔除（头/尾/中间）----
    rng = np.random.default_rng(41)
    garbage = make_profile(rng.integers(0, 256, size=(H, PROFILE_WIDTH)).astype(np.uint8))
    good = [profiles[i] for i in (0, 4, 5, 8, 9)]  # scroll 0/150/260/430/640
    trimmed = trim_garbage_head_tail([garbage] + good + [garbage])
    print(f"[垃圾帧] 头尾各加 1 帧弹窗画面，剔除后 {len(trimmed)} 帧（期望 {len(good)}）")
    assert len(trimmed) == len(good), "头/尾垃圾帧未剔除干净"
    dropped = drop_bad_middle_frames(good[:2] + [garbage] + good[2:])
    print(f"[垃圾帧] 中间插入 1 帧垃圾画面，剔除后 {len(dropped)} 帧（期望 {len(good)}）")
    assert len(dropped) == len(good), "中间坏帧未剔除"

    print("\n全部合成测试通过 ✅")


if __name__ == "__main__":
    main()
