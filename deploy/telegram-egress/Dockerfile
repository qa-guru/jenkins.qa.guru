FROM python:3.14-alpine@sha256:fc403c2c50f4565c87acd31ec1c134cd3bbd7819a35f3018307515d7ed1f6c86

COPY telegram-egress/telegram_egress_relay.py /usr/local/bin/telegram_egress_relay.py

ENTRYPOINT ["python3", "/usr/local/bin/telegram_egress_relay.py"]
