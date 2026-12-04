# KeyboardDark（Theos + GitHub Actions 版）

用 **Apple 的 ld64**（macOS runner 上的 Xcode + Theos）编译，产出真正的
**arm64 + arm64e** 切片，系统 App（SpringBoard / 设置）和设置面板才能正常加载。

## 目录

```
Makefile                     tweak 工程（ARCHS = arm64 arm64e，roothide scheme）
Tweak.m                      插件源码（不含任何静态 ObjC 类）
KeyboardDark.plist           MobileSubstrate 过滤（Bundles = com.apple.UIKit）
control                      deb 元信息
prefs/                       设置面板 bundle 子工程
  Makefile
  KeyboardDarkPrefs.m
  PSListController.h
  Resources/Info.plist
  Resources/Root.plist
  Resources/icon*.png
layout/Library/PreferenceLoader/Preferences/KeyboardDark.plist
.github/workflows/build.yml  自动打包工作流
```

## 上传到 GitHub

1. 在 GitHub 新建一个仓库（比如 `KeyboardDark`，Public/Private 都行）。
2. 把本目录里的**所有文件**（含 `.github`、`layout`、`prefs`）上传到仓库根目录。
   - 用网页上传：Add file → Upload files，拖入解压后的全部内容；
   - 或者本地：`git init && git add . && git commit -m init && git push`。
3. 确认仓库根目录能看到 `Makefile`。

## 编译

推上去后自动触发；也可以在 **Actions → Build KeyboardDark deb → Run workflow** 手动跑。

成功后在该次运行页面底部 **Artifacts → KeyboardDark-deb** 下载 zip，里面是：

```
com.dylix.keyboarddark_1.0.9_iphoneos-arm64e.deb
```

约 1~3 分钟。

## 安装

1. 先卸载手机上现有的 KeyboardDark（只卸这个包，不要动依赖）：
   `dpkg -r com.dylix.keyboarddark`
2. 安装新 deb → respring。
3. 设置 → KeyboardDark：总开关 / Dock 工具条开关。
4. 第三方 App 需要 Bootstrap → App List 打开注入；系统 App 默认注入。

## 说明

- `THEOS_PACKAGE_SCHEME = roothide`：安装路径为 jbroot 相对的 `/Library/...`，
  Architecture 为 `iphoneos-arm64e`，与 roothide 官方包一致。
- 设置面板由 `prefs/` 子工程编译成 `KeyboardDarkPrefs.bundle`，
  安装到 `/Library/PreferenceBundles`，入口 plist 在 `layout/Library/PreferenceLoader/Preferences/`。
- 插件源码启动阶段不使用 `objc_getClassList`，不会拖崩 Swift 宿主。
- 全局开关通过 CFPreferences 读取域 `com.dylix.keyboarddark` 的 `Enabled` / `DockEnabled`。