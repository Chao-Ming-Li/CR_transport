#pragma once
// Device copies of the coefficient tables exported by the CPU solvers
// (Solver::tables(), CUDA_PORT_CODEX.md step C1). Each Device*Tables owns the
// device arrays; view() returns a small POD struct of raw pointers that
// kernels take by value. The layouts are exactly those of the host Tables,
// and download() rebuilds the host Tables from the device copies (round-trip
// test, CUDA_PORT_CODEX.md step C2).

#include "cuda_check.cuh"

#include "../momentum_solver.hpp"
#include "../nuclear_solver.hpp"
#include "../pp_solver.hpp"
#include "../spatial_solver.hpp"

namespace cr_cuda {

    // ---- Diffusion (CN-ADI Thomas factors), arrays [kk*nR + i] and [kk*nz + j],
    // kk = uniform ? 0 : k. active == false: advance() leaves the density untouched.
    struct DiffusionView {
        int nR, nz, nrigidity;
        bool uniform, active;
        double half_dt;
        const double *radial_lower, *radial_upper, *radial_a, *radial_cp, *radial_inverse_pivot;
        const double *vertical_lower, *vertical_upper, *vertical_a, *vertical_cp, *vertical_inverse_pivot;
    };

    class DeviceDiffusionTables {
    public:
        using Tables = cr_diffusion::Solver::Tables;
        explicit DeviceDiffusionTables(const Tables &t)
            : nR_(t.nR), nz_(t.nz), nrigidity_(t.nrigidity), uniform_(t.uniform), active_(t.active), half_dt_(t.half_dt),
              radial_lower_(t.radial_lower), radial_upper_(t.radial_upper), radial_a_(t.radial_a),
              radial_cp_(t.radial_cp), radial_inverse_pivot_(t.radial_inverse_pivot),
              vertical_lower_(t.vertical_lower), vertical_upper_(t.vertical_upper), vertical_a_(t.vertical_a),
              vertical_cp_(t.vertical_cp), vertical_inverse_pivot_(t.vertical_inverse_pivot) {}
        DiffusionView view() const {
            return {nR_, nz_, nrigidity_, uniform_, active_, half_dt_,
                    radial_lower_.data(), radial_upper_.data(), radial_a_.data(), radial_cp_.data(), radial_inverse_pivot_.data(),
                    vertical_lower_.data(), vertical_upper_.data(), vertical_a_.data(), vertical_cp_.data(), vertical_inverse_pivot_.data()};
        }
        Tables download() const {
            Tables t;
            t.nR = nR_; t.nz = nz_; t.nrigidity = nrigidity_;
            t.uniform = uniform_; t.active = active_; t.half_dt = half_dt_;
            t.radial_lower = radial_lower_.to_host(); t.radial_upper = radial_upper_.to_host();
            t.radial_a = radial_a_.to_host(); t.radial_cp = radial_cp_.to_host();
            t.radial_inverse_pivot = radial_inverse_pivot_.to_host();
            t.vertical_lower = vertical_lower_.to_host(); t.vertical_upper = vertical_upper_.to_host();
            t.vertical_a = vertical_a_.to_host(); t.vertical_cp = vertical_cp_.to_host();
            t.vertical_inverse_pivot = vertical_inverse_pivot_.to_host();
            return t;
        }

    private:
        int nR_, nz_, nrigidity_;
        bool uniform_, active_;
        double half_dt_;
        DeviceBuffer<double> radial_lower_, radial_upper_, radial_a_, radial_cp_, radial_inverse_pivot_;
        DeviceBuffer<double> vertical_lower_, vertical_upper_, vertical_a_, vertical_cp_, vertical_inverse_pivot_;
    };

    // ---- Advection (PLM face geometry), per-face arrays of size n+1 (entry 0 unused).
    // Kernels divide, as the CPU does: (c-l)/left_spacing, (r-c)/right_spacing,
    // (r-l)/(left_spacing+right_spacing), flux differences /radial_volume and /vertical_width.
    struct AdvectionSideView {
        const double *left_spacing, *right_spacing, *offset;
    };
    struct AdvectionView {
        int nR, nz;
        double dt; // Construction dt; kernels take the step dt as an argument.
        cr_advection::Options options;
        AdvectionSideView radial_positive, radial_negative, vertical_positive, vertical_negative;
        const double *radial_face, *radial_volume, *vertical_width;
        const double *vR, *vZ; // Field2D layouts with ghosts.
        int vR_stride, vZ_stride;
    };

    class DeviceAdvectionTables {
    public:
        using Tables = cr_advection::Solver::Tables;
        explicit DeviceAdvectionTables(const Tables &t)
            : nR_(t.nR), nz_(t.nz), dt_(t.dt), options_(t.options),
              radial_positive_(t.radial_positive), radial_negative_(t.radial_negative),
              vertical_positive_(t.vertical_positive), vertical_negative_(t.vertical_negative),
              radial_face_(t.radial_face), radial_volume_(t.radial_volume), vertical_width_(t.vertical_width),
              vR_(t.vR), vZ_(t.vZ), vR_stride_(t.vR_stride), vZ_stride_(t.vZ_stride) {}
        AdvectionView view() const {
            return {nR_, nz_, dt_, options_,
                    radial_positive_.view(), radial_negative_.view(), vertical_positive_.view(), vertical_negative_.view(),
                    radial_face_.data(), radial_volume_.data(), vertical_width_.data(),
                    vR_.data(), vZ_.data(), vR_stride_, vZ_stride_};
        }
        Tables download() const {
            Tables t;
            t.nR = nR_; t.nz = nz_; t.dt = dt_; t.options = options_;
            t.radial_positive = radial_positive_.download(); t.radial_negative = radial_negative_.download();
            t.vertical_positive = vertical_positive_.download(); t.vertical_negative = vertical_negative_.download();
            t.radial_face = radial_face_.to_host(); t.radial_volume = radial_volume_.to_host();
            t.vertical_width = vertical_width_.to_host();
            t.vR = vR_.to_host(); t.vZ = vZ_.to_host();
            t.vR_stride = vR_stride_; t.vZ_stride = vZ_stride_;
            return t;
        }

    private:
        struct Side {
            explicit Side(const Tables::Side &s)
                : left_spacing(s.left_spacing), right_spacing(s.right_spacing), offset(s.offset) {}
            AdvectionSideView view() const { return {left_spacing.data(), right_spacing.data(), offset.data()}; }
            Tables::Side download() const { return {left_spacing.to_host(), right_spacing.to_host(), offset.to_host()}; }
            DeviceBuffer<double> left_spacing, right_spacing, offset;
        };
        int nR_, nz_;
        double dt_;
        cr_advection::Options options_;
        Side radial_positive_, radial_negative_, vertical_positive_, vertical_negative_;
        DeviceBuffer<double> radial_face_, radial_volume_, vertical_width_, vR_, vZ_;
        int vR_stride_, vZ_stride_;
    };

    // ---- Momentum (log-rigidity PLM remap, Strang split around one CN system).
    // shifts [i*nz + j]; widths and system arrays [k], size n.
    struct MomentumView {
        int nR, nz, n;
        double dt;
        cr_momentum::Boundary lower, upper_boundary;
        bool has_diffusion;
        const double *shifts, *widths;
        const double *left, *right, *multiplier, *upper, *inverse_pivot;
    };

    class DeviceMomentumTables {
    public:
        using Tables = cr_momentum::Solver::Tables;
        explicit DeviceMomentumTables(const Tables &t)
            : nR_(t.nR), nz_(t.nz), n_(t.n), dt_(t.dt), lower_(t.lower), upper_boundary_(t.upper_boundary),
              has_diffusion_(t.has_diffusion), shifts_(t.shifts), widths_(t.widths), left_(t.left), right_(t.right),
              multiplier_(t.multiplier), upper_(t.upper), inverse_pivot_(t.inverse_pivot) {}
        MomentumView view() const {
            return {nR_, nz_, n_, dt_, lower_, upper_boundary_, has_diffusion_, shifts_.data(), widths_.data(),
                    left_.data(), right_.data(), multiplier_.data(), upper_.data(), inverse_pivot_.data()};
        }
        Tables download() const {
            Tables t;
            t.nR = nR_; t.nz = nz_; t.n = n_; t.dt = dt_;
            t.lower = lower_; t.upper_boundary = upper_boundary_; t.has_diffusion = has_diffusion_;
            t.shifts = shifts_.to_host(); t.widths = widths_.to_host();
            t.left = left_.to_host(); t.right = right_.to_host(); t.multiplier = multiplier_.to_host();
            t.upper = upper_.to_host(); t.inverse_pivot = inverse_pivot_.to_host();
            return t;
        }

    private:
        int nR_, nz_, n_;
        double dt_;
        cr_momentum::Boundary lower_, upper_boundary_;
        bool has_diffusion_;
        DeviceBuffer<double> shifts_, widths_, left_, right_, multiplier_, upper_, inverse_pivot_;
    };

    // ---- Nuclear (backward Euler, CSR transfers by (daughter, daughter bin), list order kept).
    struct NuclearView {
        int nR, nz, nRg, count;
        double dt;
        const int *order;                // Size count.
        const double *destruction;       // [s*nRg + k], cm^3/yr.
        const double *decay_rate;        // [s*nRg + k], 1/yr.
        const double *gas;               // [i*nz + j].
        const int *offsets;              // Size count*nRg + 1.
        const int *parent, *parent_bin;
        const double *rate;
        const unsigned char *decay;      // Nonzero: the transfer ignores gas.
    };

    class DeviceNuclearTables {
    public:
        using Tables = cr_nuclear::Solver::Tables;
        explicit DeviceNuclearTables(const Tables &t)
            : nR_(t.nR), nz_(t.nz), nRg_(t.nRg), count_(t.count), dt_(t.dt),
              order_(t.order), destruction_(t.destruction), decay_rate_(t.decay_rate), gas_(t.gas), offsets_(t.offsets),
              parent_(t.parent), parent_bin_(t.parent_bin), rate_(t.rate), decay_(t.decay) {}
        NuclearView view() const {
            return {nR_, nz_, nRg_, count_, dt_, order_.data(), destruction_.data(), decay_rate_.data(), gas_.data(),
                    offsets_.data(), parent_.data(), parent_bin_.data(), rate_.data(), decay_.data()};
        }
        Tables download() const {
            Tables t;
            t.nR = nR_; t.nz = nz_; t.nRg = nRg_; t.count = count_; t.dt = dt_;
            t.order = order_.to_host(); t.destruction = destruction_.to_host(); t.decay_rate = decay_rate_.to_host();
            t.gas = gas_.to_host(); t.offsets = offsets_.to_host(); t.parent = parent_.to_host();
            t.parent_bin = parent_bin_.to_host(); t.rate = rate_.to_host(); t.decay = decay_.to_host();
            return t;
        }

    private:
        int nR_, nz_, nRg_, count_;
        double dt_;
        DeviceBuffer<int> order_;
        DeviceBuffer<double> destruction_, decay_rate_, gas_;
        DeviceBuffer<int> offsets_, parent_, parent_bin_;
        DeviceBuffer<double> rate_;
        DeviceBuffer<unsigned char> decay_;
    };

    // ---- pp losses on the proton density: gas [i*nz + j]; bin arrays [k], size n;
    // CSR incoming transfers by daughter bin, size n + 1 offsets. log_width is empty
    // (null) for the discrete model.
    struct PpView {
        bool continuous;
        int nR, nz, n;
        const double *gas, *log_width, *removal, *loss;
        const int *offsets, *parent;
        const double *coefficient;
    };

    class DevicePpTables {
    public:
        using Tables = cr_pp::Solver::Tables;
        explicit DevicePpTables(const Tables &t)
            : continuous_(t.continuous), nR_(t.nR), nz_(t.nz), n_(t.n), gas_(t.gas), log_width_(t.log_width),
              removal_(t.removal), loss_(t.loss), offsets_(t.offsets), parent_(t.parent), coefficient_(t.coefficient) {}
        PpView view() const {
            return {continuous_, nR_, nz_, n_, gas_.data(), log_width_.data(), removal_.data(), loss_.data(),
                    offsets_.data(), parent_.data(), coefficient_.data()};
        }
        Tables download() const {
            Tables t;
            t.continuous = continuous_; t.nR = nR_; t.nz = nz_; t.n = n_;
            t.gas = gas_.to_host(); t.log_width = log_width_.to_host(); t.removal = removal_.to_host();
            t.loss = loss_.to_host(); t.offsets = offsets_.to_host(); t.parent = parent_.to_host();
            t.coefficient = coefficient_.to_host();
            return t;
        }

    private:
        bool continuous_;
        int nR_, nz_, n_;
        DeviceBuffer<double> gas_, log_width_, removal_, loss_;
        DeviceBuffer<int> offsets_, parent_;
        DeviceBuffer<double> coefficient_;
    };

} // namespace cr_cuda
