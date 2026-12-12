FROM python:3.14-alpine

COPY telegram-egress/telegram_egress_relay.py /usr/local/bin/telegram_egress_relay.py

ENTRYPOINT ["python3", "/usr/local/bin/telegram_egress_relay.py"]
