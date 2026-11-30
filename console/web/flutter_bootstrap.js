{{flutter_js}}
{{flutter_build_config}}

// The page loads nothing from anywhere but the server that serves it. The
// engine's default fetches a font for any character the bundled fonts lack
// from Google's font servers, so it is pointed at a path of the server instead,
// where such a character draws as a missing glyph. No serviceWorkerSettings,
// so no service worker is registered: a cached copy of the page would outlive
// the server it was built for.
_flutter.loader.load({
  config: { fontFallbackBaseUrl: "fonts/" },
});
