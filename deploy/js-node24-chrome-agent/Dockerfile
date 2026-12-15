# Embedded-browser variant of the JS fleet. JS/TS Test Evolution projects use
# Playwright rather than system Chrome, so bake the matching managed Chromium
# once instead of paying `playwright install --with-deps` in every job.
FROM js-node24-jenkins-agent-ext

USER root

ARG PLAYWRIGHT_VER=1.66.0
RUN npm install -g "@playwright/test@${PLAYWRIGHT_VER}"     && npx playwright install --with-deps chromium     && npm cache clean --force     && rm -rf /root/.npm
