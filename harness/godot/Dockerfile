# Headless Godot for the reliability harness. Model-written code runs here, never on Windows:
# the harness starts it with no network and only the run's workspace mounted.
FROM python:3.12-slim-bookworm
ARG GODOT_VERSION=4.7.2
ARG GODOT_SHA256=cadd3204e728a35d3f13adb7fd0d7902636b79f6b95c40c265eb73b6c35329e4
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl unzip libfontconfig1 \
 && curl -fsSL -o /tmp/godot.zip "https://github.com/godotengine/godot/releases/download/${GODOT_VERSION}-stable/Godot_v${GODOT_VERSION}-stable_linux.x86_64.zip" \
 && echo "${GODOT_SHA256}  /tmp/godot.zip" | sha256sum -c - \
 && unzip /tmp/godot.zip -d /opt/godot && mv /opt/godot/Godot_v${GODOT_VERSION}-stable_linux.x86_64 /usr/local/bin/godot \
 && rm -rf /tmp/godot.zip /opt/godot && apt-get purge -y curl unzip && apt-get autoremove -y && rm -rf /var/lib/apt/lists/*
RUN useradd -m runner
USER runner
WORKDIR /work
# Godot writes its editor settings on first start; doing it once here keeps runs quiet and fast.
RUN godot --headless --version
