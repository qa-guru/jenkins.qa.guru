# Embedded-browser variant of the Alpine Python fleet. Alpine/musl requires
# the distribution Chromium pair; Chrome for Testing linux64 is glibc-only.
FROM python-python314-jenkins-agent-ext

USER root

RUN apk add --no-cache         chromium         chromium-chromedriver     && mv /usr/lib/chromium/chromium /usr/lib/chromium/chromium.real     && rm -rf /var/cache/apk/*
COPY chromium-wrapper.sh /usr/lib/chromium/chromium
RUN chmod 755 /usr/lib/chromium/chromium     && chromedriver --version
