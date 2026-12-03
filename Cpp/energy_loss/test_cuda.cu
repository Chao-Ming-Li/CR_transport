// GPU tests for the CUDA backend on the codex/pde physics (CUDA_PORT_CODEX.md).
// The file is rebuilt one port step at a time; the claude/pde version
// (CUDA_PORT.md steps 2-9) is the template for the sections still to come.
// Step 2 (kept): device query, error handling, DeviceBuffer and DeviceState
// round trips, FP64 bit-exactness. Table uploads: test_cuda_tables.cu (C2).
// C3: sparse source injection. C4: CN-ADI diffusion (codex grids, z tile sizes).
// C5: advection (codex division form, both directions always, five wind profiles).
// C6: momentum (log-rigidity PLM remap, Strang split around CN diffusion).
// C7: nuclear reactions (Be10 decay, codex operation order).
// C8: pp losses (discrete bitwise; continuous to 1e-12, log/expm1 on the device).
// C9: GpuEvolver vs the codex main.cpp loop (intervals, tails, graphs, profile).
// C11: divide() of fast_divide.cuh equals __ddiv_rn bitwise (random and edge-case operands).
#include "cuda/cuda_check.cuh"
#include "cuda/gpu_evolver.cuh"
#include "cuda/device_state.cuh"
#include "cuda/fast_divide.cuh"
#include "cuda/kernels_advection.cuh"
#include "cuda/kernels_momentum.cuh"
#include "cuda/kernels_nuclear.cuh"
#include "cuda/kernels_pp.cuh"
#include "cuda/kernels_diffusion.cuh"
#include "cuda/kernels_source.cuh"

#include "cross_section.hpp"
#include "initialization.hpp"
#include "pp_solver.hpp"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <limits>
#include <memory>
#include <optional>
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

    // C11: divide(a, d, reciprocal_or_zero(d)) vs __ddiv_rn(a, d), bitwise. Operands: random
    // mantissas, all-ones and power-of-two neighbourhoods, both signs, zeros and subnormals for a;
    // a in 2^[emin_a, emax_a], |d| in 2^[emin_d, emax_d].
    __device__ __forceinline__ unsigned long long mix64(unsigned long long x) {
        x ^= x >> 33; x *= 0xff51afd7ed558ccdULL; x ^= x >> 33; x *= 0xc4ceb9fe1a85ec53ULL; x ^= x >> 33;
        return x;
    }
    __device__ double make_double(unsigned long long bits, int emin, int emax, int mode) {
        unsigned long long m = bits & 0xFFFFFFFFFFFFFULL;
        if (mode == 1) m = 0xFFFFFFFFFFFFFULL ^ (bits >> 60);
        if (mode == 2) m = bits >> 60;
        const int e = emin + static_cast<int>((bits >> 52) % static_cast<unsigned long long>(emax - emin + 1));
        return __longlong_as_double(static_cast<long long>((static_cast<unsigned long long>(e + 1023) << 52) | m));
    }
    __global__ void division_check(unsigned long long *bad, unsigned long long seed, int emin_a, int emax_a, int emin_d, int emax_d,
                                   int iterations) {
        const unsigned long long t = blockIdx.x * static_cast<unsigned long long>(blockDim.x) + threadIdx.x;
        for (int n = 0; n < iterations; ++n) {
            const unsigned long long r1 = mix64(seed ^ (t * 0x9E3779B97F4A7C15ULL + n)), r2 = mix64(r1 + 0x632BE59BD9B4E019ULL);
            double a = make_double(r1, emin_a, emax_a, (r1 >> 62) == 1 ? 1 : (r1 >> 62) == 2 ? 2 : 0);
            if (r2 & 1) a = -a;
            if ((r1 & 0xF0) == 0x10) a = (r1 & 0x100) ? 0.0 : -0.0;
            if ((r1 & 0xF0) == 0x20) a = __longlong_as_double(static_cast<long long>(r1 & 0x800FFFFFFFFFFFFFULL));
            const int mode = static_cast<int>((r2 >> 61) % 4);
            double d = make_double(r2, emin_d, emax_d, mode == 3 ? 0 : mode);
            if (r2 & 0x200) d = -d;
            const double fast = divide(a, d, reciprocal_or_zero(d)), exact = __ddiv_rn(a, d);
            if (__double_as_longlong(fast) != __double_as_longlong(exact)) atomicAdd(bad, 1ULL);
        }
    }

    void test_division() {
        DeviceBuffer<unsigned long long> bad(1);
        const int blocks = 1024, threads = 256, iterations = 128;
        const struct { int ea0, ea1, ed0, ed1; } ranges[] = {{-900, 900, 0, 0}, {-900, 900, -40, 40}, {-60, 60, 0, 0},
                                                             {-1022, -800, -10, 10}, {800, 1023, -40, 40}};
        double cases = 0.0;
        for (const auto &r : ranges) {
            bad.fill_zero();
            division_check<<<blocks, threads>>>(bad.data(), 0x5DEECE66DULL + r.ea0 * 7919 + r.ed1, r.ea0, r.ea1, r.ed0, r.ed1, iterations);
            CUDA_CHECK_KERNEL();
            check(bad.to_host()[0] == 0, "divide() equals __ddiv_rn for a in 2^[" + std::to_string(r.ea0) + ", " + std::to_string(r.ea1) +
                                             "], d in 2^[" + std::to_string(r.ed0) + ", " + std::to_string(r.ed1) + "]");
            cases += static_cast<double>(blocks) * threads * iterations;
        }
        std::printf("  divide() vs __ddiv_rn: %.2e operand pairs, all bitwise equal (fallback ranges included)\n", cases);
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

    // The grid of codex main.cpp for model.cfg (domain_boundary = snap, spatial_refinement = 0):
    // R to 100 kpc from 50 pc cells growing by 3%; z to 100 kpc from 20 pc cells growing by 3%,
    // capped at 1 kpc. 140 x 200 cells; 60 rigidity bins from 10 GV to 10 PV.
    SpatialGrid codex_grid() {
        return SpatialGrid(AxisGrid::geometric_snapped(0.0, 100.0, 0.050, std::numeric_limits<double>::infinity(), 1.03),
                           AxisGrid::geometric_snapped(0.0, 100.0, 0.020, 1.0, 1.03));
    }
    RgGrid codex_Rg() { return RgGrid::logarithmic(61, 1e1, 1e7); }
    // model.cfg: D0 = 3.017e28 cm^2/s at 1 GV, delta = 1/3, vA = 30 km/s.
    cr_diffusion::DiffusionModel codex_diffusion_model() {
        const double D0 = 3.0171515377970484e28 * physical_constants::seconds_per_year /
                          (physical_constants::cm_per_kpc * physical_constants::cm_per_kpc);
        return cr_diffusion::DiffusionModel(D0, 1.0 / 3.0, 30.0);
    }

    // Smooth positive densities with unrelated values in the ghosts, which every
    // operator must ignore and overwrite exactly as the CPU does.
    std::vector<Field3D> smooth_initial(const SpatialGrid &grid, const RgGrid &Rg, int species) {
        std::vector<Field3D> q(species, Field3D(grid, Rg));
        for (int s = 0; s < species; ++s)
            for (int k = 0; k < Rg.size(); ++k)
                for (int i = -Field3D::NG; i < grid.nR() + Field3D::NG; ++i)
                    for (int j = -Field3D::NG; j < grid.nz() + Field3D::NG; ++j) {
                        const bool physical = i >= 0 && i < grid.nR() && j >= 0 && j < grid.nz();
                        q[s](k, i, j) = physical
                            ? (s + 1) * std::pow(1.0 + k, -2.7) *
                                  std::exp(-0.02 * (i - 0.3 * grid.nR()) * (i - 0.3 * grid.nR()) - 0.05 * j * j / (1.0 + 0.01 * grid.nz())) *
                                  (1.0 + 0.2 * std::sin(1.7 * i + 0.9 * j + s))
                            : -1e30 * (1 + s + k); // garbage ghosts
                    }
        return q;
    }

    // Runs cpu_all_step / gpu_step side by side from the same initial state and checks
    // the full fields after 1 and `steps` steps: bitwise (ghosts included) unless
    // tolerance > 0, then physical cells to that relative tolerance and ghosts bitwise.
    // Returns the number of physical cells that differ bitwise at the end.
    template <class CpuStep, class GpuStep>
    std::size_t compare_network_steps(std::vector<Field3D> cpu, CpuStep cpu_all_step, GpuStep gpu_step, int steps,
                                      const std::string &what, double tolerance = 0.0, bool print = true) {
        const int species = static_cast<int>(cpu.size());
        std::vector<Field3D> gpu = cpu;
        DeviceState state(species, cpu.front());
        state.upload(gpu);
        std::size_t bits = 0;
        for (int target : {1, steps}) {
            for (int n = target == 1 ? 0 : 1; n < target; ++n) {
                cpu_all_step(cpu);
                gpu_step(state.view());
            }
            CUDA_CHECK(cudaDeviceSynchronize());
            state.download(gpu);
            double worst = 0.0;
            bits = 0;
            for (int s = 0; s < species; ++s) {
                const Comparison c = compare(gpu[s], cpu[s]);
                check(c.ghosts_equal, "ghosts match CPU bitwise, " + what);
                worst = std::max(worst, c.relative);
                bits += c.bit_differences;
            }
            check(tolerance > 0.0 ? worst <= tolerance : bits == 0, "matches CPU, " + what);
            if (print)
                std::printf("  %-52s %2d species, %3d step%s: max rel diff %.2e, %zu cells differ bitwise\n",
                            what.c_str(), species, target, target == 1 ? " " : "s", worst, bits);
        }
        return bits;
    }

    // cpu_step advances one species (operators that act on each species separately).
    template <class CpuStep, class GpuStep>
    std::size_t compare_steps(const std::vector<Field3D> &cpu, CpuStep cpu_step, GpuStep gpu_step, int steps,
                              const std::string &what, double tolerance = 0.0, bool print = true) {
        return compare_network_steps(
            cpu, [&](std::vector<Field3D> &q) { for (Field3D &f : q) cpu_step(f); }, gpu_step, steps, what, tolerance, print);
    }

    // C4: diffusion, GPU vs cr_diffusion::Solver::advance(Field3D&) per species.
    void test_diffusion(const SpatialGrid &grid, const RgGrid &Rg, int species, cr_diffusion::Solver &cpu,
                        int steps, int tile_lines, const std::string &label) {
        DeviceDiffusion gpu(cpu.tables());
        gpu.set_tile_lines(tile_lines);
        compare_steps(smooth_initial(grid, Rg, species), [&](Field3D &q) { cpu.advance(q); },
                      [&](StateView v) { gpu.apply(v); }, steps, "diffusion " + label);
    }

    // Device milliseconds per apply() for one tile choice (events around `repeats` launches).
    double time_diffusion(DeviceDiffusion &d, DeviceState &state, int repeats) {
        d.apply(state.view()); // warm-up, allocates scratch
        cudaEvent_t start, stop;
        CUDA_CHECK(cudaEventCreate(&start));
        CUDA_CHECK(cudaEventCreate(&stop));
        CUDA_CHECK(cudaEventRecord(start));
        for (int n = 0; n < repeats; ++n) d.apply(state.view());
        CUDA_CHECK(cudaEventRecord(stop));
        CUDA_CHECK(cudaEventSynchronize(stop));
        float ms = 0.0f;
        CUDA_CHECK(cudaEventElapsedTime(&ms, start, stop));
        CUDA_CHECK(cudaEventDestroy(start));
        CUDA_CHECK(cudaEventDestroy(stop));
        return ms / repeats;
    }

    void test_diffusion_all(const SpatialGrid &small, const RgGrid &small_Rg) {
        const cr_diffusion::DiffusionModel small_model(0.02, 0.33, 3e3);
        {
            // Rigidity-dependent D on the geometric test grid; strong diffusion (dt D / dx^2 >> 1).
            cr_diffusion::Solver rigidity(small, small_Rg, small_model, 0.01), uniform(small, 0.05, 0.01);
            test_diffusion(small, small_Rg, 3, rigidity, 20, 0, "test grid, D(Rg)");
            test_diffusion(small, small_Rg, 2, uniform, 20, 0, "test grid, uniform D");
            for (int lines : {32, 16, 8, -1})
                test_diffusion(small, small_Rg, 1, rigidity, 5, lines, "test grid, D(Rg), tile " + std::to_string(lines));
        }
        // Uniform D = 0: the CPU returns without touching the density, ghosts included.
        {
            DeviceDiffusion zero(cr_diffusion::Solver(small, 0.0, 0.01).tables());
            check(!zero.active(), "diffusion with D = 0 is inactive");
            std::vector<Field3D> q = smooth_initial(small, small_Rg, 2), back = q;
            DeviceState state(2, q.front());
            state.upload(q);
            zero.apply(state.view());
            state.download(back);
            for (int s = 0; s < 2; ++s) check(bitwise_equal(q[s], back[s]), "diffusion with D = 0 leaves the state untouched");
        }
        // A rigidity-dependent solver rejects a state with a different bin count; bad tile sizes are refused.
        {
            DeviceDiffusion d(cr_diffusion::Solver(small, small_Rg, small_model, 0.01).tables());
            DeviceState other(1, Field3D(small, RgGrid::logarithmic(small_Rg.size() + 2, 1.0, 1e3)));
            bool thrown = false;
            try { d.apply(other.view()); } catch (const std::invalid_argument &) { thrown = true; }
            check(thrown, "diffusion rejects a state with a different rigidity count");
            thrown = false;
            try { d.set_tile_lines(-2); } catch (const std::invalid_argument &) { thrown = true; }
            check(thrown, "diffusion rejects tile size -2");
            thrown = false;
            try { d.set_tile_lines(1025); } catch (const std::invalid_argument &) { thrown = true; }
            check(thrown, "diffusion rejects tile size 1025");
        }
        // C11: automatic tile = most lines of which three blocks fit in an SM's shared memory.
        {
            int device = 0, shared = 0, reserved = 0;
            CUDA_CHECK(cudaGetDevice(&device));
            CUDA_CHECK(cudaDeviceGetAttribute(&shared, cudaDevAttrMaxSharedMemoryPerMultiprocessor, device));
            CUDA_CHECK(cudaDeviceGetAttribute(&reserved, cudaDevAttrReservedSharedMemoryPerBlock, device));
            for (int nz : {12, 100, 200, 400, 1000}) {
                const int lines = diffusion_tile_lines(nz), line_bytes = ((nz + 4) | 1) * 8;
                check(lines >= 1 && 3 * (lines * line_bytes + reserved) <= shared && 3 * ((lines + 1) * line_bytes + reserved) > shared,
                      "automatic diffusion tile size for nz = " + std::to_string(nz));
            }
            check(diffusion_tile_lines(100000) == -1, "rows too long for a tile use the untiled sweep");
            check(diffusion_tile_threads() >= 32 && diffusion_tile_threads() % 32 == 0, "tile threads");
        }

        // The codex grid of model.cfg (nz = 200: 16-line tiles), at the model.cfg dt and a 60x larger one.
        const SpatialGrid grid = codex_grid();
        const RgGrid Rg = codex_Rg();
        check(grid.nR() == 140 && grid.nz() == 200 && Rg.size() == 60, "codex grid size");
        const int auto_lines = diffusion_tile_lines(grid.nz());
        std::printf("  codex grid: automatic z tile %d lines x %d threads\n", auto_lines, diffusion_tile_threads());
        const auto model = codex_diffusion_model();
        cr_diffusion::Solver base(grid, Rg, model, 160.0), large(grid, Rg, model, 1e4);
        test_diffusion(grid, Rg, 10, base, 20, 0, "codex grid, dt 160 yr, network");
        test_diffusion(grid, Rg, 1, large, 20, 0, "codex grid, dt 1e4 yr, proton");
        for (int lines : {32, 20, 13, 8, 1, -1})
            test_diffusion(grid, Rg, 1, base, 5, lines, "codex grid, dt 160 yr, tile " + std::to_string(lines));

        // Timing of each tile choice on the codex grid (all bitwise identical, checked above).
        for (int species : {1, 10}) {
            DeviceState state(species, Field3D(grid, Rg));
            state.upload(smooth_initial(grid, Rg, species));
            DeviceDiffusion d(base.tables());
            std::printf("  diffusion codex grid, %2d species, ms/step:", species);
            for (int lines : {0, 32, 16, 8, -1}) {
                d.set_tile_lines(lines);
                std::printf("  %s %.3f", lines == 0 ? ("auto(" + std::to_string(auto_lines) + ")").c_str()
                                         : lines == -1 ? "untiled" : ("tile " + std::to_string(lines)).c_str(),
                            time_diffusion(d, state, 20));
            }
            std::printf("\n");
        }
    }

    // smooth_initial with signed zeros: every 7th physical cell -0.0, every 11th +0.0.
    // Zero fluxes (no wind) still change -0.0 to +0.0 on the CPU, which always computes both directions.
    std::vector<Field3D> signed_zero_initial(const SpatialGrid &grid, const RgGrid &Rg, int species) {
        std::vector<Field3D> q = smooth_initial(grid, Rg, species);
        std::size_t n = 0;
        for (Field3D &f : q)
            for (int k = 0; k < Rg.size(); ++k)
                for (int i = 0; i < grid.nR(); ++i)
                    for (int j = 0; j < grid.nz(); ++j, ++n) {
                        if (n % 7 == 0) f(k, i, j) = -0.0;
                        else if (n % 11 == 0) f(k, i, j) = 0.0;
                    }
        return q;
    }

    const char *name(cr_advection::Reconstruction r) { return r == cr_advection::Reconstruction::Constant ? "Constant" : "PLM"; }
    const char *name(cr_advection::Limiter l) {
        return l == cr_advection::Limiter::Minmod ? "Minmod" : l == cr_advection::Limiter::VanLeer ? "VanLeer" : "MC";
    }

    // C5: advection, GPU vs cr_advection::Solver::advance(Field3D&) per species.
    void test_advection_all(const SpatialGrid &small, const RgGrid &small_Rg) {
        using namespace cr_advection;
        {
            const SpatialGrid &grid = small;
            // Mixed-sign winds (both directions, every PLM side), a pure vertical wind, and no wind.
            Field2D vr(grid, Field2D::Location::RadialFace), vz(grid, Field2D::Location::VerticalFace);
            for (int i = 1; i <= grid.nR(); ++i)
                for (int j = 0; j < grid.nz(); ++j) vr(i, j) = 0.1 * std::cos(i + j);
            for (int i = 0; i < grid.nR(); ++i)
                for (int j = 1; j <= grid.nz(); ++j) vz(i, j) = 0.1 * std::sin(i - j);
            Field2D vz_only(grid, Field2D::Location::VerticalFace), vr_zero(grid, Field2D::Location::RadialFace),
                vz_zero(grid, Field2D::Location::VerticalFace);
            for (int i = 0; i < grid.nR(); ++i)
                for (int j = 1; j <= grid.nz(); ++j) vz_only(i, j) = 0.05;

            const std::vector<Field3D> initial = signed_zero_initial(grid, small_Rg, 2);
            int cases = 0;
            for (int wind = 0; wind < 3; ++wind)
                for (auto r : {Reconstruction::Constant, Reconstruction::PLM})
                    for (auto l : {Limiter::Minmod, Limiter::VanLeer, Limiter::MC})
                        for (auto ti : {TimeIntegrator::Euler, TimeIntegrator::SSPRK2})
                            for (auto sp : {Splitting::Unsplit, Splitting::RadialThenVertical}) {
                                if (sp == Splitting::RadialThenVertical && ti != TimeIntegrator::Euler) continue;
                                Options o;
                                o.reconstruction = r; o.limiter = l; o.integrator = ti; o.splitting = sp;
                                Solver cpu(grid, wind == 0 ? vr : vr_zero, wind == 0 ? vz : wind == 1 ? vz_only : vz_zero, 0.01, o);
                                DeviceAdvection gpu(cpu.tables());
                                const std::string what = std::string("advection ") + (wind == 0 ? "mixed" : wind == 1 ? "z-only" : "no-wind") +
                                                         " " + name(r) + " " + name(l) + " " +
                                                         (ti == TimeIntegrator::Euler ? "Euler" : "SSPRK2") +
                                                         (sp == Splitting::Unsplit ? "" : " split");
                                compare_steps(initial, [&](Field3D &q) { cpu.advance(q); }, [&](StateView v) { gpu.apply(v); }, 20,
                                              what, 0.0, false);
                                ++cases;
                            }
            check(cases == 54, "advection case count");
            std::printf("  advection test grid: %d scheme/wind cases (18 with no wind), 2 species with signed zeros, "
                        "1 and 20 steps: 0 cells differ bitwise\n", cases);

            // The old claude/pde shortcut (skip a direction whose velocities are all zero) would
            // keep -0.0 where the CPU now produces +0.0: check the test data can tell.
            {
                Solver cpu(grid, vr_zero, vz_zero, 0.01);
                std::vector<Field3D> q = initial;
                cpu.advance(q.front());
                std::size_t flipped = 0;
                for (int k = 0; k < small_Rg.size(); ++k)
                    for (int i = 0; i < grid.nR(); ++i)
                        for (int j = 0; j < grid.nz(); ++j)
                            flipped += std::signbit(initial.front()(k, i, j)) && !std::signbit(q.front()(k, i, j));
                check(flipped > 0, "no-wind advection turns -0.0 into +0.0 on the CPU");
                std::printf("  advection no-wind: CPU turns %zu signed zeros into +0.0; the GPU matches\n", flipped);
            }

            // A different step dt equals a CPU solver built with that dt (final partial interval).
            {
                Solver cpu(grid, vr, vz, 0.0037);
                DeviceAdvection gpu(Solver(grid, vr, vz, 0.01).tables());
                compare_steps(initial, [&](Field3D &q) { cpu.advance(q); }, [&](StateView v) { gpu.apply(v, 0.0037); }, 20,
                              "advection test grid, dt override");
            }
            // dt = 0: the CPU returns without touching the density, ghosts included.
            {
                DeviceAdvection zero(Solver(grid, vr, vz, 0.0).tables());
                std::vector<Field3D> q = initial, back = initial;
                DeviceState state(2, q.front());
                state.upload(q);
                zero.apply(state.view());
                state.download(back);
                for (int s = 0; s < 2; ++s) check(bitwise_equal(q[s], back[s]), "advection with dt = 0 leaves the state untouched");
            }
        }

        // The codex grid with each codex wind profile (100 km/s, model.cfg reference 0.5 kpc
        // and half angle 5 deg), default options. dt = 9600 yr is model.cfg's advection step
        // (dt 160 yr x advection_interval 60); 6e4 yr is a stiffer one (vertical CFL ~0.3).
        const SpatialGrid grid = codex_grid();
        const RgGrid Rg = codex_Rg();
        const std::vector<Field3D> network = signed_zero_initial(grid, Rg, 10), proton = signed_zero_initial(grid, Rg, 1);
        for (const char *profile : {"z_constant", "z_linear", "radial_constant", "radial_linear", "radial_saturating"}) {
            Field2D wR(grid, Field2D::Location::RadialFace), wZ(grid, Field2D::Location::VerticalFace);
            initialize_wind_velocity(wR, wZ, grid, 100.0, profile, 0.5, 5.0);
            for (const double dt : {9600.0, 6e4}) {
                Solver cpu(grid, wR, wZ, dt);
                DeviceAdvection gpu(cpu.tables());
                const bool full = std::string(profile) == "z_constant" && dt == 9600.0;
                compare_steps(full ? network : proton, [&](Field3D &q) { cpu.advance(q); }, [&](StateView v) { gpu.apply(v); }, 10,
                              std::string("advection codex grid, ") + profile + ", dt " + (dt == 9600.0 ? "9600" : "6e4") + " yr");
            }
        }
        {
            Field2D wR(grid, Field2D::Location::RadialFace), wZ(grid, Field2D::Location::VerticalFace);
            initialize_wind_velocity(wR, wZ, grid, 300.0, "radial_saturating", 2.0, 90.0);
            Solver cpu(grid, wR, wZ, 9600.0);
            DeviceAdvection gpu(cpu.tables());
            compare_steps(proton, [&](Field3D &q) { cpu.advance(q); }, [&](StateView v) { gpu.apply(v); }, 10,
                          "advection codex grid, radial_saturating 300 km/s, 90 deg");
        }

        // Timing: model.cfg wind and options on the codex grid.
        {
            Field2D wR(grid, Field2D::Location::RadialFace), wZ(grid, Field2D::Location::VerticalFace);
            initialize_wind_velocity(wR, wZ, grid, 100.0, "z_constant", 0.5, 5.0);
            DeviceAdvection gpu(Solver(grid, wR, wZ, 9600.0).tables());
            for (int species : {1, 10}) {
                DeviceState state(species, Field3D(grid, Rg));
                state.upload(smooth_initial(grid, Rg, species));
                gpu.apply(state.view()); // warm-up, allocates
                cudaEvent_t start, stop;
                CUDA_CHECK(cudaEventCreate(&start));
                CUDA_CHECK(cudaEventCreate(&stop));
                CUDA_CHECK(cudaEventRecord(start));
                for (int n = 0; n < 20; ++n) gpu.apply(state.view());
                CUDA_CHECK(cudaEventRecord(stop));
                CUDA_CHECK(cudaEventSynchronize(stop));
                float ms = 0.0f;
                CUDA_CHECK(cudaEventElapsedTime(&ms, start, stop));
                CUDA_CHECK(cudaEventDestroy(start));
                CUDA_CHECK(cudaEventDestroy(stop));
                std::printf("  advection codex grid, %2d species, PLM VanLeer SSPRK2: %.3f ms per advection step\n", species, ms / 20);
            }
        }
    }

    // Smallest and largest per-cell rigidity shift (in bins) of a momentum solver.
    std::pair<double, double> shift_range(const cr_momentum::Solver &solver) {
        const auto t = solver.tables();
        const auto [lo, hi] = std::minmax_element(t.shifts.begin(), t.shifts.end());
        return {*lo, *hi};
    }

    // C6: momentum, GPU vs cr_momentum::Solver::advance(Field3D&) per species.
    void test_momentum_all(const SpatialGrid &small, const RgGrid &small_Rg) {
        using cr_momentum::Boundary;
        using cr_momentum::Solver;
        {
            const SpatialGrid &grid = small;
            // Nonuniform divergence of both signs: compression and expansion, a different shift per cell.
            Field2D vr(grid, Field2D::Location::RadialFace), vz(grid, Field2D::Location::VerticalFace);
            for (int i = 1; i <= grid.nR(); ++i)
                for (int j = 0; j < grid.nz(); ++j) vr(i, j) = 0.1 * std::cos(i + j);
            for (int i = 0; i < grid.nR(); ++i)
                for (int j = 1; j <= grid.nz(); ++j) vz(i, j) = 0.1 * std::sin(i - j);
            Field2D vr0(grid, Field2D::Location::RadialFace), vz0(grid, Field2D::Location::VerticalFace);
            const cr_diffusion::DiffusionModel model(0.02, 0.33, 3e3), no_reacceleration(0.02, 0.33, 0.0);
            const std::vector<Field3D> initial = signed_zero_initial(grid, small_Rg, 3);

            struct Case {
                const char *label;
                const Field2D &vr, &vz;
                const cr_diffusion::DiffusionModel &model;
                double dt;
                Boundary lower, upper;
            };
            const Case cases[] = {
                {"outflow/outflow", vr, vz, model, 0.01, Boundary::Outflow, Boundary::Outflow},
                {"zero-flux/zero-flux", vr, vz, model, 0.01, Boundary::ZeroFlux, Boundary::ZeroFlux},
                {"outflow/zero-flux", vr, vz, model, 0.01, Boundary::Outflow, Boundary::ZeroFlux},
                {"zero-flux/outflow", vr, vz, model, 0.01, Boundary::ZeroFlux, Boundary::Outflow},
                {"remap only (vA = 0)", vr, vz, no_reacceleration, 0.01, Boundary::Outflow, Boundary::Outflow},
                {"CN only (no wind)", vr0, vz0, model, 0.01, Boundary::Outflow, Boundary::Outflow},
                {"no wind, vA = 0 (identity)", vr0, vz0, no_reacceleration, 0.01, Boundary::Outflow, Boundary::Outflow},
                {"multi-bin shifts, outflow/outflow", vr, vz, model, 30.0, Boundary::Outflow, Boundary::Outflow},
                {"multi-bin shifts, zero-flux/zero-flux", vr, vz, model, 30.0, Boundary::ZeroFlux, Boundary::ZeroFlux},
                {"multi-bin remap only, zero-flux/outflow", vr, vz, no_reacceleration, 30.0, Boundary::ZeroFlux, Boundary::Outflow},
                {"shifts clamped to +-n, zero-flux/zero-flux", vr, vz, model, 1e3, Boundary::ZeroFlux, Boundary::ZeroFlux},
                {"shifts clamped to +-n, outflow/zero-flux", vr, vz, no_reacceleration, 1e3, Boundary::Outflow, Boundary::ZeroFlux},
            };
            for (const Case &c : cases) {
                Solver cpu(grid, small_Rg, c.vr, c.vz, c.model, c.dt, c.lower, c.upper);
                DeviceMomentum gpu(cpu.tables());
                const auto [lo, hi] = shift_range(cpu);
                if (c.dt == 30.0) check(lo < -1.0 && hi > 1.0, "momentum shifts beyond one bin, both signs");
                if (c.dt == 1e3) check(lo < -small_Rg.size() && hi > small_Rg.size(), "momentum shifts beyond the grid");
                compare_steps(initial, [&](Field3D &q) { cpu.advance(q); }, [&](StateView v) { gpu.apply(v); }, 20,
                              std::string("momentum test grid, ") + c.label);
                std::printf("    shifts %+.3g .. %+.3g bins, rigidity diffusion %s\n", lo, hi, gpu.view().has_diffusion ? "on" : "off");
            }

            // Zero-flux boundaries conserve sum_k q_k * width_k in every spatial cell.
            {
                DeviceMomentum gpu(Solver(grid, small_Rg, vr, vz, model, 30.0, Boundary::ZeroFlux, Boundary::ZeroFlux).tables());
                const std::vector<Field3D> q = smooth_initial(grid, small_Rg, 3);
                DeviceState state(3, q.front());
                state.upload(q);
                for (int step = 0; step < 20; ++step) gpu.apply(state.view());
                std::vector<Field3D> back = q;
                state.download(back);
                double worst = 0.0;
                for (int s = 0; s < 3; ++s)
                    for (int i = 0; i < grid.nR(); ++i)
                        for (int j = 0; j < grid.nz(); ++j) {
                            double before = 0.0, after = 0.0;
                            for (int k = 0; k < small_Rg.size(); ++k) {
                                before += q[s](k, i, j) * small_Rg.width(k);
                                after += back[s](k, i, j) * small_Rg.width(k);
                            }
                            worst = std::max(worst, std::abs(after - before) / std::abs(before));
                        }
                check(worst <= 1e-13, "momentum zero-flux conserves particle number to 1e-13");
                std::printf("  momentum zero-flux particle number, multi-bin shifts, 20 steps: worst relative change %.2e per cell\n", worst);
            }
            // A state with a different rigidity count is rejected.
            {
                DeviceMomentum gpu(Solver(grid, small_Rg, vr, vz, model, 0.01).tables());
                DeviceState other(1, Field3D(grid, RgGrid::logarithmic(small_Rg.size() + 2, 1.0, 1e3)));
                bool thrown = false;
                try { gpu.apply(other.view()); } catch (const std::invalid_argument &) { thrown = true; }
                check(thrown, "momentum rejects a state with a different rigidity count");
            }
        }

        // The codex grid as in main.cpp: model.cfg D0, delta, vA = 30 km/s, outflow at both
        // rigidity ends, dt = 160 yr x momentum_interval 180 = 28800 yr, two wind profiles.
        const SpatialGrid grid = codex_grid();
        const RgGrid Rg = codex_Rg();
        const auto model = codex_diffusion_model();
        for (const char *profile : {"z_constant", "radial_saturating"}) {
            Field2D wR(grid, Field2D::Location::RadialFace), wZ(grid, Field2D::Location::VerticalFace);
            initialize_wind_velocity(wR, wZ, grid, 100.0, profile, 0.5, 5.0);
            Solver cpu(grid, Rg, wR, wZ, model, 28800.0, Boundary::Outflow, Boundary::Outflow);
            DeviceMomentum gpu(cpu.tables());
            const bool network = std::string(profile) == "z_constant";
            compare_steps(signed_zero_initial(grid, Rg, network ? 10 : 1), [&](Field3D &q) { cpu.advance(q); },
                          [&](StateView v) { gpu.apply(v); }, 10, std::string("momentum codex grid, ") + profile + ", dt 28800 yr");
            const auto [lo, hi] = shift_range(cpu);
            std::printf("    shifts %+.3g .. %+.3g bins\n", lo, hi);

            // Timing.
            if (network)
                for (int species : {1, 10}) {
                    DeviceState state(species, Field3D(grid, Rg));
                    state.upload(smooth_initial(grid, Rg, species));
                    gpu.apply(state.view()); // warm-up, allocates
                    cudaEvent_t start, stop;
                    CUDA_CHECK(cudaEventCreate(&start));
                    CUDA_CHECK(cudaEventCreate(&stop));
                    CUDA_CHECK(cudaEventRecord(start));
                    for (int n = 0; n < 20; ++n) gpu.apply(state.view());
                    CUDA_CHECK(cudaEventRecord(stop));
                    CUDA_CHECK(cudaEventSynchronize(stop));
                    float ms = 0.0f;
                    CUDA_CHECK(cudaEventElapsedTime(&ms, start, stop));
                    CUDA_CHECK(cudaEventDestroy(start));
                    CUDA_CHECK(cudaEventDestroy(stop));
                    std::printf("  momentum codex grid, %2d species: %.3f ms per momentum step\n", species, ms / 20);
                }
        }
    }

    // C14: Solver::advance_recording every `interval` steps (from step 0) and
    // advance_frozen in between, vs DeviceNuclear::apply_recording / apply_frozen.
    void compare_frozen_nuclear(cr_nuclear::Solver &cpu, const cr_nuclear::Solver::Tables &t, int max_classes,
                                std::vector<Field3D> initial, int interval, int steps, const std::string &what, bool print) {
        DeviceNuclear gpu(t, max_classes);
        std::vector<Field3D> production(initial.size(), Field3D(initial.front()));
        for (Field3D &f : production) std::fill(f.data().begin(), f.data().end(), 0.0);
        int cpu_step = 0, gpu_step = 0;
        bool prepared = false, refused = false;
        compare_network_steps(
            std::move(initial),
            [&](std::vector<Field3D> &q) {
                if (cpu_step++ % interval == 0) cpu.advance_recording(q, production);
                else cpu.advance_frozen(q, production);
            },
            [&](StateView v) {
                if (!prepared) {
                    try { gpu.apply_frozen(v); } catch (const std::logic_error &) { refused = true; }
                    gpu.prepare(v);
                    prepared = true;
                }
                if (gpu_step++ % interval == 0) gpu.apply_recording(v);
                else gpu.apply_frozen(v);
            },
            steps, what, 0.0, print);
        check(refused || t.dt == 0.0, "nuclear frozen step refuses to run before prepare(), " + what);
    }

    // C7: nuclear reactions, GPU vs cr_nuclear::Solver::advance(std::vector<Field3D>&).
    void test_nuclear_all(const SpatialGrid &small, const RgGrid &small_Rg) {
        using cross_section::Isotope;
        using cr_nuclear::Solver;
        const std::vector<Isotope> network = {Isotope::O16, Isotope::N15, Isotope::N14, Isotope::C13, Isotope::C12,
                                              Isotope::B11, Isotope::B10, Isotope::Be10, Isotope::Be9, Isotope::Be7};
        {
            const SpatialGrid &grid = small;
            // Nonuniform gas with gas-free cells, where only Be10 decay acts (per-cell
            // denominators), and gas with three values, one of them 0 (C11 gas classes).
            Field2D gas(grid), few(grid);
            for (int i = 0; i < grid.nR(); ++i)
                for (int j = 0; j < grid.nz(); ++j) {
                    gas(i, j) = (i + j) % 5 == 0 ? 0.0 : 1e6 * (1.0 + 0.3 * std::cos(i * j));
                    few(i, j) = (i + j) % 5 == 0 ? 0.0 : (i * j) % 3 == 0 ? 1.3e6 : 0.7e6;
                }

            struct Case {
                const char *label;
                std::vector<Isotope> isotopes;
                double helium;
            };
            const Case cases[] = {
                {"full network", network, 1.0},
                {"network, He x1.4", network, 1.4},
                {"reordered subset with Be10, B10", {Isotope::B10, Isotope::C12, Isotope::Be10, Isotope::Be7, Isotope::O16}, 1.0},
                {"reversed network", {network.rbegin(), network.rend()}, 1.0},
                {"B10 + Be10 (decay transfer)", {Isotope::B10, Isotope::Be10}, 1.0},
                {"Be10 alone (decay and loss)", {Isotope::Be10}, 1.0},
                {"C12 alone (loss only)", {Isotope::C12}, 1.0},
            };
            // dt 1e-6 yr: collisions dominate (Gamma*dt ~ 0.3 in gas); 1e5 yr: Be10 decay matters (Gamma*dt ~ 0.05)
            // and collisions are very stiff.
            for (const double dt : {1e-6, 1e5})
                for (const Case &c : cases)
                for (int variant = 0; variant < 3; ++variant) {
                    // 0: varying gas, per cell; 1: three gas values, classes; 2: the same, per cell forced.
                    Solver cpu(grid, small_Rg, variant ? few : gas, c.isotopes, dt, c.helium);
                    const Solver::Tables t = cpu.tables();
                    const auto decays = std::count(t.decay.begin(), t.decay.end(), 1);
                    const bool be10 = std::find(c.isotopes.begin(), c.isotopes.end(), Isotope::Be10) != c.isotopes.end();
                    const bool b10 = std::find(c.isotopes.begin(), c.isotopes.end(), Isotope::B10) != c.isotopes.end();
                    check((decays > 0) == (be10 && b10), "nuclear decay transfers present exactly with Be10 and B10");
                    if (be10) check(std::any_of(t.decay_rate.begin(), t.decay_rate.end(), [](double x) { return x > 0.0; }), "Be10 decay rate");
                    if (be10 && b10) {
                        int position_be10 = -1, position_b10 = -1;
                        for (int n = 0; n < t.count; ++n) {
                            if (c.isotopes[t.order[n]] == Isotope::Be10) position_be10 = n;
                            if (c.isotopes[t.order[n]] == Isotope::B10) position_b10 = n;
                        }
                        check(position_be10 < position_b10, "Be10 is updated before B10");
                    }
                    const DeviceNuclear gpu(t, variant == 2 ? 0 : DeviceNuclear::DEFAULT_GAS_CLASSES);
                    check(gpu.gas_classes() == (variant == 1 ? 3 : 0), "nuclear gas classes");
                    static const char *const mode[] = {"per cell", "3 gas classes", "3 values, per cell"};
                    compare_network_steps(signed_zero_initial(grid, small_Rg, t.count), [&](std::vector<Field3D> &q) { cpu.advance(q); },
                                          [&](StateView v) { gpu.apply(v); }, 20,
                                          std::string("nuclear test grid, dt ") + (dt < 1.0 ? "1e-6" : "1e5") + ", " + c.label +
                                              " (" + std::to_string(t.rate.size()) + " transfers, " + std::to_string(decays) + " decay, " +
                                              mode[variant] + ")",
                                          0.0, variant == 0);
                    // C14: production recorded every 3rd step, frozen in between.
                    compare_frozen_nuclear(cpu, t, variant == 2 ? 0 : DeviceNuclear::DEFAULT_GAS_CLASSES,
                                           signed_zero_initial(grid, small_Rg, t.count), 3, 20,
                                           std::string("nuclear test grid, frozen production 3, ") + c.label + ", " + mode[variant],
                                           variant == 0 && dt > 1.0);
                }

            // dt = 0: the CPU returns without touching the density.
            {
                const DeviceNuclear zero(Solver(grid, small_Rg, gas, network, 0.0, 1.0).tables());
                std::vector<Field3D> q = smooth_initial(grid, small_Rg, 10), back = q;
                DeviceState state(10, q.front());
                state.upload(q);
                zero.apply(state.view());
                state.download(back);
                for (int s = 0; s < 10; ++s) check(bitwise_equal(q[s], back[s]), "nuclear with dt = 0 leaves the state untouched");
            }
            // A state with a different species or rigidity count is rejected.
            {
                const DeviceNuclear gpu(Solver(grid, small_Rg, gas, network, 1e-6, 1.0).tables());
                for (int variant = 0; variant < 2; ++variant) {
                    DeviceState other(variant ? 10 : 9, Field3D(grid, variant ? RgGrid::logarithmic(small_Rg.size() + 2, 1.0, 1e3) : small_Rg));
                    bool thrown = false;
                    try { gpu.apply(other.view()); } catch (const std::invalid_argument &) { thrown = true; }
                    check(thrown, "nuclear rejects a state of a different shape");
                }
            }
        }

        // The codex grid with the full network at the model.cfg dt (160 yr): uniform
        // nH = 0.001 cm^-3 (model.cfg), and McMillan gas with the CGM and the local bubble.
        const SpatialGrid grid = codex_grid();
        const RgGrid Rg = codex_Rg();
        for (int profile = 0; profile < 2; ++profile) {
            Field2D gas(grid);
            if (profile == 0) initialize_gas(gas, 0.001, grid, "uniform", false, false);
            else initialize_gas(gas, 1.0, grid, "McMillan", true, true);
            Solver cpu(grid, Rg, gas, network, 160.0, 1.0);
            const DeviceNuclear gpu(cpu.tables());
            check(gpu.gas_classes() == (profile ? 0 : 1), "nuclear codex grid gas classes");
            compare_network_steps(signed_zero_initial(grid, Rg, 10), [&](std::vector<Field3D> &q) { cpu.advance(q); },
                                  [&](StateView v) { gpu.apply(v); }, 10,
                                  std::string("nuclear codex grid, network, ") + (profile ? "McMillan + CGM + bubble" : "uniform gas, 1 class"));
            compare_frozen_nuclear(cpu, cpu.tables(), DeviceNuclear::DEFAULT_GAS_CLASSES, signed_zero_initial(grid, Rg, 10), 4, 10,
                                   std::string("nuclear codex grid, frozen production 4, ") + (profile ? "McMillan" : "uniform gas"), true);
            if (profile == 0) {
                const DeviceNuclear dense(cpu.tables(), 0);
                compare_network_steps(signed_zero_initial(grid, Rg, 10), [&](std::vector<Field3D> &q) { cpu.advance(q); },
                                      [&](StateView v) { dense.apply(v); }, 10, "nuclear codex grid, network, uniform gas, per cell");
            }
            if (profile == 0) {
                DeviceState state(10, Field3D(grid, Rg));
                state.upload(smooth_initial(grid, Rg, 10));
                gpu.apply(state.view()); // warm-up
                cudaEvent_t start, stop;
                CUDA_CHECK(cudaEventCreate(&start));
                CUDA_CHECK(cudaEventCreate(&stop));
                CUDA_CHECK(cudaEventRecord(start));
                for (int n = 0; n < 20; ++n) gpu.apply(state.view());
                CUDA_CHECK(cudaEventRecord(stop));
                CUDA_CHECK(cudaEventSynchronize(stop));
                float ms = 0.0f;
                CUDA_CHECK(cudaEventElapsedTime(&ms, start, stop));
                CUDA_CHECK(cudaEventDestroy(start));
                CUDA_CHECK(cudaEventDestroy(stop));
                std::printf("  nuclear codex grid, 10 species: %.3f ms per step\n", ms / 20);
            }
        }
    }

    // A synthetic discrete pp kernel on any rigidity grid (format of pp_pythia8318.csv).
    std::filesystem::path write_pp_kernel(const RgGrid &rg) {
        const auto path = std::filesystem::temp_directory_path() / "pp_test_cuda_kernel.csv";
        std::ofstream out(path);
        out << "k,j,R_in_low_GV,R_in_high_GV,sigma_inel_mb,p_yield,n_yield\n" << std::setprecision(17);
        for (int k = 0; k < rg.size(); ++k)
            for (int j = 0; j <= k; ++j) {
                const double yield = j == k ? 0.3 : 0.2 / (1 + k - j);
                out << k << ',' << j << ',' << rg.face(k) << ',' << rg.face(k + 1) << ',' << 30.0 + k << ','
                    << 0.7 * yield << ',' << 0.3 * yield << '\n';
            }
        return path;
    }

    // pp on species `proton` of a multi-species state, GPU vs cr_pp::Solver::advance on that species.
    std::size_t test_pp(const cr_pp::Solver &cpu, const std::vector<Field3D> &initial, int proton, int steps,
                        double tolerance, const std::string &label) {
        const DevicePp gpu(cpu.tables());
        return compare_network_steps(initial, [&](std::vector<Field3D> &q) { cpu.advance(q[proton]); },
                                     [&](StateView v) { gpu.apply(v, proton); }, steps, label, tolerance);
    }

    // C8: pp losses.
    void test_pp_all(const SpatialGrid &small, const RgGrid &small_Rg) {
        constexpr double continuous_tolerance = 1e-12;
        {
            const SpatialGrid &grid = small;
            Field2D gas(grid);
            for (int i = 0; i < grid.nR(); ++i)
                for (int j = 0; j < grid.nz(); ++j)
                    gas(i, j) = (i * j) % 7 == 3 ? 0.0 : 1.0 + 0.5 * std::sin(i + 2.0 * j);
            const auto path = write_pp_kernel(small_Rg);
            // dt 3e7 yr: removal ~0.1 per step. The proton is species 1 of 3; the others must not change.
            const cr_pp::Solver discrete(small_Rg, gas, 3e7, path), continuous(small_Rg, gas, 3e7);
            std::filesystem::remove(path);
            for (int start = 0; start < 2; ++start) {
                const auto initial = start ? signed_zero_initial(grid, small_Rg, 3) : smooth_initial(grid, small_Rg, 3);
                const std::string what = start ? "signed zeros" : "smooth";
                test_pp(discrete, initial, 1, 20, 0.0, "pp test grid, discrete, " + what);
                const std::size_t bits = test_pp(continuous, initial, 1, 20, continuous_tolerance, "pp test grid, continuous, " + what);
                std::printf("    continuous: %zu cells differ bitwise (device log/expm1)\n", bits);
            }
            // A different rigidity grid or a missing species is rejected.
            {
                const DevicePp gpu(discrete.tables());
                DeviceState other(1, Field3D(grid, RgGrid::logarithmic(small_Rg.size() + 2, 1.0, 1e3)));
                bool thrown = false;
                try { gpu.apply(other.view(), 0); } catch (const std::invalid_argument &) { thrown = true; }
                check(thrown, "pp rejects a state with a different rigidity count");
                DeviceState three(3, Field3D(grid, small_Rg));
                thrown = false;
                try { gpu.apply(three.view(), 3); } catch (const std::invalid_argument &) { thrown = true; }
                check(thrown, "pp rejects a species index outside the state");
            }
        }

        // The codex grid with McMillan gas, CGM and local bubble, dt = 160 yr x pp_interval 180,
        // and a 1e7 yr step that makes the losses strong. Discrete: the bundled Pythia 10 PV table,
        // which is on the codex rigidity grid.
        const SpatialGrid grid = codex_grid();
        const RgGrid Rg = codex_Rg();
        Field2D gas(grid);
        initialize_gas(gas, 1.0, grid, "McMillan", true, true);
        const bool have_table = std::filesystem::exists("pp_pythia8318_10PV.csv");
        for (const double dt : {28800.0, 1e7}) {
            const std::string step = dt < 1e5 ? "dt 28800 yr" : "dt 1e7 yr";
            const auto initial = smooth_initial(grid, Rg, 1);
            if (have_table) {
                const cr_pp::Solver discrete(Rg, gas, dt, "pp_pythia8318_10PV.csv");
                test_pp(discrete, initial, 0, 10, 0.0, "pp codex grid, Pythia 10 PV table, " + step);
            }
            const cr_pp::Solver continuous(Rg, gas, dt);
            const std::size_t bits = test_pp(continuous, initial, 0, 10, continuous_tolerance, "pp codex grid, continuous, " + step);
            std::printf("    continuous: %zu of %d cells differ bitwise\n", bits, grid.nR() * grid.nz() * Rg.size());
        }
        if (!have_table) std::puts("  pp codex grid: pp_pythia8318_10PV.csv not found here, Pythia table case skipped");

        // Timing (1 proton species, the pp step every pp_interval base steps).
        {
            const cr_pp::Solver continuous(Rg, gas, 28800.0);
            const DevicePp gpu(continuous.tables());
            DeviceState state(1, Field3D(grid, Rg));
            state.upload(smooth_initial(grid, Rg, 1));
            gpu.apply(state.view(), 0);
            cudaEvent_t start, stop;
            CUDA_CHECK(cudaEventCreate(&start));
            CUDA_CHECK(cudaEventCreate(&stop));
            CUDA_CHECK(cudaEventRecord(start));
            for (int n = 0; n < 20; ++n) gpu.apply(state.view(), 0);
            CUDA_CHECK(cudaEventRecord(stop));
            CUDA_CHECK(cudaEventSynchronize(stop));
            float ms = 0.0f;
            CUDA_CHECK(cudaEventElapsedTime(&ms, start, stop));
            CUDA_CHECK(cudaEventDestroy(start));
            CUDA_CHECK(cudaEventDestroy(stop));
            std::printf("  pp codex grid, continuous: %.3f ms per pp step\n", ms / 20);
        }
    }

    // C9: the time loop of codex main.cpp, copied literally (sparse source list, four
    // intervals, tail solvers, nuclear after all species, pp on the proton), as the reference.
    // C13 added the nuclear interval; C14 made it the production refresh interval.
    struct LoopSetup {
        const SpatialGrid &grid;
        const RgGrid &Rg;
        const Field2D &gas;    // nuclear
        const Field2D &pp_gas; // pp (main.cpp: the same gas; the small-grid cases scale it so pp losses matter)
        const cr_diffusion::DiffusionModel &model;
        const Field2D &vR, &vZ;
        const Field3D &source_profile;
        std::vector<cross_section::Isotope> isotopes;
        std::vector<double> source_weights;
        double dt, source_rate;
        int steps, adv_interval, mom_interval, pp_interval;
        std::string pp_loss_model; // off | continuous | discrete
        std::filesystem::path pp_kernel_file;
        int nuc_interval = 1;
    };

    // The solvers of codex main.cpp for a setup.
    struct LoopSolvers {
        cr_advection::Solver advection, advection_tail;
        cr_diffusion::Solver diffusion;
        cr_momentum::Solver momentum, momentum_tail;
        cr_nuclear::Solver nuclear;
        std::optional<cr_pp::Solver> pp, pp_tail;
        int proton = -1;

        explicit LoopSolvers(const LoopSetup &p)
            : advection(p.grid, p.vR, p.vZ, p.dt * std::min(p.steps, p.adv_interval)),
              advection_tail(p.grid, p.vR, p.vZ, p.dt * (p.steps % p.adv_interval)),
              diffusion(p.grid, p.Rg, p.model, p.dt),
              momentum(p.grid, p.Rg, p.vR, p.vZ, p.model, p.dt * std::min(p.steps, p.mom_interval),
                       cr_momentum::Boundary::Outflow, cr_momentum::Boundary::Outflow),
              momentum_tail(p.grid, p.Rg, p.vR, p.vZ, p.model, p.dt * (p.steps % p.mom_interval),
                            cr_momentum::Boundary::Outflow, cr_momentum::Boundary::Outflow),
              nuclear(p.grid, p.Rg, p.gas, p.isotopes, p.dt, 1.0) {
            const auto it = std::find(p.isotopes.begin(), p.isotopes.end(), cross_section::Isotope::Proton);
            if (p.pp_loss_model == "off") return;
            if (it == p.isotopes.end()) throw std::runtime_error("pp test needs a proton species");
            proton = static_cast<int>(it - p.isotopes.begin());
            const bool discrete = p.pp_loss_model == "discrete";
            const auto initialize_pp = [&](std::optional<cr_pp::Solver> &solver, double duration) {
                if (discrete)
                    solver.emplace(p.Rg, p.pp_gas, duration, p.pp_kernel_file.string());
                else
                    solver.emplace(p.Rg, p.pp_gas, duration);
            };
            initialize_pp(pp, p.dt * std::min(p.steps, p.pp_interval));
            if (p.steps > p.pp_interval && p.steps % p.pp_interval != 0)
                initialize_pp(pp_tail, p.dt * (p.steps % p.pp_interval));
        }
    };

    // codex main.cpp, step 5, with evolve_* given.
    void cpu_loop(const LoopSetup &p, LoopSolvers &solvers, std::vector<Field3D> &density, bool evolve_advection,
                  bool evolve_momentum, bool evolve_nuclear) {
        const SpatialGrid &grid = p.grid;
        const int steps = p.steps, adv_interval = p.adv_interval, mom_interval = p.mom_interval, pp_interval = p.pp_interval;
        const int nuc_interval = p.nuc_interval;
        const int count = static_cast<int>(density.size());
        const double dt = p.dt, source_rate = p.source_rate;
        const std::vector<double> &source_weights = p.source_weights;
        const Field3D &source_profile = p.source_profile;
        auto &advection = solvers.advection, &advection_tail = solvers.advection_tail;
        auto &diffusion = solvers.diffusion;
        auto &momentum = solvers.momentum, &momentum_tail = solvers.momentum_tail;
        auto &nuclear = solvers.nuclear;
        std::vector<Field3D> nuclear_production;
        if (evolve_nuclear && nuc_interval > 1)
            nuclear_production.assign(count, Field3D(grid, p.Rg));
        auto &pp = solvers.pp, &pp_tail = solvers.pp_tail;
        struct SourceCell {
            std::size_t index;
            double profile;
        };
        std::vector<SourceCell> source_cells;
        for (int k = 0; k < source_profile.nrigidity(); ++k) {
            for (int i = 0; i < grid.nR(); ++i) {
                for (int j = 0; j < grid.nz(); ++j) {
                    const double profile = source_profile(k, i, j);
                    if (profile != 0.0)
                        source_cells.push_back({static_cast<std::size_t>(&source_profile(k, i, j) - source_profile.data().data()), profile});
                }
            }
        }
        for (int step = 0; step < steps; ++step) {
            for (int s = 0; s < count; ++s) {
                double *values = density[s].data().data();
                for (const SourceCell &cell : source_cells) {
                    values[cell.index] += dt * source_rate * source_weights[s] * cell.profile;
                }
                diffusion.advance(density[s]);
                if (evolve_advection && ((step + 1) % adv_interval == 0 || step + 1 == steps)) {
                    auto &solver = (step + 1) % adv_interval == 0 ? advection : advection_tail;
                    solver.advance(density[s]);
                }
                if (evolve_momentum && ((step + 1) % mom_interval == 0 || step + 1 == steps)) {
                    auto &solver = (step + 1) % mom_interval == 0 ? momentum : momentum_tail;
                    solver.advance(density[s]);
                }
            }
            if (evolve_nuclear) {
                if (nuc_interval == 1)
                    nuclear.advance(density);
                else if (step % nuc_interval == 0)
                    nuclear.advance_recording(density, nuclear_production);
                else
                    nuclear.advance_frozen(density, nuclear_production);
            }
            if (pp && ((step + 1) % pp_interval == 0 || step + 1 == steps)) {
                auto &solver = (step + 1) % pp_interval == 0 || !pp_tail ? *pp : *pp_tail;
                solver.advance(density[solvers.proton]);
            }
        }
    }

    // Runs the CPU loop and GpuEvolver (graph replay) from zero density and compares every
    // species: bitwise, ghosts included, unless pp is continuous (then within 1e-11; device
    // log/expm1). With `modes`, also direct launches in uneven chunks and the profiled loop,
    // which must equal the graph run bitwise. Returns the cells that differ bitwise.
    std::size_t compare_loop(const LoopSetup &p, bool evolve_advection, bool evolve_momentum, bool evolve_nuclear,
                             const std::string &what, bool modes = true) {
        const int count = static_cast<int>(p.isotopes.size());
        LoopSolvers solvers(p);
        std::vector<Field3D> cpu(count, Field3D(p.grid, p.Rg));
        const std::vector<Field3D> zero = cpu;
        const auto t0 = std::chrono::steady_clock::now();
        cpu_loop(p, solvers, cpu, evolve_advection, evolve_momentum, evolve_nuclear);
        const auto t1 = std::chrono::steady_clock::now();

        GpuEvolver::Operators op{solvers.diffusion};
        if (evolve_advection) {
            op.advection = &solvers.advection;
            op.advection_tail = &solvers.advection_tail;
        }
        if (evolve_momentum) {
            op.momentum = &solvers.momentum;
            op.momentum_tail = &solvers.momentum_tail;
        }
        if (evolve_nuclear) op.nuclear = &solvers.nuclear;
        if (solvers.pp) {
            op.pp = &*solvers.pp;
            op.pp_tail = solvers.pp_tail ? &*solvers.pp_tail : nullptr;
            op.proton = solvers.proton;
        }
        const GpuEvolver::Schedule schedule{p.steps, p.adv_interval, p.mom_interval, p.pp_interval, p.nuc_interval};
        auto make = [&] { return std::make_unique<GpuEvolver>(zero, p.source_profile, p.source_weights, p.dt, p.source_rate, schedule, op); };
        std::vector<Field3D> gpu = zero;
        auto graphed = make();
        const auto t2 = std::chrono::steady_clock::now();
        graphed->run();
        const auto t3 = std::chrono::steady_clock::now();
        graphed->download(gpu);
        check(graphed->step() == p.steps, "evolver counts its steps, " + what);
        bool thrown = false;
        try { graphed->run(1); } catch (const std::out_of_range &) { thrown = true; }
        check(thrown || p.steps < 0, "evolver refuses to run past the schedule, " + what);

        const bool continuous = p.pp_loss_model == "continuous";
        const double tolerance = continuous ? 1e-11 : 0.0;
        double worst = 0.0;
        std::size_t bits = 0;
        bool positive = false;
        for (int s = 0; s < count; ++s) {
            const Comparison c = compare(gpu[s], cpu[s]);
            if (!continuous) check(c.ghosts_equal, "evolver ghosts match CPU bitwise, " + what);
            worst = std::max(worst, c.relative);
            bits += c.bit_differences;
            for (double x : cpu[s].data()) positive = positive || x > 0.0;
        }
        check(positive, "evolver run produced a nonzero density, " + what);
        check(continuous ? worst <= tolerance : bits == 0, "evolver matches CPU, " + what);

        if (modes) {
            std::vector<Field3D> direct = zero, profiled = zero;
            auto a = make(), c = make();
            a->use_graphs(false);
            const int first = p.steps / 3;
            a->run(first);
            a->run(p.steps - first - 1 > 0 ? p.steps - first - 1 : 0);
            a->run();
            a->download(direct);
            const GpuEvolver::Profile prof = c->profile();
            c->download(profiled);
            check(prof.steps == p.steps, "profiled loop counts its steps, " + what);
            for (int s = 0; s < count; ++s) {
                check(bitwise_equal(direct[s], gpu[s]), "direct launches in chunks equal graph replay, " + what);
                check(bitwise_equal(profiled[s], gpu[s]), "profiled loop equals graph replay, " + what);
            }
        }
        const double cpu_ms = std::chrono::duration<double, std::milli>(t1 - t0).count() / p.steps;
        const double gpu_ms = std::chrono::duration<double, std::milli>(t3 - t2).count() / p.steps;
        std::printf("  %-58s %2d species, %4d steps: max rel diff %.2e, %zu cells differ bitwise (CPU %.2f, GPU %.3f ms/step)\n",
                    what.c_str(), count, p.steps, worst, bits, cpu_ms, gpu_ms);
        return bits;
    }

    void test_evolver_all(const SpatialGrid &small, const RgGrid &small_Rg) {
        using cross_section::Isotope;
        const std::vector<Isotope> network = {Isotope::O16, Isotope::N15, Isotope::N14, Isotope::C13, Isotope::C12,
                                              Isotope::B11, Isotope::B10, Isotope::Be10, Isotope::Be9, Isotope::Be7};
        const std::vector<double> network_weights = {1, 0, 0.1, 0, 1, 0, 0, 0, 0, 0};
        const std::vector<Isotope> mixed = {Isotope::O16, Isotope::C12, Isotope::Proton, Isotope::B10, Isotope::Be10};
        const std::vector<double> mixed_weights = {1, 1, 3, 0, 0};
        {
            const SpatialGrid &grid = small;
            Field2D vr(grid, Field2D::Location::RadialFace), vz(grid, Field2D::Location::VerticalFace);
            for (int i = 1; i <= grid.nR(); ++i)
                for (int j = 0; j < grid.nz(); ++j) vr(i, j) = 0.1 * std::cos(i + j);
            for (int i = 0; i < grid.nR(); ++i)
                for (int j = 1; j <= grid.nz(); ++j) vz(i, j) = 0.1 * std::sin(i - j);
            Field2D vr0(grid, Field2D::Location::RadialFace), vz0(grid, Field2D::Location::VerticalFace);
            Field2D gas(grid), pp_gas(grid);
            for (int i = 0; i < grid.nR(); ++i)
                for (int j = 0; j < grid.nz(); ++j) {
                    gas(i, j) = (i * j) % 7 == 3 ? 0.0 : 100.0 * (1.0 + 0.3 * std::cos(i * j)); // Gamma*dt ~ 0.3
                    pp_gas(i, j) = 1e6 * gas(i, j); // pp removal ~0.1 per pp step of 0.05
                }
            Field3D profile(grid, small_Rg);
            initialize_CR_source(profile, grid, small_Rg, 1.2, 0.3, 0.0, 2.3, "thin_disk", 300.0);
            const cr_diffusion::DiffusionModel model(0.02, 0.33, 3e3), no_vA(0.02, 0.33, 0.0);
            const auto kernel = write_pp_kernel(small_Rg);

            struct Case {
                const char *label;
                bool wind, vA, nuclear, proton;
                const char *pp;
                int steps, adv, mom, pp_interval;
                int nuc = 1;
            };
            const Case cases[] = {
                {"network, all intervals 1", true, true, true, false, "off", 10, 1, 1, 1},
                {"network, intervals 3/4/5, tails", true, true, true, false, "off", 11, 3, 4, 5},
                {"network, intervals 4/2, divisible", true, true, true, false, "off", 8, 4, 2, 2},
                {"network, steps < intervals", true, true, true, false, "off", 5, 7, 9, 9},
                {"network, no wind (no advection), tails", false, true, true, false, "off", 10, 3, 4, 4},
                {"network, no wind, vA = 0 (no momentum)", false, false, true, false, "off", 10, 3, 4, 4},
                {"proton, intervals 2/3, pp discrete 5 + tail", true, true, false, true, "discrete", 13, 2, 3, 5},
                {"proton, pp continuous 5 + tail", true, true, false, true, "continuous", 13, 2, 3, 5},
                {"proton, pp discrete, steps < pp interval", true, true, false, true, "discrete", 4, 2, 3, 5},
                {"proton, pp discrete 4, divisible", true, true, false, true, "discrete", 12, 3, 4, 4},
                {"mixed with proton, nuclear + pp discrete", true, true, true, false, "discrete", 11, 3, 2, 4},
                {"mixed with proton, nuclear + pp continuous", true, true, true, false, "continuous", 11, 3, 2, 4},
                {"proton, no wind, vA = 0, pp discrete", false, false, false, true, "discrete", 9, 2, 2, 2},
                {"network, nuclear interval 4", true, true, true, false, "off", 11, 3, 4, 5, 4},
                {"network, nuclear interval 5, divisible", true, true, true, false, "off", 10, 2, 3, 3, 5},
                {"network, steps < nuclear interval", true, true, true, false, "off", 5, 2, 3, 3, 7},
                {"network, no wind, vA = 0, nuclear 3", false, false, true, false, "off", 10, 3, 4, 4, 3},
                {"mixed with proton, nuclear 3 + pp discrete 4", true, true, true, false, "discrete", 11, 3, 2, 4, 3},
                {"mixed with proton, nuclear 2 + pp continuous 4", true, true, true, false, "continuous", 11, 3, 2, 4, 2},
            };
            for (const Case &c : cases) {
                const bool is_mixed = c.nuclear && std::string(c.pp) != "off";
                const std::vector<Isotope> isotopes = c.proton ? std::vector<Isotope>{Isotope::Proton} : is_mixed ? mixed : network;
                const std::vector<double> weights = c.proton ? std::vector<double>{1.0} : is_mixed ? mixed_weights : network_weights;
                const LoopSetup p{grid, small_Rg, gas, pp_gas, c.vA ? model : no_vA, c.wind ? vr : vr0, c.wind ? vz : vz0, profile,
                                  isotopes, weights, 0.01, 1.7, c.steps, c.adv, c.mom, c.pp_interval, c.pp, kernel, c.nuc};
                compare_loop(p, c.wind, c.wind || c.vA, c.nuclear, std::string("evolver test grid, ") + c.label);
            }
            // Missing tail solvers and a missing proton index are rejected.
            {
                const LoopSetup p{grid, small_Rg, gas, pp_gas, model, vr, vz, profile, {Isotope::Proton}, {1.0},
                                  0.01, 1.7, 7, 3, 3, 3, "discrete", kernel};
                LoopSolvers s(p);
                const std::vector<Field3D> zero(1, Field3D(grid, small_Rg));
                auto rejects = [&](GpuEvolver::Operators op, const char *what) {
                    bool thrown = false;
                    try { GpuEvolver e(zero, profile, {1.0}, 0.01, 1.7, {7, 3, 3, 3}, op); } catch (const std::invalid_argument &) { thrown = true; }
                    check(thrown, what);
                };
                GpuEvolver::Operators a{s.diffusion}, m{s.diffusion}, q{s.diffusion};
                a.advection = &s.advection;
                rejects(a, "evolver rejects advection without its tail");
                m.momentum = &s.momentum;
                rejects(m, "evolver rejects momentum without its tail");
                q.pp = &*s.pp;
                rejects(q, "evolver rejects pp without the proton index");
            }
            std::filesystem::remove(kernel);
        }

        // The codex grid and model.cfg physics (McMillan gas with CGM and local bubble, wind
        // 100 km/s z_constant, thin-disk source with a 3 PV cutoff, vA = 30 km/s), dt = 160 yr,
        // with the intervals scaled down so that a short run has several main steps and tails.
        const SpatialGrid grid = codex_grid();
        const RgGrid Rg = codex_Rg();
        Field2D vR(grid, Field2D::Location::RadialFace), vZ(grid, Field2D::Location::VerticalFace);
        initialize_wind_velocity(vR, vZ, grid, 100.0, "z_constant", 0.5, 5.0);
        Field2D gas(grid);
        initialize_gas(gas, 0.001, grid, "McMillan", true, true);
        Field3D profile(grid, Rg);
        initialize_CR_source(profile, grid, Rg, 10.0, 0.010, 0.0, 2.0, "thin_disk", 3e6);
        const auto model = codex_diffusion_model();
        const bool have_table = std::filesystem::exists("pp_pythia8318_10PV.csv");
        const LoopSetup proton_run{grid, Rg, gas, gas, model, vR, vZ, profile, {Isotope::Proton}, {1.0}, 160.0, 1e-8,
                                   50, 6, 18, 18, "continuous", {}};
        compare_loop(proton_run, true, true, false, "evolver codex grid, proton, intervals 6/18, pp continuous");
        if (have_table) {
            const LoopSetup table_run{grid, Rg, gas, gas, model, vR, vZ, profile, {Isotope::Proton}, {1.0}, 160.0, 1e-8,
                                      50, 6, 18, 18, "discrete", "pp_pythia8318_10PV.csv"};
            compare_loop(table_run, true, true, false, "evolver codex grid, proton, pp Pythia 10 PV table", false);
        } else {
            std::puts("  evolver codex grid: pp_pythia8318_10PV.csv not found here, Pythia table case skipped");
        }
        const LoopSetup network_run{grid, Rg, gas, gas, model, vR, vZ, profile, network, network_weights, 160.0, 1e-8,
                                    20, 6, 9, 9, "off", {}};
        compare_loop(network_run, true, true, true, "evolver codex grid, network, intervals 6/9", false);
        LoopSetup nuclear_run = network_run;
        nuclear_run.nuc_interval = 6;
        compare_loop(nuclear_run, true, true, true, "evolver codex grid, network, intervals 6/9, nuclear 6", false);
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
        const SpatialGrid codex = codex_grid();
        const RgGrid codex_bins = codex_Rg();
        test_state(small, small_Rg, 3, "test grid");
        test_state(codex, codex_bins, 10, "codex grid");
        CUDA_CHECK(cudaDeviceSynchronize());
        std::puts("CUDA step 2: device buffers and state layout passed (tables: test_cuda_tables).");
        test_division();
        std::puts("CUDA step C11: reciprocal division (fast_divide.cuh) bitwise equal to IEEE division.");

        const std::vector<double> network = {1.0, 0.5, 0.25, 0.1, 0.05, 0.0, 1e-3, 2e-2, 0.7, 3.0};
        test_source(small, small_Rg, {1.0, 0.3, 1e-4}, "thin_disk", 2.0, 0.5, 0.0, "test grid");
        test_source(small, small_Rg, {1.0, 0.3, 1e-4}, "gaussian", 1.5, 0.0, 0.0, "test grid");
        test_source(codex, codex_bins, network, "snr", 8.5, 0.0, 1e5, "codex grid");
        test_source(codex, codex_bins, {1.0}, "pulsar", 8.5, 0.0, 0.0, "codex grid");
        test_source(codex, codex_bins, network, "thin_disk", 10.0, 0.010, 3e6, "codex grid");
        std::puts("CUDA step C3: sparse source injection passed.");

        test_diffusion_all(small, small_Rg);
        std::puts("CUDA step C4: diffusion (codex grid, every z tile size) bitwise equal to the CPU.");

        test_advection_all(small, small_Rg);
        std::puts("CUDA step C5: advection (54 scheme/wind cases, five codex wind profiles) bitwise equal to the CPU.");

        test_momentum_all(small, small_Rg);
        std::puts("CUDA step C6: momentum (remap + CN, every boundary, multi-bin and clamped shifts) bitwise equal to the CPU.");

        test_nuclear_all(small, small_Rg);
        std::puts("CUDA step C7: nuclear reactions (Be10 decay, codex order, gas profiles) bitwise equal to the CPU.");

        test_pp_all(small, small_Rg);
        std::puts("CUDA step C8: pp losses: discrete bitwise equal to the CPU, continuous within 1e-12.");

        test_evolver_all(small, small_Rg);
        std::puts("CUDA step C9: GpuEvolver time loop (intervals, tails, pp, nuclear production interval) equal to the codex main.cpp loop.");
    } catch (const std::exception &e) {
        std::cerr << e.what() << '\n';
        return 1;
    }
}
