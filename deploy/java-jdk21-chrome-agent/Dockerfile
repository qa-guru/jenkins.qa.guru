# Embedded-browser variant of the JDK21 fleet. Built as a layer on top of the
# regular educational image so the browserless base contract stays unchanged.
FROM java-jdk21-jenkins-agent-ext

USER root

RUN apt-get update     && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends         chromium         chromium-driver     && mv /usr/lib/chromium/chromium /usr/lib/chromium/chromium.real     && rm -rf /var/lib/apt/lists/*
COPY chromium-wrapper.sh /usr/lib/chromium/chromium
RUN chmod 755 /usr/lib/chromium/chromium     && /usr/bin/chromedriver --version
