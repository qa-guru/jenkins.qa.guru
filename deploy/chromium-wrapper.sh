#!/bin/sh
# chrome под root в docker падает без --no-sandbox; chromedriver запускает
# бинарь напрямую, минуя обёртку дистрибутива — поэтому подменяем сам binary.
exec /usr/lib/chromium/chromium.real --no-sandbox --disable-dev-shm-usage "$@"
