function Controller()
{
    this.upgradeCheckedDir = "";
    // Run immediately on installer startup (before TargetDirectoryInUse check).
    if (installer.isInstaller()) {
        this.handleExistingInstall(installer.value("TargetDir"));
    }
}

Controller.prototype.handleExistingInstall = function(rawDir)
{
    if (!rawDir)
        return;
    var norm = rawDir.replace(/\\/g, "/").replace(/\/+$/, "");
    if (!norm || norm === this.upgradeCheckedDir)
        return;

    var maint = norm + "/NyaDeskMaintenance.exe";
    var comp = norm + "/components.xml";
    if (!installer.fileExists(maint) && !installer.fileExists(comp))
        return;

    this.upgradeCheckedDir = norm;
    var reply = QMessageBox.question(
        "nyadesk.upgrade",
        "覆盖更新 NyaDesk",
        "检测到本机已安装旧版 NyaDesk：\n" + norm +
            "\n\n是否自动关闭正在运行的 NyaDesk 并直接覆盖更新？\n（你的设备 ID、服务器地址与配置将完整保留）",
        QMessageBox.Yes | QMessageBox.No,
        QMessageBox.Yes
    );
    if (reply != QMessageBox.Yes)
        return;

    // Request elevation so performOperation runs inside QtIFW's elevated helper.
    if (!installer.gainAdminRights()) {
        QMessageBox.warning(
            "nyadesk.upgrade.uac",
            "需要管理员权限",
            "未能获取管理员权限，无法自动清理旧版安装目录。请以管理员身份运行安装程序或更换目录。",
            QMessageBox.Ok
        );
        return;
    }

    if (systemInfo.productType === "windows") {
        var winDir = norm.replace(/\//g, "\\");
        var script =
            "taskkill /F /IM nyadesk.exe >nul 2>&1 & " +
            "taskkill /F /IM nyadesk-net.exe >nul 2>&1 & " +
            "taskkill /F /IM nyadesk-host.exe >nul 2>&1 & " +
            "ping -n 2 127.0.0.1 >nul & " +
            "rmdir /S /Q \"" + winDir + "\"";
        installer.performOperation("Execute", ["{0,1,2,3,5,32,128}", "cmd", "/C", script]);

        if (installer.fileExists(comp))
            installer.performOperation("Delete", [comp]);
        if (installer.fileExists(maint))
            installer.performOperation("Delete", [maint]);
        if (installer.fileExists(norm + "/NyaDeskMaintenance.dat"))
            installer.performOperation("Delete", [norm + "/NyaDeskMaintenance.dat"]);
        if (installer.fileExists(norm + "/NyaDeskMaintenance.ini"))
            installer.performOperation("Delete", [norm + "/NyaDeskMaintenance.ini"]);
    } else {
        installer.performOperation("Execute", ["{0,1}", "pkill", "-f", "nyadesk"]);
        installer.performOperation("Execute", ["{0,1}", "rm", "-rf", norm]);
    }

    if (installer.fileExists(maint) || installer.fileExists(comp)) {
        this.upgradeCheckedDir = "";
        QMessageBox.warning(
            "nyadesk.upgrade.locked",
            "旧版文件被占用",
            "旧版 NyaDesk 目录仍有文件被占用，未能完全清理。\n请先完全退出 NyaDesk 后重新运行安装程序。",
            QMessageBox.Ok
        );
    }
}

Controller.prototype.TargetDirectoryPageCallback = function()
{
    if (!installer.isInstaller())
        return;
    var self = this;
    var page = gui.currentPageWidget();
    var currentDir = (page && page.TargetDirectoryLineEdit)
                         ? page.TargetDirectoryLineEdit.text
                         : installer.value("TargetDir");
    this.handleExistingInstall(currentDir);

    if (page && page.TargetDirectoryLineEdit) {
        page.TargetDirectoryLineEdit.editingFinished.connect(function() {
            self.handleExistingInstall(page.TargetDirectoryLineEdit.text);
        });
    }
}
