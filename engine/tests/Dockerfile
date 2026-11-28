FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends bats jq restic docker.io curl ca-certificates netcat-openbsd util-linux sqlite3 procps iproute2 git openssh-client rsync && rm -rf /var/lib/apt/lists/*
WORKDIR /engine
