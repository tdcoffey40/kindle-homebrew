# Cross-compile for Kindle PW2+ (FW < 5.16.3 => kindlepw2 toolchain)
# CROSS is the gcc prefix, injected by build.sh from inside the container.
CROSS ?= arm-kindlepw2-linux-gnueabi-
CC     := $(CROSS)gcc
CFLAGS := -O2 -Wall -Wextra
OUT    := out
SRC    := src/hello.c

all: $(OUT)/hello

$(OUT)/hello: $(SRC)
	@mkdir -p $(OUT)
	$(CC) $(CFLAGS) -o $@ $(SRC)

clean:
	rm -rf $(OUT)/hello
