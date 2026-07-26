{{flutter_js}}
{{flutter_build_config}}

for (const build of _flutter.buildConfig.builds) {
  build.mainJsPath = `${build.mainJsPath}?release=service-worker-free-1`;
}

// Mellon Chat v2 is a protected test surface. Do not register Flutter's
// generated service worker: authenticated application and authentication UI
// updates must become visible immediately after a deployment.
_flutter.loader.load();
