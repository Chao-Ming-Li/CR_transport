// GPU tests for the CUDA backend on the codex/pde physics (CUDA_PORT_CODEX.md).
// The file is rebuilt one port step at a time; the claude/pde version
// (CUDA_PORT.md steps 2-9) is the template for the sections still to come.
// Step 2 (kept): device query, error handling, DeviceBuffer and DeviceState
// round trips, FP64 bit-exactness. Table uploads: test_cuda_tables.cu (C2).
// C3: sparse source injection.
#include "cuda/cuda_check.cuh"
#include "cuda/device_state.cuh"
#include "cuda/kernels_source.cuh"

#include "initialization.hpp"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

namespace {

    using namespace cr_cuda;

    void check(bool ok, const std::string &what) {
        if (!ok) throw std::runtime_error("CUDA test failed: " + what);
    }

    // Bitwise comparison of a device array with the host original.
    template <class T>
    bool same(const T *device, const std::vector<T> &host) {
        if (host.empty()) return true;
        if (!device) return false;
        std::vector<T> back(host.size());
        CUDA_CHECK(cudaMemcpy(back.data(), device, host.size() * sizeof(T), cudaMemcpyDeviceToHost));
        return std::memcmp(back.data(), host.data(), host.size() * sizeof(T)) == 0;
    }

    bool bitwise_equal(const Field3D &a, const Field3D &b) {
        return a.data().size() == b.data().size() &&
               std::memcmp(a.data().data(), b.data().data(), a.data().size() * sizeof(double)) == 0;
    }

    int device_summary() {
        int count = 0;
        const cudaError_t error = cudaGetDeviceCount(&count);
        if (error != cudaSuccess || count == 0) {
            std::cerr << "No usable CUDA device (" << cudaGetErrorString(error)
                      << "). Run this test on a GPU node, e.g. condor_submit cuda/test_cuda.sub.\n";
            return 0;
        }
        int device = 0, driver = 0, runtime = 0;
        CUDA_CHECK(cudaGetDevice(&device));
        CUDA_CHECK(cudaDriverGetVersion(&driver));
        CUDA_CHECK(cudaRuntimeGetVersion(&runtime));
        cudaDeviceProp p{};
        CUDA_CHECK(cudaGetDeviceProperties(&p, device));
        std::printf("Device %d of %d: %s, compute capability %d.%d, %d SMs, %.1f GB, L2 %.1f MB\n",
                    device, count, p.name, p.major, p.minor, p.multiProcessorCount,
                    p.totalGlobalMem / 1e9, p.l2CacheSize / 1048576.0);
        std::printf("Driver %d.%d, runtime %d.%d\n", driver / 1000, (driver % 1000) / 10, runtime / 1000, (runtime % 1000) / 10);
        return count;
    }

    __global__ void fma_kernel(const double *x, double *y, std::size_t n) {
        const std::size_t i = blockIdx.x * static_cast<std::size_t>(blockDim.x) + threadIdx.x;
        if (i < n) y[i] = __fma_rn(x[i], 3.0, 1.0 / 7.0);
    }

    // Negates physical cells of every species and rigidity bin; ghosts untouched.
    __global__ void negate_physical(StateView v) {
        const int j = blockIdx.x * blockDim.x + threadIdx.x;
        const int i = blockIdx.y;
        const int sk = blockIdx.z; // s*nrigidity + k
        if (j >= v.nz) return;
        const int s = sk / v.nrigidity, k = sk % v.nrigidity;
        double *q = v.q + s * v.species_stride + k * v.plane;
        q[(i + DeviceState::NG) * v.row + (j + DeviceState::NG)] *= -1.0;
    }

    void test_errors() {
        bool thrown = false;
        try {
            CUDA_CHECK(cudaSetDevice(-1));
        } catch (const std::runtime_error &e) {
            thrown = std::string(e.what()).find("cudaSetDevice(-1)") != std::string::npos;
        }
        check(thrown, "CUDA_CHECK throws with the failing expression");
        cudaGetLastError(); // Clear the (non-sticky) error.
        CUDA_CHECK(cudaSetDevice(0));
    }

    void test_buffer() {
        std::vector<double> host(100003);
        for (std::size_t i = 0; i < host.size(); ++i)
            host[i] = std::ldexp(std::sin(1.0 + i), static_cast<int>(i % 2000) - 1000); // incl. subnormals
        host[0] = -0.0;
        DeviceBuffer<double> a(host);
        check(a.size() == host.size(), "buffer size");
        check(a.to_host() == host && same(a.data(), host), "buffer round trip");

        DeviceBuffer<double> b(std::move(a));
        check(a.data() == nullptr && a.size() == 0 && same(b.data(), host), "buffer move");

        std::vector<double> part(10, 42.0), back(10);
        b.upload(part.data(), part.size(), 500);
        b.download(back.data(), back.size(), 500);
        check(back == part, "buffer offset copy");
        bool range = false;
        try { b.download(back.data(), back.size(), host.size() - 5); } catch (const std::out_of_range &) { range = true; }
        check(range, "buffer range check");

        // Kernel launch and FP64 rounding identical to the host.
        DeviceBuffer<double> x(host), y(host.size());
        const int threads = 256;
        fma_kernel<<<static_cast<unsigned>((host.size() + threads - 1) / threads), threads>>>(x.data(), y.data(), host.size());
        CUDA_CHECK_KERNEL();
        std::vector<double> expected(host.size());
        for (std::size_t i = 0; i < host.size(); ++i) expected[i] = std::fma(host[i], 3.0, 1.0 / 7.0);
        check(same(y.data(), expected), "FP64 fma bit-exact on device");

        DeviceBuffer<int> empty(std::vector<int>{});
        check(empty.size() == 0 && empty.to_host().empty(), "empty buffer");
    }

    void test_state(const SpatialGrid &grid, const RgGrid &Rg, int species, const char *label) {
        std::vector<Field3D> q(species, Field3D(grid, Rg)), back(species, Field3D(grid, Rg));
        for (int s = 0; s < species; ++s) {
            auto d = q[s].data();
            for (std::size_t n = 0; n < d.size(); ++n) d[n] = (s + 1) * 1e-300 * std::exp(0.001 * n) + n; // ghosts too
        }
        DeviceState state(species, q.front());
        state.upload(q);
        state.download(back);
        for (int s = 0; s < species; ++s) check(bitwise_equal(q[s], back[s]), std::string("state round trip, ") + label);

        const StateView v = state.view();
        dim3 block(32), blocks((v.nz + 31) / 32, v.nR, v.species * v.nrigidity);
        negate_physical<<<blocks, block>>>(v);
        CUDA_CHECK_KERNEL();
        state.download(back);
        for (int s = 0; s < species; ++s)
            for (int k = 0; k < Rg.size(); ++k)
                for (int i = -DeviceState::NG; i < grid.nR() + DeviceState::NG; ++i)
                    for (int j = -DeviceState::NG; j < grid.nz() + DeviceState::NG; ++j) {
                        const bool physical = i >= 0 && i < grid.nR() && j >= 0 && j < grid.nz();
                        check(back[s](k, i, j) == (physical ? -q[s](k, i, j) : q[s](k, i, j)),
                              std::string("state indexing, ") + label);
                    }
        std::printf("  state %-14s %d species, %.1f MB\n", label, species, state.bytes() / 1e6);
    }

    // max|a - b| / max|b| over physical cells; also whether ghosts are bitwise equal
    // and how many physical cells differ bitwise.
    struct Comparison {
        double relative = 0.0;
        std::size_t bit_differences = 0;
        bool ghosts_equal = true;
    };

    Comparison compare(const Field3D &gpu, const Field3D &cpu) {
        Comparison c;
        double max_diff = 0.0, max_ref = 0.0;
        for (int k = 0; k < cpu.nrigidity(); ++k)
            for (int i = -Field3D::NG; i < cpu.nR() + Field3D::NG; ++i)
                for (int j = -Field3D::NG; j < cpu.nz() + Field3D::NG; ++j) {
                    const double a = gpu(k, i, j), b = cpu(k, i, j);
                    const bool physical = i >= 0 && i < cpu.nR() && j >= 0 && j < cpu.nz();
                    const bool bits_differ = std::memcmp(&a, &b, sizeof(double)) != 0;
                    if (!physical) {
                        c.ghosts_equal = c.ghosts_equal && !bits_differ;
                        continue;
                    }
                    c.bit_differences += bits_differ;
                    max_diff = std::max(max_diff, std::abs(a - b));
                    max_ref = std::max(max_ref, std::abs(b));
                }
        c.relative = max_ref > 0.0 ? max_diff / max_ref : max_diff;
        return c;
    }

    // C3: source injection, GPU vs the sparse loop of codex main.cpp, after 1 and 20 steps.
    // Initial densities include +0.0 and -0.0 in physical cells. Most profiles have
    // zero cells (thin disk; SNR and pulsar above z = 2 kpc and beyond R = 15 kpc),
    // where a dense add would turn -0.0 into +0.0 and differ bitwise.
    void test_source(const SpatialGrid &grid, const RgGrid &Rg, const std::vector<double> &weights,
                     const std::string &profile_name, double source_R, double source_z, double cutoff_GV, const char *label) {
        const double dt = 40.0, source_rate = 1.7;
        const int species = static_cast<int>(weights.size());
        Field3D profile(grid, Rg);
        initialize_CR_source(profile, grid, Rg, source_R, source_z, 0.25 * source_R, 2.3, profile_name, cutoff_GV);

        // codex main.cpp: nonzero profile cells, listed once in storage order.
        struct SourceCell {
            std::size_t index;
            double profile;
        };
        std::vector<SourceCell> source_cells;
        for (int k = 0; k < profile.nrigidity(); ++k)
            for (int i = 0; i < grid.nR(); ++i)
                for (int j = 0; j < grid.nz(); ++j) {
                    const double value = profile(k, i, j);
                    if (value != 0.0)
                        source_cells.push_back({static_cast<std::size_t>(&profile(k, i, j) - profile.data().data()), value});
                }
        const std::size_t physical = static_cast<std::size_t>(Rg.size()) * grid.nR() * grid.nz();
        check(!source_cells.empty(), std::string("source profile has nonzero cells, ") + label);
        const bool has_zeros = source_cells.size() < physical;

        std::vector<Field3D> cpu(species, Field3D(grid, Rg));
        for (int s = 0; s < species; ++s) {
            auto d = cpu[s].data();
            for (std::size_t n = 0; n < d.size(); ++n) {
                const double value = (s + 1) * 1e-3 * std::exp(-1e-4 * n) * (1.0 + 0.5 * std::sin(n)); // ghosts too
                d[n] = n % 3 == 0 ? -0.0 : n % 3 == 1 ? 0.0 : value;
            }
        }
        std::vector<Field3D> gpu = cpu, dense = cpu;

        DeviceState state(species, cpu.front());
        state.upload(gpu);
        const DeviceSource source(profile, weights, dt, source_rate);
        check(source.species() == species, "source species count");

        auto cpu_step = [&] {
            for (int s = 0; s < species; ++s) {
                double *values = cpu[s].data().data();
                for (const SourceCell &cell : source_cells)
                    values[cell.index] += dt * source_rate * weights[s] * cell.profile;
            }
        };
        // The claude/pde loop: every physical cell. Used only to show the test can tell them apart.
        auto dense_step = [&] {
            for (int s = 0; s < species; ++s)
                for (int k = 0; k < Rg.size(); ++k)
                    for (int i = 0; i < grid.nR(); ++i)
                        for (int j = 0; j < grid.nz(); ++j)
                            dense[s](k, i, j) += dt * source_rate * weights[s] * profile(k, i, j);
        };

        for (int steps : {1, 20}) {
            const int previous = steps == 1 ? 0 : 1;
            for (int n = previous; n < steps; ++n) {
                cpu_step();
                dense_step();
                source.apply(state.view());
            }
            CUDA_CHECK(cudaDeviceSynchronize());
            state.download(gpu);
            std::size_t bits = 0, dense_bits = 0;
            for (int s = 0; s < species; ++s) {
                const Comparison c = compare(gpu[s], cpu[s]);
                check(c.ghosts_equal, std::string("source leaves ghosts untouched, ") + label);
                bits += c.bit_differences;
                dense_bits += compare(dense[s], cpu[s]).bit_differences;
            }
            check(bits == 0, std::string("source bitwise equal to the codex loop, ") + label);
            // With zero profile cells the -0.0 densities there must expose a dense add;
            // without any, the two loops are the same arithmetic.
            check(has_zeros ? dense_bits > 0 : dense_bits == 0, std::string("dense vs sparse injection, ") + label);
            std::printf("  source %-22s %-9s %2d species, %2d step%s: %zu of %zu cells nonzero, %zu cells differ (dense add: %zu)\n",
                        label, profile_name.c_str(), species, steps, steps == 1 ? " " : "s",
                        source_cells.size(), physical, bits, dense_bits);
        }

        bool shape = false;
        try {
            DeviceState other(species + 1, cpu.front());
            source.apply(other.view());
        } catch (const std::invalid_argument &) { shape = true; }
        check(shape, "source rejects a state of a different shape");
    }

} // namespace

int main() {
    try {
        if (device_summary() == 0) return 2;
        test_errors();
        test_buffer();
        std::puts("  buffer: round trip, move, offsets, range check, FP64 fma bit-exact");

        const SpatialGrid small(AxisGrid::geometric(9, 0.0, 3.0, 1.1), AxisGrid::geometric(12, 0.0, 2.0, 1.12));
        const RgGrid small_Rg = RgGrid::logarithmic(10, 1.0, 1e3);
        // codex default size: 140 x 200 geometric cells, 60 rigidity bins.
        const SpatialGrid codex(AxisGrid::geometric(140, 0.0, 30.0, 1.01), AxisGrid::geometric(200, 0.0, 10.0, 1.015));
        const RgGrid codex_Rg = RgGrid::logarithmic(61, 1.0, 1e6);
        test_state(small, small_Rg, 3, "test grid");
        test_state(codex, codex_Rg, 10, "codex grid");
        CUDA_CHECK(cudaDeviceSynchronize());
        std::puts("CUDA step 2: device buffers and state layout passed (tables: test_cuda_tables).");

        const std::vector<double> network = {1.0, 0.5, 0.25, 0.1, 0.05, 0.0, 1e-3, 2e-2, 0.7, 3.0};
        test_source(small, small_Rg, {1.0, 0.3, 1e-4}, "thin_disk", 2.0, 0.5, 0.0, "test grid");
        test_source(small, small_Rg, {1.0, 0.3, 1e-4}, "gaussian", 1.5, 0.0, 0.0, "test grid");
        test_source(codex, codex_Rg, network, "snr", 8.5, 0.0, 1e5, "codex grid");
        test_source(codex, codex_Rg, {1.0}, "pulsar", 8.5, 0.0, 0.0, "codex grid");
        test_source(codex, codex_Rg, network, "thin_disk", 10.0, 0.2, 0.0, "codex grid");
        std::puts("CUDA step C3: sparse source injection passed.");
    } catch (const std::exception &e) {
        std::cerr << e.what() << '\n';
        return 1;
    }
}
