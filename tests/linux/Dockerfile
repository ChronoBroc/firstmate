FROM node:22-bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends git tini libnss-wrapper procps gawk jq tmux ca-certificates python3 curl && rm -rf /var/lib/apt/lists/*
RUN npm install -g tasks-axi@0.2.6
ENTRYPOINT ["/usr/bin/tini", "--"]
