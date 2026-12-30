# TomatoAutoMore 1.9.7 交接摘要

## 本版定位
重构版：删除 1.9.5/1.9.6 那套打补丁式的 sendEvent 全局事件拦截（已被真机日志证伪），
改用系统轻点手势从根上消除「侧滑误进正文飞滚」；同时按用户要求把万字状态字
从 createStatus 映射改成「日期 + 更新文案」拼接。

## 改动一：事件拦截重构（核心）

**病根**：1.9.5/1.9.6 在 sendEvent 里堆了时间/位移/moved/view 四重判定想拦「滑动误触」，
但真机探针日志证明——触发 bug 的那次手势起点 x=7.3 < 24，代码直接放行、根本没介入；
真正的问题是旧实现在「点简介」时吞掉了 Ended 事件，破坏了原生手势状态机。
方向错了，怎么加判定都没用。

**修法**：
- 删除 `TAMSendEvent`、`gOrigSendEvent` 及 4 个 `kTouch*Key`、`kCommentTimerKey`。
- 新增 `TAMIntroTap`（系统 `UITapGestureRecognizer`），在书封页 VC `viewDidAppear`
  后给简介 card（`SSBookCoverIntroductionView`）挂载，按 card 去重、card 重建自动重挂。
- 手势属性 `cancelsTouchesInView=NO`：不吞原生触摸、不破坏原生手势状态机。
- 系统手势只在轻点触发，滑动/长按自动不触发 → 侧滑误进正文从根上消失。
- action 里判定：把触点从 card 坐标系转到正文行 `SSGrowLabel`(text≥8) 或「更多」label，
  命中才调 `onClickMoreIntroduction`；标签按钮坐标在矩形外，不误伤。

## 改动二：状态字（createStatus 全作废）

用户明确：断更那套字段作废，不用区分连载/完结/断更，代码里的 createStatus 判断全删。

**新内容**：`日期 + 空格 + subtext`
- subtext 源：`FQReaderSaaSBookDetailDataView._subtext`（直读 ivar 优先，
  property/KVC `subtext` 兜底，排除「本书书评」占位与「人点评」）。
  实测文案含：连载更新110天 / 已完结 / 13天前更新 / 04-12更新 / 连载至168章。
- 日期源：`bookData.lastChapterUpdateTime` 时间戳，秒/毫秒自动判断（>1e12 除 1000），
  `NSDateFormatter` yyyy-MM-dd，系统时区。用户确认时间戳必定有值。
- 示例：2026-12-18 连载更新110天 / 2022-04-12 04-12更新 / 2021-11-11 连载至168章。
- 位置：万字正下方，左对齐万字左边缘，12pt 灰字，不可点。
- 轮询：与人点评合并为一个 `TAMWatchStats` 每秒检测，两个都读到就停表、弹窗关闭即停。

## 保留（已真机验证，不动）
- 评论区入口：`SSBookCoverBookCommentListView.clickMoreAction`
- 关弹窗：`SSBookCover609AbstractView.onBackBtnClick`（先关再开，解决评论页被挡）
- 点评三档取值（`_scoreDesc`，含「点评」>「评分人数不足」> 占位不显示）
- 撑高白名单 `TAMIsAbstractPanel`、安全 swizzle `TAMSwizzle`、`@try/@catch`

## 成品
- 文件：TomatoAutoMore_1.9.7.dylib
- 大小：207296 字节
- md5：640f996d0f13ca87234fc0828a0c8bd6
- 架构：fat arm64 + 真 arm64e，ldid 签名，依赖齐全，终检全过

## 真机验证重点
1. 侧滑从屏外滑入、按住简介区滑动 → 不再误进正文飞滚（核心）
2. 正常轻点简介正文行 /「更多」→ 仍能弹窗；点标签按钮不误触
3. 万字下方状态字显示为「日期 更新文案」，左对齐万字；评分区不受影响
4. 长文案（如 2026-12-18 连载更新110天）若顶出屏幕右边——本版先按用户要求左对齐实测，
   超出再另行调整
