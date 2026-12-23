FROM n0computer/iroh-relay:v1.0.3 AS relay
FROM python:3.13-alpine
COPY --from=relay /iroh-relay /iroh-relay
COPY gate.py relay.toml /
CMD ["python3", "/gate.py"]
