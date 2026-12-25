#!/bin/sh
set -u

# Prepare the local Kanidm history userscript before the image starts its web
# server. This injects scripts only; it does not patch Stremio application code.
if ! node /usr/local/bin/stremio-local-history-patch.js; then
    echo "Stremio local Kanidm history preparation failed" >&2
    exit 1
fi

# Keep the ordering helper in the same container/network namespace as Stremio
# and Torrentio. The image's normal startup remains the foreground process.
node /usr/local/bin/torrentio-order-proxy.js &
proxy_pid=$!
sleep 1
if ! kill -0 "$proxy_pid" 2>/dev/null; then
    echo "torrentio ordering proxy failed to start" >&2
    exit 1
fi

if [ "$#" -eq 0 ]; then
    set -- /srv/stremio-server/stremio-web-service-run.sh
fi
exec "$@"
