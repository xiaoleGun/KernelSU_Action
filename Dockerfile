FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update -qq && \
    apt-get install -y --no-install-recommends \
      bc bison build-essential ca-certificates ccache cpio curl \
      device-tree-compiler flex gawk git libelf-dev libncurses-dev \
      libssl-dev lz4 make python3 rsync unzip zip zstd && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /work
COPY . /work

ENTRYPOINT ["bash", "scripts/run-local.sh"]
