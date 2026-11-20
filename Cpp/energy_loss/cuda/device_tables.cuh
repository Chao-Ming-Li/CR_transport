#pragma once
// Device copies of the coefficient tables exported by the CPU solvers
// (Solver::tables(), CUDA_PORT.md step 1). Each Device*Tables owns the
// device arrays; view() returns a small POD struct of raw pointers that
// kernels take by value. The layouts are exactly those of the host Tables.

#include "cuda_check.cuh"

#include "../momentum_solver.hpp"
#include "../nuclear_solver.hpp"
#include "../spatial_solver.hpp"

namespace cr_cuda {

    // ---- Diffusion (CN-ADI Thomas factors), arrays [kk*nR + i] and [kk*nz + j],
    // kk = uniform ? 0 : k.
    struct DiffusionView {
        int nR, nz, nrigidity;
        bool uniform;
        double half_dt;
        const double *radial_lower, *radial_upper, *radial_a, *radial_cp, *radial_inverse_pivot;
        const double *vertical_lower, *vertical_upper, *vertical_a, *vertical_cp, *vertical_inverse_pivot;
    };

    class DeviceDiffusionTables {
    public:
        explicit DeviceDiffusionTables(const cr_diffusion::Solver::Tables &t)
            : nR_(t.nR), nz_(t.nz), nrigidity_(t.nrigidity), uniform_(t.uniform), half_dt_(t.half_dt),
              radial_lower_(t.radial_lower), radial_upper_(t.radial_upper), radial_a_(t.radial_a),
              radial_cp_(t.radial_cp), radial_inverse_pivot_(t.radial_inverse_pivot),
              vertical_lower_(t.vertical_lower), vertical_upper_(t.vertical_upper), vertical_a_(t.vertical_a),
              vertical_cp_(t.vertical_cp), vertical_inverse_pivot_(t.vertical_inverse_pivot) {}
        DiffusionView view() const {
            return {nR_, nz_, nrigidity_, uniform_, half_dt_,
                    radial_lower_.data(), radial_upper_.data(), radial_a_.data(), radial_cp_.data(), radial_inverse_pivot_.data(),
                    vertical_lower_.data(), vertical_upper_.data(), vertical_a_.data(), vertical_cp_.data(), vertical_inverse_pivot_.data()};
        }

    private:
        int nR_, nz_, nrigidity_;
        bool uniform_;
        double half_dt_;
        DeviceBuffer<double> radial_lower_, radial_upper_, radial_a_, radial_cp_, radial_inverse_pivot_;
        DeviceBuffer<double> vertical_lower_, vertical_upper_, vertical_a_, vertical_cp_, vertical_inverse_pivot_;
    };

    // ---- Advection (PLM face geometry), per-face arrays of size n+1.
    struct AdvectionSideView {
        const double *inverse_left, *inverse_right, *inverse_central, *offset;
    };
    struct AdvectionView {
        int nR, nz;
        double dt; // Construction dt; kernels take the step dt as an argument.
        cr_advection::Options options;
        bool radial_active, vertical_active;
        AdvectionSideView radial_positive, radial_negative, vertical_positive, vertical_negative;
        const double *radial_face, *inverse_radial_volume, *inverse_vertical_width;
        const double *vR, *vZ; // Field2D layouts with ghosts.
        int vR_stride, vZ_stride;
    };

    class DeviceAdvectionTables {
    public:
        explicit DeviceAdvectionTables(const cr_advection::Solver::Tables &t)
            : nR_(t.nR), nz_(t.nz), dt_(t.dt), options_(t.options),
              radial_active_(t.radial_active), vertical_active_(t.vertical_active),
              radial_positive_(t.radial_positive), radial_negative_(t.radial_negative),
              vertical_positive_(t.vertical_positive), vertical_negative_(t.vertical_negative),
              radial_face_(t.radial_face), inverse_radial_volume_(t.inverse_radial_volume),
              inverse_vertical_width_(t.inverse_vertical_width), vR_(t.vR), vZ_(t.vZ),
              vR_stride_(t.vR_stride), vZ_stride_(t.vZ_stride) {}
        AdvectionView view() const {
            return {nR_, nz_, dt_, options_, radial_active_, vertical_active_,
                    radial_positive_.view(), radial_negative_.view(), vertical_positive_.view(), vertical_negative_.view(),
                    radial_face_.data(), inverse_radial_volume_.data(), inverse_vertical_width_.data(),
                    vR_.data(), vZ_.data(), vR_stride_, vZ_stride_};
        }

    private:
        struct Side {
            explicit Side(const cr_advection::Solver::Tables::Side &s)
                : inverse_left(s.inverse_left), inverse_right(s.inverse_right),
                  inverse_central(s.inverse_central), offset(s.offset) {}
            AdvectionSideView view() const {
                return {inverse_left.data(), inverse_right.data(), inverse_central.data(), offset.data()};
            }
            DeviceBuffer<double> inverse_left, inverse_right, inverse_central, offset;
        };
        int nR_, nz_;
        double dt_;
        cr_advection::Options options_;
        bool radial_active_, vertical_active_;
        Side radial_positive_, radial_negative_, vertical_positive_, vertical_negative_;
        DeviceBuffer<double> radial_face_, inverse_radial_volume_, inverse_vertical_width_, vR_, vZ_;
        int vR_stride_, vZ_stride_;
    };

    // ---- Momentum (CN in rigidity), system arrays [system*n + k], cell_system [i*nz + j].
    struct MomentumView {
        int nR, nz, n, nsystems;
        const double *lower, *diagonal, *upper, *sub, *cp, *inverse_pivot;
        const int *cell_system;
    };

    class DeviceMomentumTables {
    public:
        explicit DeviceMomentumTables(const cr_momentum::Solver::Tables &t)
            : nR_(t.nR), nz_(t.nz), n_(t.n), nsystems_(t.nsystems),
              lower_(t.lower), diagonal_(t.diagonal), upper_(t.upper),
              sub_(t.sub), cp_(t.cp), inverse_pivot_(t.inverse_pivot), cell_system_(t.cell_system) {}
        MomentumView view() const {
            return {nR_, nz_, n_, nsystems_, lower_.data(), diagonal_.data(), upper_.data(),
                    sub_.data(), cp_.data(), inverse_pivot_.data(), cell_system_.data()};
        }

    private:
        int nR_, nz_, n_, nsystems_;
        DeviceBuffer<double> lower_, diagonal_, upper_, sub_, cp_, inverse_pivot_;
        DeviceBuffer<int> cell_system_;
    };

    // ---- Nuclear (backward Euler, CSR transfers by (daughter, daughter bin)).
    struct NuclearView {
        int nR, nz, nRg, count;
        double dt;
        const int *order;          // Size count.
        const double *destruction; // [s*nRg + k].
        const double *gas;         // [i*nz + j].
        const int *offsets;        // Size count*nRg + 1.
        const int *parent, *parent_bin;
        const double *rate;
    };

    class DeviceNuclearTables {
    public:
        explicit DeviceNuclearTables(const cr_nuclear::Solver::Tables &t)
            : nR_(t.nR), nz_(t.nz), nRg_(t.nRg), count_(t.count), dt_(t.dt),
              order_(t.order), destruction_(t.destruction), gas_(t.gas), offsets_(t.offsets),
              parent_(t.parent), parent_bin_(t.parent_bin), rate_(t.rate) {}
        NuclearView view() const {
            return {nR_, nz_, nRg_, count_, dt_, order_.data(), destruction_.data(), gas_.data(),
                    offsets_.data(), parent_.data(), parent_bin_.data(), rate_.data()};
        }

    private:
        int nR_, nz_, nRg_, count_;
        double dt_;
        DeviceBuffer<int> order_;
        DeviceBuffer<double> destruction_, gas_;
        DeviceBuffer<int> offsets_, parent_, parent_bin_;
        DeviceBuffer<double> rate_;
    };

} // namespace cr_cuda
