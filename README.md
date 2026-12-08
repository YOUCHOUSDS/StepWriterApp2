# StepWriter —— 往 iOS 健康 App 写步数

用 TrollStore 安装，写完健康数据后微信运动会读到（需在健康里把本 App 设为优先数据源）。

## 为什么需要自己编译

iOS 上往 HealthKit 写数据必须有 `com.apple.developer.healthkit` 权限，
普通免费证书签不了。用 GitHub Actions 的 macOS runner 编译成**未签名 ipa**，
再交给 TrollStore 假签名安装，就绕开了开发者账号。

## 三步拿到 ipa

1. 在 GitHub 新建一个仓库（Private 也可以），把本目录**全部内容**传上去
   （网页版可以直接把文件夹拖进上传框，注意 `.github` 目录要一起上传）
2. 进入仓库的 **Actions** 标签页 → 左侧 `build-ipa` → 右侧 **Run workflow** → 绿色按钮
3. 等 5-8 分钟，点进这次运行 → 页面底部 **Artifacts** → 下载 `StepWriter-ipa.zip`
   解压得到 `StepWriter.ipa`

> 首次运行 GitHub 可能会要求你点一下 "I understand my workflows, go ahead and enable them"。

## 装到手机

1. 把 `StepWriter.ipa` 传到 iPhone（AirDrop / 微信文件传输助手都行）
2. 用 **TrollStore** 打开这个 ipa → Install
3. 桌面上出现「步数写入」

## 用

1. 打开 App → 点 **申请健康权限** → 允许「步数」的写入和读取
2. 输入步数（例如 20005）→ 点 **写入步数**
3. 打开「健康」→ 浏览 → 活动 → 步数，确认数字变了
4. **关键一步**：健康 → 浏览 → 步数 → 拉到最下面「数据来源与访问权限」→ 编辑
   → 把 **步数写入** 拖到最上面
5. 微信 → 我 → 设置 → 通用 → 辅助功能 → 微信运动（确保已开启）
   并在 设置 → 健康 → 数据访问权限与设备 → 微信 → 打开「步数」

微信运动不是实时刷新，通常 10-30 分钟同步一次；想立刻看效果就把微信杀掉重开，
再进微信运动下拉刷新排行榜。

## 注意

- App 每次写入前会先删掉**本 App 当天**写入的所有步数样本，所以重复点不会累加
- 只影响本 App 写入的数据，不会动 iPhone 自己记的步数
- 若健康里「步数」显示多个来源，务必按第 4 步调整优先级，否则微信可能读到手机原生那个数
