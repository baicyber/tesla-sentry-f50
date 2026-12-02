"""回归: MSE seek/分片切换/跨事件切换时不能闪出解码器残留的旧镜头帧 (stale 遮罩)。

历史 bug (26.0.27/26.0.28): 单路播放中, MSE 480p 视频在分片边界 seek /
seekTo 等待新数据时, 浏览器 <video> 保留解码器里上一刻的旧帧。真机铁证:
三个不同事件(12:06/12:08/12:22)、不同镜头(前视/左B柱)的截图逐像素相同
(平均差 0.79/255), 即同一帧被跨事件/跨镜头复用显示。

26.0.28 的修复不彻底: staleOffIfCurrent 仅靠 readyState>=2 + timeupdate 撤
遮罩, 而旧帧的 readyState 同样 >=2, timeupdate 一到就误撤, 700ms 兜底又
无条件撤, 于是旧帧照样露出。

26.0.29 修复: 新视频挂载即盖不透明遮罩; 撤除完全交给 requestVideoFrameCallback,
且必须确认呈现帧的 mediaTime 已到达 seek 目标(才是真新帧); 关闭播放器彻底
releaseVideo 释放解码器。本测试纯静态分析, 跨平台可跑。
"""
import re
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
VIEWER = REPO / "sentry-viewer.py"


class TestStaleFrameMask(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.text = VIEWER.read_text(encoding="utf-8")

    def test_stale_mask_css_exists(self):
        self.assertIn(".player .vcell .stale", self.text, "缺少 .stale 遮罩 CSS")
        self.assertIn(".player .vcell .stale.on", self.text, "缺少 .stale.on 显示态")
        m = re.search(r"\.player \.vcell \.stale \{[^}]*inset:0[^}]*z-index:1", self.text)
        self.assertIsNotNone(m, ".stale 必须 inset:0 全屏且 z-index:1")
        self.assertIn(".player .cload.buffering { z-index:2", self.text,
                      "缓冲中提示必须在遮罩之上可见")

    def test_stale_on_off_helpers_exist(self):
        self.assertIn("function staleOn(v, target)", self.text, "缺少 staleOn(v, target)")
        self.assertIn("function staleOffIfCurrent(v)", self.text, "缺少 staleOffIfCurrent")
        i = self.text.find("function staleOn(v, target)")
        j = self.text.find("function staleOffIfCurrent(v)")
        block = self.text[i:j]
        self.assertIn("createElement('div')", block)
        self.assertIn("className = 'stale'", block)
        self.assertIn("classList.add('on')", block)

    def test_stale_off_only_via_rvfc_media_time(self):
        """撤遮罩必须依赖呈现帧 mediaTime, 不能靠 readyState 误撤。"""
        i = self.text.find("function staleOffIfCurrent(v)")
        j = self.text.find("function ", i + 10)
        block = self.text[i:j]
        self.assertIn("requestVideoFrameCallback", block, "撤除应交给 rvfc")
        # 支持 rvfc 时直接 return, 不让 timeupdate 靠 readyState 误撤
        self.assertIn("if (typeof v.requestVideoFrameCallback === 'function') return", block,
                      "旧帧 readyState 也>=2, 必须禁止 timeupdate 误撤")

    def test_stale_on_checks_presented_frame_media_time(self):
        """rvfc 回调必须校验 mediaTime 到达 seek 目标才算新帧。"""
        i = self.text.find("function staleOn(v, target)")
        j = self.text.find("function staleOffIfCurrent(v)")
        block = self.text[i:j]
        self.assertIn("v._staleTarget", block, "须记录 seek 目标时间")
        self.assertIn("meta && meta.mediaTime", block, "须读呈现帧 mediaTime")
        self.assertIn("mt >= v._staleTarget", block, "须确认呈现帧到达目标")
        self.assertIn("setTimeout(waitFrame, 6000)", block, "缺超时兜底")
        # 兜底撤罩前必须确认视频已解码出帧, 否则慢速网络会提前露旧帧
        self.assertIn("v.readyState >= 2 && v.videoWidth > 0", block,
                      "兜底撤罩前须确认已有真实帧")
        self.assertIn("addEventListener('error', finish", block, "加载失败须撤罩露重试")

    def test_stale_on_invalidate_pending(self):
        i = self.text.find("function staleOn(v, target)")
        j = self.text.find("function staleOffIfCurrent(v)")
        block = self.text[i:j]
        self.assertIn("v._staleDone = false", block, "新一轮等待须作废上轮撤遮罩回调")
        self.assertIn("cancelVideoFrameCallback", block, "须取消上一轮 rvfc")

    def test_new_video_mounted_covered(self):
        """新挂载的视频默认盖遮罩 —— 解决跨事件旧帧串台的关键。"""
        needle = "if (!reused) staleOn(v, offset);"
        self.assertIn(needle, self.text, "新视频挂载时必须先盖遮罩")

    def test_close_player_releases_videos(self):
        """关闭播放器必须彻底释放解码器, 否则跨事件旧帧残留。"""
        i = self.text.find("function closePlayer()")
        j = self.text.find("function ", i + 10)
        block = self.text[i:j]
        # 26.0.36 起范围扩大到整棵 player: 脱离格子的 video 也会继续解码并盖画面。
        covered = "activeVideos().forEach" in block or "querySelectorAll('#player video')" in block
        self.assertTrue(covered, "closePlayer 须遍历释放 player 内的 video")
        self.assertIn("releaseVideo(v)", block, "closePlayer 须 releaseVideo")

    def test_mse_waiting_covers_stale(self):
        i = self.text.find("v.onwaiting = () =>")
        j = self.text.find("v.onended =", i)
        block = self.text[i:j]
        self.assertIn("staleOn(v)", block, "onwaiting 的 MSE 分支未盖遮罩")

    def test_part_boundary_seek_covers_stale(self):
        i = self.text.find("if (playable > target && !video.dataset.positioning)")
        j = self.text.find("finalPartEnd =", i)
        block = self.text[i:j]
        self.assertIn("staleOn(video)", block, "分片边界 seek 未盖遮罩")

    def test_mse_part_rejects_foreign_owner(self):
        """分片下载期间 video 若被换到另一个源文件, 旧分片禁止 append。
        真机录屏证据: 白天银车/夜间车库两套画面按分片 2 秒交替, 源视频和
        服务端缓存都干净, 只能是异源分片被 append 进同一个 SourceBuffer。"""
        i = self.text.find("function previewStream(")
        j = self.text.find("function makeVideo()", i)
        block = self.text[i:j]
        self.assertIn("const ownerUrl = file.url", block, "须记录分片来源文件")
        self.assertIn("video._mseOwner = ownerUrl", block, "须给 video 打上归属标记")
        self.assertIn("video._mseOwner !== ownerUrl", block, "append 前须校验归属")
        self.assertIn("video.dataset.fileUrl !== ownerUrl", block, "换主后须丢弃旧分片")

    def test_new_frame_events_clear_stale(self):
        i = self.text.find("v.onloadeddata = v.oncanplay = v.onplaying")
        j = self.text.find("v.onended =", i)
        block = self.text[i:j]
        self.assertIn("staleOffIfCurrent(v)", block)
        self.assertIn("'timeupdate'", block)
        self.assertIn("'seeked'", block)


    def test_stale_on_requires_fresh_presented_frame(self):
        """旧帧 mediaTime 可能已大于目标, 只判到达目标会误放行。"""
        i = self.text.find("function staleOn(v, target)")
        j = self.text.find("function staleOffIfCurrent(v)")
        block = self.text[i:j]
        self.assertIn("v._staleBaseFrames", block, "须记录挂载时已呈现帧数")
        self.assertIn("frameIsNew(meta)", block, "撤罩须要求本视频元素真正新呈现一帧")
        self.assertIn("meta.presentedFrames", block, "须用 rvfc 的 presentedFrames 判定新帧")
        self.assertIn("mt <= v._staleTarget + 2.0", block,
                      "须限制呈现帧时间上界, 否则旧帧 mediaTime 偏大时会被当新帧")
        self.assertIn("age > 20000", block, "无回调时须有硬兜底, 避免永久遮罩")

    def test_stale_target_clamped_to_duration(self):
        """片长未知时目标可能越界, 元数据到达后须钳制。"""
        self.assertIn("v._staleTarget = Math.min(v._staleTarget, Math.max(0, length - 0.2))",
                      self.text, "目标时间须在 loadedmetadata 后按真实片长钳制")

    def test_non_rvfc_fallback_waits_for_new_frame(self):
        """无 rvfc 的浏览器兜底也不能靠 readyState 提前露旧帧。"""
        i = self.text.find("function staleOffIfCurrent(v)")
        j = self.text.find("function ", i + 10)
        block = self.text[i:j]
        self.assertIn("v._staleStart", block)
        self.assertIn("v._staleBaseFrames", block)
        self.assertIn("q.totalVideoFrames <= v._staleBaseFrames", block)


    def test_hold_does_not_paint_old_frame(self):
        """连续播放的过渡层不能再把上一帧真实画面画出来。"""
        i = self.text.find("const still = document.createElement('canvas')")
        j = self.text.find("holdTimer = setTimeout", i)
        block = self.text[i:j]
        self.assertNotIn("drawImage(last", block,
                         "过渡 canvas 画上一帧真实画面会在遮罩撤掉后闪出旧镜头")
        self.assertIn("fillRect", block, "过渡 canvas 应只填深色占位")
        m = re.search(r"\.player \.vcell canvas\.hold \{[^}]*z-index:(\d+)", self.text)
        self.assertIsNotNone(m)
        self.assertLess(int(m.group(1)), 1, "过渡层层级必须低于 .stale(z-index:1)")


    def test_buffering_and_seek_cover_non_mse(self):
        """普通 mp4 缓冲/seek 也要盖遮罩, 不能只在 MSE 分支盖。"""
        i = self.text.find("v.onwaiting = () =>")
        j = self.text.find("v.onended =", i)
        block = self.text[i:j]
        self.assertIn("status.textContent = '缓冲中…'", block)
        self.assertIn("staleOn(v);", block)
        # 遮罩调用必须在 if (v.dataset.mse) 块之外
        mse_pos = block.find("if (v.dataset.mse) {")
        stale_pos = block.find("staleOn(v);")
        self.assertGreater(stale_pos, mse_pos)
        self.assertIn("maskedSeek(v, target, 0.05)", self.text,
                      "seek 到新位置也要盖遮罩")


    def test_all_js_seeks_are_masked(self):
        """播放中的 JS 主动 seek 是旧帧串台的主要来源, 必须全部门控。"""
        i = self.text.find("function syncOverview(videos)")
        j = self.text.find("function tryPlay(", i)
        self.assertIn("maskedSeek(v, target, 0.12)", self.text[i:j],
                      "全览同步的 seek 必须门控, 否则播放中周期性闪旧镜头")
        i = self.text.find("const position = () =>")
        j = self.text.find("v.addEventListener('loadedmetadata', position", i)
        self.assertIn("maskedSeek(v, pos, 0.02)", self.text[i:j],
                      "元数据到达后的定位 seek 也必须门控")
        i = self.text.find("function tick()")
        self.assertIn("maskedSeek(v, target, 0.12)", self.text[i:],
                      "播放纠偏 seek 必须门控")
        self.assertGreaterEqual(self.text.count("v.currentTime = "), 1)


    def test_video_element_gated_until_new_frame(self):
        """遮罩之外, video 元素本身也要在等待新帧时透明。"""
        self.assertIn('video[data-frame-gate="0"] { opacity:0; }', self.text,
                      "须有 CSS 门控, 遮罩被误撤时旧帧仍不可见")
        i = self.text.find("function staleOn(v, target)")
        j = self.text.find("function staleOffIfCurrent(v)")
        block = self.text[i:j]
        self.assertIn("v.dataset.frameGate = '0'", block)
        self.assertIn("delete v.dataset.frameGate", block)
        self.assertIn("v._staleSawSignal = false", block)
        self.assertIn("v.addEventListener('loadeddata', sawSignal", block)
        self.assertIn("v.addEventListener('seeked', sawSignal", block)
        self.assertIn("v._staleSawSignal && age >= 1000", block,
                      "无 rvfc 时不能只靠 readyState 撤罩")


    def test_single_picture_invariants(self):
        """同一个播放器里绝不能有两条录像在画: 真机录屏里会出现两套画面按两秒交替。"""
        # 1) 每格只允许一个 video
        i = self.text.find("cell.prepend(v);")
        j = self.text.find("// 新挂载的视频在真实首帧解码呈现前", i)
        self.assertIn("querySelectorAll('video')", self.text[i:j],
                      "挂载时必须清掉同格里多出来的 video")
        # 2) 每格只允许一条分片流写入
        i = self.text.find("function previewStream(video, file, seconds, quality, signal, failed)")
        j = self.text.find("const params = new URLSearchParams", i)
        block = self.text[i:j]
        self.assertIn("video._mseToken = token", block, "分片流必须有唯一写入令牌")
        self.assertIn("video._mseStop()", block, "新流启动前必须停掉同一个元素上的旧流")
        self.assertIn("signal.addEventListener('abort', stop", self.text[i:],
                      "abort 必须停流")
        self.assertIn("video._mseToken !== token", self.text[i:],
                      "append 前必须校验写入令牌")
        # 3) 释放视频必须停掉分片流
        i = self.text.find("function releaseVideo(v)")
        j = self.text.find("function purgeStrayVideos", i)
        self.assertIn("v._mseStop()", self.text[i:j], "releaseVideo 必须停流")
        # 4) 自检 + 自愈
        self.assertIn("function enforceSinglePicture()", self.text)
        i = self.text.find("function tick()")
        j = self.text.find("const now = performance.now(), elapsed", i)
        self.assertIn("enforceSinglePicture()", self.text[i:j],
                      "tick 必须每秒自检, 否则叠加画面不会被发现")
        i = self.text.find("grid.replaceChildren(...cells);")
        self.assertIn("purgeStrayVideos(cells)", self.text[i:i + 400],
                      "重建后必须清掉播放器里多余的 video")
        # 5) 关闭播放器要清整棵 player, 不只 vgrid
        i = self.text.find("function closePlayer()")
        self.assertIn("querySelectorAll('#player video')", self.text[i:i + 2000],
                      "关闭播放器必须释放所有 video 元素")
        # 6) 轮询重建要复用同一路文件的 video, 不能每次重新拉流
        self.assertIn("showClip(curClipIx, playbackOffset(), false, false, true)", self.text,
                      "实时预览轮询重建必须复用仍然匹配的 video")

    def test_part_source_tag_blocks_cross_camera_bleed(self):
        """26.0.37: 分片必须带源文件标识, 前端写入前校验归属。

        真机铁证: 全览模式 12/02 12:44:57 事件, 左B柱 与 右B柱 两格画面逐像素
        近似(差 7.33), 而源文件该两路差异 37.38(白车 vs 橙车)。服务端四路缓存
        key 各不相同(c65d/20e8/a24c/b913), 数据分组也正确 -> 只能是某一格
        append 了别路的分片。故服务端下发 X-Preview-Src, 前端不一致即丢弃。
        """
        # 服务端下发标识
        self.assertIn('("X-Preview-Src", os.path.basename(fp))', self.text,
                      "分片响应必须带 X-Preview-Src")
        # _send 支持自定义头
        i = self.text.find("def _send(self, code, body")
        j = self.text.find("def _json", i)
        block = self.text[i:j]
        self.assertIn("extra=None", block, "_send 必须支持额外响应头")
        self.assertIn("self.send_header(key, val)", block, "_send 必须真正写出额外头")
        # 前端校验
        self.assertIn("response.headers.get('X-Preview-Src')", self.text,
                      "前端必须读取分片来源标记")
        self.assertIn("srcTag !== wantSrc", self.text,
                      "来源不一致必须拒收")
        # 拒收后不许污染, 且要重挂这一路
        i = self.text.find("srcTag !== wantSrc")
        j = self.text.find("const data = await response.arrayBuffer()", i)
        block = self.text[i:j]
        self.assertNotIn("appendBuffer", block, "来源不一致时绝不能 append")
        self.assertIn("retryCamera(myCam)", block, "连续错配要重挂该路")

    def test_append_checks_camera_owner(self):
        """append 前必须同时校验 cam, 元素被换给别的摄像头后旧流写不进来。"""
        self.assertIn("const myCam = video.dataset.cam", self.text,
                      "分片流要记住自己服务的摄像头")
        i = self.text.find("if (video._mseToken !== token")
        block = self.text[i:i + 400]
        self.assertIn("video.dataset.cam !== myCam", block,
                      "append 前必须校验摄像头未变")

    def test_one_cell_per_camera(self):
        """同一摄像头只允许一个格子: 多余格子会把 2x2 撑成 2x3。"""
        # 自检去重
        i = self.text.find("function enforceSinglePicture()")
        j = self.text.find("function ", i + 10)
        block = self.text[i:j]
        self.assertIn("seen.has(cam)", block, "自检必须识别重复摄像头格子")
        self.assertIn("seen.add(cam)", block, "自检必须记录已见摄像头")
        self.assertIn("seen.size !== want.size", block, "缺格也要触发重建")
        # 实时预览增量挂载去重
        i = self.text.find("function addLiveCameras(previous)")
        j = self.text.find("async function liveTick", i)
        block = self.text[i:j]
        self.assertIn("cells.has(cam)", block, "增量挂载必须去掉重复摄像头格子")

    def test_async_mount_guards_generation_and_cam(self):
        """等待元数据期间这一格被接管后, 旧流程不许再写 src。"""
        i = self.text.find("const url = await readySource(file, curQ, signal, openParts)")
        block = self.text[i:i + 400]
        self.assertIn("generation !== renderId", block,
                      "异步挂载必须校验代次, 否则旧流程会把流挂到新格子上")
        self.assertIn("v.dataset.cam !== cam", block, "异步挂载必须校验摄像头未变")

    def test_part_response_not_browser_cached(self):
        """分片响应禁止浏览器缓存, 避免换了源仍拿到旧分片。"""
        i = self.text.find('self._send(200, data, "video/mp2t"')
        block = self.text[i:i + 400]
        self.assertIn('cache="no-store"', block, "分片不得被浏览器缓存")


if __name__ == "__main__":
    unittest.main()
