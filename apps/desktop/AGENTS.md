# NyaDesk 交付流程

每轮完成仓库修改后，都要升版本、重新打包、提交 Git，并推送到 GitHub。只读排查不触发交付。

1. 未指定版本时，在仓库及已有交付中最高的版本基础上增加补丁号，不复用旧版本号。同步以下版本位置（桌面端不再有 Qt/CMakeLists.txt、net/、ui/ 等旧路径）：
   - `apps/desktop/VERSION`（纯 `x.y.z`，安装器、ZIP、`.deb`、macOS 包名和发布脚本都从这里读版本）
   - `apps/core/Cargo.toml` 的 `workspace.package.version` 与 `apps/core/Cargo.lock`
   - `apps/desktop/shell/Cargo.toml` 与 `apps/desktop/shell/Cargo.lock`（`nyadesk-shell`，产出的 `nyadesk.exe` 是 Rust 原生窗口壳）
   - `apps/network/cmd/nyadesk-net/main.go` 的 `const version` 与 `apps/network/mobile/engine.go` 的 `Version`
   - `apps/nyadesk_ui/pubspec.yaml` 的 `version: <version>+<build>` 与 `apps/nyadesk_ui/windows/CMakeLists.txt` 的 `FLUTTER_VERSION`
   - Android 的 `apps/android/app/build.gradle.kts` 的 `nyadeskVersionName`（以及需要时递增的 versionCode）
2. 按 README 的 Release 流程生成 Windows x64 安装包 `dist/NyaDesk-Setup-<version>.exe`、便携包 `dist/NyaDesk-win64-<version>.zip` 和 Ubuntu 24.04 x64 安装包 `dist/nyadesk_<version>_amd64.deb`。运行与改动相关的测试（`make test` 或各子项目独立测试入口，见 README），校验包内版本、运行库和主要组件。验证 Linux 包的安装、启动和卸载。每个包都使用本轮构建产物。
3. 仅暂存本轮相关的源文件，版本号和对应改动都要纳入提交；不提交 `dist/` 或构建产物。检查远端分支后正常推送，不强推。确认 GitHub 的分支指向本轮提交。
4. 每次升级安装包版本，都为已推送的提交创建 `v<version>` GitHub Release。先建草稿、上传并核对同版本的 Windows 安装包、便携 ZIP 和 Linux `.deb`，再发布。附简短变更说明，汇报 Release、提交和验证结果。不推送二进制到 Git 历史，不覆盖已有版本或已发布的附件。
