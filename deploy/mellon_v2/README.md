# Isolated Mellon v2 web target

The v2 release web build is served from a unique, disposable nginx container.
It is deliberately unrelated to the legacy `mellon-chat-web` container and
must never reuse port 8081.

Build release web with pinned, same-origin engine and font resources:

```sh
flutter build web --release --no-web-resources-cdn --no-wasm-dry-run
node scripts/mellon_v2/write_build_manifest.mjs \
  apps/mellon_v2_flutter/build/web
```

`write_build_manifest.mjs` fails closed if CanvasKit or Roboto would be loaded
from a third-party CDN. Web always uses its current origin and the nginx
`/oauth` and `/v1` proxy below; never embed a cross-origin control-plane URL in
a web release. Deployed web builds use the default external authentication
path. Synthetic auth is reserved for local automated tests and must not be
compiled into a served bundle.

Mount the release `build/web` directory read-only at
`/usr/share/nginx/html`, mount `nginx.conf.template` read-only at
`/etc/nginx/templates/default.conf.template`, set `CONTROL_PLANE_PORT` to the
unique host-loopback control-plane port, and set
`NGINX_ENVSUBST_FILTER=CONTROL_PLANE_PORT`. Add the Docker host-gateway mapping
for `host.docker.internal`, publish container port 8080 on a unique host
loopback port, and give the container a run-specific name.

The template serves SPA routes and same-origin proxies `/oauth`, `/v1`, and
`/healthz`. It includes restrictive browser headers and does not expose local
debug logs. Test containers/data are removed only as an explicit cleanup step;
the human-facing legacy container remains untouched.
