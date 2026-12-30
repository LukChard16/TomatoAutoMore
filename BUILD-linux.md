# TomatoAutoMore Linux 本地编译指南（v1.2.0 实测）

> 2026-10-25 全流程实测通过：在纯 Linux 沙箱里产出 **arm64 + arm64e fat dylib（已签名）**，
> 与 GitHub Actions（macOS）产物结构一致。本文记录完整链路与全部踩坑。

## 一、为什么需要这份文档

原计划用 GitHub Actions（macOS runner）编译，但 GitHub 账号纠纷后，需要一条
**不依赖 macOS、不依赖 GitHub** 的编译通道。结论：**任何免费 Linux CI 都能编译**
（GitLab 400 分钟/月、Gitee Go、Azure Pipelines 公共仓库无限分钟、Cirrus CI 等）。

## 二、环境准备（一次性）

```bash
# 1. Theos 官方 Linux 工具链（LLVM 11.1 + arm64e 补丁，约 200MB）
curl -LO https://github.com/sbingner/llvm-project/releases/latest/download/linux-ios-arm64e-clang-toolchain.tar.lzma
TMP=$(mktemp -d) && tar -xvf linux-ios-arm64e-clang-toolchain.tar.lzma -C $TMP
mkdir -p ~/theos/toolchain/linux/iphone
mv $TMP/ios-arm64e-clang-toolchain/* ~/theos/toolchain/linux/iphone/

# 2. iOS 16.5 SDK（theos/sdks 官方源）
curl -LO https://github.com/theos/sdks/archive/master.zip
unzip master.zip -d $TMP && mv $TMP/sdks-master/iPhoneOS16.5.sdk ~/theos/sdks/
```

工具链内含 `clang / ld / ldid / lipo`，**无需安装任何系统包**。

## 三、一键编译

```bash
# 自动探测 ~/theos 下的工具链与 SDK
bash linux-build.sh /path/to/TomatoAutoMore /path/to/out

# 或显式指定
TC=~/theos/toolchain/linux/iphone SDK=~/theos/sdks/iPhoneOS16.5.sdk \
  bash linux-build.sh /path/to/TomatoAutoMore /path/to/out

VER=v1.2.0 bash linux-build.sh ...   # 自定义版本号
```

产出：`out/<版本>_arm64.dylib`、`out/<版本>_arm64e.dylib`、`out/<版本>.dylib`（fat，已签名）。

## 四、踩坑记录（v1.2.0 实测，按严重程度排序）

### 坑 1：Ubuntu 自带 clang 编不出真 arm64e（最坑）

主线 LLVM（实测 Ubuntu 22.04 clang-18.1.3）用 `-target arm64e-apple-ios` 编译，
链接能过、`file` 也能显示 arm64e，**但 slice 内部 Mach-O header 的 cpusubtype 是 0**
（arm64 冒充）。fat header 里手写 subtype=2 也没用，slice 内部才是加载器认的值。

**唯一解法：换 Theos 官方 Linux 工具链（LLVM 11.1 + arm64e 补丁）。**
编译后用这段验证真假：

```bash
python3 -c "
import struct
sl = open('out/xxx_arm64e.dylib','rb').read()
cs = struct.unpack('<I', sl[8:12])[0]
print('真 arm64e' if cs == 2 else f'伪 arm64e (cpusubtype={cs})')"
```

### 坑 2：Linux clang 不认 Apple clang 的 `-dynamiclib`

macOS 上用 `-dynamiclib` 产 dylib；Linux 上必须写 **`-shared`**。
架构参数也要从 `-arch arm64 -arch arm64e`（Apple clang 独有）改成
`--target=arm64-apple-ios` / `--target=arm64e-apple-ios`。

### 坑 3：ldid 直接签 fat 包会抹掉 arm64e 身份

自编 ldid（xerub/ldid 源码）执行 `ldid -S fat.dylib` 时，重建 fat header
会把 arm64e 的 cpusubtype 写成 0。**必须先分别签名单架构文件再 lipo 合成**，
或用工具链自带的 ldid（无此问题，本脚本用的就是它）。

### 坑 4：Ubuntu 18 的 lld 不接受 `-flavor darwin`

`-fuse-ld=lld -Wl,-flavor,darwin` 会报 `unknown argument '-flavor'`。
正确做法是用 `--ld-path=/usr/bin/ld64.lld-18` 让 lld 以 Mach-O 模式运行，
并手动补 darwin 链接参数：`-Wl,-arch,arm64 -Wl,-platform_version,ios,16.4.0,16.4 -Wl,-syslibroot,<SDK> -F<SDK>/System/Library/Frameworks`。
（用 Theos 工具链可跳过本条，它自带配置好的 ld。）

## 五、与 GitHub Actions（macOS）产物差异

| 项 | Actions (macos-latest) | Linux 工具链 |
|---|---|---|
| 编译器 | Apple clang | LLVM 11.1 + arm64e 补丁 |
| 动态库参数 | `-dynamiclib` | `-shared` |
| arm64e | ✅ | ✅ 真 arm64e（cpusubtype=2） |
| PAC caps | ✅ PAC00 标志 | ⚠️ 无（可加载运行，非"正统"） |
| install_name | 完整路径 | 空（Substitute 按路径加载，无影响） |

> theapplewiki 确认：**arm64e 设备大多数情况可直接运行 arm64 二进制**。
> 所以即使 arm64e 编译失败，仅 arm64 产物也能注入使用。

## 六、接入免费 Linux CI（以 GitLab 为例）

```yaml
# .gitlab-ci.yml
build:
  image: ubuntu:22.04
  script:
    - apt-get update -qq && apt-get install -y -qq curl xz-utils unzip python3 > /dev/null
    - curl -sLO https://github.com/sbingner/llvm-project/releases/latest/download/linux-ios-arm64e-clang-toolchain.tar.lzma
    - tar -xf linux-ios-arm64e-clang-toolchain.tar.lzma
    - mkdir -p toolchain/linux/iphone && mv ios-arm64e-clang-toolchain/* toolchain/linux/iphone/
    - curl -sLO https://github.com/theos/sdks/archive/master.zip && unzip -q master.zip
    - mv sdks-master/iPhoneOS16.5.sdk sdks/
    - TC=$PWD/toolchain/linux/iphone SDK=$PWD/sdks/iPhoneOS16.5.sdk VER=ci-$CI_COMMIT_SHORT_SHA bash linux-build.sh .
  artifacts:
    paths: ["out/*.dylib"]
```

其他平台（Gitee Go / Azure Pipelines / Cirrus CI）同理：Linux 容器 + 本脚本即可。

## 七、产物使用（越狱侧）

```bash
# 传到手机后（SFTP / Filza）：
ldid -S /Library/MobileSubstrate/DynamicLibraries/TomatoAutoMore.dylib  # 若 CI 未签
# 注入方式任选其一：
#   a) Substitute/Substrate 过滤器注入 com.dragon.read
#   b) 用 inject/substitute 命令行手动注入番茄小说进程
# 详细用法见仓库 README.md
```
