FROM docker.io/library/python:3.13-alpine@sha256:758d04216452bb905dc25d2c34792b88c111eb4306b754a4cabb655293fca8a5
COPY uploader.py /app/uploader.py
USER 65532:65532
ENTRYPOINT ["python3", "-I", "/app/uploader.py"]
