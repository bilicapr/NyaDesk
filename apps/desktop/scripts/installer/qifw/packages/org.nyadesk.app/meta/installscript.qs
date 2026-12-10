function Component()
{
}

Component.prototype.createOperations = function()
{
    component.createOperations();

    if (systemInfo.productType === "windows") {
        component.addOperation("CreateShortcut",
            "@TargetDir@/nyadesk.exe", "@StartMenuDir@/NyaDesk.lnk");
        component.addOperation("CreateShortcut",
            "@TargetDir@/nyadesk.exe", "@DesktopDir@/NyaDesk.lnk");
        // The maintenance tool is the uninstaller (and updater); expose it in
        // the start menu so it is easy to find.
        component.addOperation("CreateShortcut",
            "@TargetDir@/NyaDeskMaintenance.exe", "@StartMenuDir@/卸载 NyaDesk.lnk");
    } else if (systemInfo.productType === "linux") {
        component.addOperation("Execute", "chmod", "+x",
            "@TargetDir@/nyadesk",
            "@TargetDir@/bin/nyadesk-net",
            "@TargetDir@/bin/nyadesk-host");
        component.addOperation("CreateShortcut",
            "@TargetDir@/nyadesk", "@DesktopDir@/NyaDesk.desktop");
        component.addOperation("CreateShortcut",
            "@TargetDir@/nyadesk", "@StartMenuDir@/NyaDesk.desktop");
    }
}
