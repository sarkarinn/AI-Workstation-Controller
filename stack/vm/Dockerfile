# AWC VM: a Linux workspace the assistant uses for risky, untrusted or heavy tasks.
# It is a Docker container rather than a full virtual machine (Windows 10 Home has no
# Hyper-V), but it is isolated the same way that matters here: no access to Windows
# files except the AWC Outputs folder, and no internet unless switched on.
#
# Preloaded so it can do useful work: documents, charts, spreadsheets and data, plus
# the "functions" in /opt/awc/functions: clip video from almost any site (yt-dlp, ffmpeg),
# record a stream or a web page, read a page in Firefox with mandatory ad-blocking,
# and inspect an untrusted site. Finished files go in workspace/outputs, which is the
# user's Documents\AWC Outputs folder.
FROM python:3.12-slim-bookworm

ENV PLAYWRIGHT_BROWSERS_PATH=/opt/awc/browsers \
    PIP_DISABLE_PIP_VERSION_CHECK=1

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      git curl ca-certificates jq nano unzip zip procps tini sqlite3 pandoc \
      ffmpeg file libatomic1 \
 && pip install --no-cache-dir \
      fastapi==0.115.6 uvicorn==0.34.0 \
      numpy pandas matplotlib openpyxl python-docx python-pptx reportlab markdown \
      pillow requests beautifulsoup4 pyyaml tabulate chess \
      "yt-dlp[default]==2026.12.6" deno==2.9.8 playwright==1.65.3 adblock==0.6.0 \
 && python -m playwright install --with-deps firefox \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --create-home --uid 1000 --shell /bin/bash agent \
 && mkdir -p /home/agent/workspace/outputs && chown -R agent:agent /home/agent/workspace

# The toolbox: the user's list of programs in toolbox.txt ("apt" and "pip" lines; the "core"
# lines above are listed there too, so the whole VM can be seen in one place). Changing the
# list rebuilds from here: Rebuild on the control panel's Toolbox tab, or
# Set-AWCVM.ps1 -Action Rebuild. `awc-tools` in a VM prints the list.
COPY toolbox.txt /opt/awc/toolbox.txt
COPY bin/install-toolbox bin/awc-tools bin/transcribe /usr/local/bin/
RUN sed -i 's/\r$//' /usr/local/bin/install-toolbox /usr/local/bin/awc-tools /usr/local/bin/transcribe \
 && chmod 755 /usr/local/bin/install-toolbox /usr/local/bin/awc-tools /usr/local/bin/transcribe \
 && install-toolbox /opt/awc/toolbox.txt
ENV AWC_WHISPER_MODEL=/opt/awc/models/whisper-base
# uBlock Origin in every Firefox in the VMs, as standard: a pinned, checksummed copy, baked into
# the image so it survives every rebuild. Playwright's Firefox ignores enterprise policies, so
# browser.py puts this file into each fresh Firefox profile. Site inspection leaves it out, to
# see everything a site really tries to load.
ARG UBLOCK_URL=https://addons.mozilla.org/firefox/downloads/file/5316374/ublock_origin-1.77.4.xpi
ARG UBLOCK_SHA256=5ffd52b863d5a02a639423e90252f7a7f8866c5599e360970f4d1f69dfc4b74a
RUN mkdir -p /opt/awc/firefox \
 && curl -fsSL -o /opt/awc/firefox/ublock_origin.xpi "$UBLOCK_URL" \
 && echo "$UBLOCK_SHA256  /opt/awc/firefox/ublock_origin.xpi" | sha256sum -c - \
 && chmod -R a+rX /opt/awc/firefox
# Ad and tracker filter lists (the same lists uBlock Origin uses) and a known-malware
# list for site inspection. Rebuilding the image (Update-AWC.ps1) refreshes them.
ARG LISTS_DATE=unset
RUN mkdir -p /opt/awc/filters && cd /opt/awc/filters \
 && echo "$LISTS_DATE" > fetched.txt \
 && curl -fsSL -o easylist.txt https://easylist.to/easylist/easylist.txt \
 && curl -fsSL -o easyprivacy.txt https://easylist.to/easylist/easyprivacy.txt \
 && curl -fsSL -o ublock-filters.txt https://ublockorigin.github.io/uAssets/filters/filters.txt \
 && curl -fsSL -o urlhaus.txt https://malware-filter.gitlab.io/malware-filter/urlhaus-filter-ag.txt \
 && date -u +%Y-%m-%d >> fetched.txt

COPY agent.py /opt/awc/agent.py
COPY functions/ /opt/awc/functions/
USER agent
WORKDIR /home/agent
ENV PIP_USER=1 PATH=/home/agent/.local/bin:$PATH MPLCONFIGDIR=/tmp/matplotlib HOME=/home/agent
ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["sh", "-c", "mkdir -p /home/agent/workspace/outputs && exec python -m uvicorn --app-dir /opt/awc agent:app --host 0.0.0.0 --port 8000 --no-access-log"]
