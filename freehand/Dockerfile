FROM python:3.12-slim
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 HOME=/workspace
RUN python -m pip install --no-cache-dir --only-binary=:all: freehand-ai==0.1.6 \
    && freehand --version && command -v bash
COPY server.py /opt/vims/freehand_server.py
RUN --network=none --mount=type=bind,target=/opt/verify \
    cd /opt/verify && HOME=/tmp VIMS_TEST_IMAGE=1 python -m unittest -v
WORKDIR /workspace
USER 65532:65532
EXPOSE 19700
ENTRYPOINT ["python", "-I", "/opt/vims/freehand_server.py"]
