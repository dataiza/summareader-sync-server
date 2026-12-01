#!/usr/bin/env bash
# Builds the operator's web page and puts it in webui/, where the server
# embeds it with go:embed.
#
# Every way of building the server runs this first. Without it the server
# still builds, and shows the placeholder page at /.
set -euo pipefail

cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

command -v flutter >/dev/null || {
  echo "No Flutter toolchain, so the web page cannot be built. The server builds without it and shows a placeholder at /." >&2
  exit 1
}

(
  cd console
  flutter pub get
  # --no-web-resources-cdn: the page loads nothing from anywhere but the server.
  flutter build web --release -t lib/main_web.dart --no-web-resources-cdn
)

# Nothing registers or serves a service worker, so the file is dead weight.
rm -f console/build/web/flutter_service_worker.js

# The page is built with dart2js and the local CanvasKit, so the browser loads
# main.dart.js and one canvaskit variant only. The debug symbols and the
# skwasm and wimp renderers are never requested, and together they added about
# 40 MB to every server binary.
rm -f console/build/web/canvaskit/skwasm* console/build/web/canvaskit/wimp*
find console/build/web -name '*.symbols' -delete

# Everything but the two committed files goes, so a file the last build made
# and this one did not cannot linger in the binary.
find webui -mindepth 1 -maxdepth 1 ! -name placeholder.html ! -name .gitignore -exec rm -rf {} +
cp -R console/build/web/. webui/
