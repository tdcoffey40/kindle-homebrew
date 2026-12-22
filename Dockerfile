# Builds the kindlepw2 cross toolchain from source (no registry auth needed).
FROM ubuntu:24.04

RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential autoconf automake bison flex gawk libtool libtool-bin \
    libncurses-dev curl file git gperf help2man texinfo unzip wget xz-utils \
    ca-certificates python3 \
 && rm -rf /var/lib/apt/lists/*

# crosstool-NG refuses to run as root
RUN useradd -m -s /bin/bash kox
USER kox
WORKDIR /home/kox

RUN git clone --depth 1 https://github.com/koreader/koxtoolchain.git
# Builds gcc/glibc/binutils for arm-kindlepw2-linux-gnueabi -> ~/x-tools
RUN cd koxtoolchain && ./gen-tc.sh kindlepw2

# Convenience: put the cross bin on PATH for interactive use
RUN echo 'export PATH=$(ls -d /home/kox/x-tools/*/bin | head -1):$PATH' >> /home/kox/.bashrc
WORKDIR /work
