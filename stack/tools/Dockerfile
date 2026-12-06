# AWC tool server: offers the VMs and memory to Open WebUI (OpenAPI) and OpenHands (MCP).
FROM python:3.12-slim-bookworm
RUN pip install --no-cache-dir fastapi==0.115.6 uvicorn==0.34.0 \
 && useradd --create-home --uid 1000 tools
COPY server.py /opt/awc/server.py
USER tools
CMD ["python", "-m", "uvicorn", "--app-dir", "/opt/awc", "server:app", "--host", "0.0.0.0", "--port", "8000", "--no-access-log"]
