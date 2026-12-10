# NyaDesk 交付流程

每轮完成仓库修改后，都要升版本、重新打包、提交 Git，并推送到 GitHub。只读排查不触发交付。

1. 未指定版本时，在仓库及已有交付中最高的版本基础上增加补丁号，不复用旧版本号。同步 `CMakeLists.txt`、`Cargo.toml` / `Cargo.lock`、`net/cmd/nyadesk-net/main.go`、`net/mobile/engine.go` 和 `ui/app.rc`（含数字与字符串版本）。安装器版本由打包脚本从 CMake 读取。
2. 按 README 的 Release 流程生成 Windows x64 安装包 `dist/NyaDesk-Setup-<version>.exe`、便携包 `dist/NyaDesk-win64-<version>.zip` 和 Ubuntu 24.04 x64 安装包 `dist/nyadesk_<version>_amd64.deb`。运行与改动相关的测试，校验包内版本、运行库和主要组件。验证 Linux 包的安装、启动和卸载。每个包都使用本轮构建产物。
3. 仅暂存本轮相关的源文件，版本号和对应改动都要纳入提交；不提交 `dist/` 或构建产物。检查远端分支后正常推送，不强推。确认 GitHub 的分支指向本轮提交。
4. 每次升级安装包版本，都为已推送的提交创建 `v<version>` GitHub Release。先建草稿、上传并核对同版本的 Windows 安装包、便携 ZIP 和 Linux `.deb`，再发布。附简短变更说明，汇报 Release、提交和验证结果。不推送二进制到 Git 历史，不覆盖已有版本或已发布的附件。
