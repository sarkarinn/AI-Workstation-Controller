# Aider (a coding assistant built with small models in mind) on top of the harness's headless Godot
# image, so the same tasks can be run through Aider instead of the harness's own tool loop.
#   docker build -t awc-harness-godot:1.0 harness\godot     (first)
#   docker build -t awc-harness-aider:0.86.2 harness\aider
FROM awc-harness-godot:1.0
USER root
RUN apt-get update && apt-get install -y --no-install-recommends git && rm -rf /var/lib/apt/lists/* \
 && pip install --no-cache-dir aider-chat==0.86.2
USER runner
RUN git config --global user.email harness@localhost && git config --global user.name harness \
 && git config --global init.defaultBranch main && git config --global safe.directory "*"
WORKDIR /work
