// GPU tests for the CUDA backend (CUDA_PORT.md). Step 2: device query, error
// handling, DeviceBuffer and DeviceState round trips, FP64 bit-exactness,
// and upload of every solver's coefficient tables. Step 3: source injection.
// Step 4: CN-ADI diffusion. Step 5: advection. Step 6: momentum. Step 7: nuclear. Step 8: GpuEvolver time loop.
// Later steps add one GPU-vs-CPU comparison per operator.
#include "cuda/cuda_check.cuh"
#include "cuda/device_state.cuh"
#include "cuda/device_tables.cuh"
#include "cuda/gpu_evolver.cuh"
#include "cuda/kernels_advection.cuh"
#include "cuda/kernels_diffusion.cuh"
#include "cuda/kernels_momentum.cuh"
#include "cuda/kernels_nuclear.cuh"
#include "cuda/kernels_source.cuh"

#include "initialization.hpp"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <iostream>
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

    void test_tables(const SpatialGrid &grid, const RgGrid &Rg) {
        Field2D vr(grid, Field2D::Location::RadialFace), vz(grid, Field2D::Location::VerticalFace);
        for (int i = 1; i <= grid.nR(); ++i)
            for (int j = 0; j < grid.nz(); ++j) vr(i, j) = 0.1 * std::cos(i + j);
        for (int i = 0; i < grid.nR(); ++i)
            for (int j = 1; j <= grid.nz(); ++j) vz(i, j) = 0.1 * std::sin(i - j);
        const cr_diffusion::DiffusionModel model(0.02, 0.33, 3e3);

        for (int uniform = 0; uniform < 2; ++uniform) {
            const auto t = uniform ? cr_diffusion::Solver(grid, 0.02, 0.01).tables()
                                   : cr_diffusion::Solver(grid, Rg, model, 0.01).tables();
            const DeviceDiffusionTables d(t);
            const DiffusionView v = d.view();
            check(v.nR == t.nR && v.nz == t.nz && v.nrigidity == t.nrigidity && v.uniform == t.uniform && v.half_dt == t.half_dt, "diffusion scalars");
            check(same(v.radial_lower, t.radial_lower) && same(v.radial_upper, t.radial_upper) && same(v.radial_a, t.radial_a) &&
                  same(v.radial_cp, t.radial_cp) && same(v.radial_inverse_pivot, t.radial_inverse_pivot) &&
                  same(v.vertical_lower, t.vertical_lower) && same(v.vertical_upper, t.vertical_upper) && same(v.vertical_a, t.vertical_a) &&
                  same(v.vertical_cp, t.vertical_cp) && same(v.vertical_inverse_pivot, t.vertical_inverse_pivot), "diffusion arrays");
        }
        {
            const auto t = cr_advection::Solver(grid, vr, vz, 0.01, cr_advection::Options{}).tables();
            const DeviceAdvectionTables d(t);
            const AdvectionView v = d.view();
            check(v.nR == t.nR && v.nz == t.nz && v.dt == t.dt && v.radial_active == t.radial_active &&
                  v.vertical_active == t.vertical_active && v.vR_stride == t.vR_stride && v.vZ_stride == t.vZ_stride &&
                  v.options.limiter == t.options.limiter && v.options.integrator == t.options.integrator &&
                  v.options.reconstruction == t.options.reconstruction && v.options.splitting == t.options.splitting, "advection scalars");
            auto side = [](const AdvectionSideView &a, const cr_advection::Solver::Tables::Side &b) {
                return same(a.inverse_left, b.inverse_left) && same(a.inverse_right, b.inverse_right) &&
                       same(a.inverse_central, b.inverse_central) && same(a.offset, b.offset);
            };
            check(side(v.radial_positive, t.radial_positive) && side(v.radial_negative, t.radial_negative) &&
                  side(v.vertical_positive, t.vertical_positive) && side(v.vertical_negative, t.vertical_negative), "advection geometry");
            check(same(v.radial_face, t.radial_face) && same(v.inverse_radial_volume, t.inverse_radial_volume) &&
                  same(v.inverse_vertical_width, t.inverse_vertical_width) && same(v.vR, t.vR) && same(v.vZ, t.vZ), "advection arrays");
        }
        {
            const auto t = cr_momentum::Solver(grid, Rg, vr, vz, model, 0.01, cr_momentum::Boundary::Outflow, cr_momentum::Boundary::Outflow).tables();
            check(t.nsystems > 1, "momentum system count");
            const DeviceMomentumTables d(t);
            const MomentumView v = d.view();
            check(v.nR == t.nR && v.nz == t.nz && v.n == t.n && v.nsystems == t.nsystems, "momentum scalars");
            check(same(v.lower, t.lower) && same(v.diagonal, t.diagonal) && same(v.upper, t.upper) && same(v.sub, t.sub) &&
                  same(v.cp, t.cp) && same(v.inverse_pivot, t.inverse_pivot) && same(v.cell_system, t.cell_system), "momentum arrays");
        }
        {
            using cross_section::Isotope;
            Field2D gas(grid);
            for (int i = 0; i < grid.nR(); ++i)
                for (int j = 0; j < grid.nz(); ++j) gas(i, j) = 1e6 * (1.0 + 0.3 * std::cos(i * j));
            const std::vector<Isotope> isotopes = {Isotope::O16, Isotope::N15, Isotope::N14, Isotope::C13, Isotope::C12,
                                                   Isotope::B11, Isotope::B10, Isotope::Be10, Isotope::Be9, Isotope::Be7};
            const auto t = cr_nuclear::Solver(grid, Rg, gas, isotopes, 1e-6, 1.0).tables();
            check(!t.rate.empty(), "nuclear transfers present");
            const DeviceNuclearTables d(t);
            const NuclearView v = d.view();
            check(v.nR == t.nR && v.nz == t.nz && v.nRg == t.nRg && v.count == t.count && v.dt == t.dt, "nuclear scalars");
            check(same(v.order, t.order) && same(v.destruction, t.destruction) && same(v.gas, t.gas) && same(v.offsets, t.offsets) &&
                  same(v.parent, t.parent) && same(v.parent_bin, t.parent_bin) && same(v.rate, t.rate), "nuclear arrays");
        }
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

    // Step 3: source injection, GPU vs the CPU loop of main.cpp, after 1 and 20 steps.
    void test_source(const SpatialGrid &grid, const RgGrid &Rg, const std::vector<double> &weights, const char *label) {
        const double dt = 2.5e4, source_rate = 1.7;
        const int species = static_cast<int>(weights.size());
        Field3D profile(grid, Rg);
        const double R_max = grid.R().face(grid.nR());
        initialize_CR_source(profile, grid, Rg, 0.37 * R_max, 0.0, 0.25 * R_max, 2.3);

        std::vector<Field3D> cpu(species, Field3D(grid, Rg));
        for (int s = 0; s < species; ++s) {
            auto d = cpu[s].data();
            for (std::size_t n = 0; n < d.size(); ++n) d[n] = (s + 1) * 1e-3 * std::exp(-1e-4 * n) * (1.0 + 0.5 * std::sin(n)); // ghosts too
        }
        std::vector<Field3D> gpu = cpu;

        DeviceState state(species, cpu.front());
        state.upload(gpu);
        const DeviceSource source(profile, weights, dt, source_rate);
        check(source.species() == species, "source species count");

        auto cpu_step = [&] {
            for (int s = 0; s < species; ++s)
                for (int k = 0; k < Rg.size(); ++k)
                    for (int i = 0; i < grid.nR(); ++i)
                        for (int j = 0; j < grid.nz(); ++j)
                            cpu[s](k, i, j) += dt * source_rate * weights[s] * profile(k, i, j);
        };

        for (int steps : {1, 20}) {
            const int previous = steps == 1 ? 0 : 1;
            for (int n = previous; n < steps; ++n) {
                cpu_step();
                source.apply(state.view());
            }
            CUDA_CHECK(cudaDeviceSynchronize());
            state.download(gpu);
            double worst = 0.0;
            std::size_t bits = 0;
            for (int s = 0; s < species; ++s) {
                const Comparison c = compare(gpu[s], cpu[s]);
                check(c.ghosts_equal, std::string("source leaves ghosts untouched, ") + label);
                worst = std::max(worst, c.relative);
                bits += c.bit_differences;
            }
            check(worst <= 1e-12, std::string("source matches CPU to 1e-12, ") + label);
            std::printf("  source %-14s %2d species, %2d step%s: max rel diff %.2e, %zu cells differ bitwise\n",
                        label, species, steps, steps == 1 ? " " : "s", worst, bits);
        }

        bool shape = false;
        try {
            DeviceState other(species + 1, cpu.front());
            source.apply(other.view());
        } catch (const std::invalid_argument &) { shape = true; }
        check(shape, "source rejects a state of a different shape");
    }

    // Smooth positive densities with unrelated values in the ghosts, which every
    // operator must ignore and overwrite exactly as the CPU does.
    std::vector<Field3D> diffusion_initial(const SpatialGrid &grid, const RgGrid &Rg, int species) {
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

    // Step 4: diffusion, GPU vs cr_diffusion::Solver::advance(Field3D&) per species,
    // after 1 and 20 steps. Ghosts must match the CPU bitwise too.
    void test_diffusion(const SpatialGrid &grid, const RgGrid &Rg, int species, cr_diffusion::Solver cpu_solver, const char *label) {
        std::vector<Field3D> cpu = diffusion_initial(grid, Rg, species), gpu = cpu;
        DeviceState state(species, cpu.front());
        state.upload(gpu);
        DeviceDiffusion diffusion(cpu_solver.tables());

        for (int steps : {1, 20}) {
            for (int n = steps == 1 ? 0 : 1; n < steps; ++n) {
                for (int s = 0; s < species; ++s) cpu_solver.advance(cpu[s]);
                diffusion.apply(state.view());
            }
            CUDA_CHECK(cudaDeviceSynchronize());
            state.download(gpu);
            double worst = 0.0;
            std::size_t bits = 0;
            for (int s = 0; s < species; ++s) {
                const Comparison c = compare(gpu[s], cpu[s]);
                check(c.ghosts_equal, std::string("diffusion ghosts match CPU bitwise, ") + label);
                worst = std::max(worst, c.relative);
                bits += c.bit_differences;
            }
            check(worst <= 1e-12, std::string("diffusion matches CPU to 1e-12, ") + label);
            std::printf("  diffusion %-26s %2d species, %2d step%s: max rel diff %.2e, %zu cells differ bitwise\n",
                        label, species, steps, steps == 1 ? " " : "s", worst, bits);
        }
    }

    // Runs cpu_step / gpu_step side by side from the same initial state and checks
    // the full fields (ghosts bitwise, physical cells to 1e-12) after 1 and steps steps.
    // Returns the number of physical cells that differ bitwise at the end.
    // cpu_all_step advances the whole species vector (coupled operators: nuclear).
    template <class CpuStep, class GpuStep>
    std::size_t compare_network_steps(std::vector<Field3D> cpu, CpuStep cpu_all_step, GpuStep gpu_step, int steps,
                                      const std::string &what, bool print) {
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
            check(worst <= 1e-12, "matches CPU to 1e-12, " + what);
            if (print)
                std::printf("  %-44s %2d species, %2d step%s: max rel diff %.2e, %zu cells differ bitwise\n",
                            what.c_str(), species, target, target == 1 ? " " : "s", worst, bits);
        }
        return bits;
    }

    // cpu_step advances one species (uncoupled operators).
    template <class CpuStep, class GpuStep>
    std::size_t compare_steps(const std::vector<Field3D> &cpu, CpuStep cpu_step, GpuStep gpu_step, int steps,
                              const std::string &what, bool print) {
        return compare_network_steps(
            cpu, [&](std::vector<Field3D> &q) { for (Field3D &f : q) cpu_step(f); }, gpu_step, steps, what, print);
    }

    const char *name(cr_advection::Reconstruction r) { return r == cr_advection::Reconstruction::Constant ? "Constant" : "PLM"; }
    const char *name(cr_advection::Limiter l) {
        return l == cr_advection::Limiter::Minmod ? "Minmod" : l == cr_advection::Limiter::VanLeer ? "VanLeer" : "MC";
    }

    // Step 5: advection, GPU vs cr_advection::Solver::advance(Field3D&) per species.
    void test_advection_all(const SpatialGrid &small, const RgGrid &small_Rg) {
        using namespace cr_advection;
        const SpatialGrid &grid = small;
        // Mixed-sign winds (both directions, every PLM side), a pure vertical wind
        // (radial direction skipped), and no wind at all (both skipped).
        Field2D vr(grid, Field2D::Location::RadialFace), vz(grid, Field2D::Location::VerticalFace);
        for (int i = 1; i <= grid.nR(); ++i)
            for (int j = 0; j < grid.nz(); ++j) vr(i, j) = 0.1 * std::cos(i + j);
        for (int i = 0; i < grid.nR(); ++i)
            for (int j = 1; j <= grid.nz(); ++j) vz(i, j) = 0.1 * std::sin(i - j);
        Field2D vz_only(grid, Field2D::Location::VerticalFace), vr_zero(grid, Field2D::Location::RadialFace),
            vz_zero(grid, Field2D::Location::VerticalFace);
        for (int i = 0; i < grid.nR(); ++i)
            for (int j = 1; j <= grid.nz(); ++j) vz_only(i, j) = 0.05;

        const std::vector<Field3D> initial = diffusion_initial(grid, small_Rg, 2);
        int cases = 0;
        std::size_t bits = 0;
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
                            bits += compare_steps(initial, [&](Field3D &q) { cpu.advance(q); }, [&](StateView v) { gpu.apply(v); }, 20, what, false);
                            ++cases;
                        }
        check(cases == 54, "advection case count");
        std::printf("  advection test grid: %d scheme/wind cases (incl. 18 with no wind), 2 species, 1 and 20 steps: "
                    "all within 1e-12, %zu cells differ bitwise\n", cases, bits);

        // A different step dt equals a CPU solver built with that dt (final partial interval).
        {
            Solver cpu(grid, vr, vz, 0.0037);
            DeviceAdvection gpu(Solver(grid, vr, vz, 0.01).tables());
            compare_steps(initial, [&](Field3D &q) { cpu.advance(q); }, [&](StateView v) { gpu.apply(v, 0.0037); }, 20,
                          "advection test grid, dt override", true);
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

        // Default grid with the model.cfg wind (100 km/s, +z, zero at z = 0) and default options.
        // dt = 500 yr keeps the vertical CFL number near 0.5.
        const SpatialGrid big(AxisGrid::linear(100, 0.0, 20.0), AxisGrid::linear(100, 0.0, 10.0));
        const RgGrid Rg = RgGrid::logarithmic(51, 10.0, 1e6);
        Field2D wR(big, Field2D::Location::RadialFace), wZ(big, Field2D::Location::VerticalFace);
        initialize_wind_velocity(wR, wZ, 100.0);
        Solver cpu(big, wR, wZ, 500.0);
        DeviceAdvection gpu(cpu.tables());
        check(!gpu.view().radial_active && gpu.view().vertical_active, "model wind is vertical only");
        compare_steps(diffusion_initial(big, Rg, 10), [&](Field3D &q) { cpu.advance(q); }, [&](StateView v) { gpu.apply(v); }, 20,
                      "advection default grid, model wind", true);
    }

    // Step 6: momentum, GPU vs cr_momentum::Solver::advance(Field3D&) per species.
    void test_momentum_all(const SpatialGrid &small, const RgGrid &small_Rg) {
        using cr_momentum::Boundary;
        using cr_momentum::Solver;
        const SpatialGrid &grid = small;
        // Nonuniform divergence: a different CN system in almost every cell, with
        // compression and expansion (both adiabatic directions).
        Field2D vr(grid, Field2D::Location::RadialFace), vz(grid, Field2D::Location::VerticalFace);
        for (int i = 1; i <= grid.nR(); ++i)
            for (int j = 0; j < grid.nz(); ++j) vr(i, j) = 0.1 * std::cos(i + j);
        for (int i = 0; i < grid.nR(); ++i)
            for (int j = 1; j <= grid.nz(); ++j) vz(i, j) = 0.1 * std::sin(i - j);
        Field2D vr0(grid, Field2D::Location::RadialFace), vz0(grid, Field2D::Location::VerticalFace);
        const cr_diffusion::DiffusionModel model(0.02, 0.33, 3e3), no_reacceleration(0.02, 0.33, 0.0);
        const std::vector<Field3D> initial = diffusion_initial(grid, small_Rg, 3);

        struct Case {
            const char *label;
            const Field2D &vr, &vz;
            const cr_diffusion::DiffusionModel &model;
            Boundary lower, upper;
        };
        const Case cases[] = {
            {"momentum test grid, outflow/outflow", vr, vz, model, Boundary::Outflow, Boundary::Outflow},
            {"momentum test grid, zero-flux/zero-flux", vr, vz, model, Boundary::ZeroFlux, Boundary::ZeroFlux},
            {"momentum test grid, outflow/zero-flux", vr, vz, model, Boundary::Outflow, Boundary::ZeroFlux},
            {"momentum test grid, zero-flux/outflow", vr, vz, model, Boundary::ZeroFlux, Boundary::Outflow},
            {"momentum test grid, wind only (vA = 0)", vr, vz, no_reacceleration, Boundary::Outflow, Boundary::Outflow},
            {"momentum test grid, reacceleration only", vr0, vz0, model, Boundary::Outflow, Boundary::Outflow},
        };
        for (const Case &c : cases) {
            Solver cpu(grid, small_Rg, c.vr, c.vz, c.model, 0.01, c.lower, c.upper);
            const DeviceMomentum gpu(cpu.tables());
            check(&c.vr == &vr0 ? gpu.view().nsystems == 1 : gpu.view().nsystems > 10, "momentum system count");
            compare_steps(initial, [&](Field3D &q) { cpu.advance(q); }, [&](StateView v) { gpu.apply(v); }, 20, c.label, true);
        }

        // Zero-flux boundaries conserve sum_k q_k * width_k in every spatial cell.
        {
            const DeviceMomentum gpu(Solver(grid, small_Rg, vr, vz, model, 0.01, Boundary::ZeroFlux, Boundary::ZeroFlux).tables());
            std::vector<Field3D> q = initial;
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
            std::printf("  momentum zero-flux particle number, 20 steps: worst relative change %.2e per cell\n", worst);
        }
        // A state with a different rigidity count is rejected.
        {
            const DeviceMomentum gpu(Solver(grid, small_Rg, vr, vz, model, 0.01).tables());
            DeviceState other(1, Field3D(grid, RgGrid::logarithmic(small_Rg.size() + 2, 1.0, 1e3)));
            bool thrown = false;
            try { gpu.apply(other.view()); } catch (const std::invalid_argument &) { thrown = true; }
            check(thrown, "momentum rejects a state with a different rigidity count");
        }

        // Default grid as in main.cpp: model.cfg wind (100 km/s), D0, delta, vA = 30 km/s,
        // dt = 1e4 yr, outflow at both rigidity ends. The wind diverges only in the bottom
        // row (area/volume differs per radial cell there), so a few systems plus div = 0.
        const SpatialGrid big(AxisGrid::linear(100, 0.0, 20.0), AxisGrid::linear(100, 0.0, 10.0));
        const RgGrid Rg = RgGrid::logarithmic(51, 10.0, 1e6);
        Field2D wR(big, Field2D::Location::RadialFace), wZ(big, Field2D::Location::VerticalFace);
        initialize_wind_velocity(wR, wZ, 100.0);
        const double D0 = 3.0171515377970484e28 * 3.15576e7 / (3.0856775814913673e21 * 3.0856775814913673e21);
        Solver cpu(big, Rg, wR, wZ, cr_diffusion::DiffusionModel(D0, 1.0 / 3.0, 30.0), 1e4, Boundary::Outflow, Boundary::Outflow);
        const DeviceMomentum gpu(cpu.tables());
        check(gpu.view().nsystems >= 2 && gpu.view().nsystems <= big.nR() + 1, "model wind momentum system count");
        compare_steps(diffusion_initial(big, Rg, 10), [&](Field3D &q) { cpu.advance(q); }, [&](StateView v) { gpu.apply(v); }, 20,
                      "momentum default grid, model wind + vA", true);
        std::printf("  momentum default grid uses %d CN systems\n", gpu.view().nsystems);
    }

    // Step 7: nuclear reactions, GPU vs cr_nuclear::Solver::advance(std::vector<Field3D>&).
    void test_nuclear_all(const SpatialGrid &small, const RgGrid &small_Rg) {
        using cross_section::Isotope;
        using cr_nuclear::Solver;
        const SpatialGrid &grid = small;
        Field2D gas(grid);
        for (int i = 0; i < grid.nR(); ++i)
            for (int j = 0; j < grid.nz(); ++j) gas(i, j) = 1e6 * (1.0 + 0.3 * std::cos(i * j));
        const std::vector<Isotope> network = {Isotope::O16, Isotope::N15, Isotope::N14, Isotope::C13, Isotope::C12,
                                              Isotope::B11, Isotope::B10, Isotope::Be10, Isotope::Be9, Isotope::Be7};

        struct Case {
            const char *label;
            std::vector<Isotope> isotopes;
            double helium;
        };
        const Case cases[] = {
            {"nuclear test grid, full network", network, 1.0},
            {"nuclear test grid, network, He x1.4", network, 1.4},
            {"nuclear test grid, reordered subset", {Isotope::B11, Isotope::C12, Isotope::Be7, Isotope::O16}, 1.0},
            {"nuclear test grid, reversed network", {network.rbegin(), network.rend()}, 1.0},
            {"nuclear test grid, C12 alone (loss only)", {Isotope::C12}, 1.0},
        };
        for (const Case &c : cases) {
            Solver cpu(grid, small_Rg, gas, c.isotopes, 1e-6, c.helium); // Gamma*dt ~ 0.3
            const Solver::Tables t = cpu.tables();
            bool identity = true;
            for (int s = 0; s < t.count; ++s) identity = identity && t.order[s] == s;
            if (c.isotopes.size() > 1 && c.isotopes.front() != Isotope::O16)
                check(!identity, "subset is updated in a different order than stored");
            check(c.isotopes.size() == 1 ? t.rate.empty() : !t.rate.empty(), "nuclear transfer count");
            const DeviceNuclear gpu(t);
            compare_network_steps(diffusion_initial(grid, small_Rg, t.count), [&](std::vector<Field3D> &q) { cpu.advance(q); },
                                  [&](StateView v) { gpu.apply(v); }, 20,
                                  std::string(c.label) + " (" + std::to_string(t.rate.size()) + " transfers)", true);
        }

        // dt = 0: the CPU returns without touching the density.
        {
            const DeviceNuclear zero(Solver(grid, small_Rg, gas, network, 0.0, 1.0).tables());
            std::vector<Field3D> q = diffusion_initial(grid, small_Rg, 10), back = q;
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

        // Default grid of model.cfg with the full network: uniform nH = 1 cm^-3, dt = 1e4 yr.
        const SpatialGrid big(AxisGrid::linear(100, 0.0, 20.0), AxisGrid::linear(100, 0.0, 10.0));
        const RgGrid Rg = RgGrid::logarithmic(51, 10.0, 1e6);
        Field2D nH(big);
        initialize_gas(nH, 1.0, big);
        Solver cpu(big, Rg, nH, network, 1e4, 1.0);
        const DeviceNuclear gpu(cpu.tables());
        compare_network_steps(diffusion_initial(big, Rg, 10), [&](std::vector<Field3D> &q) { cpu.advance(q); },
                              [&](StateView v) { gpu.apply(v); }, 20,
                              "nuclear default grid, network (" + std::to_string(cpu.tables().rate.size()) + " transfers)", true);
    }

    // Step 8: the time loop of main.cpp, copied literally (without OpenMP), as the reference.
    struct LoopSetup {
        const SpatialGrid &grid;
        const Field2D &vR, &vZ;
        const Field3D &source_profile;
        std::vector<double> source_weights;
        double dt, source_rate;
        int steps, advection_interval;
        bool evolve_advection, evolve_momentum, evolve_nuclear;
    };

    void cpu_loop(const LoopSetup &p, std::vector<Field3D> &density, cr_diffusion::Solver &diffusion,
                  cr_momentum::Solver &momentum, cr_nuclear::Solver &nuclear) {
        const SpatialGrid &grid = p.grid;
        const int steps = p.steps, advection_interval = p.advection_interval, count = static_cast<int>(density.size());
        const double dt = p.dt, source_rate = p.source_rate;
        const std::vector<double> &source_weights = p.source_weights;
        const Field3D &source_profile = p.source_profile;
        cr_advection::Solver advection(grid, p.vR, p.vZ, advection_interval * dt);
        std::optional<cr_advection::Solver> final_advection;
        if (steps % advection_interval != 0)
            final_advection.emplace(grid, p.vR, p.vZ, (steps % advection_interval) * dt);
        const int nrigidity = source_profile.nrigidity();
        for (int step = 0; step < steps; ++step) {
            const bool interval_end = (step + 1) % advection_interval == 0;
            cr_advection::Solver *advection_now = !p.evolve_advection ? nullptr
                : interval_end ? &advection
                : step + 1 == steps ? &*final_advection : nullptr;
            for (int s = 0; s < count; ++s) {
                for (int k = 0; k < nrigidity; ++k)
                    for (int i = 0; i < grid.nR(); ++i)
                        for (int j = 0; j < grid.nz(); ++j)
                            density[s](k, i, j) += dt * source_rate * source_weights[s] * source_profile(k, i, j);
                diffusion.advance(density[s]);
                if (advection_now) advection_now->advance(density[s]);
                if (p.evolve_momentum) momentum.advance(density[s]);
            }
            if (p.evolve_nuclear) nuclear.advance(density);
        }
    }

    // Runs main.cpp's loop on the CPU and GpuEvolver on the GPU from zero density and
    // compares every species, ghosts included. Returns the number of differing cells.
    std::size_t compare_loop(const LoopSetup &p, const RgGrid &Rg, const Field2D &gas, const cr_diffusion::DiffusionModel &model,
                             const std::vector<cross_section::Isotope> &isotopes, const std::string &what) {
        const int count = static_cast<int>(isotopes.size());
        cr_diffusion::Solver diffusion(p.grid, Rg, model, p.dt);
        cr_momentum::Solver momentum(p.grid, Rg, p.vR, p.vZ, model, p.dt, cr_momentum::Boundary::Outflow, cr_momentum::Boundary::Outflow);
        cr_nuclear::Solver nuclear(p.grid, Rg, gas, isotopes, p.dt, 1.0);
        const cr_advection::Solver advection(p.grid, p.vR, p.vZ, p.advection_interval * p.dt);

        std::vector<Field3D> cpu(count, Field3D(p.grid, Rg)), gpu = cpu;
        const auto t0 = std::chrono::steady_clock::now();
        cpu_loop(p, cpu, diffusion, momentum, nuclear);
        const auto t1 = std::chrono::steady_clock::now();
        const GpuEvolver::Operators operators{diffusion, p.evolve_advection ? &advection : nullptr,
                                              p.evolve_momentum ? &momentum : nullptr, p.evolve_nuclear ? &nuclear : nullptr};
        GpuEvolver evolver(gpu, p.source_profile, p.source_weights, p.dt, p.source_rate, p.advection_interval, operators);
        const auto t2 = std::chrono::steady_clock::now();
        evolver.run(p.steps);
        const auto t3 = std::chrono::steady_clock::now();
        evolver.download(gpu);

        double worst = 0.0;
        std::size_t bits = 0;
        bool positive = false;
        for (int s = 0; s < count; ++s) {
            const Comparison c = compare(gpu[s], cpu[s]);
            check(c.ghosts_equal, "evolver ghosts match CPU bitwise, " + what);
            worst = std::max(worst, c.relative);
            bits += c.bit_differences;
            for (double x : cpu[s].data()) positive = positive || x > 0.0;
        }
        check(positive, "evolver run produced a nonzero density, " + what);
        check(worst <= 1e-12, "evolver matches CPU to 1e-12, " + what);
        const double cpu_ms = std::chrono::duration<double, std::milli>(t1 - t0).count() / p.steps;
        const double gpu_ms = std::chrono::duration<double, std::milli>(t3 - t2).count() / p.steps;
        std::printf("  %-46s %2d species, %3d steps: max rel diff %.2e, %zu cells differ bitwise (CPU %.2f, GPU %.2f ms/step)\n",
                    what.c_str(), count, p.steps, worst, bits, cpu_ms, gpu_ms);
        return bits;
    }

    void test_evolver_all(const SpatialGrid &small, const RgGrid &small_Rg) {
        using cross_section::Isotope;
        const std::vector<Isotope> network = {Isotope::O16, Isotope::N15, Isotope::N14, Isotope::C13, Isotope::C12,
                                              Isotope::B11, Isotope::B10, Isotope::Be10, Isotope::Be9, Isotope::Be7};
        const std::vector<double> network_weights = {1, 0, 0.1, 0, 1, 0, 0, 0, 0, 0};
        {
            const SpatialGrid &grid = small;
            Field2D vr(grid, Field2D::Location::RadialFace), vz(grid, Field2D::Location::VerticalFace);
            for (int i = 1; i <= grid.nR(); ++i)
                for (int j = 0; j < grid.nz(); ++j) vr(i, j) = 0.1 * std::cos(i + j);
            for (int i = 0; i < grid.nR(); ++i)
                for (int j = 1; j <= grid.nz(); ++j) vz(i, j) = 0.1 * std::sin(i - j);
            Field2D vr0(grid, Field2D::Location::RadialFace), vz0(grid, Field2D::Location::VerticalFace);
            Field2D gas(grid);
            for (int i = 0; i < grid.nR(); ++i)
                for (int j = 0; j < grid.nz(); ++j) gas(i, j) = 100.0 * (1.0 + 0.3 * std::cos(i * j)); // Gamma*dt ~ 0.3
            Field3D profile(grid, small_Rg);
            const double R_max = grid.R().face(grid.nR());
            initialize_CR_source(profile, grid, small_Rg, 0.37 * R_max, 0.0, 0.25 * R_max, 2.3);
            const cr_diffusion::DiffusionModel model(0.02, 0.33, 3e3), no_vA(0.02, 0.33, 0.0);

            struct Case {
                const char *label;
                bool wind, vA, nuclear;
                int steps, interval;
            };
            const Case cases[] = {
                {"evolver test grid, network, every step", true, true, true, 10, 1},
                {"evolver test grid, network, interval 3 + partial", true, true, true, 10, 3},
                {"evolver test grid, network, interval 4, no partial", true, true, true, 8, 4},
                {"evolver test grid, proton (no nuclear)", true, true, false, 10, 1},
                {"evolver test grid, network, no wind (no advection)", false, true, true, 10, 2},
                {"evolver test grid, proton, no wind, vA = 0", false, false, false, 10, 1},
            };
            for (const Case &c : cases) {
                const LoopSetup p{grid, c.wind ? vr : vr0, c.wind ? vz : vz0, profile,
                                  c.nuclear ? network_weights : std::vector<double>{1.0}, 0.01, 1.7, c.steps, c.interval,
                                  c.wind, c.wind || c.vA, c.nuclear};
                compare_loop(p, small_Rg, gas, c.vA ? model : no_vA, c.nuclear ? network : std::vector<Isotope>{Isotope::Proton}, c.label);
            }
        }

        // Default grid of model.cfg (100 x 100 cells of 1 kpc, 50 bins, dt = 1e4 yr, wind 100 km/s,
        // vA = 30 km/s, nH = 1, source at R = z = 10 kpc), network and proton.
        const SpatialGrid grid(AxisGrid::linear(100, 0.0, 100.0), AxisGrid::linear(100, 0.0, 100.0));
        const RgGrid Rg = RgGrid::logarithmic(51, 10.0, 1e6);
        Field2D vR(grid, Field2D::Location::RadialFace), vZ(grid, Field2D::Location::VerticalFace);
        initialize_wind_velocity(vR, vZ, 100.0);
        Field2D gas(grid);
        initialize_gas(gas, 1.0, grid);
        Field3D profile(grid, Rg);
        initialize_CR_source(profile, grid, Rg, 10.0, 10.0, 3.0, 2.0);
        const double D0 = 3.0171515377970484e28 * 3.15576e7 / (3.0856775814913673e21 * 3.0856775814913673e21);
        const cr_diffusion::DiffusionModel model(D0, 1.0 / 3.0, 30.0);
        const LoopSetup network_run{grid, vR, vZ, profile, network_weights, 1e4, 1e-8, 20, 1, true, true, true};
        compare_loop(network_run, Rg, gas, model, network, "evolver default grid, network");
        const LoopSetup proton_run{grid, vR, vZ, profile, {1.0}, 3e3, 1e-8, 50, 3, true, true, false}; // advection CFL ~0.9
        compare_loop(proton_run, Rg, gas, model, {Isotope::Proton}, "evolver default grid, proton, dt 3e3, interval 3");
    }

    // Step 9: graph replay, direct launches and the profiled loop give the same bits;
    // per-operator device time and ms/step with and without graphs on the default grid.
    void benchmark_case(const char *label, const std::vector<cross_section::Isotope> &isotopes,
                        const std::vector<double> &weights, bool nuclear_on, int steps) {
        const SpatialGrid grid(AxisGrid::linear(100, 0.0, 100.0), AxisGrid::linear(100, 0.0, 100.0));
        const RgGrid Rg = RgGrid::logarithmic(51, 10.0, 1e6);
        Field2D vR(grid, Field2D::Location::RadialFace), vZ(grid, Field2D::Location::VerticalFace);
        initialize_wind_velocity(vR, vZ, 100.0);
        Field2D gas(grid);
        initialize_gas(gas, 1.0, grid);
        Field3D profile(grid, Rg);
        initialize_CR_source(profile, grid, Rg, 10.0, 10.0, 3.0, 2.0);
        const double D0 = 3.0171515377970484e28 * 3.15576e7 / (3.0856775814913673e21 * 3.0856775814913673e21);
        const cr_diffusion::DiffusionModel model(D0, 1.0 / 3.0, 30.0);
        const double dt = 1e4;
        const cr_diffusion::Solver diffusion(grid, Rg, model, dt);
        const cr_advection::Solver advection(grid, vR, vZ, dt);
        const cr_momentum::Solver momentum(grid, Rg, vR, vZ, model, dt, cr_momentum::Boundary::Outflow, cr_momentum::Boundary::Outflow);
        const cr_nuclear::Solver nuclear(grid, Rg, gas, isotopes, dt, 1.0);
        const GpuEvolver::Operators operators{diffusion, &advection, &momentum, nuclear_on ? &nuclear : nullptr};
        const int count = static_cast<int>(isotopes.size());
        const std::vector<Field3D> zero(count, Field3D(grid, Rg));
        auto make = [&] { return std::make_unique<GpuEvolver>(zero, profile, weights, dt, 1e-8, 1, operators); };

        // Same bits: direct launches, graph replay, profiled launches.
        std::vector<Field3D> direct = zero, graphed = zero, profiled = zero;
        auto a = make(), b = make(), c = make();
        a->use_graphs(false);
        a->run(steps);
        a->download(direct);
        b->run(steps);
        b->download(graphed);
        const GpuEvolver::Profile p = c->profile(steps);
        c->download(profiled);
        for (int s = 0; s < count; ++s) {
            check(bitwise_equal(direct[s], graphed[s]), std::string("graph replay equals direct launches, ") + label);
            check(bitwise_equal(direct[s], profiled[s]), std::string("profiled loop equals direct launches, ") + label);
        }

        // Wall time per step after warm-up (the graphs of b are already instantiated).
        auto time = [&](GpuEvolver &e) {
            const auto t0 = std::chrono::steady_clock::now();
            e.run(steps);
            return std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count() / steps;
        };
        const double direct_ms = time(*a), graph_ms = time(*b);
        const double n = p.steps;
        std::printf("  %-8s %2d species, %d steps, device ms/step: source %.3f, diffusion %.3f, advection %.3f, momentum %.3f, nuclear %.3f, sum %.3f\n",
                    label, count, steps, p.source / n, p.diffusion / n, p.advection / n, p.momentum / n, p.nuclear / n, p.total() / n);
        std::printf("  %-8s wall ms/step: direct launches %.3f, graph replay %.3f; graph, direct and profiled runs bitwise equal\n",
                    label, direct_ms, graph_ms);
    }

    void test_benchmark() {
        using cross_section::Isotope;
        benchmark_case("proton", {Isotope::Proton}, {1.0}, false, 100);
        benchmark_case("network",
                       {Isotope::O16, Isotope::N15, Isotope::N14, Isotope::C13, Isotope::C12,
                        Isotope::B11, Isotope::B10, Isotope::Be10, Isotope::Be9, Isotope::Be7},
                       {1, 0, 0.1, 0, 1, 0, 0, 0, 0, 0}, true, 30);
    }

    void test_diffusion_all(const SpatialGrid &small, const RgGrid &small_Rg) {
        // Rigidity-dependent D on a geometric test grid; strong diffusion (dt D / dx^2 >> 1).
        test_diffusion(small, small_Rg, 3, cr_diffusion::Solver(small, small_Rg, cr_diffusion::DiffusionModel(0.02, 0.33, 3e3), 0.01),
                       "test grid, D(Rg)");
        test_diffusion(small, small_Rg, 2, cr_diffusion::Solver(small, 0.05, 0.01), "test grid, uniform D");

        // Uniform D = 0: the CPU returns without touching the density, ghosts included.
        {
            DeviceDiffusion zero(cr_diffusion::Solver(small, 0.0, 0.01).tables());
            check(!zero.active(), "diffusion with D = 0 is inactive");
            std::vector<Field3D> q = diffusion_initial(small, small_Rg, 2), back = q;
            DeviceState state(2, q.front());
            state.upload(q);
            zero.apply(state.view());
            state.download(back);
            for (int s = 0; s < 2; ++s) check(bitwise_equal(q[s], back[s]), "diffusion with D = 0 leaves the state untouched");
        }
        // A rigidity-dependent solver rejects a state with a different bin count.
        {
            DeviceDiffusion d(cr_diffusion::Solver(small, small_Rg, cr_diffusion::DiffusionModel(0.02, 0.33, 3e3), 0.01).tables());
            DeviceState other(1, Field3D(small, RgGrid::logarithmic(small_Rg.size() + 2, 1.0, 1e3)));
            bool thrown = false;
            try { d.apply(other.view()); } catch (const std::invalid_argument &) { thrown = true; }
            check(thrown, "diffusion rejects a state with a different rigidity count");
        }

        // Default grid of model.cfg: 100 x 100 cells, 50 rigidity bins, dt = 1e4 yr,
        // D0 = 3.017e28 cm^2/s at 1 GV (~9.99e-8 kpc^2/yr), delta = 1/3.
        const SpatialGrid grid(AxisGrid::linear(100, 0.0, 20.0), AxisGrid::linear(100, 0.0, 10.0));
        const RgGrid Rg = RgGrid::logarithmic(51, 10.0, 1e6);
        const double D0 = 3.0171515377970484e28 * 3.15576e7 / (3.0856775814913673e21 * 3.0856775814913673e21);
        test_diffusion(grid, Rg, 10, cr_diffusion::Solver(grid, Rg, cr_diffusion::DiffusionModel(D0, 1.0 / 3.0, 30.0), 1e4),
                       "default grid, D(Rg)");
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
        test_state(small, small_Rg, 3, "test grid");
        test_state(SpatialGrid(AxisGrid::linear(100, 0.0, 20.0), AxisGrid::linear(100, 0.0, 10.0)),
                   RgGrid::logarithmic(51, 10.0, 1e6), 10, "default grid");

        test_tables(small, small_Rg);
        std::puts("  tables: diffusion (rigidity-dependent, uniform), advection, momentum, nuclear uploaded bit-exact");
        CUDA_CHECK(cudaDeviceSynchronize());
        std::puts("CUDA step 2: device buffers, state layout and coefficient tables passed.");

        test_source(small, small_Rg, {1.0, 0.3, 1e-4}, "test grid");
        test_source(SpatialGrid(AxisGrid::linear(100, 0.0, 20.0), AxisGrid::linear(100, 0.0, 10.0)),
                    RgGrid::logarithmic(51, 10.0, 1e6), {1.0, 0.5, 0.25, 0.1, 0.05, 0.0, 1e-3, 2e-2, 0.7, 3.0}, "default grid");
        std::puts("CUDA step 3: source injection passed.");

        test_diffusion_all(small, small_Rg);
        std::puts("CUDA step 4: diffusion (R and z sweeps) passed.");

        test_advection_all(small, small_Rg);
        std::puts("CUDA step 5: advection (all schemes, flux + update kernels) passed.");

        test_momentum_all(small, small_Rg);
        std::puts("CUDA step 6: momentum (CN in rigidity) passed.");

        test_nuclear_all(small, small_Rg);
        std::puts("CUDA step 7: nuclear reactions (CSR transfers, parent-to-daughter order) passed.");

        test_evolver_all(small, small_Rg);
        std::puts("CUDA step 8: GpuEvolver time loop (all operators, advection_interval) passed.");

        test_benchmark();
        std::puts("CUDA step 9: CUDA graph replay and profiled loop bitwise equal to direct launches; timings above.");
    } catch (const std::exception &e) {
        std::cerr << e.what() << '\n';
        return 1;
    }
}
