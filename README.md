# DualCam 双摄相机

一款在 iPhone 上同时调用后置广角和前置摄像头录像的小应用：两路画面实时合成（主画面全屏、另一路在右下角画中画，点小窗或点「切换」按钮可互换主次），连同麦克风声音一起写成一个 mp4，录完自动存入系统相册。录制为竖屏，需要支持多摄同时采集的 iPhone（iPhone XS 及更新机型）和 iOS 16 以上系统。

## 构建与安装

把本仓库推到 GitHub 后，GitHub Actions（macos-14）会自动用 XcodeGen 生成工程并用 xcodebuild 无签名编译，在 Actions 页面的 Artifacts 里下载 `DualCam-ipa`，解压得到 `DualCam.ipa`，传到 iPhone 上用 TrollStore 安装即可。也可以在 Actions 页面手动点 “Run workflow” 触发构建。
