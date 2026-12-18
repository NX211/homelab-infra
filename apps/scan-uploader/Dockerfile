FROM docker.io/library/python:3.13-alpine@sha256:2dafa4c95926379dcc636436837cce19e084c7c42cf65f141e011529febca06e
COPY uploader.py /app/uploader.py
USER 65532:65532
ENTRYPOINT ["python3", "-I", "/app/uploader.py"]
