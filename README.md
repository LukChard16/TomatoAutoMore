# TomatoAutoMore

番茄免费小说（com.dragon.read）增强 dylib，注入即生效、自包含，不依赖设置页。

## 功能
1. 进入书籍首页自动弹「更多」
2. 点简介正文行 /「更多」= 点「更多」（系统轻点手势）
3. 简介弹窗自动撑高
4. 标题左右显示 评分 / 字数（评分 0 → 16pt「暂无评分」；字数自适应 万/字）
5. 分数下方点评文案，点分数 / 点评 = 进评论区
6. 万字下方状态字「日期 更新文案」，日期+文案都就绪才显示

人点评（`setScoreDesc:`）与状态字（`setSubtext:`）均为 setter 事件驱动，全插件零轮询、无缓存、无延迟重试、无补扫。

## 1.9.16 改动
只改 `TAMExpand`：删除 `kTargetHKey` 高度冻结，改为每次布局幂等重算、只增不减
`H = MIN(top + contentH + kInset, supH - 40)`，仅当 `H > 当前高度 + 1` 时增高。
网络波动导致量早了可自愈，内容补齐后下一次布局即推到正确高度。

## 构建
纯 Linux 即可编译 arm64 + 真 arm64e fat dylib（ldid ad-hoc 签名），详见 `BUILD-linux.md`：

```bash
bash linux-build.sh /path/to/TomatoAutoMore /path/to/out
```

核心文件：`TomatoAutoMore_main.m`、`ptftouch/`（PTFakeMetaTouch 原生触摸库）、`control`、`build.sh`、`linux-build.sh`。

## 安装
Release 附件为成品 fat dylib（arm64 + 真 arm64e，双架构 ldid 签名），用巨魔注入器注入 `com.dragon.read` 直接替换，无需重装 App。
