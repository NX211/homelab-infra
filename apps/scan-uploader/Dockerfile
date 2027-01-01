FROM docker.io/library/python:3.15-alpine@sha256:13776e2caf0d34b5e76aedb7cec8682d4912b694e2cfda15ec7391124c1d211b
COPY uploader.py /app/uploader.py
USER 65532:65532
ENTRYPOINT ["python3", "-I", "/app/uploader.py"]
