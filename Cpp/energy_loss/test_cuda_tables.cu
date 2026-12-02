// CUDA_PORT_CODEX.md step C2: every exported solver table survives the trip to
// the device bit for bit. Each table is checked twice: through download()
// (the owned device buffers) and through view() (the raw pointers kernels get),
// so a view field wired to the wrong buffer is caught as well.
#include "cuda/device_tables.cuh"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <string>
#include <type_traits>
#include <vector>

namespace {

    using namespace cr_cuda;

    static_assert(std::is_trivially_copyable_v<DiffusionView> && std::is_trivially_copyable_v<AdvectionView> &&
                  std::is_trivially_copyable_v<MomentumView> && std::is_trivially_copyable_v<NuclearView> &&
                  std::is_trivially_copyable_v<PpView>, "Views are passed to kernels by value");

    int checked = 0;

    void check(bool ok, const std::string &what) {
        if (!ok) throw std::runtime_error("Device table test failed: " + what);
    }

    template <class T>
    void same(const T &a, const T &b, const std::string &what) {
        static_assert(std::is_trivially_copyable_v<T>);
        check(std::memcmp(&a, &b, sizeof(T)) == 0, what);
    }

    template <class T>
    void same(const std::vector<T> &a, const std::vector<T> &b, const std::string &what) {
        check(a.size() == b.size(), what + " size");
        check(a.empty() || std::memcmp(a.data(), b.data(), a.size() * sizeof(T)) == 0, what + " values");
        ++checked;
    }

    // Reads count elements through a raw device pointer taken from a view.
    template <class T>
    std::vector<T> read(const T *device, std::size_t count) {
        std::vector<T> host(count);
        if (count > 0) {
            check(device != nullptr, "null view pointer");
            CUDA_CHECK(cudaMemcpy(host.data(), device, count * sizeof(T), cudaMemcpyDeviceToHost));
        }
        return host;
    }

    template <class T>
    void same_view(const T *device, const std::vector<T> &host, const std::string &what) {
        same(read(device, host.size()), host, what + " (view)");
    }

    // ---------------- per-table comparisons ----------------
    void compare(const cr_diffusion::Solver::Tables &h, const std::string &name) {
        const DeviceDiffusionTables d(h);
        const auto t = d.download();
        same(t.nR, h.nR, name + " nR"); same(t.nz, h.nz, name + " nz"); same(t.nrigidity, h.nrigidity, name + " nrigidity");
        same(t.uniform, h.uniform, name + " uniform"); same(t.active, h.active, name + " active");
        same(t.half_dt, h.half_dt, name + " half_dt");
        same(t.radial_lower, h.radial_lower, name + " radial_lower");
        same(t.radial_upper, h.radial_upper, name + " radial_upper");
        same(t.radial_a, h.radial_a, name + " radial_a");
        same(t.radial_cp, h.radial_cp, name + " radial_cp");
        same(t.radial_inverse_pivot, h.radial_inverse_pivot, name + " radial_inverse_pivot");
        same(t.vertical_lower, h.vertical_lower, name + " vertical_lower");
        same(t.vertical_upper, h.vertical_upper, name + " vertical_upper");
        same(t.vertical_a, h.vertical_a, name + " vertical_a");
        same(t.vertical_cp, h.vertical_cp, name + " vertical_cp");
        same(t.vertical_inverse_pivot, h.vertical_inverse_pivot, name + " vertical_inverse_pivot");

        const DiffusionView v = d.view();
        same(v.nR, h.nR, name + " view nR"); same(v.nz, h.nz, name + " view nz");
        same(v.nrigidity, h.nrigidity, name + " view nrigidity"); same(v.uniform, h.uniform, name + " view uniform");
        same(v.active, h.active, name + " view active"); same(v.half_dt, h.half_dt, name + " view half_dt");
        same_view(v.radial_lower, h.radial_lower, name + " radial_lower");
        same_view(v.radial_upper, h.radial_upper, name + " radial_upper");
        same_view(v.radial_a, h.radial_a, name + " radial_a");
        same_view(v.radial_cp, h.radial_cp, name + " radial_cp");
        same_view(v.radial_inverse_pivot, h.radial_inverse_pivot, name + " radial_inverse_pivot");
        same_view(v.vertical_lower, h.vertical_lower, name + " vertical_lower");
        same_view(v.vertical_upper, h.vertical_upper, name + " vertical_upper");
        same_view(v.vertical_a, h.vertical_a, name + " vertical_a");
        same_view(v.vertical_cp, h.vertical_cp, name + " vertical_cp");
        same_view(v.vertical_inverse_pivot, h.vertical_inverse_pivot, name + " vertical_inverse_pivot");
    }

    void compare_side(const cr_advection::Solver::Tables::Side &t, const cr_advection::Solver::Tables::Side &h,
                      const AdvectionSideView &v, const std::string &name) {
        same(t.left_spacing, h.left_spacing, name + " left_spacing");
        same(t.right_spacing, h.right_spacing, name + " right_spacing");
        same(t.offset, h.offset, name + " offset");
        same_view(v.left_spacing, h.left_spacing, name + " left_spacing");
        same_view(v.right_spacing, h.right_spacing, name + " right_spacing");
        same_view(v.offset, h.offset, name + " offset");
    }

    void compare(const cr_advection::Solver::Tables &h, const std::string &name) {
        const DeviceAdvectionTables d(h);
        const auto t = d.download();
        const AdvectionView v = d.view();
        same(t.nR, h.nR, name + " nR"); same(t.nz, h.nz, name + " nz"); same(t.dt, h.dt, name + " dt");
        same(t.options, h.options, name + " options");
        same(t.vR_stride, h.vR_stride, name + " vR_stride"); same(t.vZ_stride, h.vZ_stride, name + " vZ_stride");
        same(v.nR, h.nR, name + " view nR"); same(v.nz, h.nz, name + " view nz"); same(v.dt, h.dt, name + " view dt");
        same(v.options, h.options, name + " view options");
        same(v.vR_stride, h.vR_stride, name + " view vR_stride"); same(v.vZ_stride, h.vZ_stride, name + " view vZ_stride");
        compare_side(t.radial_positive, h.radial_positive, v.radial_positive, name + " radial_positive");
        compare_side(t.radial_negative, h.radial_negative, v.radial_negative, name + " radial_negative");
        compare_side(t.vertical_positive, h.vertical_positive, v.vertical_positive, name + " vertical_positive");
        compare_side(t.vertical_negative, h.vertical_negative, v.vertical_negative, name + " vertical_negative");
        same(t.radial_face, h.radial_face, name + " radial_face");
        same(t.radial_volume, h.radial_volume, name + " radial_volume");
        same(t.vertical_width, h.vertical_width, name + " vertical_width");
        same(t.vR, h.vR, name + " vR"); same(t.vZ, h.vZ, name + " vZ");
        same_view(v.radial_face, h.radial_face, name + " radial_face");
        same_view(v.radial_volume, h.radial_volume, name + " radial_volume");
        same_view(v.vertical_width, h.vertical_width, name + " vertical_width");
        same_view(v.vR, h.vR, name + " vR"); same_view(v.vZ, h.vZ, name + " vZ");
    }

    void compare(const cr_momentum::Solver::Tables &h, const std::string &name) {
        const DeviceMomentumTables d(h);
        const auto t = d.download();
        const MomentumView v = d.view();
        same(t.nR, h.nR, name + " nR"); same(t.nz, h.nz, name + " nz"); same(t.n, h.n, name + " n");
        same(t.dt, h.dt, name + " dt"); same(t.lower, h.lower, name + " lower");
        same(t.upper_boundary, h.upper_boundary, name + " upper_boundary");
        same(t.has_diffusion, h.has_diffusion, name + " has_diffusion");
        same(v.nR, h.nR, name + " view nR"); same(v.nz, h.nz, name + " view nz"); same(v.n, h.n, name + " view n");
        same(v.dt, h.dt, name + " view dt"); same(v.lower, h.lower, name + " view lower");
        same(v.upper_boundary, h.upper_boundary, name + " view upper_boundary");
        same(v.has_diffusion, h.has_diffusion, name + " view has_diffusion");
        same(t.shifts, h.shifts, name + " shifts"); same_view(v.shifts, h.shifts, name + " shifts");
        same(t.widths, h.widths, name + " widths"); same_view(v.widths, h.widths, name + " widths");
        same(t.left, h.left, name + " left"); same_view(v.left, h.left, name + " left");
        same(t.right, h.right, name + " right"); same_view(v.right, h.right, name + " right");
        same(t.multiplier, h.multiplier, name + " multiplier"); same_view(v.multiplier, h.multiplier, name + " multiplier");
        same(t.upper, h.upper, name + " upper"); same_view(v.upper, h.upper, name + " upper");
        same(t.inverse_pivot, h.inverse_pivot, name + " inverse_pivot");
        same_view(v.inverse_pivot, h.inverse_pivot, name + " inverse_pivot");
    }

    void compare(const cr_nuclear::Solver::Tables &h, const std::string &name) {
        const DeviceNuclearTables d(h);
        const auto t = d.download();
        const NuclearView v = d.view();
        same(t.nR, h.nR, name + " nR"); same(t.nz, h.nz, name + " nz"); same(t.nRg, h.nRg, name + " nRg");
        same(t.count, h.count, name + " count"); same(t.dt, h.dt, name + " dt");
        same(v.nR, h.nR, name + " view nR"); same(v.nz, h.nz, name + " view nz"); same(v.nRg, h.nRg, name + " view nRg");
        same(v.count, h.count, name + " view count"); same(v.dt, h.dt, name + " view dt");
        same(t.order, h.order, name + " order"); same_view(v.order, h.order, name + " order");
        same(t.destruction, h.destruction, name + " destruction"); same_view(v.destruction, h.destruction, name + " destruction");
        same(t.decay_rate, h.decay_rate, name + " decay_rate"); same_view(v.decay_rate, h.decay_rate, name + " decay_rate");
        same(t.gas, h.gas, name + " gas"); same_view(v.gas, h.gas, name + " gas");
        same(t.offsets, h.offsets, name + " offsets"); same_view(v.offsets, h.offsets, name + " offsets");
        same(t.parent, h.parent, name + " parent"); same_view(v.parent, h.parent, name + " parent");
        same(t.parent_bin, h.parent_bin, name + " parent_bin"); same_view(v.parent_bin, h.parent_bin, name + " parent_bin");
        same(t.rate, h.rate, name + " rate"); same_view(v.rate, h.rate, name + " rate");
        same(t.decay, h.decay, name + " decay"); same_view(v.decay, h.decay, name + " decay");
    }

    void compare(const cr_pp::Solver::Tables &h, const std::string &name) {
        const DevicePpTables d(h);
        const auto t = d.download();
        const PpView v = d.view();
        same(t.continuous, h.continuous, name + " continuous");
        same(t.nR, h.nR, name + " nR"); same(t.nz, h.nz, name + " nz"); same(t.n, h.n, name + " n");
        same(v.continuous, h.continuous, name + " view continuous");
        same(v.nR, h.nR, name + " view nR"); same(v.nz, h.nz, name + " view nz"); same(v.n, h.n, name + " view n");
        same(t.gas, h.gas, name + " gas"); same_view(v.gas, h.gas, name + " gas");
        same(t.log_width, h.log_width, name + " log_width"); same_view(v.log_width, h.log_width, name + " log_width");
        same(t.removal, h.removal, name + " removal"); same_view(v.removal, h.removal, name + " removal");
        same(t.loss, h.loss, name + " loss"); same_view(v.loss, h.loss, name + " loss");
        same(t.offsets, h.offsets, name + " offsets"); same_view(v.offsets, h.offsets, name + " offsets");
        same(t.parent, h.parent, name + " parent"); same_view(v.parent, h.parent, name + " parent");
        same(t.coefficient, h.coefficient, name + " coefficient"); same_view(v.coefficient, h.coefficient, name + " coefficient");
    }

    std::filesystem::path write_pp_kernel(const RgGrid &rg) {
        const auto path = std::filesystem::temp_directory_path() / "pp_cuda_tables_kernel.csv";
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

} // namespace

int main() {
    int device = 0;
    CUDA_CHECK(cudaGetDevice(&device));
    cudaDeviceProp prop{};
    CUDA_CHECK(cudaGetDeviceProperties(&prop, device));
    std::cout << "Device: " << prop.name << "\n";

    // Two grids: the small nonuniform test grid of test_tables.cpp, and a
    // codex-sized geometric grid (140 x 200 cells, 60 rigidity bins).
    struct Grid { SpatialGrid grid; RgGrid Rg; const char *name; };
    const Grid grids[] = {
        {SpatialGrid(AxisGrid::geometric(9, 0.0, 3.0, 1.1), AxisGrid::geometric(12, 0.0, 2.0, 1.12)),
         RgGrid::logarithmic(9, 1.0, 1e3), "small"},
        {SpatialGrid(AxisGrid::geometric(140, 0.0, 30.0, 1.01), AxisGrid::geometric(200, 0.0, 10.0, 1.015)),
         RgGrid::logarithmic(61, 1.0, 1e6), "codex-size"},
    };
    const cr_diffusion::DiffusionModel model(0.02, 0.33, 3e3), no_dpp(0.02, 0.33, 0.0);

    for (const Grid &g : grids) {
        const SpatialGrid &grid = g.grid;
        const RgGrid &Rg = g.Rg;
        const std::string tag = std::string(g.name) + " ";
        Field2D vr(grid, Field2D::Location::RadialFace), vz(grid, Field2D::Location::VerticalFace), gas(grid);
        for (int i = 1; i <= grid.nR(); ++i)
            for (int j = 0; j < grid.nz(); ++j)
                vr(i, j) = 0.1 * std::cos(i + j);
        for (int i = 0; i < grid.nR(); ++i)
            for (int j = 1; j <= grid.nz(); ++j)
                vz(i, j) = 0.1 * std::sin(i - j);
        for (int i = 0; i < grid.nR(); ++i)
            for (int j = 0; j < grid.nz(); ++j)
                gas(i, j) = (i + j) % 5 == 0 ? 0.0 : 1.0 + 0.3 * std::cos(i * j);

        compare(cr_diffusion::Solver(grid, Rg, model, 0.01).tables(), tag + "diffusion rigidity");
        compare(cr_diffusion::Solver(grid, 0.02, 0.01).tables(), tag + "diffusion uniform");
        compare(cr_diffusion::Solver(grid, 0.0, 0.01).tables(), tag + "diffusion inactive");

        cr_advection::Options plm, constant;
        constant.reconstruction = cr_advection::Reconstruction::Constant;
        constant.limiter = cr_advection::Limiter::MC;
        constant.integrator = cr_advection::TimeIntegrator::Euler;
        constant.splitting = cr_advection::Splitting::RadialThenVertical;
        compare(cr_advection::Solver(grid, vr, vz, 0.01, plm).tables(), tag + "advection PLM");
        compare(cr_advection::Solver(grid, vr, vz, 0.0, constant).tables(), tag + "advection constant");

        using cr_momentum::Boundary;
        compare(cr_momentum::Solver(grid, Rg, vr, vz, model, 0.01, Boundary::Outflow, Boundary::ZeroFlux).tables(), tag + "momentum diffusion");
        compare(cr_momentum::Solver(grid, Rg, vr, vz, no_dpp, 30.0, Boundary::ZeroFlux, Boundary::Outflow).tables(), tag + "momentum remap");

        using cross_section::Isotope;
        const std::vector<Isotope> network = {Isotope::O16, Isotope::N15, Isotope::N14, Isotope::C13, Isotope::C12,
                                              Isotope::B11, Isotope::B10, Isotope::Be10, Isotope::Be9, Isotope::Be7};
        const auto nuclear = cr_nuclear::Solver(grid, Rg, gas, network, 40.0, 1.0).tables();
        check(std::count(nuclear.decay.begin(), nuclear.decay.end(), 1) > 0, tag + "nuclear has decay transfers");
        compare(nuclear, tag + "nuclear network");
        compare(cr_nuclear::Solver(grid, Rg, gas, {Isotope::B10, Isotope::C12, Isotope::Be10}, 40.0, 1.4).tables(), tag + "nuclear subset");

        const cr_pp::Solver continuous(Rg, gas, 40.0);
        compare(continuous.tables(), tag + "pp continuous");
        const auto path = write_pp_kernel(Rg);
        const cr_pp::Solver discrete(Rg, gas, 40.0, path);
        const auto pp_discrete = discrete.tables();
        check(pp_discrete.log_width.empty() && !pp_discrete.parent.empty(), tag + "pp discrete layout");
        compare(pp_discrete, tag + "pp discrete");
        std::filesystem::remove(path);
    }

    std::cout << "Device tables: " << checked << " arrays (diffusion, advection, momentum, nuclear, pp; small and codex-size grids) "
              << "round-trip bit for bit through download() and view().\n";
}
