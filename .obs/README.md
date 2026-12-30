# 在 openSUSE Build Service 构建设备包

在 GitHub Actions 的 **Variables** 中设置 `OBS_PROJECT`（格式为 `home:用户名:marble-deb-packages`），将专用 SSH 私钥存入 **Secrets** 的 `OBS_SSH_PRIVATE_KEY`。把对应公钥添加到该用户的 SUSE 账户。镜像仓库只需设置同名的项目变量。

推送到 main 会提交变动的源包。在 Actions 中手动运行 **Build Marble packages on OBS**，留空即可提交全部，或填写逗号分隔的源包名。运行 `bash .obs/plan.sh` 可查看全部名称。`libcamera` 选择全部相机 ABI；`libcamera-0.4` 只选择其中一套。

[主工作流](../.github/workflows/build-obs.yml) 选择源包并配置仓库。[单包任务](../.github/workflows/obs-package.yml) 导出并检查 Debian 源码，使用 `osc` 提交有变化的文件，等待 OBS 完成该修订版的 ARM64 构建。版本来自 Debian changelog；需要向已安装的设备推送更新时，按 Debian 规则更新版本。

同一批选中的包按构建依赖排序。例如，`libmbim → libqmi → libssc → iio-sensor-proxy-ssc` 依次构建，`pipewire-plugin-libcamera` 等待 `libcamera-0.8`。只选择使用方时直接使用仓库里的库。内核独立构建，某个包失败不会取消无关的任务。

在 Actions 打开 **Build 包名 → ARM64 builds**，日志每分钟显示进度，任务摘要列出各发行版的结果和 OBS 日志链接。缺少的依赖还在同一仓库构建时，任务会继续等待。全部目标结束后，只要有一个失败，该包的任务就会失败。构建成功后，签名和发布进度请看 OBS 的 **Build Results**。

手动运行时勾选 `monitor_only` 可直接查看已有构建，不上传源码。单包监视任务上限为 6 小时，超时不会取消 OBS 构建。重跑监视任务不会重新编译；修复源码后推送，或在 OBS 中选择 **Rebuild** 后再监视。

[targets.json](targets.json) 同时指定原生 ARM64 构建环境和镜像所需的运行包。每个仓库只有一个 libcamera ABI；自建的 PipeWire 插件仅用于 0.8。仓库发布后，手动运行 **Verify published OBS camera packages** 检查六套环境的签名、相机包版本及插件加载。
