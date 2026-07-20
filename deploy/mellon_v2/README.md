# Isolated Mellon v2 web target

The v2 release web build is served from a unique, disposable nginx container.
It is deliberately unrelated to the legacy `mellon-chat-web` container and
must never reuse port 8081.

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
