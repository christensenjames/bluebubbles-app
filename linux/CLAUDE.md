# linux/ — Linux Native (Minimal Custom Code)

C++ code: `main.cc` + `my_application.cc/h` — standard GTK-based Flutter app wrapper, plus a workaround that rebuilds Flutter 3.50's Wayland subsurface on a scale change (flutter/flutter#196476; remove once the engine fix ships). `splash_screen.cc/h` — native splash screen shown before the Flutter engine attaches.

## Distribution Packages (project root)
- `flatpak/` — Flatpak package (`app.bluebubbles.BlueBubbles`)
- `snap/` — Snap package (`snapcraft.yaml`); core24 base, amd64/arm64, GNOME extension

## Notable Dependencies
- `desktop_webview_auth` — WebKit2GTK 4.1 (custom fork) for OAuth WebView
- ALSA audio support configured via snap layout
- GTK plugs include network, camera, desktop, wayland, x11, and opengl

## Flutter-Side Linux Code
- `lib/utils/window_effects.dart` — window transparency (limited on Linux)
- `lib/app/wrappers/titlebar_wrapper.dart` — custom titlebar
