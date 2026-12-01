
---

### Running it on Linux

```sh
chmod +x SummaReaderSync-*-x86_64.AppImage
./SummaReaderSync-*-x86_64.AppImage
```

The `chmod` is not optional and not ours: a browser cannot preserve the execute
bit, so without it your file manager offers to *open* the AppImage with
something instead of running it. In a file manager: Properties → Permissions →
**Allow executing file as program**.

One file, no repository and no package manager. It offers once to add itself to
your applications menu, and it updates itself from here.

### Running it on a Mac

Open `SummaReaderSync-*.dmg`, if this release has one, and drag the app to
Applications. It is signed and notarized, and carries its own server. It does
not update itself: download the next release's image when you want it.

### Running it on Windows

Run `summareader-sync-console-windows-x64-setup.exe`. It installs for you
alone unless you choose all users, adds a Start menu entry (and a desktop icon
if you ask), and carries its own server. The installer is not signed, so
Windows shows "Windows protected your PC": choose **More info**, then **Run
anyway**. That is expected, and your antivirus may ask as well. Uninstalling
removes the program and any service it set up, and keeps your library. If you
installed it for you alone and set up the system service (*Run from boot*),
remove that from the window first: the uninstaller has no administrator rights
to remove it.
