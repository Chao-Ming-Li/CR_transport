CXX = c++
CXXFLAGS = -std=c++20 -O2 -Wall -Wextra -Wpedantic

ifeq ($(shell uname -s),Darwin)
LIBOMP_PREFIX ?= $(shell if command -v brew >/dev/null 2>&1; then brew --prefix libomp; fi)
OMP_CXXFLAGS ?= -Xpreprocessor -fopenmp -I$(LIBOMP_PREFIX)/include
OMP_LDLIBS ?= -L$(LIBOMP_PREFIX)/lib -Wl,-rpath,$(LIBOMP_PREFIX)/lib -lomp
else
OMP_CXXFLAGS ?= -fopenmp
OMP_LDLIBS ?= -fopenmp
endif

SOURCES = configuration.cpp field.cpp initialization.cpp spatial_solver.cpp momentum_solver.cpp nuclear_solver.cpp pp_solver.cpp
HEADERS = configuration.hpp field.hpp initialization.hpp spatial_solver.hpp momentum_solver.hpp nuclear_solver.hpp cross_section.hpp pp_solver.hpp
TESTS = test_field test_spatial test_momentum test_diffusion_model test_nuclear test_gas test_pp test_tables

# CUDA backend (CUDA_PORT.md, CUDA_PORT_CODEX.md). Needs nvcc >= 12 for -std=c++20; not part of all/test.
# CUDA_ARCH lists compute capabilities: 86 = RTX 3090, 80 = A100.
# Port to this branch in progress (CUDA_PORT_CODEX.md): test_cuda_tables builds from step C2; test_cuda is
# rebuilt step by step from C3 and links only the kernels already ported (CUDA_PORTED_*). The remaining
# kernels and cr_solver_cuda are ported in C4-C9 and join the cuda target then.
NVCC ?= nvcc
CUDA_ARCH ?= 80 86
NVCCFLAGS ?= -O3 -std=c++20 $(foreach a,$(CUDA_ARCH),-gencode arch=compute_$(a),code=sm_$(a)) -Xcompiler -Wall,-Wextra
CUDA_HEADERS = cuda/cuda_check.cuh cuda/device_state.cuh cuda/device_tables.cuh cuda/kernels_source.cuh cuda/kernels_diffusion.cuh cuda/kernels_boundary.cuh cuda/kernels_advection.cuh cuda/kernels_momentum.cuh cuda/kernels_nuclear.cuh cuda/gpu_evolver.cuh cuda/kernels_pp.cuh
CUDA_SOURCES = cuda/kernels_source.cu cuda/kernels_diffusion.cu cuda/kernels_boundary.cu cuda/kernels_advection.cu cuda/kernels_momentum.cu cuda/kernels_nuclear.cu cuda/kernels_pp.cu cuda/gpu_evolver.cu
CUDA_PORTED_HEADERS = cuda/cuda_check.cuh cuda/device_state.cuh cuda/device_tables.cuh cuda/kernels_source.cuh cuda/kernels_boundary.cuh cuda/kernels_diffusion.cuh cuda/kernels_advection.cuh cuda/kernels_momentum.cuh cuda/kernels_nuclear.cuh cuda/kernels_pp.cuh
CUDA_PORTED_SOURCES = cuda/kernels_source.cu cuda/kernels_boundary.cu cuda/kernels_diffusion.cu cuda/kernels_advection.cu cuda/kernels_momentum.cu cuda/kernels_nuclear.cu cuda/kernels_pp.cu

.PHONY: all openmp test test-openmp cuda test-cuda clean
all: cr_solver
openmp: cr_solver_omp

cr_solver: main.cpp $(SOURCES) $(HEADERS)
	$(CXX) $(CXXFLAGS) main.cpp $(SOURCES) -o $@

$(TESTS): %: %.cpp $(SOURCES) $(HEADERS)
	$(CXX) $(CXXFLAGS) $< $(SOURCES) -o $@

cr_solver_omp: main.cpp $(SOURCES) $(HEADERS)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) $(OMP_CXXFLAGS) main.cpp $(SOURCES) $(LDFLAGS) $(OMP_LDLIBS) -o $@

$(addsuffix _omp,$(TESTS)): %_omp: %.cpp $(SOURCES) $(HEADERS)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) $(OMP_CXXFLAGS) $< $(SOURCES) $(LDFLAGS) $(OMP_LDLIBS) -o $@

test-openmp: $(addsuffix _omp,$(TESTS))
	set -e; for test in $^; do OMP_NUM_THREADS=$${OMP_NUM_THREADS:-4} ./$$test; done

test: $(TESTS)
	./test_field
	./test_spatial
	./test_momentum
	./test_diffusion_model
	./test_nuclear
	./test_gas
	./test_pp
	./test_tables

# cr_solver_cuda: main.cpp with the time loop on the GPU (same config and outputs as cr_solver).
cuda: test_cuda_tables test_cuda

cr_solver_cuda: main_cuda.cpp $(CUDA_SOURCES) $(SOURCES) $(HEADERS) $(CUDA_HEADERS)
	$(NVCC) $(NVCCFLAGS) main_cuda.cpp $(CUDA_SOURCES) $(SOURCES) -o $@

# Upload round trip of every solver table (C2). Header-only on the CUDA side.
test_cuda_tables: test_cuda_tables.cu cuda/cuda_check.cuh cuda/device_tables.cuh $(SOURCES) $(HEADERS)
	$(NVCC) $(NVCCFLAGS) test_cuda_tables.cu $(SOURCES) -o $@

test_cuda: test_cuda.cu $(CUDA_PORTED_SOURCES) $(SOURCES) $(HEADERS) $(CUDA_PORTED_HEADERS)
	$(NVCC) $(NVCCFLAGS) test_cuda.cu $(CUDA_PORTED_SOURCES) $(SOURCES) -o $@

# Needs a GPU: on a login node without one, submit cuda/test_cuda.sub instead.
test-cuda: test_cuda_tables test_cuda
	./test_cuda_tables
	./test_cuda

clean:
	rm -f cr_solver cr_solver_omp cr_solver_cuda test_cuda test_cuda_tables $(TESTS) $(addsuffix _omp,$(TESTS))
