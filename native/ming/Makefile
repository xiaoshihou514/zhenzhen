# Ming 原生推理服务的编译。要 CUDA 12.x（13.x 不再支持 GTX 1080 的 sm_61）与它支持的 g++。
#   make CUDA_HOME=/CUDA/安装目录 [HOSTCXX=g++-11] [ARCHS="61 75 86 89"] [BUILD=目录]
# 产物：$(BUILD)/ming-server（服务）、$(BUILD)/ming-test（与参考数据对齐、测速）、$(BUILD)/test-text（分词，不要显卡）。

CUDA_HOME ?= $(patsubst %/bin/nvcc,%,$(shell command -v nvcc 2>/dev/null))
HOSTCXX ?= g++
ARCHS ?= 61 75 86 89
BUILD ?= build
NVCC := $(CUDA_HOME)/bin/nvcc

GENCODE := $(foreach a,$(ARCHS),-gencode arch=compute_$(a),code=sm_$(a)) \
           -gencode arch=compute_$(lastword $(ARCHS)),code=compute_$(lastword $(ARCHS))
CXXFLAGS := -std=c++17 -O2 -Wall -Wextra -Wno-unused-parameter
NVFLAGS := -std=c++17 -O3 -ccbin $(HOSTCXX) $(GENCODE) -Xcompiler -Wall
LDLIBS := -L$(CUDA_HOME)/lib64 -Xlinker -rpath -Xlinker $(CUDA_HOME)/lib64 -lcublas -lcufft -lpthread

HOST_SRC := src/common.cpp src/json.cpp src/files.cpp src/tokenizer.cpp src/text.cpp
CUDA_SRC := src/kernels.cu src/model.cu
HOST_OBJ := $(HOST_SRC:src/%.cpp=$(BUILD)/%.o)
CUDA_OBJ := $(CUDA_SRC:src/%.cu=$(BUILD)/%.o)

.PHONY: all clean check-cuda
all: check-cuda $(BUILD)/ming-server $(BUILD)/ming-test $(BUILD)/test-text

check-cuda:
	@test -x "$(NVCC)" || { echo "找不到 nvcc：用 CUDA_HOME=… 指定 CUDA 12.x 的安装目录" >&2; exit 2; }

$(BUILD)/%.o: src/%.cpp src/*.h src/unicode_tab.inc | $(BUILD)
	$(HOSTCXX) $(CXXFLAGS) -I$(CUDA_HOME)/include -c $< -o $@

$(BUILD)/%.o: src/%.cu src/*.h src/*.cuh | $(BUILD)
	$(NVCC) $(NVFLAGS) -c $< -o $@

$(BUILD)/server.o: src/server.cpp src/*.h | $(BUILD)
	$(HOSTCXX) $(CXXFLAGS) -I$(CUDA_HOME)/include -c $< -o $@

$(BUILD)/engine.o: src/engine.cpp src/*.h | $(BUILD)
	$(HOSTCXX) $(CXXFLAGS) -I$(CUDA_HOME)/include -c $< -o $@

$(BUILD)/ming-server: $(BUILD)/server.o $(BUILD)/engine.o $(HOST_OBJ) $(CUDA_OBJ)
	$(NVCC) $(NVFLAGS) $^ -o $@ $(LDLIBS)

$(BUILD)/ming-test: tests/test_ref.cu $(HOST_OBJ) $(CUDA_OBJ) src/*.h
	$(NVCC) $(NVFLAGS) tests/test_ref.cu $(HOST_OBJ) $(CUDA_OBJ) -o $@ $(LDLIBS)

$(BUILD)/test-text: tests/test_text.cpp $(HOST_OBJ)
	$(HOSTCXX) $(CXXFLAGS) tests/test_text.cpp $(HOST_OBJ) -o $@ -lpthread

$(BUILD):
	mkdir -p $@

clean:
	rm -rf $(BUILD)
