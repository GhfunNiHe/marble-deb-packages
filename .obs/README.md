# 在 openSUSE Build Service 构建设备包

在 GitHub Actions 的 **Variables** 中设置 `OBS_PROJECT`（格式为 `home:用户名:marble-deb-packages`），将专用 SSH 私钥存入 **Secrets** 的 `OBS_SSH_PRIVATE_KEY`。把对应公钥添加到该用户的 SUSE 账户。镜像仓库只需设置同名的项目变量。

推送到 main 会提交变动的源包。在 Actions 中手动运行 **Build Marble packages on OBS**，留空即可提交全部，或填写逗号分隔的源包名。运行 `bash .obs/plan.sh` 可查看全部名称。`libcamera` 选择全部相机 ABI；`libcamera-0.4` 只选择其中一套。

GitHub 导出并检查 Debian 源码，使用 `osc` 创建子项目和包、提交有变化的文件。版本来自 Debian changelog。更新需要推送给已有安装的包时，应按 Debian 规则更新对应版本。编译与签名发布由 OBS 完成，上传成功后请在 OBS 项目的 **Build Results** 检查各仓库。失败时可在 Actions 重跑失败的任务。

[targets.json](targets.json) 同时指定原生 ARM64 构建环境和镜像所需的运行包。每个仓库只有一个 libcamera ABI；自建的 PipeWire 插件仅用于 0.8。仓库发布后，手动运行 **Verify published OBS camera packages** 检查六套环境的签名、相机包版本及插件加载。
