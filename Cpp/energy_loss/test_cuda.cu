// GPU tests for the CUDA backend (CUDA_PORT.md). Step 2: device query, error
// handling, DeviceBuffer and DeviceState round trips, FP64 bit-exactness,
// and upload of every solver's coefficient tables. Later steps add one
// GPU-vs-CPU comparison per operator.
#include "cuda/cuda_check.cuh"
#include "cuda/device_state.cuh"
#include "cuda/device_tables.cuh"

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
    } catch (const std::exception &e) {
        std::cerr << e.what() << '\n';
        return 1;
    }
}
